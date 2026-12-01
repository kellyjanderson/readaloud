# Local MLX TTS engines

Fish model metadata can refresh as validated data for the installed runtime;
see [catalog refresh and fallback](fish-drama-catalog.md). Current sessions retain
their captured model revision and integrity manifest throughout loading.

Read Aloud offers Fish Audio Drama 3 (bf16, 8-bit and 4-bit), Qwen3-TTS
1.7B Base/CustomVoice, Voxtral TTS 4B and MOSS-TTS v1.5. New installs choose the highest qualified Fish precision that fits measured
headroom and the 100,000,000,000-byte process-tree ceiling. Exact checkpoint,
runtime and device qualification is required; unknown devices use a disclosed
Kokoro fallback. Existing explicit choices remain selected. On macOS choose **Read Aloud > Settings… > Text-to-speech engine**.
Selecting an engine starts preparation. Fish asks before transferring missing checkpoint bytes. A saved MLX
selection does the same at launch. Settings shows measured progress, model-file totals and a fresh available-volume
measurement with its timestamp. The total is not the remaining download size or
a guarantee of future space. Cancel retains resumable data; Retry resumes
preparation without changing the selected model. Switching away cancels preparation, drains the old inference process,
and prepares the latest selection without restarting or rebuilding the app.
When a saved audio-only book opens, its prepared audio can play without loading
a speech model. Settings shows that loading is deferred and offers **Load
selected speech engine**; creating new speech also loads the required model.
The document and reading position remain available; resume playback explicitly.
Settings shows the selected engine separately from a validated active engine
and the last working choice. A last working choice may need to reload. Changing
engines cancels pending playback, preview and audio export; retry or resume is an
explicit action. Narrator choices are retained per engine. An unavailable saved
voice remains unresolved until you choose a compatible voice; returning to its
engine restores the saved choice.

