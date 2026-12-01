"""Offline comparator for the shared owner's native worker protocol."""

import base64
import contextlib
import json
import os
from pathlib import Path
import sys
import threading
import wave


PINS = {
    "fish_drama3": ("mlx-community/fish-audio-drama-3-bf16", "8c5496f9af370bb9342ab98130b27b5389d1b1cb"),
    "fish_drama3_4bit": ("mlx-community/fish-audio-drama-3-4bit", "2b0c8028998533972e77359cce56b8bf1c5d6d4a"),
    "fish_drama3_8bit": ("mlx-community/fish-audio-drama-3-8bit", "fedc7cc92bab5a180709cbaae6208d10b390bb97"),
}
PROTOCOL_OUT = sys.stdout


def emit(**frame):
    print(json.dumps(frame, separators=(",", ":")), file=PROTOCOL_OUT, flush=True)


def watch_owner(owner):
    while os.getppid() == owner:
        threading.Event().wait(0.5)
    os._exit(1)


def synthesize(worker, model_id, request):
    reference = Path(request["referenceAudioPath"])
    # The service supplied a unique 0700 directory and removes it after drain.
    output = reference.with_name("render.wav")
    token = request["renderToken"]
    rendered_bytes = 0

    def stream(_request_id, **payload):
        nonlocal rendered_bytes
        if payload.get("type") != "audioPacket":
            return
        path = Path(payload["audioPath"])
        try:
            with wave.open(str(path), "rb") as pcm:
                rate = pcm.getframerate()
                channels = pcm.getnchannels()
                if pcm.getsampwidth() != 2 or channels != 1:
                    raise ValueError("Unexpected Python comparator audio format.")
                while block := pcm.readframes(4096):
                    rendered_bytes += len(block)
                    if rendered_bytes > 8 * 1024 * 1024:
                        raise ValueError("Python comparator audio exceeded the render limit.")
                    emit(type="pcm", sampleRate=rate, channels=channels,
                         pcm=base64.b64encode(block).decode("ascii"))
        finally:
            path.unlink()

    reply = worker._reply
    worker._reply = stream
    try:
        worker._synthesize({
            "modelId": model_id, "voice": request["voiceId"],
            "text": request["text"], "referenceAudioPath": str(reference),
            "referenceText": request["referenceText"], "outputPath": str(output),
            "enableAudioPackets": True, "sessionId": token, "generationId": token,
            "chunkId": token, "synthesisIdentity": token,
            "bindingFingerprint": token, "bindingRevision": 0,
        })
    finally:
        worker._reply = reply


def main():
    owner = os.getppid()
    if owner == 1:
        return 1
    threading.Thread(target=watch_owner, args=(owner,), daemon=True).start()
    sys.path.insert(0, sys.argv[1])
    with contextlib.redirect_stdout(sys.stderr):
        import mlx_tts_worker as worker

        model_id = None
        try:
            for line in sys.stdin:
                try:
                    request = json.loads(line)
                    match request["op"]:
                        case "load":
                            requested = request["modelId"]
                            if model_id is not None or requested not in PINS:
                                raise ValueError("Unsupported Python comparator model.")
                            repo, pin = PINS[requested]
                            if request["checkpoint"] not in (pin, f"{repo}@{pin}"):
                                raise ValueError("Unsupported Python comparator checkpoint.")
                            # The service already verified the exact local revision.
                            # Supplying an explicit directory takes the worker's local-only path.
                            worker._load(requested, request["modelDirectory"], str(Path.cwd()),
                                         runtime_memory_limit_bytes=request["memoryLimitBytes"])
                            model_id = requested
                        case "synthesize":
                            if model_id is None:
                                raise ValueError("The Python comparator has no loaded model.")
                            synthesize(worker, model_id, request)
                        case "shutdown":
                            emit(ok=True)
                            return 0
                        case _:
                            raise ValueError("Unknown Python comparator operation.")
                    emit(ok=True)
                except Exception as error:
                    print(f"Fish comparator operation failed: {type(error).__name__}", file=sys.stderr)
                    emit(ok=False, message="The Python comparator could not complete the Fish operation.")
        finally:
            worker._unload()
    return 0


if __name__ == "__main__":
    sys.exit(main())
