# Native Voxtral worker

The Apple Silicon worker loads
`mlx-community/Voxtral-4B-TTS-2603-mlx-bf16@dd85c02adbae551f5bb29ded35ee60ccdfb90927`.
It uses the checkpoint's Tekken tokenizer, codec decoder and 20 preset voice
embeddings. It emits signed mono PCM16 at 24 kHz. The model license is CC BY-NC
4.0. The app bundle contains the worker and its runtime notices. Model files
remain in the local model directory. [Checkpoint and license](https://huggingface.co/mlx-community/Voxtral-4B-TTS-2603-mlx-bf16/tree/dd85c02adbae551f5bb29ded35ee60ccdfb90927)

## Build and local setup

Run `tools/voxtral_native/build_worker.sh [destination]` with Swift 6.3 or later
and the Xcode Metal toolchain. To reuse an existing checkout of the SDK, set
`READALOUD_MLX_AUDIO_SWIFT_SOURCE` to a repository containing the pinned
revision. The build uses the locked MLX Swift 0.33.0 dependency graph and creates
the arm64 worker, its adjacent Metal library and dependency notices. The Mach-O
deployment target is macOS 15.0. [Pinned SDK source](https://github.com/Neywa-Labs/mlx-audio-swift/tree/c7755e2504181a771941bb6f9f26ea79b3cdfce3)

Build the reader with `--dart-define=READALOUD_NATIVE_VOXTRAL_FULL=true` for
**Full precision** or `--dart-define=READALOUD_NATIVE_VOXTRAL_FAST=true` for
**Fast (4-bit)**. Set
`READALOUD_VOXTRAL_NATIVE_PRODUCTS` to the worker output under
`worker/.build/release` to package it from existing build products. Put the
materialized checkpoint files under
`~/.cache/readaloud-mlx-tts/models/voxtral`. The worker verifies 25 files against
the fixed revision, including both weight shards, the tokenizer and every
preset. Verification uses private APFS clones where possible and can require up
to 8,037,603,763 bytes of scratch space for copies. The worker stages and checks
the files, materializes the presets, then removes its stage before admitting
render requests. Progress reports verified bytes and then a separate model-loading
stage. [Pinned checkpoint file metadata](https://huggingface.co/api/models/mlx-community/Voxtral-4B-TTS-2603-mlx-bf16/tree/dd85c02adbae551f5bb29ded35ee60ccdfb90927?recursive=true)

Select the corresponding precision in Settings. A build without a given flag
uses the Python adapter for that selection. The Python and native profiles have
separate raw-audio identities at each precision.

## Service and comparison

The authenticated shared service holds the model lease, enforces queue and
credit limits, and admits either cold Voxtral worker with a 24 GB model reserve.
One detached task owns the loaded model and writes bounded PCM packets
synchronously. Stdin cancels the matching render token. Service generation,
lease and request identities fence retired work. The shared service owns drain
or process retirement on timeout. The input takes text and a preset voice ID.
Worker completion requires an audio end token before the bounded frame limit.

Fast uses the same verified checkpoint as Full. The resident load task applies
MLX Swift's affine 4-bit quantization with group size 64. It reports layers
after evaluation and verifies the complete packed layer set before readiness.
The target includes aligned text embedding and backbone projections plus
acoustic-transformer projections. The audio tokenizer, audio-codebook
embedding and acoustic input projection retain checkpoint precision. Fast
conversion stays in memory, and cancellation is checked between conversions.

`tools/voxtral_native/compare_workers.rb` accepts an optional `--fast` followed
by the native executable, the
installed Python interpreter, the pinned model directory, the original N01
fixture JSON and a new output directory. It maps Audrey and Ben to
`casual_female` and `casual_male` in both runtimes. It records process-cold load,
first PCM, completion and peak physical footprint. The sandbox denies network
access and writes to the checkpoint. [Original N01 evidence](https://github.com/kellyjanderson/readaloud/issues/178#issuecomment-7274240741)

The matched direct run on M5 Max with 128 GiB produced the three native lines
with their final words. Local CPU transcription added “um” to the third
Python line and recovered all three Python endings. The CPU speaker diagnostic
ranked the intended preset ahead of the alternate for all six clips. The
speaker diagnostic is model-relative and uncalibrated. The matched native
worker peaked at 16.42 GB versus 10.05 GB for Python. The first matched native
PCM arrived at 0.196 seconds from the render request, with potentially warm
filesystem and Metal caches. The earlier native scout took 6.302 seconds to
first PCM. [Direct comparison receipt](../../project/test-artifacts/voxtral-full-20261201/direct-comparison.json)

A signed arm64 QA reader on the dedicated desktop opened three documents
through normal macOS intake and played the same three lines through the shared
service. The per-process capture matched the queued waveforms in order with
cosine scores above 0.9997, and local CPU transcription recovered all final
words. The capture recorded zero drops, discontinuities or callback stalls.
The app used its private quiet route and exited after normal Quit. The
pre-existing reader stayed running and the system output stayed unchanged.
This covers a short diagnostic build on the tested Mac. Long-book operation,
live cancellation on this profile, human listening, physical output,
production registration and execution on macOS 15.0 remain open.
[Signed reader receipt](../../project/test-artifacts/voxtral-full-20261201/signed-reader.json)

The matched Fast comparison on M5 Max with 128 GiB verified that both workers
installed the same 208 affine 4-bit layers. Local CPU transcription recovered
all three lines and their final words in both runtimes. The speaker diagnostic
ranked the intended preset first for each clip. The process-cold native/Python
loads took 4.468/1.347 seconds. Peak process footprints were 18.57/9.02 GB and
MLX active memory immediately after load was 2.53/2.51 GB. Native first PCM was
4.531 seconds on the first turn and 0.087/0.096 seconds on the two subsequent
turns. Python emitted its first packet within 0.759/0.507/0.323 seconds using
its existing packet route. [Fast direct comparison receipt](../../project/test-artifacts/voxtral-fast-20261201/direct-comparison.json)

The signed Fast QA reader opened and played the same three documents. It
reported conversion progress to 208 of 208 layers and used its Fast runtime
identity on every turn. The per-process capture matched the queued waveforms
in order with cosine scores above 0.9996 and zero reported capture losses. CPU
transcription recovered all three endings. The capture and app exited after
normal cleanup. Fast has the same 20 presets and noncommercial license as
Full. The signed test used the same diagnostic deployment boundary as Full.
[Fast signed reader receipt](../../project/test-artifacts/voxtral-fast-20261201/signed-reader.json)
