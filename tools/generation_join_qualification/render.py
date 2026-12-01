"""Render one offline Qwen Base join fixture and prepare three replay cases."""

import argparse
import hashlib
import importlib.util
from importlib.metadata import version
import json
import os
from pathlib import Path
import sys
import time
import wave

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
MODEL_ID = "qwen3_tts_base_1_7b"
REVISION = "a6eb4f68e4b056f1215157bb696209bc82a6db48"
LEFT = "Before dawn, Clara unlocked the observatory"
RIGHT = "Outside, the wind carried the sound of distant bells."
RATE = 24_000
PAUSE = 5_760
EDGE_GUARD = 480
QUIET_LIMIT = 64
CASES = {"independent": "right-independent", "context": "right-context", "other-voice": "right-other"}


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_pcm(path):
    with wave.open(str(path), "rb") as wav:
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, RATE):
            raise ValueError(f"Unexpected render format: {path}")
        return np.frombuffer(wav.readframes(wav.getnframes()), dtype="<i2")


def write_pcm(path, pcm):
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        wav.writeframes(pcm.astype("<i2").tobytes())


def trim_edges(pcm, *, start=False, end=False):
    active = np.flatnonzero(np.abs(pcm.astype(np.int32)) > QUIET_LIMIT)
    if not len(active):
        raise ValueError("Render contains no signal above the quiet-edge threshold.")
    cut_head = max(0, int(active[0]) - EDGE_GUARD) if start else 0
    cut_tail = max(0, len(pcm) - int(active[-1]) - 1 - EDGE_GUARD) if end else 0
    return pcm[cut_head:len(pcm) - cut_tail], {"start": cut_head, "end": cut_tail}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    snapshot = args.snapshot.resolve(strict=True)
    output = args.output.resolve()
    if snapshot.name != REVISION:
        parser.error(f"Expected local Qwen Base snapshot {REVISION}.")
    for name in ("config.json", "model.safetensors", "speech_tokenizer/model.safetensors"):
        if not (snapshot / name).is_file():
            parser.error(f"Missing local checkpoint file: {name}.")
    output.mkdir()
    os.environ.update({"HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HOME": str(output / "hf")})
    import mlx.core as mx

    worker_source = ROOT / "assets/mlx_tts_worker.py"
    spec = importlib.util.spec_from_file_location("join_worker", worker_source)
    worker = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(worker)
    voices = {
        row["id"]: row for row in json.loads((ROOT / "assets/voice_library/library.json").read_text())["voices"]
    }
    clara = voices["library_clara"]
    hugo = voices["library_hugo"]
    for voice in (clara, hugo):
        if sha(ROOT / voice["asset"]) != voice["sha256"]:
            raise ValueError(f"Reference failed its published digest: {voice['id']}.")

    loaded = worker._load(MODEL_ID, str(snapshot), str(output / "hf"), runtime_memory_limit_bytes=12_000_000_000)
    renders = {}

    def render(name, text, voice, seed, reference=None):
        ref_path, ref_text = reference or (ROOT / voice["asset"], voice["referenceText"])
        path = output / f"{name}.wav"
        mx.random.seed(seed)
        started = time.monotonic()
        reply = worker._synthesize({
            "modelId": MODEL_ID, "text": text, "language": "en", "voice": voice["id"],
            "referenceAudioPath": str(ref_path), "referenceText": ref_text,
            "outputPath": str(path), "synthesisIdentity": f"a03-{name}",
        })
        pcm = read_pcm(path)
        renders[name] = {
            "identity": reply["synthesisIdentity"], "text": text, "voice": voice["id"],
            "referenceWavSha256": sha(ref_path), "referenceText": ref_text, "seed": seed,
            "renderWavSha256": sha(path), "rawFrames": len(pcm),
            "seconds": round(time.monotonic() - started, 3),
        }
        print(f"{name}: {len(pcm)} samples", file=sys.stderr, flush=True)
        return path, pcm

    try:
        left_path, left = render("left", LEFT, clara, 19301)
        if len(left) > 6 * RATE:
            raise ValueError("Left clip exceeds the six-second context bound.")
        _, independent = render("right-independent", RIGHT, clara, 19302)
        _, context = render("right-context", RIGHT, clara, 19302, (left_path, LEFT))
        _, other = render("right-other", RIGHT, hugo, 19302)
    finally:
        worker._unload()

    left, left_trim = trim_edges(left, start=True, end=True)
    cases = {}
    for name, right in zip(CASES, (independent, context, other), strict=True):
        right, right_trim = trim_edges(right, start=True)
        pause = np.zeros(PAUSE, dtype="<i2")
        bounds = [0, len(left), len(left) + PAUSE, len(left) + PAUSE + len(right)]
        case = output / name
        case.mkdir()
        for index, pcm in enumerate((left, pause, right)):
            write_pcm(case / f"part{index}.wav", pcm)
        write_pcm(case / "source-24k.wav", np.concatenate((left, pause, right)))
        (case / "fixture.json").write_text(json.dumps({"bounds": bounds}) + "\n")
        cases[name] = {"frameBounds": bounds, "leftTrimFrames": left_trim, "rightTrimFrames": right_trim,
                       "expectedWavSha256": sha(case / "source-24k.wav")}

    report = {
        "revision": REVISION, "modelIdentity": loaded["modelIdentity"],
        "packages": {name: version(name) for name in ("mlx", "mlx-audio", "numpy")},
        "workerSha256": sha(worker_source), "rate": RATE, "pauseFrames": PAUSE,
        "retainedQuietGuardFrames": EDGE_GUARD, "quietPcmThreshold": QUIET_LIMIT,
        "renders": renders, "cases": cases,
    }
    (output / "render.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