Drama bf16 has running-app playback evidence at native 44.1 kHz, including
short fiction turns and explicit Character choices. Full qualification remains
owned by [the Drama issue](https://github.com/kellyjanderson/readaloud/issues/111).
Builds, source tests and playback position do not establish listening quality or
the startup goal and hard limits in the [product definition](../project/product-definition.md).

## Shared native speech profiles

On Apple Silicon with macOS 15 or later, selecting Fish 4-bit or 8-bit loads a local Swift worker through the per-user Fish service. The reader checks the installed helpers and verifies the exact checkpoint before loading. When macOS requires approval for the background item, enable Read Aloud in **System Settings > General > Login Items & Extensions**, then retry preparation. Closing a reader releases its lease. Readers using the same precision share one worker. If another reader is using a different precision, its playback can finish while your request waits. You can cancel the wait or retry after a memory refusal. Once the last lease closes, a queued precision can load as soon as the previous worker exits. An idle worker with no waiting reader unloads after eight seconds. Complete saved audio books can play with the service unavailable.

The normal store is the primary reader's persistent Fish hub. Each independently sandboxed reader needs access to the same configured hub. Use **Choose shared model folder** to grant that exact folder or the parent of a configured **Read Aloud Fish Models** folder and relaunch. **Import installed snapshot** grants read access to a source. Import verifies the selected revision and preserves the source. If the service reports a store mismatch, select the hub named in the error. Offline reference playback also needs the selected voice to be available locally. The synthetic reference library ships with the app.

### Updating and removing the shared service

Finish playback and quit each reader using the shared service before replacing the app. Keep the production bundle identifier and install the updated app at the existing location. Relaunch and retry the selected model. A matching local checkpoint is eligible for reuse from Application Support or the selected shared folder. The updated executable and model files have independent identities.

If the upgraded reader reports a service signature or registration error, leave the readers closed and check the Read Aloud background item in **System Settings > General > Login Items & Extensions**. Disable the old item, then re-enable the current item and retry. A changed helper may require registration again. Keep the original app and its cached files until the new installation can reconnect. Disabling the service while a reader holds a lease interrupts that reader's speech. [Apple Service Management registration and removal](https://developer.apple.com/documentation/servicemanagement/updating-your-app-package-installer-to-use-the-new-service-management-api)

An older reader may still use its private Python worker. It can finish independently of the shared worker. Its memory use reduces macOS headroom available for new model admissions. It does not share the new worker's loaded weights. After it quits, the updated reader can retry a refused admission. Keep the speech runtime for ordinary bf16, Qwen, Voxtral and MOSS configurations. The optional ModernBookNLP runtime has its own installation and remains available independently.

For removal, quit all readers, disable Read Aloud's background item and remove the app bundle. To retain offline models for a reinstall, keep the Fish hub under the app's Application Support directory or the separate shared folder. To reclaim checkpoint space, explicitly remove only that hub after confirming that no reader or other install uses it. Keep saved `.radoc` files and their audio assets for model-free replay.

The build uses Soniqo speech-swift v0.0.30 at commit 8effd8f, a locked SwiftPM graph and Metal kernels built for that graph. An Apple Silicon Mac with the Xcode Metal toolchain can prebuild the worker with `tools/build_fish_native_worker.sh`. For an offline Xcode build, set `READALOUD_FISH_NATIVE_PRODUCTS` to the resulting `.readaloud-tools/fish-worker/worker/.build/release` directory. It contains the executable, Metal library, resource bundles and license files. Building this code requires no checkpoint transfer.

### Optional single-turn adapters

Build with `--dart-define=READALOUD_NATIVE_FISH_BF16=true` to run the separate-turn bf16 adapter through the shared service. Ordinary bf16 builds retain the Python scene adapter. The opt-in adapter checks a 95 GB cold admission reserve after accounting for operating-system headroom.

Build with `--dart-define=READALOUD_NATIVE_QWEN_BASE=true` to use the native Qwen Base reference-voice adapter. It looks for revision `a6eb4f68e4b056f1215157bb696209bc82a6db48` of `mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16` under `~/.cache/huggingface/hub`. The worker verifies the local snapshot and prepares tokenizer data in its own scratch directory. For offline builds, set `READALOUD_QWEN_NATIVE_PRODUCTS` to the release products from `tools/qwen_native/build_worker.sh`. The app bundles this worker and its Metal library together. [Qwen build and measurements](../macos/QwenNative/README.md)

Build with `--dart-define=READALOUD_NATIVE_QWEN_CUSTOMVOICE=true` for the native Qwen CustomVoice preset adapter. The same helper verifies revision `52f4770fd9726457eae3d3b6aa92047a25a10776` of `mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16` under the local Hugging Face hub. Builds without this opt-in use the existing Python adapter, including its local model-folder support. [Qwen build and measurements](../macos/QwenNative/README.md)

Build with `--dart-define=READALOUD_NATIVE_VOXTRAL_FULL=true` for native Voxtral
**Full precision** or `--dart-define=READALOUD_NATIVE_VOXTRAL_FAST=true` for native
**Fast (4-bit)** on Apple Silicon. Each flag enables its corresponding Settings
selection. Both use the materialized bf16 snapshot in
`~/.cache/readaloud-mlx-tts/models/voxtral`, including its Tekken tokenizer, codec
weights and preset voices. Fast quantizes the text and acoustic model layers in
memory before rendering. Both selections use the existing Python backend in
ordinary builds. The weights carry a noncommercial license and remain in the
local model folder. [Voxtral build and measurements](../macos/VoxtralNative/README.md)

Build with `--dart-define=READALOUD_NATIVE_MOSS=true` for the native MOSS v1.5 reference-voice adapter. The signed helper verifies the pinned local checkpoint and audio tokenizer. Ordinary builds use the Python-backed adapter. [MOSS build and measurements](../macos/MossNative/README.md)

## Support and evidence

This is a development support matrix, not a release certification. Settings exposes
all rows below; availability still requires the matching model, voice assets and
runtime. Source coverage is recorded by the [engine catalog tests](../test/speech_engine_catalog_test.dart),
[worker tests](../tools/mlx_tts_worker_test.py) and controller/runtime tests.
Those locations do not assert a new test run for this documentation change.

| Engine / selectable configuration | Source state | Native evidence and limits | Distributed state |
| --- | --- | --- | --- |
| Fish Drama 3 bf16 | Pinned Python scene adapter and optional separate-turn Swift worker | Native worker rendered three deliveries. Signed two-reader admission was refused on available memory | Unreleased; final candidate packaging/onboarding open |
| Fish Drama 3 8-bit | Pinned checkpoint and shared Swift worker for separate turns | Two-reader precision switching and captured final words on M5 Max with 128 GiB | Unreleased; final candidate packaging/onboarding open |
| Fish Drama 3 4-bit | Verified native store, shared Swift worker and separate-turn reference voices | Two signed readers, matched process captures and an ordinary offline book export on M5 Max with 128 GiB | Feature branch, local arm64 build |
| Qwen3-TTS Base | Reference-conditioned Python adapter and optional native Swift worker | Signed native reader captured three complete turns on M5 Max. Cold document open took 14.32 seconds. | Local arm64 build with the native opt-in or declared Python runtime |
| Qwen3-TTS CustomVoice | Fixed-preset Python adapter and optional native Swift worker | Nine native preset samples and three complete turns from a signed opt-in reader on M5 Max. Limited voice count remains. | Local arm64 build with the native opt-in or declared Python runtime |
| Voxtral TTS 4B Full precision | Python preset adapter and optional pinned native Swift worker | Matched N01 comparison and three complete turns captured from a signed reader on M5 Max | Local arm64 opt-in build or declared Python runtime; noncommercial model license |
| Voxtral TTS 4B Fast (4-bit) | Python preset adapter and optional native Swift worker with affine 4-bit in-memory quantization | All 208 quantized layers matched Python. Three matched turns reached their final words in the signed native reader and direct comparator. | Local arm64 opt-in build or declared Python runtime; noncommercial model license |
| MOSS-TTS v1.5 | Reference-conditioned Python adapter and opt-in Swift worker | Signed three-turn playback, speaker order and final words passed on M5 Max. Full-tail waveform qualification remains open. | Local arm64 opt-in build or declared Python runtime |
| Kokoro | ONNX adapter and resource/voice routing implemented | Earlier P0–P4 bounded evidence; current candidate/human gates remain open | Local Kokoro-only builds possible; public release qualification open |

Historical Python Fish qualification uses `mlx-audio-0.6.3-mlx-0.32.4-complete-v3` on
Apple M5 Max with 137,438,953,472 bytes (128 GiB) RAM. The exact bundled checkpoint
revisions are:

| Engine ID | Checkpoint revision |
| --- | --- |
| `fish_drama3` | `8c5496f9af370bb9342ab98130b27b5389d1b1cb` |
| `fish_drama3_8bit` | `fedc7cc92bab5a180709cbaae6208d10b390bb97` |
| `fish_drama3_4bit` | `2b0c8028998533972e77359cce56b8bf1c5d6d4a` |

The [catalog](../assets/fish_drama_models.json) and
[trusted memory records](../lib/src/services/qualified_engine_selection_service.dart)
bind these identities. A refreshed descriptor cannot confer native qualification.
Other engines' earlier smoke observations do not pin the model snapshot of a future
candidate; record its exact revision/runtime/hardware before reusing evidence.

The [S7/S8 final receipt](https://github.com/kellyjanderson/readaloud/issues/112#issuecomment-6816503511)
and [integration receipt](https://github.com/kellyjanderson/readaloud/issues/112#issuecomment-6827533847)
identify qualified S8 `a1ea19e` and identical integrated tree `36b9efe`.
Their strict candidate checks, natural EOF/save and model-free replay are bounded
software-output evidence. The extended 180-second run passes its components while
retaining an overall diagnostic `false`; do not report that whole run as a pass.
Subsequent consolidation requires applicable candidate checks. Physical output,
physical M3, current human listening/usability and final distribution remain
separate gates. Earlier accepted scene samples do not certify this candidate.

On November 16, an ordinary signed QA build at `9f69510` emitted a matched
30-minute, 41-second contiguous Fish 8-bit interval from the latest local
Chapter 1 and Chapter 2. This is warm partial-book software-output evidence;
startup, the uncredited prefix/tail, human listening and physical M3 remain
unqualified. Subsequent sandbox export repair has its own signed-app evidence.
Exact source identities, acoustic measurements and limits are in the
[S11 native receipt](../project/test-artifacts/s11-fish-native-20261116/README.md).

The same receipt records first/reusable post-startup loads of
2,099.705/525.851 ms, within the ten-/five-second hard limits. Separately measured
startup is 4,218.100/275.554 ms and total launch-to-emission is
6,317.906/801.514 ms; first launch still misses the two-second goal.
Only the load hard limits exclude ordinary startup. All target document
preparation, resource setup and synthesis after the explicit load request remain
inside those clocks; no warmup shift or guessed startup subtraction is allowed.

## Model downloads and cache

When a Fish variant is selected, the reader checks its pinned files offline. It
imports matching files from accessible older installations and Hub caches into
a persistent model-only store. On a miss, Settings shows the repository and
remaining bytes. **Download missing files** authorizes that request. Cancel,
switch engines or quit to stop preparation. Retry uses completed blobs and the
saved HTTP range offset. Verification and loading into memory have separate stages.

The default store is `read_aloud/mlx-tts/fish-store/hub` in Application Support.
To share files between sandboxed reader apps, choose the same parent using
**Choose shared model folder** in each app, then relaunch each. The store is
`Read Aloud Fish Models/hub` under that folder. Each app remembers its own
macOS access grant. **Import installed snapshot** grants access to an existing
snapshot for the next launch. Import copies only matching manifest files and
leaves the source in place. The store contains no documents or voice recordings.
Other MLX engines retain their existing Hub download behavior.

File verification does not establish listening quality, memory fit or native
playback qualification. The support matrix records separate bounded M5 evidence;
M3 and current human acceptance remain open.

The recognized Hub checkpoints are:

| Engine ID | Checkpoint | Approx. size | License |
| --- | --- | ---: | --- |
| `fish_drama3` | `mlx-community/fish-audio-drama-3-bf16` | 72.38 GB | Fish Audio Community License |
| `fish_drama3_8bit` | `mlx-community/fish-audio-drama-3-8bit` | 42.18 GB | Fish Audio Community License |
| `fish_drama3_4bit` | `mlx-community/fish-audio-drama-3-4bit` | 23.78 GB | Fish Audio Community License |
| `qwen3_tts_1_7b` | `mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16` | 4.2 GB | Apache 2.0 |
| `qwen3_tts_base_1_7b` | `mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16` | 4.2 GB | Apache 2.0 |
| `voxtral_4b` | `mlx-community/Voxtral-4B-TTS-2603-mlx-bf16` | 7.5 GB | CC BY-NC 4.0; noncommercial use only |
| `moss_tts_8b` | `OpenMOSS-Team/MOSS-TTS-v1.5` | 16 GB | Apache 2.0 |

Previously installed checkpoints in either the current app-support model
directory or the older sandbox container directory are reused. Checkpoints
are not committed to Git or bundled into the application. The JSON-lines
Python worker is bundled as a Flutter asset. Install the build's arm64 Python
runtime and MLX packages once with `sh tools/install_mlx_tts_runtime.sh`.
The Xcode embed phase assembles and signs the standalone interpreter/packages
for sandbox inheritance outside the bundle, then packages its signed tree as
`Resources/python-runtimes/mlx.zip` with an adjacent schema-2 content manifest.
All Mach-O code and Metal libraries remain signed and bound in the app under
`Resources/python-runtimes/mlx-native/`; the ZIP contains only Python/data.
It does not archive the build venv. First MLX use verifies the bundled targets
and extracts data into an immutable Application Support view under
`python-runtimes/v2/mlx/<signed-tree-digest>-<bundle-location-digest>/`, containing
only explicit verified links to the app's native code. The bundled interpreter
receives this view as its own `PYTHONHOME`. Moving the app creates a new view;
changed/missing bundle code fails visibly. No native code runs from extraction.
Archive/tree verification reports measured progress; extraction reports an
explicit stage. Closing the resource owner cancels and drains installation.
Model weights remain in the cache. The sandbox cannot execute the external
build-time interpreter directly. Completed portable-book playback does not
extract or initialize this runtime.

For development, `READALOUD_TTS_ENGINE` can still override the saved preference
for the process that launches the macOS app:

```sh
READALOUD_TTS_ENGINE=qwen3_tts_1_7b tools/flutter run -d macos
READALOUD_TTS_ENGINE=voxtral_4b tools/flutter run -d macos
READALOUD_TTS_ENGINE=moss_tts_8b tools/flutter run -d macos
```

The build input interpreter is installed at
`<app-support>/read_aloud/mlx-tts/runtime/venv/bin/python`. The packaged app executes
its signed bundled standalone interpreter with a verified extracted data home. It must be arm64
with `mlx==0.32.4` and `mlx-audio==0.6.3`. `READALOUD_MLX_PYTHON` can override
the packaged interpreter explicitly when the override is accessible to the sandbox.
This override has developer provenance and does not qualify a bundled runtime. An alternate local
checkpoint directory can be supplied with `READALOUD_MLX_TTS_MODEL_PATH`; it
must be readable from the app sandbox. If no recognized `READALOUD_TTS_ENGINE`
is present, an explicit saved preference is used. With no explicit choice, the\nqualified-device/headroom policy above selects Fish or discloses the Kokoro fallback.

## Runtime boundary

### Local macOS release packaging

Install the arm64 MLX runtime with `sh tools/install_mlx_tts_runtime.sh` before
building a candidate with the ordinary Python-backed speech profiles. The embed
phase can succeed with a warning when the Python runtime is absent. Bundled
Fish 4-bit and 8-bit still require a verified checkpoint and shared service
registration on supported Apple Silicon.
For the full candidate, also follow the independent
[ModernBookNLP packaging prerequisites](modernbooknlp-provider.md), including its
qualified OpenMP artifact. Model weights remain in persistent app storage across
rebuilds and are not included by either runtime embed step.

Verify the candidate's `Resources/python-runtimes/` contains the declared schema-2
manifests, Python/data ZIPs and signed native roots (`mlx`, and `modernbooknlp`
when declared). The isolated candidate also seals its own exact Mach lookup
entitlement and LaunchAgent descriptor. Record those identities with the source commit and
model/runtime provenance. Validate clean-profile bootstrap, packaged runtime
installation and model reuse in the actual candidate before distribution;
these final onboarding/package checks remain open under
[release #122](https://github.com/kellyjanderson/readaloud/issues/122).
[Notices and distribution approval](release-compliance.md) remain separate.

Local releases must retain `Runner/Release.entitlements`. The file-picker
plugin checks the running app's signed entitlements before presenting a panel;
an unsigned build fails before the user can choose a document. For a local
arm64 release, use ad-hoc signing with the configured release entitlements:

```sh
sh tools/build_macos_release.sh
```

Run this bundle check before handing a candidate to a user. It rejects unsigned
or invalid bundles, missing sandbox entitlements and a mismatched bundled Fish
service name, descriptor, worker or Metal library. Exercise File > Open in the running release.
The wrapper reseals the outer bundle after Flutter and Python embedding so
incremental builds cannot retain a stale resource signature. It preserves the
embedded interpreter's sandbox-inheritance signature. The wrapper also accepts
`tools/mlx_playback_smoke.dart` as its first argument for a native smoke candidate.

### Optional native playback smoke test

Model-dependent tests are opt-in and are not prerequisites for ordinary source
checks. Install/download the requested model through the application first. A
missing checkpoint or failed download is a prerequisite failure, not evidence of
bad audio. The dedicated `tools/drama_settings_smoke.dart` target checks launch
and selection downloads, private fiction display and replacement before weights
finish; it explicitly does not claim Drama audio acceptance.


`tools/mlx_playback_smoke.dart` mounts the real application UI with its normal
controller, synthesis pipeline and native audio player. It imports a supplied
short dialogue, requests playback and requires at least 500 ms of advancing
native playback plus non-silent PCM audio. Reader preferences are isolated in
memory. It shuts down the engine and application on either success or failure.
Full-document completion within five seconds is a separate optional assertion:
set `READALOUD_SMOKE_REQUIRE_COMPLETE_DOCUMENT=1` only for a fixture that fits
the bounded prepared-range window. Longer stories can start playing while
preparation waits for reading or display demand; the playback probe records
that state without requiring eager whole-document preparation.

The November 3 native regression read the City fixture with Qwen Base and the
downloaded Fish Ethan reference: 522 ms advancing playback, non-silent PCM16
(peak 15,501), native 24 kHz output, and 5,231 words in eight prepared ranges.
This exercises the shared worker and downloaded references; it is not Drama
inference, a full-story continuity test, or a listening-quality judgment.

Build a separate test candidate using Xcode's `FLUTTER_TARGET=tools/mlx_playback_smoke.dart`
override (or `sh tools/build_macos_release.sh tools/mlx_playback_smoke.dart`).
Before running it, isolate the test bundle and sandbox so normal File Open
events and user settings cannot replace the test fixture:

```sh
sh tools/prepare_mlx_playback_test_app.sh /path/to/read_aloud.app /tmp/ReadAloudPlaybackTest.app
ruby tools/run_mlx_playback_smoke.rb /tmp/ReadAloudPlaybackTest.app/Contents/MacOS/read_aloud \
  "$HOME/Library/Containers/com.kellyjanderson.readAloud.mlxPlaybackTest/Data/tmp/new-playback-receipts"
```

The runner tests Voxtral, Qwen and MOSS sequentially by default; append an engine
ID such as `fish_drama3` to select a single backend. Each run is bounded to six
minutes plus `READALOUD_SMOKE_PLAY_SECONDS`. It requests normal Quit after success
or failure, verifies app/owned-child exit, and reports forced cleanup as failure.
Rebuild with `FLUTTER_TARGET=lib/main.dart`
before handing a normal release app to a user. The smoke establishes native
playback and non-silent generated audio; acoustic quality still needs listening.

For S3 dialogue checks, `READALOUD_SMOKE_REQUIRE_END=1` requires contiguous
completed source spans through the final word. `READALOUD_SMOKE_CAST_VOICES`
accepts a JSON map of Character labels to explicit voice IDs, and
`READALOUD_SMOKE_EXPECT_CAST_SEQUENCE=Mara,Mira,Mara` checks dialogue order.
`READALOUD_SMOKE_WHISPER_TEXT` and `READALOUD_SMOKE_SHOUT_TEXT` identify
synthetic-fixture segments to receive explicit canonical delivery annotations;
they do not infer directions from
prose. `READALOUD_SMOKE_TRANSPORT=1` checks pause, seek acknowledgment and a
superseded pending Play. The receipt separates transport latency, startup,
playhead stalls, app/worker peak footprint and UI event-loop delay. The latter
is a timer-latency diagnostic, not a claim of human input-response acceptance.
Release-build metrics are written beside the receipt as `.metrics.jsonl` only
when this harness explicitly installs its observer.

For actual app-output evidence, compile `tools/capture_macos_app_audio.swift`
with `swiftc -parse-as-library` and run the resulting executable with the owned
test PID, a new WAV path and a duration of at most 300 seconds. ScreenCaptureKit
filters to that process; it does not change output routing or record a microphone.
It rejects capture packet timestamp discontinuities of 100 ms or more so a
missing capture interval cannot silently shorten the evidence recording.
The tool requires existing screen/audio-capture authorization and does not
request new permissions. Start it before first speech. Run
`tools/compare_captured_dialogue.py RECEIPT CAPTURE.wav NEW_RESULT.json` with the
managed MLX Python to compare captured waveforms to queued files. It requires
strong whole-turn acoustic matches and measures gaps between matched turns;
human review still decides transcript correctness, expression and perceived
voice continuity. Keep private manuscript recordings local.

`tools/mlx_tts_worker_test.py`, run with the MLX runtime Python, separately
regresses full generator consumption and native sample-rate preservation and rejects
unknown presets or missing reference conditioning.

The selected engine replaces only chunk synthesis. Read Aloud retains its
existing document preparation, pronunciation/text planning, voice assignment,
chunk planning, admission, cache, cancellation/staleness checks, playback and
export pipeline. The legacy Kokoro respelling of `for` as `four` is restricted
to Kokoro; MLX engines receive the original `for`, including when reopening
an existing prepared book. Explicit pronunciation choices still apply. Previously
rendered audio is preserved; new synthesis uses the corrected text.

Engine-specific pronunciation and expressive adjustments require a versioned
record for the exact engine/model context. A different model, revision or precision
does not inherit another model's exceptions. Saved books retain adjustment
references separately from their text. Recognized legacy records migrate when
opened; an unknown or mismatched adjustment is retained but not applied.
Document intent such as a pronunciation request or “whispered” direction remains
separate. The pinned Drama bf16 adapter lowers one unambiguous, explicit,
whole-segment whisper or shout direction to native `[whispers]` or `[shouting]`
cues, preserving directed turn boundaries within a scene. Partial/conflicting directions, other
delivery types and untested variants remain preserved with unsupported fallback.
The November 5 S3 listening check found expressive delivery but failed perceived
Character continuity: Mara sounded like a different person between her whispered
and ordinary turns. Matching selected reference IDs does not satisfy this gate.
A subsequent direct-native scene sample passed the user's same-person listening
check and a revised whisper/shout sample passed the requested contrast check.
Scene synthesis is now integrated into playback and export. The integrated
app capture passed the user's listening check for the whispered warning,
shouted reply and recognizable returning voice. This fixture does not establish
identity across scene boundaries or all character references; broader acceptance
remains open in [S3 evidence](https://github.com/kellyjanderson/readaloud/issues/111#issuecomment-6680557601). Unchanged raw speech is reused across
seek/replay; join corrections have their own cache identity.

For the Python-backed adapters, a supervised child process loads one model and handles one
request at a time. Cancellation retires the in-flight process so it cannot
publish stale output; a later request reloads the same model identity into a fresh worker before synthesis. On app quit the
native delegate asks Dart to shut the worker down, waits for its response, and
has a bounded 12-second termination fallback. Generated PCM is written as
mono PCM16 WAV at the model's native sample rate. Drama stays at 44.1 kHz.
Artifact duration, boundary silence measurements and export derive timing from
the WAV header. Playback/export introduce no sample-rate conversion.

If synthesis fails after producing valid audio, that audio is retained. The
error gives the saved incomplete WAV path when available; request provenance is
stored beside it under `generated-audio/mlx-raw-v1/incomplete` in Application
Support. Cancellation also retains packets already written. Retry creates a
separate attempt and does not overwrite the earlier recording. Incomplete
passages are not automatically played or treated as complete cached speech;
automatic continuation within a failed chunk is not yet implemented. Completed
cached audio remains reusable. Drama's empty final stream marker is handled as
normal completion, preserving all preceding samples at 44.1 kHz.

MOSS-TTS v1.5 may download its separate audio-tokenizer files into the selected
Hugging Face cache the first time it loads.

These models currently receive the planned plain-text chunk and a supported
preset or a selected synthetic audio reference. Engine-specific phoneme/IPA adaptation and acoustic quality have
not been qualified. The integration is for side-by-side engine evaluation;
it does not establish that any model improves pronunciation or meets the
existing latency target. Speech-rate support is scoped by the engine capability profile; current Fish
rate handling uses player-side post-processing rather than native model speed. Voxtral's noncommercial license must be observed.

Voxtral defaults to **Full precision**. Settings offers optional **Fast (4-bit)** inference;
changing precision retires and reloads the model in the current session. Fast
quantizes the same 208 eligible layers in memory in the Python and Swift
workers. The original cached checkpoint is retained. Runtime and precision
participate in the speech-cache identity. Qwen and MOSS keep their original
precision.

Fish playback uses a bounded 30-second high / 20-second low playable-audio lead;
other MLX adapters use 20-second high / 12-second low lead. The existing 64-chunk
cap applies to both. The Fish threshold covers the observed 16.5-second complete-WAV
generation in the long native probe; it is not a hardware-independent guarantee.
Voxtral and Fish warm the startup buffer before playback. Fish's single-chunk
shortcut requires twenty playable seconds, or a ready following chunk;
Qwen and MOSS start with their first validated chunk. At the five-second MLX
warmup deadline, already validated audio can start rather than failing solely
because the target lead was not reached. Cancellation and stale-result checks
continue to apply. Release timing measurements and thresholds are optional
through the native Dart speech migration. [Release scope](https://github.com/kellyjanderson/readaloud/issues/122#issuecomment-7242850979)

For a sustained native check, set `READALOUD_SMOKE_DOCUMENT_PATH` to a local text
file, `READALOUD_SMOKE_PLAY_SECONDS=45`, and
`READALOUD_SMOKE_QUANTIZATION_BITS=4`. The probe records source preparation,
native playback advancement/stalls and non-silent emitted PCM, then closes the
app and worker. It does not replace acoustic loopback or pronunciation listening.
`tools/mlx_tts_benchmark.py` compares worker synthesis time against generated
audio duration using a supplied corpus; it writes audio and a JSON receipt.

Document-processing diagnostics are independent of synthesis. Build
`tools/document_preparation_smoke.dart`, clone into the isolated QA bundle, and
invoke its executable with `SOURCE_TEXT RECEIPT_JSON`. It opens the real reader
UI, runs three document imports with an engine that cannot synthesize, records
completion and main-isolate timer responsiveness, then closes the app. Its
preparation timing starts at import, not application launch. The local source
test can use `READALOUD_PREPARATION_FIXTURE=/path/to/file.txt` to exercise the same
controller/worker path without committing a private passage.

## Voice selection and qualification

The minimum evaluation requirement is 30 distinct usable voice identities per
engine. Voice count is separate from acoustic quality, pronunciation and latency.

| Configuration | Selection | Meets the count requirement |
| --- | --- | --- |
| Fish Audio Drama 3 | 13 Fish Official plus 30 synthetic references | Count available; native acoustic qualification pending |
| Qwen3-TTS 1.7B Base | 43 reference identities | Yes; acoustic qualification remains separate |
| MOSS-TTS v1.5 8B | The same 43 reference identities | Yes; acoustic qualification remains separate |
| Qwen3-TTS 1.7B CustomVoice | All 9 fixed native speakers | No; retained separately as a limited configuration |
| Voxtral 4B local MLX | All 20 native presets | No; the released local decoder/runtime lacks the reference encoder |
| Kokoro | 54 catalog presets across languages (28 English) | Catalog count only; installed availability is shown in Voice Management |

Choose **Qwen3-TTS 1.7B Base** or **MOSS-TTS** in Settings,
then open **Voice Management** to preview/select voices or
assign them to characters. In ordinary Python-backed builds, Qwen Base is a separate, automatically downloaded
checkpoint; existing CustomVoice weights are retained. Reference WAVs ship in
`assets/voice_library/` and only selected files are materialized in the app cache.
Models download/load at startup; reference voices are not generated during startup.

These fictional voices were created locally with the pinned Qwen VoiceDesign
checkpoint. The manifest records descriptions, seeds, transcript, duration and
content hashes. Descriptions/accents are intentions, not certified demographics.
`tools/build_voice_library.py` builds the bank; `tools/qualify_voice_library.py`
exercises every reference through each supported backend and retains audio.
`tools/analyze_voice_library.py` compares real output/reference speaker embeddings
as an uncalibrated diagnostic. Neither unique file hashes nor an embedding rank
replace listening acceptance of perceptual voice variety.

The selected reference audio and transcript are sent to Qwen Base/MOSS for each
request. Reference content participates in prepared voice binding and audio-cache
identity. Unknown presets or missing references fail explicitly instead of
silently speaking in a default voice. The old unconditioned MOSS voice is removed.
The 30-voice requirement is not met by relabeling emotion/style variants or
creating several names for the same conditioning. Voxtral stays below this gate;
cloud voice-cloning capabilities do not establish local MLX support.

Voice Management shows the active engine and available English voice count. The
reference bank contains 43 English profiles, including 30 bundled synthetic voices
(15 female and 15 male labels) and 13 Fish Official references. A
five-English-voice list is the local Voxtral configuration; its other-language
presets do not satisfy the 15-English-default minimum. Select Drama, Qwen Base or MOSS
to use the reference bank in the current session. Settings replaces the running
engine after its previous worker has stopped.

The document-processing native probe now scrolls the real reader to its displayed
ending and checks tail text plus the EOF marker. For a long source, set
`READALOUD_PREPARATION_RUNS=1` and `READALOUD_PREPARATION_MAX_MS=60000`. This timeout
covers explicit traversal to the end; the probe separately records time to the
first range and UI timer gaps. It does not require eager whole-novel preparation
before displaying or speaking the opening.

## Drama voices, precision and memory

The three Drama choices are independently downloaded checkpoints, pinned in
`assets/fish_drama_models.json`. They require no rebuild to change. bf16 is the
primary M5 Max/128 GB target; the configured total-runtime ceiling is 100 GB.
The model card reports roughly 74 GB peak for bf16 and 26 GB for 4-bit. M3 RAM
varies; choose a precision that fits the actual machine. The app checks estimated
headroom before loading, caps MLX allocation, and retires the child at a sampled
99 GB application-plus-inference-child physical-footprint high water, queried
through macOS libproc. Each process samples itself, respecting sandbox rules;
the parent combines its footprint with telemetry from its current child only.
The reviewed M5 Max/128 GiB observations support exact runtime/checkpoint
admission with a 25% margin, separately from observed peaks. These bounded
results do not qualify physical M3 or arbitrary contexts; see the support matrix.

bf16 and 4-bit are pinned to conversions of the October 29 updated weights.
The available 8-bit conversion has an older lineage; a comparison therefore
changes both precision and checkpoint. See each pinned model's NOTICE and
license. No hosted Fish synthesis or paid API is used.

Drama preparation downloads 13 Fish Official designed English reference voices,
with pinned sample hashes, transcripts and source links in
`assets/fish_voice_library.json`. Together with the 30 existing synthetic
references there are 43 choices for every character, with no gender-based hard
filter. Remote samples are cached locally; their audio is not redistributed in
this repository. The descriptions are catalog claims, not verified acoustic
quality. Each selected reference is passed to the model; missing references
fail visibly rather than selecting a different voice.

Pinned bf16 story reading now sends bounded ordered turns to Drama's native
multi-speaker API in one generation call per scene. Each turn retains its selected
reference, source span, binding revision and explicit directions. The library owns
within-scene context; no additional model-history cache is maintained by the app.
Other precisions keep separate-turn synthesis. The app verifies bf16 model files
against the pinned revision before enabling native scenes and delivery controls,
including when a local model folder is supplied. First verification shows real
byte progress; unchanged file state reuses its local verification receipt. An
unverified checkpoint keeps plain delivery and separate turns while preserving
saved directions. Verification performed during normal app startup is reported with that startup. Verification triggered by a document load after startup belongs inside its ten-second first-load hard limit. The launch-to-speech goal remains two seconds. Qualification requires separate startup/load boundaries and emitted-audio evidence.
Drama can begin playing validated audio packets while the rest of a native scene
is still rendering. Saving reusable audio still waits for the complete scene;
an interrupted prefix is never saved as a completed passage. Until the final
duration is known, highlighting stays at the scene's source anchor. Completed
scenes retain approximate word highlighting rather than word-level alignment.
The two-second launch-to-speech goal includes app startup. The five-second
reusable-book limit and ten-second first-load limit exclude normal app startup
and include preparation needed by the measured document load afterward.
S6's bounded load evidence is recorded in
[issue #137](https://github.com/kellyjanderson/readaloud/issues/137); it does not
establish the two-second first-load launch goal or broader release acceptance.
Perceptual continuity across scene boundaries,
broader speech-rate acceptance and #111 listening gates remain open.

Sources: [Drama bf16 model card](https://huggingface.co/mlx-community/fish-audio-drama-3-bf16),
[MLX Audio Drama implementation](https://github.com/Blaizzy/mlx-audio/tree/main/mlx_audio/tts/models/fish_drama3),
[Fish public voice API](https://docs.fish.audio/api-reference/endpoint/model/list-models).

S7 memory admission uses reviewed, bounded M5 Max/128 GiB observations with a
documented 25% margin. Derived admission budgets are distinct from observed
peaks. Complete app/child coverage, OS headroom and normal pressure are checked
before and after loading and during work. Physical M3 qualification remains open.
