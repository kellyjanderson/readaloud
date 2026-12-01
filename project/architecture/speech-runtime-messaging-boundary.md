# Speech Runtime Messaging Boundary

Reconciled: November 17, 2026; deferred model startup status #152; retained P4 production lineage 295677e
Status: Current source architecture; P2 resident-resource evidence recorded in issue #51

## Implemented structure and limitations

The runtime carries session/generation identity through commands, events and chunk DTOs. `SpeechWorkerPipeline` admits at most eight pending chunks plus one active inference. The active slot includes boundary correction: the pipeline directly awaits the runtime completion hook before starting its next chunk. Predecessor-dependent correction therefore has one active task and no independent queue; per-runtime order is preserved even if native inference finishes faster than correction. Plan submission awaits capacity; cancellation and shutdown bypass the facade's admission queue so they can unblock producers. Eight is the pipeline admission limit, distinct from P3's playable-time lead and shared playback/export priority policy. Kokoro playback inference admission uses four-second low/eight-second high hysteresis and a separate 64-chunk cap; one already admitted operation may overshoot high by its chunk duration. Startup uses two chunks/four seconds or all remaining audio for a short document; impossible count-capped startup reports a terminal error rather than waiting forever.

`KokoroSpeechWorkerChunkProcessor` owns one supervised resident isolate. Resource preparation hashes the model, validates its native session, validates and loads required voice vectors, and returns immutable `PreparedVoiceBinding` records containing model/voice digests, engine/profile identity, document identity and binding revision. Serializable resolved character references preserve the cast assignment decision and join it to the resource record. Document replacement invalidates the snapshot. Active-playback voice edits retain transport-effective references while requested intent is pending; explicit application or initial-buffering supersession prepares the latest intent. Replaced document revisions cannot publish preparation success or failure. Playback supplies this exact reference set and validates it against resident ownership instead of reusing a playback token as a document revision. Native handles stay in the worker/plugin. Repeated chunks select resident vectors; ordinary speaker changes do not load a model or voice file. Requests now capture an expected content fingerprint and binding revision; the resident worker rejects a changed binding before cache lookup or inference. Content identity excludes invocation revision so unchanged validated content can be reused. The model is copied to an immutable content snapshot before its digest is bound and its path is passed to native initialization. Raw inference and predecessor-dependent corrected artifacts use separate immutable, validated publications; see [Audio artifact identity and lifetime](audio-artifact-identity-and-lifetime.md). The engine wires generation/chunk playback pins and export-lifetime pins. The accepted resource/cache probe establishes stale resident binding rejection before events/cache/inference and content-based reuse/misses, not final assignment/playback acceptance. The assignment probe separately observed pause-retained and stop-cleared pins; the supplemental run additionally observed export cancellation/drain, while listening and active-export input acceptance remain in P4.

The worker accepts one command at a time. A timeout reports failure and quarantines admission, suppresses late events, and retains ownership until the native call drains. It does not kill an isolate and pretend native inference stopped, nor create a replacement model while work is undrained. Startup timeout retains the eventual ready channel for cleanup. The final worker shutdown explicitly exits after native disposal, because the background messenger keeps its own port alive. `releaseResources` drains before closing; `dispose` awaits close and isolate exit. A permanently stuck native call can therefore leave shutdown waiting; hard native cancellation is not claimed.

On macOS, a Settings- or environment-selected MLX adapter can instead own serial chunk
inference for Qwen3-TTS 1.7B CustomVoice or Base, Voxtral TTS 4B, or MOSS-TTS v1.5 8B.
The bundled JSON-lines Python helper loads a local model directory in a
separate supervised process and emits mono 24 kHz WAV. It keeps the existing
Dart runtime, bindings, admission, cache and artifact publication path. The
native application delegate requests an orderly worker shutdown on app quit and
uses a bounded termination fallback. Cancellation retires the active process
so it cannot return a late result. The adapter does not yet translate canonical
pronunciation artifacts to model-specific phonemes; it consumes planned text
and preset voice IDs or selected audio references. The versioned synthetic bank supplies 30 identities to Qwen Base/MOSS; its manifest is loaded once and requested WAVs are verified/materialized by content hash. Reference content/transcript enter binding and raw cache identity. The child passes ref_audio/ref_text to the maintained model API; unknown voices/missing references fail without default substitution. Models without at least 30 usable identities remain below voice-library acceptance (CustomVoice 9, local Voxtral 20). No comparative acoustic or latency acceptance is claimed.
MLX uses the same admission policy implementation and existing 64-chunk cap. Fish uses twenty-second low/thirty-second high steady-state playable lead; the other MLX adapters retain twelve-second low/twenty-second high lead. The long Fish probe demonstrated complete-WAV generation up to 16.5 seconds, so deliberately suspending inference until twelve seconds remained caused starvation despite faster-than-realtime synthesis overall. Complete-chunk Fish startup retains its twenty-second/two-chunk warmth policy. Incremental packet playback instead starts with 300 ms of validated playable audio, or the complete remaining short passage. This threshold is distinct from steady-state inference admission. At the five-second MLX warmup deadline, validated audio is admitted even if target warmth is not reached. All waiting remains inside launch-to-audio accounting; neither threshold proves continuity or startup acceptance. The opt-in packet route validates immutable WAV pieces before complete-scene publication through the existing ordered owner; see [artifact lifetime](audio-artifact-identity-and-lifetime.md). Voxtral retains full precision by default, with optional saved model-specific in-memory 4-bit quantization; precision participates in model binding and audio-cache identity. Original checkpoint files are retained.
Model installation, launch selection and Voxtral's noncommercial license are documented in
[MLX TTS engine setup](../../docs/mlx-tts-engines.md).

