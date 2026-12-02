"""Diagnose the signed MOSS tail comparison using retained reader and tap WAVs."""

import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
from scipy.signal import correlate, resample_poly

from diagnose_packet_capture import match, read


SOURCE_RATE = 24_000
CAPTURE_RATE = 48_000
TAIL_FRAMES = SOURCE_RATE // 4
TAIL_GATE = .94
ACTIVE_PEAK = .015
ACTIVE_WINDOW_RMS = .002
FILTER_RADIUS = 24
LOSS_COUNTERS = (
    "droppedBuffers", "poolOverflows", "deviceOverloads", "timestampDiscontinuities",
    "formatChanges", "callbackStalls",
)


def cosine(expected, observed):
    denominator = np.linalg.norm(expected) * np.linalg.norm(observed)
    return float(expected @ observed / denominator) if denominator else 0.


def final_active_frame(source):
    active = np.flatnonzero(np.abs(source) >= ACTIVE_PEAK)
    if not len(active) or active[-1] + 1 <= TAIL_FRAMES:
        raise ValueError("Expected an active 250 ms tail and preceding speech for alignment")
    return int(active[-1]) + 1


def first_low_window(source, legacy, corrected, active_end):
    # This finer diagnostic exposes whether phase error begins before the inherited tail window.
    frames = SOURCE_RATE // 20
    for start in range(0, active_end - frames + 1, frames):
        window = slice(start, start + frames)
        expected = source[window]
        if np.linalg.norm(expected) / np.sqrt(frames) < ACTIVE_WINDOW_RMS:
            continue
        score = cosine(expected, legacy[window])
        if score < TAIL_GATE:
            return {
                "startSourceFrame": start, "endSourceFrame": window.stop, "legacyCosine": score,
                "alignedCosine": cosine(expected, corrected[window]),
            }
    return None


