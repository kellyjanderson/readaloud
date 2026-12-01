"""Exercise the diagnostic worker with an in-process MLX worker fixture."""

import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap


def test_profile(comparator, model_id, checkpoint):
    with tempfile.TemporaryDirectory(prefix="fish-comparator-") as work:
        root = Path(work)
        worker = root / "mlx_tts_worker.py"
        worker.write_text(textwrap.dedent(f"""
            from pathlib import Path
            import wave

            def _load(model_id, path, cache, runtime_memory_limit_bytes):
                assert model_id == {model_id!r}
                assert Path(path).resolve() == Path.cwd()
                assert runtime_memory_limit_bytes == 66_000_000_000

            def _synthesize(request):
                assert request["modelId"] == {model_id!r}
                assert request["voice"] == "fixture-voice"
                assert request["text"] == "Final fixture words."
                path = Path(request["outputPath"])
                with wave.open(str(path), "wb") as output:
                    output.setparams((1, 2, 44100, 0, "NONE", "not compressed"))
                    output.writeframes(b"ab" * 4100)
                _reply(request["sessionId"], type="audioPacket", audioPath=str(path))

            def _reply(*args, **kwargs):
                raise AssertionError("Expected the comparator's packet callback")

            def _unload():
                Path("unload").touch()
        """), encoding="utf-8")
        load = {
            "op": "load",
            "modelId": model_id,
            "checkpoint": checkpoint,
            "modelDirectory": work,
            "memoryLimitBytes": 66_000_000_000,
        }
        render = {
            "op": "synthesize",
            "renderToken": "fixture-request",
            "referenceAudioPath": str(root / "reference.wav"),
            "referenceText": "Fixture reference.",
            "voiceId": "fixture-voice",
            "text": "Final fixture words.",
        }
        commands = [
            render,
            {**load, "checkpoint": "wrong-pin"},
            {**load, "modelId": "unregistered_model"},
            load,
            load,
            render,
            {"op": "shutdown"},
        ]
        completed = subprocess.run(
            [sys.executable, "-I", str(comparator), work],
            cwd=work,
            input="".join(json.dumps(command) + "\n" for command in commands),
            capture_output=True,
            text=True,
            check=True,
            timeout=10,
        )
        replies = [json.loads(line) for line in completed.stdout.splitlines()]
        assert [reply["ok"] for reply in replies if "ok" in reply] == [
            False, False, False, True, False, True, True,
        ], completed.stderr
        packets = [reply for reply in replies if reply.get("type") == "pcm"]
        assert len(packets) == 2
        assert all(packet["sampleRate"] == 44100 and packet["channels"] == 1 for packet in packets)
        assert b"".join(base64.b64decode(packet["pcm"]) for packet in packets) == b"ab" * 4100
        assert (root / "unload").is_file()
        assert not (root / "render.wav").exists()


if __name__ == "__main__":
    comparator = Path(__file__).resolve().parents[3] / "macos/FishService/python_worker.py"
    test_profile(comparator, "fish_drama3_4bit", "2b0c8028998533972e77359cce56b8bf1c5d6d4a")
    test_profile(comparator, "fish_drama3_8bit",
                 "mlx-community/fish-audio-drama-3-8bit@fedc7cc92bab5a180709cbaae6208d10b390bb97")
    test_profile(comparator, "fish_drama3",
                 "mlx-community/fish-audio-drama-3-bf16@8c5496f9af370bb9342ab98130b27b5389d1b1cb")
    print("Fish Python comparator fixtures: exact pinned admission, PCM, and cleanup passed.")