Fish's next planning window now uses that same twenty-second low watermark.
The previous independent eight-second planning gate survived the first refill
repair: a retained long run exhausted its native playlist for 2.367 seconds while
two subsequent WAVs took 13.428 seconds to arrive. Chunk admission still owns
the duration/count bounds; the planner admits only one bounded window at a time.
Initial MLX planning is also bounded to three chunks/scenes instead of requesting
the complete prepared range. Later windows retain the existing revision and
cancellation owner.

ReaderController resource preparation makes one attempt per captured playback
or export intent. The playback pump alone schedules a newer intent. The old
inner retry loop kept revalidating Fish references after document replacement in
the retained release hang; its AOT frame checked pre-await revision values.
Current-intent guards run before native admission and after success/failure;
binding state is committed before publishing stage completion. Pending resource
work responds to the same Pause action shown by the reading surface. Unit
stale-success/error tests and the running file-import/annotation fixture cover
the repaired path; the original hang evidence remains retained in #111/#113.

The [accepted resource run 2](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6395918850) at harness source `25f1dfe` recorded four inferences, two balanced session opens/closes, sixteen tensor releases and final zero sessions/tensors with no native errors. It shares unchanged production behavior with `295677e`; it is not a playback, RSS-isolation or listening result. Assignment295 subsequently failed its listening timeout and then cleaned up to zero sessions/tensors/sources/pins/tasks. The [e18c81d supplemental run](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6396165816) exited zero with 133 inferences, three balanced session opens/closes and 532 tensor releases, peak one session/four tensors and final zero native resources, sources, pins and preparation tasks. This bounded cleanup evidence does not establish listening or input during active export.