def score_turn(source, capture):
    active_end = final_active_frame(source)
    tail_start = active_end - TAIL_FRAMES
    reference = resample_poly(source, 2, 1)
    if len(capture) < len(reference):
        raise ValueError("Capture is shorter than the expected turn")

    original_grid = resample_poly(capture, 1, 2)
    old_start = int(np.argmax(correlate(original_grid, source, mode="valid", method="fft")))
    old_observed = original_grid[old_start:old_start + len(source)]

    # Choose one offset from the speech before the scored tail and keep it for the whole turn.
    body = reference[:2 * tail_start]
    start, body_cosine = match(capture, body)
    observed = capture[start:start + len(reference)]
    if len(observed) != len(reference):
        raise ValueError("Capture ends before the expected turn ends")
    if body_cosine < TAIL_GATE:
        raise ValueError(f"Could not align the preceding speech at 48 kHz: {body_cosine:.6f}")
    phase = start % 2
    rephased = resample_poly(capture[phase:], 1, 2)
    aligned = rephased[start // 2:start // 2 + len(source)]

    source_tail = slice(tail_start, active_end)
    capture_tail = slice(2 * tail_start, 2 * active_end)
    native_tail = cosine(reference[capture_tail], observed[capture_tail])
    latest_expected = int(np.flatnonzero(np.abs(source) >= 2e-5)[-1]) * 2 + 1
    latest_observed = int(np.flatnonzero(np.abs(observed) >= 1e-5)[-1]) + 1
    return {
        "sourceFrames": len(source),
        "legacyStartFrame48kHz": old_start * 2,
        "bodyAlignedStartFrame48kHz": start,
        "phaseCorrectionFrames48kHz": start - old_start * 2,
        "legacyFullWaveformCosine": cosine(source, old_observed),
        "alignedFullWaveformCosine48kHz": cosine(reference, observed),
        "tailSourceFrames": [tail_start, active_end],
        "legacyTailCosine": cosine(source[source_tail], old_observed[source_tail]),
        "alignedTailCosine24kHz": cosine(source[source_tail], aligned[source_tail]),
        "alignedTailCosine48kHz": native_tail,
        "firstLegacyWindowBelowGate": first_low_window(source, old_observed, aligned, active_end),
        "lastSourceSampleAtMinus94dBFS48kHz": latest_expected,
        "lastCaptureSampleAtMinus100dBFS48kHz": latest_observed,
        "alignedTailPassed": native_tail >= TAIL_GATE,
    }, observed


def transfer_input(source):
    return np.lib.stride_tricks.sliding_window_view(
        np.pad(source, FILTER_RADIUS), 2 * FILTER_RADIUS + 1,
    )


def learn_transfer(source, observed):
    # Each tap phase is fitted on an earlier body segment used only for calibration.
    frames = min(SOURCE_RATE, final_active_frame(source) - TAIL_FRAMES - FILTER_RADIUS)
    inputs = transfer_input(source)[:frames]
    outputs = observed[:2 * frames].reshape(-1, 2)
    if len(inputs) < 2 * FILTER_RADIUS + 1:
        raise ValueError("Too little preceding speech to fit the optional transfer control")
    return np.linalg.lstsq(inputs, outputs, rcond=None)[0], frames


def compare_transfer(source, observed, tail_frames, taps):
    tested = transfer_input(source)[slice(*tail_frames)]
    expected = (tested @ taps).ravel()
    actual = observed[2 * tail_frames[0]:2 * tail_frames[1]]
    predicted_power = float(expected @ expected)
    if not predicted_power:
        raise ValueError("The calibrated transfer did not predict any tail energy")
    return {
        "tailCosine": cosine(expected, actual),
        "tailResidualRelativeToPredicted": float(np.linalg.norm(expected - actual) / np.sqrt(predicted_power)),
        "tailGainRelativeToPredicted": float(expected @ actual / predicted_power),
    }


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_run(root, expected_sha):
    audio = root / "actual.wav"
    capture_sha = sha256(audio)
    if capture_sha != expected_sha:
        raise ValueError(f"Capture SHA-256 mismatch: {audio}")
    rate, capture = read(audio)
    timing_path = root / "actual.wav.timing.json"
    reader_path = root / "app-io/receipt.json"
    timing = json.loads(timing_path.read_text())
    reader = json.loads(reader_path.read_text())
    if not (
        rate == timing["sampleRate"] == CAPTURE_RATE
        and len(capture) == timing["frames"]
        and reader["pid"] == timing["appPid"]
        and reader["passed"] and reader["turns"] and not reader["cleanupErrors"]
        and timing["mechanism"] == "CoreAudioProcessTap"
        and timing["status"] == "complete" and not timing["errors"]
        and all(timing[key] == 0 for key in LOSS_COUNTERS)
    ):
        raise ValueError(f"Expected completed playback and a loss-free matching process tap: {root}")

    turns = []
    for turn in reader["turns"]:
        packet_sha = []
        packet_pcm = []
        for packet in turn["queuedAudio"]:
            path = root / "app-io" / Path(packet["path"]).name
            digest = sha256(path)
            packet_rate, pcm = read(path)
            if not (
                digest == packet["sha256"] and packet_rate == packet["sampleRate"] == SOURCE_RATE
                and packet["channels"] == 1 and packet["bitsPerSample"] == 16
                and len(pcm) * 2 == packet["pcmBytes"]
            ):
                raise ValueError(f"Invalid queued packet: {path}")
            packet_sha.append(digest)
            packet_pcm.append(pcm)
        turns.append((turn["turn"], packet_sha, np.concatenate(packet_pcm)))

    metadata = {
        "run": root.name, "captureSHA256": capture_sha, "captureFrames48kHz": len(capture),
        "captureTimingSHA256": sha256(timing_path), "readerReceiptSHA256": sha256(reader_path),
        "runnerReceiptSHA256": sha256(root / "runner.json"),
    }
    return metadata, capture, turns


def diagnose(runs, calibrate):
    reports = []
    taps = None
    calibration = None
    for root, capture_sha in runs:
        metadata, capture, turns = load_run(Path(root), capture_sha)
        rows = []
        end = 0
        for turn, packet_sha, source in turns:
            row, observed = score_turn(source, capture)
            start = row["bodyAlignedStartFrame48kHz"]
            if start < end:
                raise ValueError(f"Turn {turn} overlaps a preceding turn in capture: {root}")
            end = start + len(observed)
            if calibrate and taps is None:
                taps, frames = learn_transfer(source, observed)
                calibration = {
                    "run": metadata["run"], "turn": turn, "trainingSourceFrames": [0, frames],
                    "tapsPerPhase": len(taps),
                }
            if taps is not None:
                row["heldOutTransfer"] = compare_transfer(source, observed, row["tailSourceFrames"], taps)
            rows.append({"turn": turn, "sourcePacketSHA256": packet_sha, **row})
        reports.append({**metadata, "turns": rows})
    return {"finalTailCosineGate": TAIL_GATE, "calibration": calibration, "runs": reports}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", nargs=2, action="append", required=True, metavar=("RUN_DIR", "CAPTURE_SHA256"))
    parser.add_argument("--calibrate", action="store_true",
                        help="Fit a diagnostic transfer on the first run's first turn body.")
    args = parser.parse_args()
    report = diagnose(args.run, args.calibrate)
    print(json.dumps(report, indent=2))
    return 0 if all(turn["alignedTailPassed"] for run in report["runs"] for turn in run["turns"]) else 1


if __name__ == "__main__":
    raise SystemExit(main())
