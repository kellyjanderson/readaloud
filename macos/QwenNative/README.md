# Native Qwen worker

This arm64 worker supports `qwen3_tts_base_1_7b` with
`mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16@a6eb4f68e4b056f1215157bb696209bc82a6db48`.
It also supports `qwen3_tts_1_7b` with
`mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16@52f4770fd9726457eae3d3b6aa92047a25a10776`.
Both verify the pinned text tokenizer and 12 Hz speech codec. Base takes a
reference recording and transcript. CustomVoice selects from the checkpoint's
nine fixed speakers and requires the codec end token before a successful render.

## Build and package

Run `tools/qwen_native/build_worker.sh [destination]` from the repository. The
default destination is `.readaloud-tools/qwen-worker`. The build uses the pinned
[MLX Audio Swift source](https://github.com/Neywa-Labs/mlx-audio-swift/tree/c7755e2504181a771941bb6f9f26ea79b3cdfce3)
and MLX Swift 0.33.0. It requires Swift 6.3 or later and the Xcode Metal toolchain.
Build inputs include library source and kernels. Runtime loads models from the
authorized local hub. Copy these from `<destination>/worker/.build/release/`:

- `QwenNativeWorker` and its adjacent `mlx.metallib`. Give the executable a
  separate directory from workers built with a different MLX Swift version.
- `QwenNativeNotices/`, including the source revision and SwiftPM lockfile.

The worker has an arm64 Mach-O deployment target of macOS 15.0. Local executable
qualification ran on Apple M5 Max, 128 GiB, macOS 27.0.1 (26A434).

## Service contract

The worker follows the resident Fish worker's JSON-lines load, synthesize, cancel
and shutdown protocol. Use the exact model ID and either the full checkpoint
identity or its revision in `load`. `QwenNativeProfile.snapshot(inHub:)`
derives the fixed source path from a hub already authorized by the host. The
worker stages a private copy under its working directory, verifies all twelve
model and tokenizer inputs against the pinned trees
([Base](https://huggingface.co/api/models/mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16/tree/a6eb4f68e4b056f1215157bb696209bc82a6db48?recursive=true),
[CustomVoice](https://huggingface.co/api/models/mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16/tree/52f4770fd9726457eae3d3b6aa92047a25a10776?recursive=true))
and removes the stage after loading. The SDK creates its derived tokenizer in
that stage. Large files use APFS clones where available. The host's scratch
volume needs capacity for the full snapshot when cloning is unavailable
(4,544,210,194 bytes for Base or 4,520,193,026 bytes for CustomVoice).

Send `reportProgress: true` in `load` to receive `modelVerification` progress.
`completedUnits` and `totalUnits` count checksum bytes. Updates arrive at file
boundaries and after each 64 MiB of hashing. A `modelLoading` event follows
successful staging before the SDK loads the model. The terminal reply signals
that loading completed.

One task owns the model and emits bounded signed PCM16 mono frames at 24 kHz. It
passes audio to the service synchronously as the SDK produces it. Base renders
carry the selected voice's recording and transcript. CustomVoice renders carry
the preset as `voiceId`. The service retains
ownership of render admission, cancellation, timeouts and process retirement.

## Base qualification

The comparison harness at `tools/qwen_native/compare_workers.rb` ran detached
native and existing Python-backed worker children serially. The sandbox denied
network traffic and writes under the authorized hub. Both used the exact bf16
snapshot above with the repository's pinned Ava and Ben reference recording
hashes and transcript. Each child started once, loaded once, rendered three
turns, and exited on shutdown. The native payload contained the executable and
its adjacent Metal library. The Python comparator used the installed local
development runtime (Python 3.12.13, MLX 0.32.4, mlx-audio 0.6.3). The installed
app's embedded Python executable exited 133 when invoked directly, including
with `-V`.

| Direct child metric | Native Swift | Existing Python worker |
| --- | ---: | ---: |
| Model load | 3.203 s | 2.488 s |
| First render request to first PCM | 7.943 s | 4.193 s |
| Second and third request to first PCM | 0.183 s, 0.176 s | 1.284 s, 1.056 s |
| First render completion | 9.039 s | 4.196 s |
| Second and third render completion | 1.084 s, 0.940 s | 1.285 s, 1.056 s |
| Peak physical footprint | 10,481,718,000 B | 9,083,359,576 B |

The native MLX allocator peak was 6,764,262,480 bytes. CPU Whisper base decoded
the expected Ava/Ben/Ava fixture lines, including “oak tree,” “silver key,” and
“bronze bell,” from both sets of emitted WAVs. A CPU diagnostic using the Qwen
speaker encoder ranked the intended reference ahead of the alternate in all six
clips. Native cosine-score margins were 0.055–0.060. The speaker measurement is
model-relative and uncalibrated.

This evidence covers one direct child, two references and three English lines.
The comparison measures process-cold and resident rendering. A subsequent ad hoc signed QA reader exercised document intake, the shared service and per-process playback capture. All three documents reached EOF. The first document's open callback to captured speech took 14.318 seconds. The two resident opens took 0.881 and 0.882 seconds. App cancellation, minimum-OS execution, human listening and release qualification remain open. [Signed reader receipt](../../project/test-artifacts/shared-fish-20261201/qwen-reader.json)

To exercise wrong-pin, missing-file, same-size corruption, link escape and
pooled-blob verification fixtures, run
`READALOUD_QWEN_TEST_WORKER=/path/to/QwenNativeWorker ruby tools/qwen_native/worker_test.rb`.

## CustomVoice qualification

Set `READALOUD_QWEN_CUSTOMVOICE_N01_FIXTURE` to the original N01 three-turn
JSON when running `tools/qwen_native/compare_workers.rb`. Both workers use
Vivian, Ryan, Vivian for the unmodified N01 lines. Each worker also renders a
fixed English sample with all nine presets. The test runs the workers serially
with network and model-hub writes denied.

| Direct child metric | Native Swift | Existing Python worker |
| --- | ---: | ---: |
| Worker load | 3.006 s | 2.392 s |
| First render request to first PCM | 6.042 s | 0.730 s |
| Second and third request to first PCM | 0.124 s, 0.121 s | 0.636 s, 0.505 s |
| First render completion | 6.692 s | 0.733 s |
| Second and third render completion | 0.447 s, 0.458 s | 0.639 s, 0.508 s |
| Peak physical footprint | 8,456,084,176 B | 7,192,744,208 B |

CPU speaker embeddings ranked Vivian, Ryan, Vivian in order for both workers.
Whisper base returned all three expected final phrases for both. Each of the
nine native preset samples ranked the corresponding Python enrollment first
and returned “the station” at the end. The recorded transcripts include
interior word differences and a Python final determiner difference. The
speaker rankings are diagnostic. This profile remains limited to nine voices
and has no physical listening, minimum-OS or release acceptance.
[Direct comparison receipt](../../project/test-artifacts/shared-fish-20261201/qwen-customvoice-n01-comparison.json)

An ad hoc signed arm64 QA reader opened the same three short documents through
normal macOS document intake and selected Vivian, Ryan, Vivian. Each document
reached natural EOF. The exact reader's CoreAudio tap matched the queued
waveforms, preserved the selected speaker order and captured the three final
phrases. Whisper transcribed “a garden gate” on the third turn. The tap reported
zero dropped buffers, discontinuities or callback stalls. The app used its
isolated BlackHole output, recorded zero activations and exited through normal
Quit with its helper and service gone. App cancellation and a two-reader
CustomVoice switch remain open.
[Signed reader receipt](../../project/test-artifacts/shared-fish-20261201/qwen-customvoice-reader.json)
