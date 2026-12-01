"""Compare captured generation joins to single-WAV controls and source speech."""

import argparse
import json
import math
from pathlib import Path
import re
import subprocess
import tempfile

import numpy as np
from scipy.io import wavfile
from scipy.signal import correlate, find_peaks, resample_poly

from render import CASES, LEFT, PAUSE, RATE, REVISION, RIGHT, ROOT, sha


def read_audio(path):
    sample_rate, samples = wavfile.read(path)
    audio = samples if samples.ndim == 1 else samples[:, 0]
    signal = audio.astype(np.float64)
    if audio.dtype.kind == "i":
        signal /= 1 << (8 * audio.dtype.itemsize - 1)
    if not len(signal) or not np.isfinite(signal).all():
        raise ValueError(f"Cannot score empty or nonfinite audio: {path}")
    return sample_rate, signal


def resample(audio, source, target):
    divisor = math.gcd(source, target)
    return resample_poly(audio, target // divisor, source // divisor)


def words(text):
    return re.findall(r"[a-z]+", text.lower())


def transcribe(signal, rate, binary, checkpoint):
    with tempfile.TemporaryDirectory(prefix="a03-asr-") as scratch:
        path = Path(scratch) / "asr.wav"
        pcm = np.clip(resample(signal, rate, 16_000) * 32768, -32768, 32767)
        wavfile.write(path, 16_000, pcm.astype(np.int16))
        subprocess.run(
            [binary, "-ng", "-m", checkpoint, "-t", "2", "-l", "en",
             "-otxt", "-of", str(path.with_suffix("")), str(path)],
            check=True, capture_output=True, timeout=45,
        )
        return path.with_suffix(".txt").read_text().strip()


def find_segment(signal, motif):
    length = len(motif)
    if len(signal) < length:
        raise ValueError("Capture ends before the reference segment duration.")
    sums = np.concatenate(([0], np.cumsum(signal * signal)))
    powers = sums[length:] - sums[:-length]
    dots = correlate(signal, motif, mode="valid", method="fft")
    score = dots / np.sqrt(np.maximum(powers, 1e-14) * np.dot(motif, motif))
    peak = int(np.argmax(score))
    return peak, round(float(score[peak]), 7)


def pitch(audio, rate):
    frame = rate * 40 // 1000
    hop = rate // 100
    low_lag, high_lag = rate // 380, rate // 65
    voiced = []
    for start in range(0, len(audio) - frame + 1, hop):
        block = audio[start:start + frame]
        block = block - block.mean()
        if np.sqrt(np.mean(block * block)) < .012:
            continue
        correlation = correlate(block, block, method="fft")[frame - 1:frame + high_lag]
        prefix = np.concatenate(([0], np.cumsum(block * block)))
        lags = np.arange(high_lag + 1)
        powers = np.sqrt(prefix[frame - lags] * (prefix[-1] - prefix[lags]))
        normalized = correlation / np.maximum(powers, 1e-12)
        peaks = find_peaks(normalized[low_lag:])[0] + low_lag
        if len(peaks):
            threshold = max(.75, .95 * np.max(normalized[peaks]))
            acceptable = peaks[normalized[peaks] >= threshold]
            if len(acceptable):
                voiced.append(rate / acceptable[0])
    return {"voicedWindows": len(voiced), "medianHz": round(float(np.median(voiced)), 2) if voiced else None}


class VoiceScorer:
    def __init__(self, snapshot):
        import mlx.core as mx
        from mlx_audio.tts.models.qwen3_tts.config import ModelConfig
        from mlx_audio.tts.models.qwen3_tts.qwen3_tts import Model, mel_spectrogram
        from mlx_audio.tts.models.qwen3_tts.speaker_encoder import Qwen3TTSSpeakerEncoder

        mx.set_default_device(mx.cpu)
        config = ModelConfig.from_dict(json.loads((snapshot / "config.json").read_text()))
        self.encoder = Qwen3TTSSpeakerEncoder(config.speaker_encoder_config)
        weights = Model.sanitize({
            key: value for key, value in mx.load(str(snapshot / "model.safetensors")).items()
            if key.startswith("speaker_encoder.")
        })
        self.encoder.load_weights([(key.removeprefix("speaker_encoder."), value) for key, value in weights.items()])
        mx.eval(self.encoder.parameters())
        self.mels, self.array = mel_spectrogram, mx.array
        self.refs = {}
        catalog = json.loads((ROOT / "assets/voice_library/library.json").read_text())
        for voice in catalog["voices"]:
            if voice["id"] in ("library_clara", "library_hugo"):
                path = ROOT / voice["asset"]
                if sha(path) != voice["sha256"]:
                    raise ValueError(f"Unexpected reference digest: {path}")
                rate, audio = read_audio(path)
                self.refs[voice["id"]] = self.embedding(audio, rate)

    def embedding(self, audio, rate):
        pcm = resample(audio, rate, RATE).astype(np.float32)
        mels = self.mels(self.array(pcm), n_fft=1024, num_mels=128, sample_rate=RATE,
                         hop_size=256, win_size=1024, fmin=0, fmax=12000)
        vector = np.asarray(self.encoder(mels)).reshape(-1).astype(np.float64)
        return vector / np.linalg.norm(vector)

    def measure(self, audio, rate):
        vector = self.embedding(audio, rate)
        return vector, {voice: round(float(vector @ ref), 5) for voice, ref in self.refs.items()}


def capture(run, expected_order):
    receipt = json.loads((run / "runner.json").read_text())
    timing = receipt["capture"]
    onset_trim = receipt["fixture"]["onsetTrimFrames"]
    if type(onset_trim) is not int or onset_trim < 0:
        raise ValueError(f"Invalid opening trim in fixture receipt: {run}")
    if onset_trim:
        expected_order[0] += f".onset-{onset_trim}.wav"
    if not (
        receipt["signatureVerified"] and receipt["readerExited"] and not receipt["survivors"]
        and not receipt["guard"]["events"] and receipt["fixture"]["seenFileOrder"] == expected_order
        and receipt["remainingReaders"] == receipt["priorReaders"]
        and receipt["currentDefaultOutput"] == receipt["priorDefaultOutput"]
        and receipt["observedRoutesAndSystemDefaults"]
        and all(route[0] == "BlackHole16ch_UID" for route in receipt["observedRoutesAndSystemDefaults"])
        and timing["status"] == "complete" and not timing["errors"]
        and all(timing[key] == 0 for key in ("droppedBuffers", "timestampDiscontinuities", "deviceOverloads"))
    ):
        raise ValueError(f"Invalid capture, playback order or lifecycle: {run}")
    path = run / "capture.wav"
    rate, audio = read_audio(path)
    if float(rate) != timing["sampleRate"]:
        raise ValueError(f"Capture timing disagrees with WAV rate: {run}")
    return rate, audio, {"bundleId": receipt["bundleId"], "wavSha256": sha(path),
                         "appSha256": receipt["appSha256"], "frames": len(audio), "onsetTrimSourceFrames": onset_trim}


def score_capture(case, control_run, joined_run):
    control_rate, control, control_receipt = capture(control_run, ["source-24k.wav"])
    rate, joined, joined_receipt = capture(joined_run, ["part0.wav", "part1.wav", "part2.wav"])
    if rate != control_rate or rate != 2 * RATE:
        raise ValueError("Expected matched process captures at the same 48 kHz output rate.")
    bounds = json.loads((case / "fixture.json").read_text())["bounds"]
    source_rate, source = read_audio(case / "source-24k.wav")
    if not (
        len(bounds) == 4 and bounds[0] == 0 and 0 < bounds[1] < bounds[2] < bounds[3]
        and bounds[3] == len(source) and source_rate == RATE and bounds[2] - bounds[1] == PAUSE
        and not np.any(source[bounds[1]:bounds[2]])
    ):
        raise ValueError(f"Fixture must contain exactly the authored silent interval: {case}")
    trim = control_receipt["onsetTrimSourceFrames"]
    if trim != joined_receipt["onsetTrimSourceFrames"] or trim >= bounds[1]:
        raise ValueError("Control and joined replay require the same valid opening trim.")
    left_frames, right_start, total = ((frame - trim) * 2 for frame in bounds[1:])
    candidate = resample(source[trim:], RATE, rate)
    start, control_match = find_segment(control, candidate[:left_frames])
    expected = control[start:start + total]
    if len(expected) != total:
        raise ValueError("The control lacks the full expected audio.")
    expected_right_start, control_right_match = find_segment(control, candidate[right_start:])
    if expected_right_start != start + right_start or min(control_match, control_right_match) < .95:
        raise ValueError("Control speech does not match both source clips at the expected offsets.")
    left_start, left_match = find_segment(joined, expected[:left_frames])
    observed_right_start, right_match = find_segment(joined, expected[right_start:])
    aligned = joined[left_start:left_start + total]
    if len(aligned) != total:
        raise ValueError("Joined capture lacks the expected emitted extent.")
    error = aligned - expected
    max_error = float(np.max(np.abs(error)))
    extra = observed_right_start - left_start - right_start
    pause_peak = float(np.max(np.abs(aligned[left_frames + 64:right_start - 64])))
    return rate, aligned, left_frames, right_start, {
        "control": control_receipt, "join": joined_receipt,
        "placementStartFrame": left_start, "rightStartFrame": observed_right_start,
        "leftCorrelation": left_match, "rightCorrelation": right_match,
        "devicePauseFrames": right_start - left_frames, "extraDeviceFrames": extra,
        "interiorPausePeak": pause_peak, "exactEqualFrames": int(np.count_nonzero(error == 0)),
        "comparedDeviceFrames": total, "maxSampleError": max_error,
        "placementPassed": extra == 0 and min(left_match, right_match) >= .999 and pause_peak < 1e-5
        and max_error < .001,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("renders", type=Path)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("whisper_model", type=Path)
    parser.add_argument("--whisper", default="whisper-cli")
    parser.add_argument("--case", metavar=("NAME", "CONTROL_RUN", "JOIN_RUN"), nargs=3, action="append", required=True)
    args = parser.parse_args()
    if args.snapshot.resolve().name != REVISION or not args.whisper_model.is_file():
        parser.error("The pinned local Qwen snapshot and local whisper.cpp model must exist.")
    voice = VoiceScorer(args.snapshot)
    whisper = (args.whisper, args.whisper_model)
    raw_left_rate, raw_left_pcm = read_audio(args.renders / "left.wav")
    raw_left = transcribe(raw_left_pcm, raw_left_rate, *whisper)
    report = {
        "whisperModelSha256": sha(args.whisper_model),
        "speakerReferenceCosine": round(float(voice.refs["library_clara"] @ voice.refs["library_hugo"]), 5),
        "utterance": f"{LEFT}. {RIGHT}", "rawLeftTranscript": raw_left, "cases": {},
    }
    for name, control, joined in args.case:
        if name not in CASES or name in report["cases"]:
            parser.error(f"Unknown or duplicate capture case: {name}.")
        rate, signal, left_end, right_start, placement = score_capture(args.renders / name, Path(control), Path(joined))
        left, right = signal[:left_end], signal[right_start:]
        left_vector, left_speakers = voice.measure(left, rate)
        right_vector, right_speakers = voice.measure(right, rate)
        recognized = transcribe(signal, rate, *whisper)
        raw_path = args.renders / f"{CASES[name]}.wav"
        raw_rate, raw = read_audio(raw_path)
        raw_right = transcribe(raw, raw_rate, *whisper)
        expected_voice = "library_hugo" if name == "other-voice" else "library_clara"
        pitch_span = rate * 3 // 4
        report["cases"][name] = {
            **placement, "rawRightTranscript": raw_right, "emittedTranscript": recognized,
            "wordOrderPassed": words(recognized) == words(f"{LEFT}. {RIGHT}")
            and words(raw_left) == words(LEFT) and words(raw_right) == words(RIGHT),
            "leftVoiceMatchesClara": max(left_speakers, key=left_speakers.get) == "library_clara",
            "expectedRightVoice": expected_voice,
            "rightVoiceMatchesExpected": max(right_speakers, key=right_speakers.get) == expected_voice,
            "leftVoiceScores": left_speakers, "rightVoiceScores": right_speakers,
            "leftRightVoiceCosine": round(float(left_vector @ right_vector), 5),
            "leftEndPitch": pitch(left[-pitch_span:], rate), "rightStartPitch": pitch(right[:pitch_span], rate),
        }
    print(json.dumps(report, indent=2))
    return 0 if all(
        case[key] for case in report["cases"].values()
        for key in ("placementPassed", "wordOrderPassed", "leftVoiceMatchesClara", "rightVoiceMatchesExpected")
    ) else 1


if __name__ == "__main__":
    raise SystemExit(main())
