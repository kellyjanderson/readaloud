# Native Qwen Base worker

This arm64 worker supports `qwen3_tts_base_1_7b` with
`mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16@a6eb4f68e4b056f1215157bb696209bc82a6db48`.
The profile uses the checkpoint's text tokenizer and 12 Hz speech encoder and decoder.
The service supplies a reference recording and its transcript for each render.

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
identity or its revision in `load`. `QwenBaseNativeProfile.snapshot(inHub:)`
derives the fixed source path from a hub already authorized by the host. The
worker stages a private copy under its working directory, verifies all twelve
model and tokenizer inputs against the [pinned repository tree](https://huggingface.co/api/models/mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16/tree/a6eb4f68e4b056f1215157bb696209bc82a6db48?recursive=true)
and removes the stage after loading. The SDK creates its derived tokenizer in
that stage. Large files use APFS clones where available. The host's scratch
volume needs capacity for a full 4,544,210,194-byte copy when cloning is
unavailable.

Send `reportProgress: true` in `load` to receive `modelVerification` progress.
`completedUnits` and `totalUnits` count checksum bytes. Updates arrive at file
boundaries and after each 64 MiB of hashing. A `modelLoading` event follows
successful staging before the SDK loads the model. The terminal reply signals
that loading completed.

One task owns the model and emits bounded signed PCM16 mono frames at 24 kHz. It
passes audio to the service synchronously as the SDK produces it. Each render
requires one voice reference and a matching transcript. The service retains
ownership of render admission, cancellation, timeouts and process retirement.

## Bounded qualification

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
