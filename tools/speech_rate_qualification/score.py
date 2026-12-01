"""Measure emitted Kokoro speech and compare with independent WAV export."""
import json
from pathlib import Path
import sys

import numpy as np
from scipy.io import wavfile
from scipy.signal import correlate, find_peaks, resample_poly


def read_mono(path):
    rate, pcm = wavfile.read(path)
    if pcm.ndim == 2:
        pcm = pcm[:, 0]
    scale = np.iinfo(pcm.dtype).max + 1 if np.issubdtype(pcm.dtype, np.signedinteger) else 1
    pcm = pcm.astype(float) / scale
    if not np.isfinite(pcm).all() or not np.any(pcm):
        raise ValueError(f'{path} has no finite audible PCM')
    return rate, pcm


def match(signal, motif):
    if len(signal) < len(motif):
        raise ValueError('Reference passage exceeds its capture window')
    cumulative = np.concatenate(([0.0], np.cumsum(signal * signal)))
    powers = cumulative[len(motif):] - cumulative[:-len(motif)]
    dots = correlate(signal, motif, mode='valid', method='fft')
    scores = dots / np.sqrt(np.maximum(powers, np.finfo(float).eps) * np.dot(motif, motif))
    location = int(np.argmax(scores))
    return location, float(scores[location])


def pitch(signal, rate):
    # Estimate fundamental from periodic 45 ms speech frames. Ignore quiet,
    # unvoiced and ambiguous frames; report median and sample count together.
    low, high = round(rate / 380), round(rate / 70)
    width, step = round(.045 * rate), round(.0125 * rate)
    limit = 0.055 * np.max(np.abs(signal))
    candidates = []
    for offset in range(0, len(signal) - width, step):
        frame = signal[offset:offset + width].copy()
        frame -= np.mean(frame)
        if np.std(frame) < limit:
            continue
        ac = correlate(frame, frame, mode='full', method='fft')[width - 1:]
        ac /= ac[0] * (1.0 - np.arange(width) / width)
        peaks = find_peaks(ac[low:high + 1], height=.68)[0] + low
        if len(peaks):
            strongest = max(ac[peaks])
            lag = next(peak for peak in peaks if ac[peak] >= .9 * strongest)
            candidates.append(rate / lag)
    if len(candidates) < 10:
        raise ValueError('Pitch unavailable: fewer than 10 periodic speech frames')
    return {'medianHz': round(float(np.median(candidates)), 2),
            'frames': len(candidates)}


def score(run):
    runner = json.loads((run / 'runner.json').read_text())
    receipt = runner['fixture']
    capture_rate, capture = read_mono(run / 'capture.wav')
    timing = runner['capture']
    if timing['frames'] != len(capture) or timing['sampleRate'] != capture_rate:
        raise ValueError('Capture WAV does not match the signed runner receipt')
    origin = timing['firstPacketReceivedUnixMicros']

    exports = {}
    for export in receipt['exports']:
        rate, wave = read_mono(run / 'io' / export['file'])
        exports[export['rate']] = (
            resample_poly(wave, capture_rate, rate),
            {'sampleRate': rate, 'frames': len(wave), 'durationSeconds': len(wave) / rate},
        )

    passes = []
    for row in receipt['passes']:
        reference, export = exports[row['rate']]
        active = np.flatnonzero(np.abs(reference) > .006)
        active_start, active_end = int(active[0]), int(active[-1]) + 1
        template = reference[active_start:active_end]
        request, eof = (event['unixMicros'] for event in row['events'])
        to_frame = lambda time: round((time - origin) / 1e6 * capture_rate)
        start = max(0, to_frame(request) - capture_rate // 5)
        end = min(len(capture), to_frame(eof) + capture_rate // 4)
        segment = capture[start:end]
        placement, full_correlation = match(segment, template)
        interval = capture_rate // 5
        first, first_correlation = match(segment, template[:interval])
        last, last_correlation = match(segment, template[-interval:])
        sample = segment[placement:placement + len(template)]
        passes.append({
            'rate': row['rate'],
            'voice': row['voice'],
            'playerSpeeds': list({event['playerSpeed'] for event in row['events']}),
            'export': export,
            'captureFromFirstToLastActiveSeconds': (last + interval - first) / capture_rate,
            'referenceActiveSeconds': len(template) / capture_rate,
            'fullCorrelation': round(full_correlation, 6),
            'firstCorrelation': round(first_correlation, 6),
            'lastCorrelation': round(last_correlation, 6),
            'capturePitch': pitch(sample, capture_rate),
            'exportPitch': pitch(template, capture_rate),
            'rawFileCount': len(row['raw']),
            'regeneratedChunks': sum(m['metric'] == 'chunkRegenerated' for m in row['metrics']),
        })

    slow, fast, restored = receipt['passes']
    raw_new_rate_adds = bool(slow['raw'] and set(fast['raw']) - set(slow['raw']))
    raw_restored_unchanged = fast['raw'] == restored['raw'] and all(
        fast['raw'].get(key) == value for key, value in slow['raw'].items()
    )
    bounded_pass = (
        receipt.get('error') is None and raw_new_rate_adds and raw_restored_unchanged
        and passes[0]['regeneratedChunks'] > 0 and passes[1]['regeneratedChunks'] > 0
        and passes[2]['regeneratedChunks'] == 0
        and passes[0]['export']['durationSeconds'] > passes[1]['export']['durationSeconds']
        and passes[0]['captureFromFirstToLastActiveSeconds'] > passes[1]['captureFromFirstToLastActiveSeconds']
        and all(
            case['playerSpeeds'] == [1.0]
            and min(case['fullCorrelation'], case['firstCorrelation'], case['lastCorrelation']) > .9
            and abs(case['captureFromFirstToLastActiveSeconds'] - case['referenceActiveSeconds']) < .035
            and abs(case['capturePitch']['medianHz'] - case['exportPitch']['medianHz']) < 3
            for case in passes
        )
    )
    return {'boundedPass': bounded_pass, 'passes': passes,
            'rawNewRateAdds': raw_new_rate_adds, 'rawRestoredUnchanged': raw_restored_unchanged,
            'bookBytes': receipt['bookBytes'], 'captureRate': capture_rate,
            'maxPacketGapSeconds': timing['maxPacketGapSeconds']}


if __name__ == '__main__':
    result = score(Path(sys.argv[1]))
    print(json.dumps(result, indent=2))
    sys.exit(0 if result['boundedPass'] else 1)