The macOS plugin serializes ONNX calls on `ortQueue`. The model runner disposes every allocated input and output tensor on success and failure before closing the session, including on macOS. Partially registered native outputs roll back if metadata extraction fails. The former per-chunk macOS close workaround is replaced by resident ownership and explicit drain/close. Native resource counts and close-cycle evidence belong in [P2](https://github.com/kellyjanderson/readaloud/issues/51), distinct from acoustic quality or UI proof.

The optional `ResourcePreparationCapable` engine bridge gates document speech readiness on resource preparation and preserves failed/stale preparation states. Direct speak/export paths also prepare resources. Pause and jumps retain the context; document replacement, end-of-document and shutdown release it after drain. Natural completion during export records an epoch-owned release debt and closes after the lease drains, provided no replacement/replay has superseded it. Replay re-prepares before synthesis and joins any in-flight player stop/clear reset before replacing sources. Runtime shutdown also drains tracked boundary-correction futures and suppresses their stale terminals. Correction validates session/generation/work-item identity before work and after either outcome; cancellation suppresses publication while the running compute isolate drains. Failed predecessors clear their trailing-silence reference, so later correction receives unknown predecessor context rather than an older successful chunk's silence. Default correction executes in a compute isolate and returns a new corrected artifact path. It never edits the raw cache file. Runtime maps and publication stay on the main isolate; successful predecessor identity and trailing silence are cleared together on failure/cancellation. Separate playback/export runtimes each own one correction slot and non-owning cancellable leases of one prioritized native owner. Queued cancellation settles independently of the export lead gate; active native work is not preempted. Blocked and never-admitted plan chunks receive cancellation outcomes. Concurrent export no longer stops playback; its integrated acceptance remains recorded in P3.

`READALOUD_ORT_RESOURCE_TRACE=1` reports native session/tensor counts after each operation. `READALOUD_RESOURCE` records context preparation/release and cumulative vector loads. The isolated [native probe](../../tools/p2_native_probe.dart) and [validator](../../tools/run_p2_native_probe.rb) exercise 300 uncached A/B/A chunks plus release/reprepare/new-owner close cycles. The context count is configurable; 12 contexts produce 333 uncached chunks. The isolated failure probe covers malformed private model bytes, truncated private voice bytes with recovery, and native tensor-shape failure followed by valid inference. Source/failure tests do not substitute for native measurements.

The October 24 P2 native run at source commit `3d0366b` passed 333 strict WAV decodes, emitted PCM/duration/provenance checks, 12 session opens/closes and 1,332 tensor releases, with peaks of one session/four tensors and zero retained handles. Recreated-context disposal RSS ranged approximately 1072–1087 MiB over the observed cycles, supporting a bounded plateau for this fixture only. Asset failure/recovery cases also returned to zero handles. Ordinary app Play/Pause/Resume/forward jump/end/replay was exercised separately; these observations do not establish perceptual quality or uninterrupted long-document playback. Detailed immutable build provenance and remaining limits live in #51.

A current integrated-lineage run used production source `1767ed6` and the corrected probe harness delta later committed as `b329c2c`; the run manifest retains checkout HEAD `1767ed6` and the executable hash. The isolated arm64 P2 bundle completed 306 uncached inferences over three resource contexts. Three sessions opened/closed, 1,224 tensors were released, peak counts were one session/four tensors, final counts were zero/zero, and all 306 WAVs passed strict format/hash/duration validation. Repeated same-voice PCM was bit-identical for this fixed utterance. One-second RSS sampling peaked at 1,235.4 MiB across the whole run; during the first context's post-warm 300-chunk interval it ranged 915.2–1,147.7 MiB, falling from 1,144.8 MiB to 929.2 MiB. Runtime model/voice hashes matched the bundle. This supports bounded resource use for this fixture, not a universal memory threshold or long-duration live-playback stability. The [current P2 evidence](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6407243488) preserves provenance and artifacts. Two earlier harness attempts failed before the full run because the probe omitted required binding metadata and then reused cached content; both cleaned up to zero handles. The request factory now supplies binding fingerprint/revision and unique synthesis identity, with focused test coverage.

## Shared native speech service on macOS

On macOS arm64, the independent Voxtral Full and Fast opt-ins use the shared
service's preset-only path and reserve 24 GB for a cold model load. Both profiles
verify the local bf16 checkpoint and report completed bytes before model
construction. The Fast load task evaluates and counts 208 affine 4-bit layer
replacements. The shared owner requires completed conversion and the expected
precision before publishing readiness. The worker uses incremental codec
decode with a synchronous PCM consumer, so model execution, bounded pipe
writes and token cancellation stay with the render task. The two native model
leases and raw audio identities are distinct. Ordinary builds use the existing
Python profiles. [Voxtral runtime and evidence](../../macos/VoxtralNative/README.md)

The opt-in MOSS v1.5 reference-voice adapter shares the service's single resident worker policy and 35 GB cold admission. The helper verifies its pinned checkpoint and separate audio tokenizer in private staging before load. It renders a bounded turn, checks cancellation during the token loop, requires speech and sequence termination, and then sends 24 kHz PCM. Its cache runtime identity includes the codec revision. Ordinary builds select Python for MOSS. [MOSS runtime and evidence](../../macos/MossNative/README.md)

The Flutter Fish 4-bit and 8-bit processors ask the local bridge for the selected native capability before preparing a snapshot. Swift verifies the bundled catalog pin through the N01 store. It takes the same per-pin file lock as Python, verifies file identity against private qualification receipts, and publishes complete content by atomic replacement. Independent readers may hold their own security-scoped bookmarks to the same store. The service independently verifies its authorized root before loading. Model transfer requires approval for the outstanding bytes. Disk verification, transfer, memory admission and inference report separate stages.

One per-user Mach service owns the resident worker. Each NSXPC connection is bound to a signing requirement. A Team-signed package uses its designated identifier and signing team. Local ad hoc pairing checks the sealed application and exact code hashes. The app's bundle identifier determines its bundled service name. Signing binds the exact Mach lookup entitlement, bundle metadata and agent descriptor. This gives signed QA candidates their own endpoint and container-scoped model hub. Before ServiceManagement registration, the bridge checks the active entitlement and bundled descriptor on its existing registration queue. The service also supports isolated diagnostic job names with explicitly pinned peers. A disconnected or incompatible service reports a recoverable error to the caller.

The Mac candidate receipt records the signed arm64 service and speech worker identities and their Metal libraries alongside both packaged Python runtime manifests. An incremental build with no configured source for a Python runtime clears that runtime's old build outputs. The existing engine eligibility matrix retains Python-backed profiles and optional analysis. Upgrades preserve the model store and saved documents. A manual service recovery starts after all readers holding leases have quit. [Upgrade and removal guidance](../../docs/mlx-tts-engines.md#updating-and-removing-the-shared-service)

On M5 Max, the ordinary package and isolated standard-app candidate passed signed bundle inspection with both Python runtimes present. An isolated diagnostic joined two signed readers to the packaged service binary with a synthetic worker. It exercised protocol refusal, per-client Quit and final worker retirement. A separate signed replay fixture emitted all seven stored audio spans with no synthesis calls. System-managed registration, signed replacement with a retained real model, and real-weight coexistence with a legacy private worker require further qualification. [Packaging and playback evidence](../test-artifacts/n07-packaging-20261201/receipt.json)

The service's serial state queue owns up to four model leases with two outstanding renders per client. It samples the participating reader trees, the service and the worker by PID before admission, applies the 100 GB ceiling, checks system pressure and retains the OS reserve. Warm joins reuse the worker and its resident weights. The blocking pipe, model verification and inference run outside the UI and service state queues. Playback and export use fair client turns. Each pull supplies frame credit up to 4,096 frames. Per-render buffering is capped at 8 MiB. An overrun fails that render. Retired lease, generation, request and revision identities fence late PCM and errors.

The packaged Apple Silicon worker uses the pinned Soniqo implementation on macOS 15 or newer. It loads from the verified local directory, streams signed 16-bit mono PCM and cancels by render token. Last-client retirement starts an eight-second idle grace before worker shutdown. Worker death invalidates its generation. Saved complete audio uses the existing player without acquiring a lease. The Python comparator uses its own backend identity on the same service contract. Each backend and checkpoint has a distinct lease and audio identity. A different precision enters a cancellable FIFO wait with a 180-second deadline. When the active leases drain, the service waits for the old worker to exit, measures the participating processes again, and either loads the requested profile or returns a refusal.

The optional single-turn bf16 adapter shares the Fish worker and reserves 95 GB on cold admission. A direct M5 Max worker rendered five passages. The signed two-reader attempt later measured 70.90 GB available before the OS reserve and refused the cold load. [Native bf16 and comparator evidence](../test-artifacts/shared-fish-20261201/bf16-comparator.json)

The optional Qwen Base and CustomVoice profiles use a separate signed helper with its own Metal library. The service selects the fixed revision in the user's local Hugging Face hub and reserves 14 GB on cold admission. The helper verifies the checkpoint, codec and tokenizer in private staging before inference. Base takes reference audio and a transcript. CustomVoice takes one of nine preset IDs and requires the codec end token for successful completion. Each native profile has a distinct runtime, model lease and cache identity. The same bounded lease, render credit and cancellation owner apply to both. Ordinary packages retain the existing Python adapters. [Qwen qualification](../../macos/QwenNative/README.md)

The bounded M5 Max comparison records the process sets, single model load, measured admission, matched process captures and cleanup for both backends. Subsequent signed M5 Max checks exercised a cancellable wait and the 8-bit → 4-bit → 8-bit transition. The 8-bit reader pair shared one load. The observed whole-tree peak was 44,347,507,976 bytes. System-managed installation, distribution signing and other devices require their own qualification. [8-bit admission measurements](../test-artifacts/shared-fish-20261201/memory-qualification.json) [Two-reader evidence](../test-artifacts/shared-fish-20261130/runtime.json) and [reader and store evidence](../test-artifacts/shared-fish-20261130/reader-and-store.json)

## Persistent model download identity

MLX model files live under Application Support, separate from the app bundle, checkout and build outputs. Normal debug/release builds use the same bundle identity and therefore the same cache. Deliberately isolated probe bundle identities remain separate macOS sandboxes. The Python loader checks every configured candidate with `local_files_only` before requesting network metadata; a complete pinned Drama snapshot is checked against its required-file catalog and reused offline. Cache hits explicitly report Using downloaded speech model files. Generic snapshots require weights as well as config and validate declared weight-index shards.

If files are missing, the loader uses Hugging Face's dry-run metadata to establish the total and identify cached files, pins that metadata revision for the transfer, and downloads into one persistent app cache. Errors propagate for retry in that same destination; a network error never starts a second copy in another cache. The maintained Hub downloader owns blob locks, reuse and resumption. Its aggregate reconstruction counter includes resumed work; the UI adds already cached bytes and uses the full manifest total, rather than treating fresh network transfer as whole-model progress. Unknown sizes remain unknown. See the [Hub download API](https://huggingface.co/docs/huggingface_hub/guides/download) and [issue #119](https://github.com/kellyjanderson/readaloud/issues/119). Reuse does not imply that an interrupted snapshot is complete, nor that loading weights into memory is a new download.

## Source and tests

- [speech_runtime.dart](../../lib/src/services/speech_runtime.dart)
- [speech_worker_pipeline.dart](../../lib/src/services/speech_worker_pipeline.dart)
- [kokoro_speech_worker_processor.dart](../../lib/src/services/kokoro_speech_worker_processor.dart)
- [kokoro_model_runner.dart](../../lib/src/services/kokoro_model_runner.dart)
- [FlutterOnnxruntimePlugin.swift](../../third_party/flutter_onnxruntime/macos/Classes/FlutterOnnxruntimePlugin.swift)
- [speech_runtime_test.dart](../../test/speech_runtime_test.dart)
- [speech_worker_pipeline_test.dart](../../test/speech_worker_pipeline_test.dart)
- [p2_native_probe_test.dart](../../test/p2_native_probe_test.dart)

P0 ran the focused runtime/pipeline tests and full suite on native arm64 Flutter 3.41.5 / Dart 3.11.3. The full run passed 241 tests with one existing PDF integration smoke skip. Deterministic failure/startup fixtures characterize current behavior; they do not establish audible continuity, resource drain, or responsiveness. See P0 for commands, baseline assets and remaining acceptance. The original ignored Intel SDK remains unsuitable for this arm64 host.

## Design and remaining acceptance

See [prepared document runtime ACD](https://github.com/kellyjanderson/readaloud/issues/48) and its [implementation plan](https://github.com/kellyjanderson/readaloud/issues/48). Historical design prose is preserved in the [architecture snapshot](../archive/architecture/2026-10-24/speech-runtime-messaging-boundary.md).

## Retained child contracts

These legacy contracts describe intended behavior and acceptance; `final` denotes refinement, not verified implementation. New changes use GitHub design and slice issues; final architecture stays in this repository.

- [boundary candidate metadata contract](../specifications/boundary-candidate-metadata-contract.md)
- [boundary corrected chunk output and reuse](../specifications/boundary-corrected-chunk-output-and-reuse.md)
- [boundary silence thresholds](../specifications/boundary-silence-thresholds.md)
- [generated audio cache](../specifications/generated-audio-cache.md)
- [initial and resumed boundary handling](../specifications/initial-and-resumed-boundary-handling.md)
- [native engine queue policy](../specifications/native-engine-queue-policy.md)
- [platform capability and fallback policy](../specifications/platform-capability-and-fallback-policy.md)
- [playback coordination](../specifications/playback-coordination.md)
- [playback progress and jump mapping](../specifications/playback-progress-and-jump-mapping.md)
- [sendable runtime dto contract](../specifications/sendable-runtime-dto-contract.md)
- [speech runtime command protocol](../specifications/speech-runtime-command-protocol.md)
- [speech runtime event protocol](../specifications/speech-runtime-event-protocol.md)
- [speech runtime lifecycle and ownership](../specifications/speech-runtime-lifecycle-and-ownership.md)
- [speech worker pipeline](../specifications/speech-worker-pipeline.md)
- [trim and cap join correction](../specifications/trim-and-cap-join-correction.md)

## MLX model preparation and replacement

The controller can warm a selected MLX model after explicit launch input and
prepares it immediately on a Settings selection, independently of document
binding preparation. Passive restore and rendered-book intake defer model loading:
the engine session publishes `deferred`, with no active identity or fictitious
progress. Settings explains model-free saved playback and offers an explicit
load action through the existing initialization owner. New speech still demands
initialization; loading, validation, cancellation and failure retain their
existing epoch-fenced paths. The engine's
single admission owner serializes model preparation and synthesis. One current
replacement loop reads the latest desired engine after old resources drain;
rapid selection changes retire an obsolete preparation before the next model
starts. UI callbacks carry their owning engine identity and old callbacks cannot
publish new-session state. Document/cast preferences and reading position remain
in the controller. Shutdown is shared/idempotent; it retires an active Python
load/inference before waiting for the admission drain.

A playback/export lease forwards cancellation only for its own active generation.
It cannot cancel another lease with the same generation string. The Python
supervisor reserves admission before process start, associates stream/exit
callbacks with their child, and retires malformed, timed-out or cancelled children.
A replacement process reloads the recorded model and verifies its identity before
accepting synthesis. Cache identity includes the loaded model identity, helper
version, voice/reference identity and text. Custom local model identity includes
config hash and weight file path/size/mtime; it is not a full weight-byte audit.
Artifact lookup/publication run on an isolate; temporary WAVs have unique
request-owned directories. Queue bounds remain eight pending pipeline chunks and
three pending shared admissions, with one active synthesis.

The native app and Python child each sample their own physical footprint;
sandbox policy forbids the app from querying the child's libproc counters.
One child-owned daemon emits memory telemetry every two seconds through the
locked JSON-lines writer. The supervisor combines it with one in-flight native
self-query, ignores retired-child messages, and retires the worker at 99 GB or
after 30 seconds without telemetry. Child exit owns sampler cancellation.
These are sampled guardrails, not a proved hard real-time 100 GB bound.

The worker consumes all model-generated pieces and validates finite mono output
and constant rate. An explicitly final, streaming, zero-sample packet is a
terminal marker; it does not erase preceding audio. Empty unmarked packets,
non-finite/multichannel output, rate changes, data after the terminal marker and
generations containing no audio still fail. The iterator is drained/closed so a
late producer exception is not silently converted into success.

Validated packets are written incrementally to a unique PCM16 WAV with its
header updated and flushed after each packet. The existing single Python child
owns the writer; the admitted Dart request owns its unique persistent attempt
directory under `generated-audio/mlx-raw-v1/incomplete`. Initial request metadata
records `complete: false` and source/voice/model/session/generation/chunk identity.
Cancellation and failures retire/join the child before request cleanup. Failed
or cancelled attempts containing WAV data are retained without automatic
eviction; failure text identifies the retained prefix where available. These
files never qualify as complete cache hits or automatically start playback.
Resume/stitching inside a failed text chunk is not implemented because token to
audio alignment has not been established. Empty attempts can be removed.

On successful generator completion, the WAV is published with a no-clobber hard
link; only its duplicate staging link is removed. Dart removes the attempt copy
only after immutable artifact publication succeeds and a joined worker-isolate
checksum comparison confirms identical WAV bytes. A competing different render
or unverifiable published file leaves the attempt intact. Previously published audio
and failed attempt prefixes survive later failures and retries. The PCM16
conversion matches the prior MLX Audio writer, so valid existing cache entries
retain their engine identity and need not be rendered again. See [#120](https://github.com/kellyjanderson/readaloud/issues/120)
for boundary, malformed-tail, retry and process-termination regression evidence.
The artifact
store, boundary correction and export carry the WAV sample rate instead of
assuming Kokoro's 24 kHz. Boundary derivative identity was versioned to prevent
reuse of derivatives computed with the old timing assumption.

Drama has bf16/8-/4-bit pinned repository entries and 43 selectable reference
voices including 13 cached Fish Official designed references. For Drama, the Dart
worker derives a sorted reference set from the current document/revision's
prepared bindings, partitions casts larger than sixteen into bounded groups,
and sends the selected voice plus that group's audio/transcripts. The Python
adapter assigns native `<|speaker:N|>` slots and calls MLX Audio's existing
multi-reference generator. Slot ownership never escapes into persistent character
identity. MLX Audio owns encoding and prefill reuse through its existing
content-keyed voice cache; Read Aloud adds no tensor/history cache. Ordered
reference digests participate in raw artifact identity, and only Drama's engine
version changes for this binding protocol. Non-Drama adapters retain their prior
identity and behavior. Qualified bf16 Drama packs ordered, contiguous source turns
into one native scene call, targeting 75 words and at most sixteen turns. The
second planning pass cannot extend past the realized annotation horizon. Other
model contexts retain per-character chunks. Native per-turn timestamps remain
unavailable; word highlighting uses the existing approximate duration mapping.
Source regressions establish ownership, emitted-sample retention
and format behavior. They do not establish real Drama acoustic quality, sustained
memory, M3 performance or uninterrupted chapter playback; native evidence is
recorded in #111.


Scene and delivery qualification uses the bundled immutable bf16 repository file
manifest, not the selected engine name or a local folder's name. The native
Python owner verifies file contents with Hugging Face Hub's hashing utility.
Its app-owned verification receipt is reusable only while the directory, pinned
manifest and every file's device/inode/size/mtime/ctime remain identical. A
changed file is rechecked; a mismatch disables native scenes and model-specific
whisper/shout lowering while retaining canonical content intent. The first
verification reports completed bytes and may add preparation latency. It runs
in the existing single native model-load owner, with selection cancellation and
shutdown retiring that process; it adds no queue or UI-thread hashing. This is
capability qualification, not portable publishing metadata or a security claim
against hostile file replacement. Source checks cover altered/missing files,
receipt reuse and per-request tokenization capability isolation. Runtime and
startup acceptance remain separate gates in #111.

## Lazy packaged Python runtimes

[S6 R5](https://github.com/kellyjanderson/readaloud/issues/137#issuecomment-6711654830)
replaces R4's extracted native code after macOS refused its execution. It retains
R4's resource-owner lifecycle, without qualifying neural cold startup or
relaxing the opening-to-audible requirement. `package_python_runtime.rb` receives
the existing relocated standalone tree after signing, including the installed
site packages, licenses and the qualified BookNLP OpenMP replacement. It reads
the exact Python version header and package metadata without executing an
inheritance-signed interpreter from the build shell. It creates a ZIP with
macOS `ditto` and a schema-2 manifest under `Resources/python-runtimes/`.
Content classification keeps every supported Mach-O (including extensionless
executables and arm64 universal libraries), plus adjacent `.metallib` resources,
in `Resources/python-runtimes/<runtimeId>-native/` with the original relative
layout. Known interpreter/`.so`/`.dylib` members that are not valid Mach-O fail
packaging. Build-owned copies of universal dependencies are thinned to their
arm64 slice with system `lipo` before signing; inputs lacking arm64 are refused.
Managed source runtimes remain untouched. Every Mach-O is signed and verified
before packaging; the interpreter
retains sandbox inheritance entitlements. Only Python/data members enter the ZIP.
The complete signed inventory, modes, link targets, package/Python identities
and policy determine its digest; source paths and version labels alone do not.
Explicit `bundledNative` members bind each code/resource target's bundle path,
mode, size and post-sign hash. Both archives/manifests and native roots are
mandatory for full candidate admission. No native code is extracted, copied or
re-signed in Application Support, and no quarantine/security policy is changed.

`PackagedPythonRuntimeOwner` projects progress on the main isolate and admits
at most one attempt per runtime ID (MLX and BookNLP), with no request queue.
Same immutable resource consumers share an attempt through individual leases.
Each message identifies runtime, signed-tree digest (once parsed), attempt and
consumer revision. Manifest parsing, archive hashing and metadata inspection,
extraction, inventory/tree hashing, filesystem publication and executable
verification run in an explicit installer isolate. The existing maintained
`archive` decoder inspects ZIP metadata; its error-swallowing extraction helpers
are not used. macOS `ditto -x -k` owns extraction and preserves executable/link
metadata. Application policy owns exact inventory, safe parents and contained
relative links, file size/hash/mode checks and signed arm64 interpreter admission.

Attempts stage privately on the destination volume under Application Support
`python-runtimes/v2/<runtimeId>/`. Before acquisition the installer verifies the
current bundled native inventory, file types, contained paths, modes and hashes.
An attempt extracts only the exact declared data inventory, then creates only
explicit manifest-owned links to verified native targets. Ordinary relative
links may leave the view only through the exact declared native target.
Verified output receives a flushed completion receipt and is published as
`<signedTreeDigest>-<canonicalBundleLocationDigest>` through macOS `renamex_np` with
`RENAME_EXCL`. This narrow platform call supplies atomic no-replace semantics
that ordinary directory rename cannot provide for an existing empty corrupt
directory. Another process's winning publication is fully verified and reused;
only the losing attempt's staging is removed. Published trees are immutable and
never evicted, repaired in place or replaced. Corrupt output fails visibly.
Existing publications are fully verified before reuse. Relocation creates a new
view and never rewrites an old view's links. Old R4/v1 publications are not reused.
Missing/changed bundle code fails acquisition with reinstall guidance.

On macOS the installer hashes with the existing platform CommonCrypto SHA256
implementation through FFI and an owned 64 KiB read buffer. File validation uses
finite batches of at most sixteen tasks; cancellation/failure joins the current
batch before installer reuse. Exact digest, mode, type, link, inventory, arm64 and
signature checks remain mandatory on reuse. The faster hashing implementation
does not turn an installed runtime receipt into permission to skip verification.

macOS keeps Flutter UI and platform runners separate. Model preparation owns an
activity across runtime acquisition, verification and model initialization; its
owner releases it when preparation drains, including failure before Python starts.
Each MLX process request additionally
owns a native `ProcessInfo` activity requesting user-initiated, latency-critical
execution while allowing idle system sleep. Native ownership is capped at eight
unique tokens; release is idempotent and occurs on success, failure, retirement
and shutdown. No machine preference is changed. Native counters expose starts,
ends, peak and remaining owners for bounded acceptance. This is scheduling intent,
not proof of a specific historical stall cause or a universal responsiveness fix.

Acquisition returns `VerifiedPythonRuntime` with the bundled interpreter and
immutable Python home. MLX and BookNLP pass that home as `PYTHONHOME` only to
their own child process. Each keeps its independent runtime; global environment
state never changes. Explicit developer interpreter overrides and injected
providers keep their provenance and receive no inferred packaged home.

A lease cancels its consumer result immediately and suppresses later callbacks.
Last-interest cancellation signals the installer, kills/reaps its owned child,
drains cooperative hash/validation work and removes its staging. Stage commands
have a three-minute bound; the overall attempt has a ten-minute bound. Closing
MLX resources or stopping/replacing BookNLP setup cancels and drains the lease
before obsolete Python can launch. BookNLP's production factory acquires this
progress/cancel lifetime before awaiting installation; injected diagnostic
factories retain the existing no-argument constructor. MLX's explicit developer
interpreter override retains separate caller-authorized provenance. Completed
portable-book playback bypasses these feature factories entirely.

Progress counts actual verified archive bytes and tree file bytes, with actual
verified entry counts in the tree message. Extraction and executable verification
report stages with unknown totals; stage completion is not overall readiness.
Focused source tests exercise real `ditto`, signed arm64 fixture preservation,
corruption, native target/binding tampering, relocation, paths/links/modes,
per-child homes, immutable reuse, concurrent publishers, revision
replacement, cancellation and cleanup. These source checks alone do not establish native
sandboxed Python launch, real MLX/BookNLP behavior, first-use responsiveness,
fresh launch-to-emitted-audio timing or human listening; those remain separate
running-app gates in #137.

The [November 7 R5 native receipt](../test-artifacts/s6-finish-checks-20261107/r5-native-qualification.json)
records the production resolver at `99fb512`, using signed sandbox test apps.
Real Fish3 regenerated exactly the changed Character's 0:51 scene while preserving
three neighboring WAV hashes; reopening the published book made zero new exports
or synthesis callbacks. All four playback captures matched their queued waves,
with maximum join gaps at most 0.02ms; UI heartbeat maximum was 123ms. Real
ModernBookNLP analysis/persistence and both extraction-cancellation probes passed.
All apps quit normally with no owned processes left. These are bounded fixtures,
not full-book or human listening acceptance. The missing-middle run reused a raw
audio cache entry and does not resolve the earlier 1021.68ms cold-uncached gap.

Under the former 2000ms hard limit, fresh saved-book speech failed with captured onset upper bounds
were 2378.144ms for direct process launch and 2363.608ms through ordinary macOS
LaunchServices. Both clocks start before opening, without a Play gate, and require
expected-waveform alignment. This improves the earlier 4.77–4.91s native-position
failure. The November 10 startup policy now uses a two-second goal, a five-second hard limit for reusable `.radoc` loads and a ten-second hard limit for first loads. These saved-book timing values fit the revised five-second ceiling and miss the goal. Original receipts retain their original verdicts. S6 still needs its other acceptance gates. The prior Save-run 511ms heartbeat, uncached continuity and final user listening remain recorded.

[R25](https://github.com/kellyjanderson/readaloud/issues/110#issuecomment-6791030471)
subsequently excludes normal app startup from the hard load deadlines. The native
QA clock records startup completion, target document loading and Play through
`CLOCK_MONOTONIC_RAW`, shared with capture and the external runner. Normal startup
may prepare the selected model without synthesizing or processing the target;
all work triggered by the later target-load request remains timed. The reporters
retain launch-to-speech and its two-second goal separately. Missing post-startup
boundaries cannot be reconstructed from historical launch-only receipts.

The [R25 v11 receipts](../test-artifacts/s6-r6-20261111/README.md), source
`f5f3c8a`, measured first document loading to captured speech at 5351.837 ms
and reusable loading at 283.542 ms. Ordinary startup was 9953.107 ms and
288.717 ms respectively. Both load hard limits passed; first-load launch to
speech still missed the two-second goal. These use fresh private target raw
stores or model-forbidden complete books, with installed assets and OS caches
disclosed. All four complete waveform matches passed in both cases.
The complete initial/change/reuse/uncached-repair sequence also passed all
four waveform checks but failed its overall native gate on a 263 ms response
during final Save. That failed control remains recorded. The bounded main-channel
probe now retains native-entry/return timestamps and active-app state for diagnosis;
its monotonic 250 ms gate is unchanged. Neither these fixtures nor a passing
source suite establish arbitrary-book, physical-speaker or human listening acceptance.

The subsequent foreground v12 sequence, native code `f2d96a2`, passed all four
functional and strict complete-waveform checks, with maximum joins of 0.01 ms.
Immediate native-main response peaked at 230 ms across 3359 samples; 3267
observed the application active. UI heartbeat peaked at 9 ms. Ten activities
started and ended, none remained, and normal Quit left no owned processes.
This qualifies that bounded foreground run without identifying the cause of
the earlier 263 ms failure. First-load/reusable timing uses the separate ungated
v11 receipts; the controlled full-sequence Play gates cannot establish load timing.
Human listening/usability remains collected for S11 under the release decision.

The build-owned relocated staging tree omits a CPython bytecode cache only when
its corresponding `.py` source is present. Sourceless modules, source packages,
native code/signatures and licenses remain. This explicit embed-script option
reduces duplicate resource bytes before the signed-tree manifest is generated;
the packaging input is otherwise read-only. The helper validates contained links
before omission, and uses maintained ZIP compression at level nine.

MLX model startup loads the voice catalog metadata without materializing every
Fish recording. Existing binding preparation materializes only requested voices
and reports their bounded preparation count. An unrelated reference download can
no longer block model startup; selected reference validation and cancellation
remain in the binding path. This does not itself establish cold-model continuity.

## Packaged runtime progress ownership

The packaged Python installer worker owns one `RuntimeProgressPublisher` per
attempt. Maintained Dart `Timer` and `Stopwatch` schedule a single latest
immutable progress value; there is no growing publication queue. Same-stage
counts publish at most every100ms. First values, stage/unit/denominator changes,
resets and final counts publish immediately. A quiet producer's pending real
count still flushes at the existing deadline. Closing the publisher cancels its
one timer and discards its slot before cancellation, terminal cleanup, success
or failure; late work cannot publish into a replacement attempt. Asset
verification, actual counts and runtime identity are unchanged.

This application-specific publication policy addresses measured bursts of
verification notifications; it does not replace installation or verification
with synthetic progress. Deterministic publisher/cancellation tests and dated
running-app evidence are in the S7 progress test and
[diagnostic record](../test-artifacts/s7-physical-progress-20261111/README.md).
That record includes failures and a secondary-recorder setup failure. A single
cold native timing pass does not establish a universal responsiveness cure.
