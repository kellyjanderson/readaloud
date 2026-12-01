# Native MOSS-TTS v1.5

Build for Apple Silicon on macOS 15 or later with
`--dart-define=READALOUD_NATIVE_MOSS=true`. Ordinary builds use the Python
reference-voice adapter. The native opt-in reserves 35 GB on a cold load after
the shared service accounts for system and reader memory.

| Asset | Exact revision |
| --- | --- |
| `OpenMOSS-Team/MOSS-TTS-v1.5` bf16 | `cdd3b911b1585e3f2dbc7775ef10f9926f58850a` |
| `OpenMOSS-Team/MOSS-Audio-Tokenizer` float32 | `3cd226ba2947efa357ef453bcad111b6eafba782` |
| `Neywa-Labs/mlx-audio-swift` | `c7755e2504181a771941bb6f9f26ea79b3cdfce3` |

The service first checks the model snapshot in the local Hugging Face hub at
`~/.cache/huggingface/hub`. It also accepts the exact checkpoint in
`~/.cache/readaloud-mlx-tts/models/moss`. The codec comes from its pinned
snapshot in the Hugging Face hub. The helper verifies both weight sets and the
text tokenizer as it stages their private copies. Missing or corrupt assets
surface a load failure. This path uses local files and keeps model assets out
of the app bundle. [Checkpoint tree](https://huggingface.co/OpenMOSS-Team/MOSS-TTS-v1.5/tree/cdd3b911b1585e3f2dbc7775ef10f9926f58850a) ·
[Codec tree](https://huggingface.co/OpenMOSS-Team/MOSS-Audio-Tokenizer/tree/3cd226ba2947efa357ef453bcad111b6eafba782)

```sh
tools/moss_native/build_worker.sh
```

For an offline app build, set `READALOUD_MOSS_NATIVE_PRODUCTS` to
`.readaloud-tools/moss-worker/worker/.build/release`. The app signs the helper
with its own Metal library and bundled runtime notices.

The resident worker processes one request at a time under the shared service.
Synthesis uses the selected reference audio in the same generation mode as the
Python reader. The reference transcript remains part of the reader's binding.
The Swift delay-pattern implementation renders a bounded turn before any PCM
arrives. It checks cancellation between token steps and requires both speech
and sequence termination before it returns audio. The worker supplies 24 kHz
mono PCM16 in blocks of at most 4,096 frames. The service owns the render token,
bounded output queue, and timeout. It drops late results after cancellation
or lease retirement.

The direct M5 Max comparison used the original N01 Audrey, Ben, Audrey fixture.
CPU Whisper recognized all words in three native turns and two Python turns.
It recognized all six final words. The pinned Qwen speaker encoder ranked the
expected reference first in every turn. Native first PCM by turn was 5.38,
1.94 and 2.05 seconds, with a 25.46 GB process peak footprint. The Python
adapter measured 4.88, 1.82 and 2.00 seconds, with a 26.17 GB process peak
footprint. Codec initialization occurred before the native load reply and
during the Python first render. These measurements describe a bounded English
fixture and direct worker output. Human listening and broader device, voice
and language coverage remain open. [N05g work order](https://github.com/kellyjanderson/readaloud/issues/188)

The signed QA reader opened the same three documents, played all words to EOF,
and captured the expected speaker order and final phrases. Byte verification
reported progress against 24,094,275,787 bytes before the model-load wait.
The virtual output route, zero target activations, normal Quit, and worker
exit passed.

Full-tail waveform qualification remains open. The clean signed run passed the
word checks and its full-turn capture cosine ranged from 0.992 to 0.996.
Two final 250 ms windows reached 0.765 and 0.749 against the inherited 0.94
gate. A sample-lag search and frequency analysis did not localize the cause.
The first signed run's retained capture passed that waveform gate and its
external harness recorded a final-marker race. The two receipts preserve the
different results. [Direct comparison](../../project/test-artifacts/moss-v15-20261201/direct-comparison.json) ·
[Signed capture](../../project/test-artifacts/moss-v15-20261201/signed-reader.json)
