import unittest

import numpy as np
from scipy.signal import chirp, resample_poly

from score_moss_tail import SOURCE_RATE, TAIL_GATE, compare_transfer, learn_transfer, score_turn


class MossTailScoringTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Distinct voiced and frication-like regions keep placement unambiguous while
        # making a half-source-sample offset observable in the final active window.
        t = np.arange(SOURCE_RATE) / SOURCE_RATE
        envelope = np.sin(np.pi * t / .75) ** 2
        body = envelope * (.18 * chirp(t, 210, .75, 480) + .06 * chirp(t, 700, .75, 10_900))
        tail = .035 * chirp(t, 6_500, 1, 9_500)
        cls.source = np.where(t < .75, body, tail)
        cls.reference = .5 * resample_poly(cls.source, 2, 1)

    def score(self, signal, start=321):
        return score_turn(self.source, np.pad(signal, (start, 512)))

    def test_global_odd_phase_reproduces_legacy_false_failure(self):
        self.assertEqual(TAIL_GATE, .94)
        even, _ = self.score(self.reference, 320)
        odd, _ = self.score(self.reference, 321)
        self.assertEqual(even["phaseCorrectionFrames48kHz"], 0)
        self.assertEqual(abs(odd["phaseCorrectionFrames48kHz"]), 1)
        self.assertEqual(odd["bodyAlignedStartFrame48kHz"], 321)
        self.assertGreaterEqual(even["legacyTailCosine"], .94)
        self.assertLess(odd["legacyTailCosine"], .94)
        self.assertTrue(odd["alignedTailPassed"])
        self.assertAlmostEqual(odd["alignedTailCosine48kHz"], 1., places=12)

    def test_tail_only_phase_shift_remains_a_failure(self):
        start = 3 * len(self.reference) // 4
        shifted = np.r_[self.reference[:start], 0., self.reference[start:-1]]
        result, _ = self.score(shifted)
        self.assertEqual(result["bodyAlignedStartFrame48kHz"], 321)
        self.assertFalse(result["alignedTailPassed"])

    def test_tail_truncation_remains_a_failure_with_a_complete_capture(self):
        truncated = self.reference.copy()
        truncated[-len(truncated) // 8:] = 0.
        result, _ = self.score(truncated)
        self.assertEqual(result["bodyAlignedStartFrame48kHz"], 321)
        self.assertFalse(result["alignedTailPassed"])
        self.assertLess(result["lastCaptureSampleAtMinus100dBFS48kHz"],
                        result["lastSourceSampleAtMinus94dBFS48kHz"])

    def test_transfer_calibration_reports_tail_attenuation_cosine_cannot_see(self):
        intact, observed = self.score(self.reference)
        taps, training_frames = learn_transfer(self.source, observed)
        self.assertLessEqual(training_frames, intact["tailSourceFrames"][0])
        baseline = compare_transfer(self.source, observed, intact["tailSourceFrames"], taps)
        fade = self.reference.copy()
        fade[2 * intact["tailSourceFrames"][0]:] *= .3
        result, observed = self.score(fade)
        self.assertTrue(result["alignedTailPassed"])
        attenuated = compare_transfer(self.source, observed, result["tailSourceFrames"], taps)
        self.assertAlmostEqual(attenuated["tailGainRelativeToPredicted"] /
                               baseline["tailGainRelativeToPredicted"], .3, places=3)
        self.assertGreater(attenuated["tailResidualRelativeToPredicted"],
                           baseline["tailResidualRelativeToPredicted"] + .1)


if __name__ == "__main__":
    unittest.main()
