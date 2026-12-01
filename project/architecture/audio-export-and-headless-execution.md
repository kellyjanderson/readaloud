# Audio Export and Headless Execution

Reconciled: November 17, 2026; S11 whole-source finalized-scene registration and sandboxed WAV/JSON publication source repairs (#152), S9.1 shared RIFF/PCM core (#146), RC2 #90 complete-range export; retained P4 native evidence e18c81d
Status: Bounded P4 native export/cancellation evidence; active-export input and human listening unverified

## Implemented structure and limitations

Launch options select interactive reading or headless execution. The headless runner imports inputs and uses the TTS engine instead of a separate synthesis implementation. Export assembles finalized chunk WAVs and metadata. Pronunciation and sentence probes exercise speech generation and emit diagnostic artifacts.

The export, pronunciation and sentence runners share `HeadlessReaderSession`
for controller/importer construction, initialization, exact requested-voice
resolution and bounded speed options. Each runner keeps its workload and reports,
and closes its one session in `finally`, including missing voice and initialization
failure. Close is idempotent and delegates to the existing controller disposal;
this extraction adds no worker, queue, cancellation policy or stronger native
shutdown claim. `headless_reader_session_test.dart` covers option ordering,
missing-voice refusal and failure cleanup. Native process exit remains separate
acceptance under #151/#114.

`--convert-book` is an explicit headless operation with its own controller,
ephemeral reader preferences and exclusive per-destination work-directory lock.
It accepts the same file intake as normal Open and consumes range credit through
verified EOF. It requires the existing `HF_HUB_OFFLINE=1` engine setting and
installed speech assets. That setting suppresses supported Hugging Face fetches
and model catalogue refresh through the existing adapters. The command reports
text completion, analysis member count, verified rendered scenes and archive
publication separately. New optional provider analysis uses the default-disabled
setting. Saved analysis members are preserved by package publication.

Conversion uses the existing full-source exporter and exact artifact cache
lookups. It stages a scratch WAV and validates current-attempt scenes through the
durable scene reader. It requires continuous coverage of all prepared words
before the v5 package worker can stage and atomically replace the user output.
Ordinary WAV export can copy verified matching saved placements directly. Offline
conversion from a saved book uses scene publication to collect the receipts
required for the new complete archive.
An interrupted or failed conversion can reuse verified prepared ranges. A retry
still invokes export planning and assembly. Real model cache reuse across process
restart and emitted playback of a converted book require native evidence.
SIGINT/SIGTERM revoke active work before publication admission. The command drains
preparation, package and speech owners before releasing the destination lock.

Offline model probes use `tools/mlx_protocol_client.py` to own one production
JSON-lines child and one request at a time through standard `subprocess` and
`selectors`. Metadata is a data-only worker command derived from adapter lists
and bundled model/reference catalogs. Protocol buffers/events are bounded and
identity checked; packetized completed PCM must equal ordered packet PCM.
Timeout, cancellation and protocol failure retire/reap the owned child, and
complete receipts require acknowledged shutdown and successful process exit.
Benchmark/voice-bank workload and acoustic policy remain separate. No production
seed override exists, so those receipts report null rather than inventing a seed.
VoiceDesign authoring drains its generator before publishing a reference; this
change regenerated no assets. Descriptor-based QA staging creates an independent
root, includes current Fish variants/reference caches and refuses overwrite and
escaping symlinks. Fake-process/catalog/generator tests establish these tool
contracts; actual model/app, native timing and listening are separate #151 gates.

`ExportedAudioAssembler` is a stateful main-isolate supervisor with one active request and no waiting queue. Overlap is rejected. Each accepted request has a monotonic owner-local identity and a dedicated pure Dart isolate; only DTOs, file paths, progress and the terminal result cross the port. The worker scans RIFF sections, verifies matching PCM formats, copies audio in at most 64 KiB blocks and streams one chunk's JSON metadata at a time. It retains the request graph and per-chunk format descriptors, not whole-document PCM. WAV encoding, metadata traversal, file I/O and publication are worker-owned. Source chunks remain read-only.

Cancellation is cooperative between bounded reads/writes and at an explicit staged/commit handshake. `cancel()` suppresses publication before commit authorization; after authorization, the short synchronous publication step completes and returns its result. `shutdown()` closes intake, cancels staging and awaits worker exit and file/temp cleanup. The default five-minute deadline requests cancellation and reports a timeout after drain; it does not pretend an unresponsive filesystem operation was forcibly cancelled. Worker errors/exit become terminal failures; a previous request's callbacks cannot clear a newer request. The engine owns document/session invalidation and must call these lifecycle seams. Progress callbacks are short main-isolate notifications, never assembly work.

Audio and sidecar are flushed to a unique staging directory. On macOS, the
existing Foundation replacement-directory facility allocates a same-volume
stage without requiring write access to the destination's parent. One native
owner retains the exact selected WAV URL and allocated stage; publication and
release accept only that owner ID. The assembly worker performs PCM/metadata
work there. After the existing staged/current-owner commit handshake, the one
native owner spans two utility-queue coordination phases. The first write scope
atomically installs the complete staged WAV and returns. Only then does the
owner construct/register a fresh `NSFilePresenter` and `NSFileCoordinator` for
the exact same-basename adjacent JSON. Sidecar inspection, backup, publication
and ordinary sidecar rollback stay inside that related-only write scope; WAV
rollback reacquires a primary write scope. A device/inode fence checks that the
WAV is still the installed file before JSON mutation or WAV rollback. A foreign
replacement is preserved and recovery backups retained, rather than overwritten.
`Info.plist` declares JSON as a related supporting type with handler rank None;
it does not claim the default JSON handler. This follows Apple's
[related-item access](https://developer.apple.com/documentation/foundation/nsfilepresenter/primarypresenteditemurl)
and [sidecar declaration guidance](https://developer.apple.com/videos/play/wwdc2019/701/?time=1601).
No broader directory grant or private-metadata relocation is used. Other
platforms retain beside-destination staging; CLI output still includes adjacent
JSON.

Publication renames the complete WAV first and sidecar last as its commit
marker. Existing outputs are backed up and restored on ordinary publication
errors; if rollback itself fails, the error names the retained recovery
directory. POSIX rename refuses cross-volume moves rather than falling back to
copying. Each rename is atomic, but two filesystem paths are not crash-atomic
as a pair. There is no pair-wide coordination lock across the phases, no claim
of excluding external writers between them, and the inode fence is not content
attestation against in-place changes. Cancellation before commit leaves prior outputs intact. Once native
publication is admitted it drains before stage release and the next request;
shutdown joins the same operation. Replies and native owner state return to the
main thread, while coordination, rename/rollback and stage cleanup remain on a
utility queue. Normal Quit also joins the exact active native stage's release;
publication requested after termination starts is refused and cleaned through
the same worker/owner drain. Quit also cancels pending primary/JSON coordination;
an already admitted filesystem body drains, and rollback keeps its own cleanup
scope. The existing twelve-second native termination fallback defers while the
exact export owner remains active, then resumes after release. A blocked
filesystem operation can therefore delay Quit; the deadline is not proof of
completed cleanup or an unconditional bound on process exit. No cache chunk may be used as the output
path. Native destination
failures retain their diagnostic cause and expose a retry/location action.
Each coordination wait has a ten-second cooperative cancellation budget before
its accessor is admitted; running filesystem I/O still drains rather than being
reported as forcibly interrupted.

The S11 ordinary signed-app Save Audio failure was diagnosed as forbidden
parent-directory temporary creation; a separate in-container Fish export
succeeded. The first repair safely staged and rolled back, but registering the
related presenter before a new WAV existed failed with ENOENT. A fresh bundle
identity reproduced that failure; a SavePanel overwrite of an existing WAV
successfully created its previously absent JSON. Denied-parent staging,
capability refusal, commit cancellation/drain, authority-entry ordering and
Foundation pair rollback, foreign-inode refusal and pending coordination
cancellation now have bounded source coverage. Registering late
inside the first coordination block also failed natively, as did fresh/computed
URL and retained-SavePanel-URL variants. The isolated signed Cocoa two-phase
probe then created a new WAV/JSON pair with exact fixture hashes and removed its
stage. The production implementation at `a6fa96e` subsequently passed signed
Flutter/Fish 8-bit export through the ordinary reader/controller/SavePanel route
(with a diagnostic observer): both a new external pair and an explicitly accepted
overwrite produced five chunks / 1,173,271 frames of 44.1 kHz mono PCM16 exactly
matching ordered synthesis sources. Normal Quit while the JSON coordination
claim was held cancelled the pending operation, rolled back the WAV and released
the stage before the holder was released; app and synthesis worker exit were
verified. This establishes these bounded native cases, not arbitrary filesystem
behavior, human audio quality or final packaged-candidate acceptance. See the
[native receipt](../test-artifacts/s11-fish-native-20261116/README.md).
Existing long-playback evidence belongs to its original candidate,
independently of this export repair.

The filesystem replay tools carry a helper-only immutable baseline under
`tools/fixtures/`, with origin commit and verified helper SHA-256. They do not
require that historical commit to exist in a public clone. Tracked unit prose is
synthetic; authored chapter inputs and native WAV/JSON fixtures remain local.

Durations come from decoded frame counts rather than the caller's possibly stale duration hints: the result carries microsecond-rounded duration, sidecar milliseconds round to the nearest millisecond, and exact frame counts/sample rate remain recorded. Ancillary RIFF sections and odd chunk padding are parsed; malformed lengths, unsupported/non-PCM formats, incompatible chunk formats and output exceeding the RIFF size limit fail before publication.

Export/probe outputs are local artifacts and are excluded from normal source control. Audio correctness requires comparing emitted output with the intended phrase and routing, not merely a successful process exit. Model availability, native plugin lifetime and toolchain compatibility affect all these routes.

For Save Audio on a complete multi-range `radoc-v5` book, the controller opens
one export-owned package reader and checks the manifest identity against the
open book. It verifies and decodes prepared members in order and uses the same
worker graph combiner as checkpoint export. The resulting graph starts at word
zero. Saved Character choices enter through the normal restore path, with local
edits and Resets taking precedence. This work leaves the display range and its
bounded playback cache in place. Progress counts verified ranges before scene
rendering. Replacement, engine or voice intent changes retire assembly before
dispatch. The book owner joins assembly and temporary package cleanup before
releasing source access. The existing speech engine and atomic WAV/JSON
publication consume the completed request. [Issue #223](https://github.com/kellyjanderson/readaloud/issues/223)

For a fully rendered portable book, Save Audio checks the scene choices used
by offline replay before model preparation. It admits complete verified WAV
members with compatible realization and PCM, the current boundary policy,
and a matching predecessor chain. The per-scene members already contain
resolved boundary audio. Local replacements, gaps and mismatches send export
through the existing rendition route. A separate export reader owns the
verified package members through WAV staging and publication. A stale document
or realization suppresses commit admission, and the stage drains before the
reader frees those input files. [Issue #194](https://github.com/kellyjanderson/readaloud/issues/194)

The audio assembler accepts explicit half-open `AudioPlacement` spans. Source
offsets carry a caller's resolved overlap decisions. An optional semantic
pause occurrence may span asset and explicit-silence fragments on one output
interval. Assembly checks contiguous output, source bounds, matching rates
and complete pause ownership, copies bounded PCM blocks, and records output
and source frame coordinates in the sidecar. Portable v5 scenes enter as
whole finalized spans. Live packet placement and device conversion belong
to playback. Mixed-rate assets require a caller-owned conversion before
assembly.

A new controller export is refused while voice choices are pending, with an apply-first message. Accepted export work snapshots document, planning context, exact realization/resource identity and assignment revision before planning, and guards document/assignment ownership at preparation and dispatch. Already dispatched work uses its captured references rather than borrowing later requested choices. Export owns a separate resident planner/tokenizer/runtime, shares the single native synthesis admission owner with playback, and yields inference admission below playback's low-water lead. It does not stop playback or create a second native model session. Native resource replacement cancels and drains the export owner from initialization onward; direct headless callers prepare their own revision-zero context, while controller requests validate supplied resident bindings. Accepted corrected artifacts remain pinned through assembly and runtime/planner drain, including cancellation/failure. Assembly receives ordered per-chunk metadata after bounded synthesis windows; metadata grows with document length, but whole PCM is never accumulated on the UI isolate.

RC2 #90 also accepts a complete committed multi-range checkpoint. The controller reads all its ranges, validates their contiguous coverage/totals and merges existing derived data on a worker before planning export from the beginning. Global word offsets and source ordering cover the full book, even when playback currently displays its last fragment. Required cast resources are prepared against the complete graph while retaining the resident playback document identity. Partial, cancelled or corrupt checkpoints cannot dispatch an audio export. Whole-document graph metadata is materialized for explicit export; ordinary opening/replay remains incremental. Source tests with a recording engine establish request coverage and failure boundaries, not synthesized or live audio. Current-candidate native export/playback/resource competition remains an acceptance requirement.

## Shared RIFF/PCM structure

The first [C03 consumer group](https://github.com/kellyjanderson/readaloud/issues/146)
uses `pcm_wav.dart` for immutable `PcmFormat`/`PcmWavLayout`, structural scanning
and canonical PCM headers. The byte-buffer adapter and `pcm_wav_io.dart` file
adapter drive the same scan state machine. It retains one fmt/data descriptor,
never a chunk list; requests are only the 12-byte RIFF header, 8-byte chunk headers
and 16-byte PCM fmt prefix. Ancillary payloads and fmt extensions are skipped by
offset, including odd-byte padding. Exactly one fmt and data chunk are required,
in either order. RIFF signature/declared extent, chunk bounds/padding, integer PCM
format code, nonzero rate/channels, supported bit depth, byte rate/block alignment
and whole-frame data length are validated before consumers receive a layout.

Export keeps its integer PCM8/16/24/32 subset, native sample rates/channels and
whole-export format matching. The shared header includes final odd padding in
RIFF size but excludes it from data size. Assembly copies source sample bytes
unchanged in the existing 64 KiB blocks, discards source pad bytes and writes one
final pad when needed. Existing worker admission, request identity, staging,
commit handshake, timeout, cancellation, publication and scene-turn metadata
remain with `ExportedAudioAssembler`. The file adapter introduces no owner,
queue, task or file lifetime: the caller serializes its handle, selects the worker
execution context and closes it in `finally`. Checkpoints bracket every bounded
structural read; worker cancellation discards both stale success and failure,
drains cleanup and preserves the established terminal-result route.

Analysis keeps a separate PCM16-only policy and its existing sample normalization
(including `abs(-32768) / 32767`), PCM/WAV hashes, envelope, frame accounting and
microsecond-rounded duration for valid inputs. It now finds fmt by structure
rather than assuming fixed offsets, so metadata, extended PCM fmt and
data-before-fmt layouts are supported. This deliberately tightens invalid-input
behavior: malformed extents, duplicate/missing fmt/data, truncated headers,
payloads or padding, non-PCM codes (including float/extensible), zero fields,
inconsistent byte rate/alignment and partial frames raise `FormatException`.
Earlier analysis could accept some of these or fail incidentally; invalid-input
parity is not claimed. Valid integer PCM8/24/32 still fails analysis's explicit
PCM16 policy with `StateError`.

The maintained [wav 1.5.0 package](https://pub.dev/packages/wav) was evaluated for
this extraction. Its public `Wav.readFile`/`read` API materializes complete bytes
and decoded `Float64List` channels; its upstream
[file adapter](https://github.com/liamappelbe/wav/blob/master/lib/wav_io.dart)
uses `File.readAsBytes`, and its
[byte reader](https://github.com/liamappelbe/wav/blob/master/lib/bytes_reader.dart)
walks an already resident buffer. This does not meet the concrete requirements
for bounded random-access structural reads and byte-preserving streamed assembly.
No dependency was installed or adopted; this is a candidate-specific evaluation,
not a claim that every WAV library was surveyed.

Independent source fixtures cover 24/44.1/48 kHz, supported integer depths and
mono/stereo, exact payload preservation, odd metadata/data padding, fmt ordering,
extensions, malformed/refusal cases and PCM16 analysis arithmetic. A caller-owned
handle instrumented against a sparse file with 512 MiB PCM and 256 MiB metadata
records just `[12, 8, 8, 16, 8]` bytes requested (52 bytes total), establishing
bounded structural scanning rather than whole-payload loading. Existing
cancellation/drain/deadline, previous-output restoration, alias protection and
request isolation tests remain applicable. These are source-level results;
current-candidate native emitted-audio/export comparison and human listening
remain required before final S9 acceptance. Artifact validation, boundary
correction, Kokoro encoding and package validation retain their own adapters;
this group does not complete [C03/#114](https://github.com/kellyjanderson/readaloud/issues/114).

## Bounded P4 native evidence

The engine accepts optional assembler injection at `843f6b5`; the default remains `ExportedAudioAssembler`. The `e18c81d` repair changes only the supplemental probe's early-release latch and timeout-state cleanup. Its diagnostic hold waits before actual assembly and must not be described as CPU-heavy export work.

The [supplemental audit](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6396165816) verified cancellation while the held export retained 118 pins: playback had stopped, then export drained before the new Heart playback acknowledgment. No cancelled WAV/sidecar was published. A1/A2 each covered words [0,134) in 11 chunks with 1,219,944 frames at 24 kHz and identical PCM (also matching P3); B covered the same words with different PCM and 1,177,800 frames. Those three exports and a 118-chunk long export strictly decoded and exactly matched ordered source PCM. The retained audit validated 135 unique artifacts; final native resources, sources, pins and tasks were zero. The [root acceptance audit](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6396216177) additionally compared A1 byte-for-byte with the accepted P3 export. This establishes bounded ownership and emitted realization, not perceptual quality.

Actual UI action count was zero after CUA binding timeouts. The blocker was recorded before diagnostic release; readiness signals are not input proof. Export-phase debug frame totals included a 63.745 ms maximum; callback receipt intervals are not input latency or smoothness acceptance. Input during active export and human listening remain open.

## Source and tests


- [app_launch_options.dart](../../lib/src/services/app_launch_options.dart)
- [headless_session_runner_io.dart](../../lib/src/services/headless_session_runner_io.dart)
- [pcm_wav.dart](../../lib/src/services/pcm_wav.dart)
- [pcm_wav_io.dart](../../lib/src/services/pcm_wav_io.dart)
- [wav_analysis_service.dart](../../lib/src/services/wav_analysis_service.dart)
- [exported_audio_assembler.dart](../../lib/src/services/exported_audio_assembler.dart)
- [pronunciation_probe_runner_io.dart](../../lib/src/services/pronunciation_probe_runner_io.dart)
- [sentence_probe_runner_io.dart](../../lib/src/services/sentence_probe_runner_io.dart)
- [app_launch_options_test.dart](../../test/app_launch_options_test.dart)
- [pcm_wav_test.dart](../../test/pcm_wav_test.dart)
- [pcm_wav_io_test.dart](../../test/pcm_wav_io_test.dart)
- [exported_audio_assembler_test.dart](../../test/exported_audio_assembler_test.dart)
- [pronunciation_probe_runner_io_test.dart](../../test/pronunciation_probe_runner_io_test.dart)
- [sentence_probe_runner_io_test.dart](../../test/sentence_probe_runner_io_test.dart)

Focused tests exercise source-order PCM across block boundaries, ancillary RIFF sections, frame-derived durations, staged cancellation, overlap rejection, deadline/shutdown drain, retry isolation, malformed/mismatched inputs and rollback after sidecar publication failure. They use explicit completion barriers rather than sleep-based synchronization. These source tests do not establish native export/playback competition, frame timing, audible continuity or perceptual quality; P3's bounded native matrix is recorded in [P3](https://github.com/kellyjanderson/readaloud/issues/52); current assignment/frame/input acceptance remains in [P4](https://github.com/kellyjanderson/readaloud/issues/53) and [FINAL](https://github.com/kellyjanderson/readaloud/issues/54). Use the pinned native arm64 toolchain in [development guidance](../../docs/development.md).

## Design and remaining acceptance

See [prepared document runtime ACD](https://github.com/kellyjanderson/readaloud/issues/48) and its [implementation plan](https://github.com/kellyjanderson/readaloud/issues/48). Historical design prose is preserved in the [architecture snapshot](../archive/architecture/2026-10-24/audio-export-and-headless-execution.md).

## Retained child contracts

These legacy contracts describe intended behavior and acceptance; `final` denotes refinement, not verified implementation. New changes use GitHub design and slice issues; final architecture stays in this repository.

- [audio export assembly](../specifications/audio-export-assembly.md)
- [command line mode selection](../specifications/command-line-mode-selection.md)
- [generated audio cache](../specifications/generated-audio-cache.md)
- [headless synthesis session](../specifications/headless-synthesis-session.md)
- [in app audio export workflow](../specifications/in-app-audio-export-workflow.md)
- [native engine queue policy](../specifications/native-engine-queue-policy.md)
- [platform capability and fallback policy](../specifications/platform-capability-and-fallback-policy.md)
- [playback coordination](../specifications/playback-coordination.md)
- [sendable runtime dto contract](../specifications/sendable-runtime-dto-contract.md)
- [speech qa debug tooling](../specifications/speech-qa-debug-tooling.md)
- [speech runtime command protocol](../specifications/speech-runtime-command-protocol.md)
- [speech runtime event protocol](../specifications/speech-runtime-event-protocol.md)
- [speech runtime lifecycle and ownership](../specifications/speech-runtime-lifecycle-and-ownership.md)

## Portable book publishing

File → **Save Audio Book…** (Cmd-S) writes a `radoc-v5` ZIP package through the
platform save panel. It includes complete prepared ranges, analysis/Character
state, canonical directions, voice intent, scene dependencies and available raw
and final WAVs. Audio coverage may be partial and is explicit; missing audio is
never EOF. The legacy controller export default retains v4 JSON when no audio is
available; the Save Audio Book UI explicitly requests v5, including a book whose
rendering has not started. Original input/checkpoint paths are protected.

The package owner uses the maintained archive codec plus bounded streaming I/O;
it admits one worker and no queue. Limits are 10,000 members, 64 MiB per member,
2 GiB total archive, 2 MiB manifest and 8 MiB directory. Export stores members
without compression and atomically renames a staged archive after current-owner
admission; import also accepts bounded raw DEFLATE. Cancellation suppresses stale
publication and drains before cleanup. Metadata and PCM copying stay off the UI
isolate. The signed macOS target grants only user-selected read/write file access
for NSSavePanel, retaining sandboxing and app-scoped bookmarks; see the published
[S6 R2 amendment](../interim/s6-r2/publishing-access.md).

The C02 reader draft also recognizes `radoc-v6` ZIP manifests. A final scene
may declare `format.container: flac` with `bitsPerSample: 16`, one channel,
24 kHz and an exact positive frame count. This profile uses standalone native
FLAC with at most 4,096 frames per encoded block, a nonzero STREAMINFO PCM MD5,
and an optional bounded seek table. WAV scenes and raw WAV members use the
existing reader. Manifest source identity, prepared words, directions,
provenance and book placement remain authoritative. The package does not
interpret optional FLAC tags as book metadata.

On macOS arm64, the existing package request isolate stages only the demanded
compressed member, checks ZIP CRC and manifest SHA-256, and bounds FLAC metadata
to 1 MiB/64 blocks and the seek table to 4,096 points before invoking system
AudioToolbox. It reads at most 4,096 frames per native call and has one request
in flight with no queue. A frame-window request returns at most 16,384 asset-local
frames. Normal scene materialization streams a canonical WAV into the private
package cache, checks the decoded PCM MD5 and exact length, then admits the path
for the current request. The decoded WAV must fit the per-member size limit.
That materialization completes per scene before handing its file to the
existing player. Cancellation is checked between bounded reads and on publication.
The request closes the native and file handles and removes its temporary stage
before draining. Window reads verify the compressed asset and the requested
range. The full-stream PCM checksum is verified on WAV materialization.

The C03 package writer accepts explicit v6 manifests. Scenes marked FLAC take
finalized canonical mono 24 kHz PCM16 WAV inputs. Staging encodes those samples
without another placement, pause or rate-conversion pass. Unmarked scene WAVs,
raw WAVs and non-audio members keep their existing codecs. A caller can
republish a v6 scene from the verified WAV returned by member materialization.
The manifest retains its prepared coverage, directions, intent and scene
provenance. Hashes and sizes describe the actual staged ZIP members.

The package export isolate owns encoding and verification within the existing
single admitted request. It uses the system AudioToolbox encoder with a
4,096-frame packet cap, two bounded passes and no extra queue. The encoder needs
one full packet to finalize, so inputs shorter than 4,096 frames use a smaller
packet down to 192 frames. For shorter assets the caller can declare WAV in the
same v6 manifest. An explicitly marked FLAC refuses unsupported input. The
worker compares each decoded PCM byte with the finalized WAV and checks the
STREAMINFO PCM checksum and EOF before hashing the compressed member. Progress
reports encoded and verified frames independently. Cancellation is checked
between blocks and before the existing revision-gated atomic replacement.
The service drains native handles and removes private staging on failure or
cancellation, so a retry can publish to the same destination.

The existing File → Save Audio Book flow requests v5. A typed generated scene
asset can supply its WAV member directly from FLAC in the package worker's
private export stage. The worker checks decoded frames and the original WAV
digest, then validates the staged member against the portable manifest. Ordinary
archived WAV and v6 FLAC members retain their existing paths. Complete offline
WAV export can likewise use a generated replacement when its source span,
PCM format and full predecessor chain are compatible. The export's private
projection survives assembly and is then removed.

C02 checks exact
mono PCM, scene materialization, local seek, corruption and D03 canonical
saved-range reads. C03 checks v6 export, offline reopen and republish with the
A04 placed PCM, explicit WAV, interruption and retry. Signed application
playback, emitted continuity and listening still need separate evidence.
[C02](https://github.com/kellyjanderson/readaloud/issues/196) ·
[C03](https://github.com/kellyjanderson/readaloud/issues/197)

Book publishing discovers the durable scene repository even in a cold plain-text
session, using an independent read owner; no new playback/export is required to
find previously committed scenes. The 2 MiB manifest bound remains unchanged.
The root intent retains the published voice catalogue. Scene intent omits only
a byte-identical catalogue when its captured engine, raw dependency engine and
root engine match exactly; directions, choices, bindings, model/capability
dependencies and raw/final audio remain captured unchanged. Before republishing
a compacted scene under another catalogue or engine, or persisting its boundary
derivative, the original catalogue is restored only from its matching original
root. Different or ambiguous scope retains scene metadata without inheriting a
new engine's catalogue. These changes and synthetic 395-scene/6,661-word scale,
offline reopen, cold-save and cross-engine republish checks are tracked in
[#152](https://github.com/kellyjanderson/readaloud/issues/152#issuecomment-6968002561).
Source checks do not establish native full-book Save Audio Book or listening
acceptance.

The existing exporter additionally accepts an awaited per-scene publication
callback, cancellation/current predicate and source-word offset. Ordinary Save
Audio connects that callback to the same durable scene repository as playback,
so immediately saving an audio book includes finalized export scenes and their
raw audio, dependencies, bindings and captured intent. The controller captures
the complete export document and zero source-word offset before planning;
displaying a later prepared fragment cannot shift canonical directions again.
Before dispatch, engine/document identity, voice assignment, rate and captured
resource-binding intent fence preparation. Once dispatched, the WAV keeps its
accepted voice/resource snapshot while playback choices may change; document or
engine replacement, export lifetime and actual engine cancellation still own
its completion. Scene publication and reader-status updates retain the stricter
captured-intent predicate. A scene whose intent retires is skipped without
failing the captured WAV, and the repository's final commit checks that same
strict predicate. The engine's existing export cancellation
future owns in-flight repository cancellation; committed scenes survive a later
cancelled or obsolete attempt. Failures from a superseded export cannot replace
the current owner's status. This source repair is tracked in
[#152](https://github.com/kellyjanderson/readaloud/issues/152#issuecomment-6966658951);
fresh controller export-to-book, complete-range direction coordinates, copied
WAV/metadata reuse and stale callback tests establish the wiring. Current-candidate
native export-to-book and human listening remain separate acceptance gates.

One export-owned **Save audio** reading stage reports the number of successfully
persisted finalized scenes. Its total stays unknown while rendering and assembly
run, including after the last scene callback; only the exporter's return after
WAV/JSON publication completes the operation. Current failures retain the count
and expose failure; actual cancellation settles the old ticket as cancelled.
Playback edits alone preserve a dispatched WAV operation. Counts advance only
after confirmed repository commits, including when a callback safely skips
old-intent registration. Document and stage-generation admission suppress late reports, and a
retired export's cancellation signal cannot settle a successor attempt. Held
final-publication tests establish these boundaries in source; the native
count-advancement gate remains in the
[#152 clarification](https://github.com/kellyjanderson/readaloud/issues/152#issuecomment-6966891216).

Playback's scene-ready tail and export's publication tail are independent of
native inference admission. Their callbacks share one controller publication
owner over `RenderedSceneRepository`: one active callback and at most one other
producer waiting, because each existing producer awaits its callback before
admitting the next. The existing pinned `synchronized` 3.4.0 package owns active
publication. Its built-in wait queue has no cancellation removal, so waiting
stays outside that queue and races the active owner's normalized drain against
the scene cancellation signal. Waiting cancellation detaches promptly; current
document/engine/scene ownership is checked again before synchronous lock
acquisition. A failed publisher releases the lock without failing another
producer's drain future. Shutdown invalidates old callbacks, cancels repository
work and joins the active publication owner. No new scheduler or inference queue
is introduced. Held playback/export tests cover serialization, failure isolation,
cancelled-waiter rejection and shutdown join; the
[bounded repair work order](https://github.com/kellyjanderson/readaloud/issues/152#issuecomment-6966983684)
records the original overlap finding and native acceptance limit.

Selective book regeneration sends one bounded plan with no continuation to this exporter. Its
existing runtime, tokenizer, resource admission and assembly lifecycle retain
ownership; export cancellation does not tear down concurrently playing saved
audio. Saved-audio generations do not compete for inference, so their bounded
scene exports can run below the playback low-water mark; waiting for that lead
would deadlock a missing-scene refill. Ordinary synthesized playback retains its
existing priority rule. Dedicated source tests exercise callback provenance, pins and drain. Real
save-panel access, copied offline replay, launch timing and emitted continuity
remain separately qualified in [#137](https://github.com/kellyjanderson/readaloud/issues/137).

## Standalone FLAC

The macOS File menu offers a separate **Save Audio as FLAC…** action on arm64.
The selected format travels through the controller into ordinary synthesis
export or the model-free saved-book path. Both use the same one-request
assembly worker. The worker first writes the finalized placements to a private
canonical WAV, then calls the C03 encoder and exact PCM verifier off the UI
isolate. It refuses input PCM outside 24 kHz mono PCM16, output shorter than
192 frames, and noncanonical WAV chunks whose container metadata cannot be
represented in the sidecar. The existing sidecar schema carries the same
frame positions, scene metadata and provenance as the corresponding WAV export.

Encoding and verification report completed frames for each stage. The
worker retains its staged/current-owner barrier and cooperative cancellation
checkpoints up to publication admission. macOS derives the sidecar from the
authorized save URL and uses its declared related-item scope on the existing
coordination queue. The WAV sidecar is `<name>.json` and the FLAC sidecar is
`<name>.flac-json`. One audio format's export cannot replace the other's
sidecar. No standalone WAV intermediate is published for FLAC. The existing
stage rollback and cleanup rules apply to both formats.
