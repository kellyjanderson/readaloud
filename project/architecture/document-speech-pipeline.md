# Document and Speech Pipeline

Reconciled: October 26, 2026; RC2 #90 R5 source changes, with native acceptance separate
Status: Incremental preparation and checkpoint replay implemented; native/release/audio acceptance pending

## Implemented structure and limitations

`DocumentImportService` retains parsing and semantic rules for text/Markdown, HTML, EPUB, PDF, DOCX and RTF. Interactive intake calls `DocumentPreparationSupervisor`: the main-isolate controller owns intake/revision state; pure Dart workers perform decode/decompression, parsing, normalization, mapping, annotations, heuristic attribution, cast construction, pronunciation artifacts, display HTML and word spans. Interactive range intake publishes immutable, contiguous prepared fragments as they become ready; it does not wait for every later range before exposing the first range. The controller keeps a bounded reading-ahead window (up to eight unconsumed ranges) and exposes per-stage preparation progress. A full window pauses acquisition, parsing and persistence with an explicit waiting state; a confirmed final publication bypasses credit waiting so EOF can complete even at exact capacity. Text/container intake keeps one bounded successor to prove EOF independently of dialogue attribution lookahead. Native PDF pages retain demand extraction, so absence of a successor halo does not claim EOF. Cancellation marks outstanding stages cancelled; publication callbacks recheck revision ownership after notifying listeners before installing a credit wait. Waiting stages do not animate progress bars, and completed source stages disappear after successful EOF. Each callback carries operation/document/watch identity and publication sequence; stale outcomes are discarded. This permits early display and downstream planning while later preparation continues, but does not itself prove first-audio timing, uninterrupted playback, or that expensive source adapters are universally incremental.

The supervisor admits one active operation and one latest pending descriptor. File byte acquisition occurs only after admission; access recovery remains a small platform bridge. Replacement cancels pending requests and suppresses old outcomes immediately. A native PDF extraction runs through pdfrx's existing native worker and owns document disposal in `finally`; only raw text/character rectangles cross into the pure worker, where a data-only page adapter runs pdfrx's existing reading-order formatter; the Dart supervisor waits for that adapter to drain before admitting the replacement. Pure Dart workers are killed on cancellation/timeout and their exit is awaited. A two-minute default deadline emits a terminal timeout; non-cancellable file/native bridges may keep the active slot until they drain. Shutdown stops intake, cancels pending work and awaits that drain. `ReaderController.shutdownPreparation()` exposes awaitable preparation cleanup; synchronous Flutter `dispose()` invalidates identities immediately and starts cleanup, without claiming that native teardown has already finished.

Requests carry owner, revision, operation kind and optional watch session. Success, failure and cleanup are accepted only for the current identity, including after engine-stop, bookmark and access awaits. File watchers have separate session ownership. The controller preserves the previously displayed document while preparing its replacement; `isDisplayReady`, `isDocumentPrepared` and transport-derived `isAudioReady` are distinct. `startPlayback` refuses entry during preparation. Display and preparation become ready together for a new document in this slice. The published `preparedDocumentRevision` and `preparationOwnerId` identify the accepted graph for subsequent resource ownership. Cast voice IDs remain available through the existing assignment resolver; resident-resource readiness belongs to P2, not these preparation flags.

`ReaderDocument.preparedSnapshot` retains computed HTML/text/word spans and freezes nested collections on the worker. The typed graph transfers directly on worker exit; UI-side JSON decode and repeated analysis are avoided. Normal Open Document picker intake accepts `.radoc` v1, v2 and v3 through the serialization service, bypassing ordinary source-import analysis; malformed or unsupported files are refused with compatible-version re-export guidance. V3 additionally carries the shared Character state, selected voice and Reset tombstone; v2 optionally carries validated explicit cast voice choices; a fresh preference store restores them, while existing local choices take precedence over an older exported snapshot. Validation precedes document/preference mutation. Native handles/resources are not restored. The instrumented `.radoc-v2` codec remains a separate immutable inspection API. It is distinct from the normal application's `.radoc` restore path. See [RC2 design #83](https://github.com/kellyjanderson/readaloud/issues/83), [persistence #90](https://github.com/kellyjanderson/readaloud/issues/90), and [picker intake #101](https://github.com/kellyjanderson/readaloud/issues/101).

Automatic `ReaderDocumentRepository` checkpoints are separate from user-exported `.radoc` files. Each prepared range is serialized to an immutable, size-bounded file and committed before the producer receives credit for another range. A checksummed manifest records source revision, dependency/schema versions, generation and contiguous source/word/segment coverage; only successful producer EOF marks it complete. A bounded manifest lookup admits complete-checkpoint replay without source acquisition or repeated worker analysis. Directly captured text/bytes retain content revisions and full-input hashing before lookup; callback-acquired inputs conservatively miss because they lack a stable pre-admission revision.

For local macOS regular files, the source owner records canonical symlink target plus device/inode/inode generation, size, nanosecond mtime/ctime and mode. Dart's millisecond `FileStat` cannot distinguish every ordinary rewrite; a fixed-size `/usr/bin/stat` probe supplies the higher-resolution receipt without reading book bytes. Controller identity probes share one serialized lane with captured-input hashing; the supervisor's one active operation owns subsequent validation. A probe has a one-second deadline and kills/drains its subprocess on timeout. Missing or unsupported metadata misses conservatively. File restore bookmarks are prepared before capturing this revision, because bookmark creation can change ctime without changing content. This preserves strict source-change detection during acquisition. The supervisor revalidates before acquisition, every cached range publication and successful EOF; a changed source fails with retry guidance and cannot complete a checkpoint. This is trusted local filesystem generation evidence, not cryptographic source identity or proof against a filesystem/provider that lies about change metadata. Symlink retargeting changes the revision. Random-access ZIP/PDF adapters can complete a checkpoint using stable path-generation evidence without claiming full raw-byte hash coverage. Only an actual acquired-byte receipt authorizes content-identity migration.

Missing/incompatible manifests miss safely. Corrupt ranges invalidate only their immutable generation during ordinary reading. Ordinary Open rebuilds an interrupted checkpoint from the source. Explicit offline conversion can resume the contiguous verified prefix of a local macOS file checkpoint. It checks range hashes, source and dependency revisions and source/word/segment joins. It stages the prefix into a fresh generation before publishing the new manifest. A failed range or manifest write leaves the earlier manifest intact and the cursor available for retry. Cancellation revokes the writer before it can authorize a new manifest rename and joins any bounded write in flight. A successful rename is the commit point. The resumed source adapter traverses the prefix to restore stream state and validate EOF; it skips prepared-fragment normalization, mapping and analysis for the ranges already verified. Missing or damaged members end reuse at the preceding verified range.

Partial checkpoints remain ineligible for complete export. Explicit repository/controller export reads every committed range in order, checks contiguous source/word/segment coverage and manifest totals, then merges derived graphs on a pure worker. Segment/cast IDs and annotation/evidence content are retained. Producer-local annotation/pronunciation counters receive range-qualified IDs, and export adjusts global ordinals and voice word offsets. This produces an ordinary v4 `.radoc` or complete audio-planning graph using the existing derived data. Whole-graph metadata grows with the document during explicit export. One controller export is admitted at a time. Replacement cancels publication between reads and after finite worker work. Staged files are renamed only while current, temporary files are removed on failure/cancel, and shutdown awaits document-export drain. The graph export covers prepared data. Portable rendered assets use the separate audio-book format. Normal-app restore and emitted-audio qualification remain with #83/#90.

Preparation exposes controller APIs for cancellation and retry (`cancelDocumentPreparation`, `retryDocumentPreparation`), stage progress, and bounded range consumption. Cancellation suppresses stale publication and releases a paused consumer credit; retries start a new operation revision. The normal picker path also refuses malformed `.radoc` input while preserving the active document. These APIs and tests establish software behavior only; they do not establish native app acceptance, release readiness or audible output quality.

`SpeechAnnotation` also represents optional span-level delivery intent (`whispered`, `shouted`, `spoken`, `sung`) and inflection intent (`rising`, `falling`, `level`). Each intent carries explicit-source/user provenance and confidence; unknown remains absent. The inference service accepts caller-supplied explicit intents with validated speech-word ranges; it does not infer performance or emotion from prose, punctuation or dialogue tags. Importers and UI do not yet supply these intents automatically. V2 preserves these canonical values and rejects invalid vocabulary, provenance, confidence or spans during decode; V1 omits the new kinds to preserve its existing output. Voice-session realization retains each intent and records `unsupported` with `engine_default` fallback in session/segment diagnostics for current engine adapters; this does not claim or alter acoustic delivery. See [R3 slice #79](https://github.com/kellyjanderson/readaloud/issues/79).

The controller constructs the small fixed bundled sample synchronously at startup. Later sample requests use the worker. `loadDocument` accepts an already constructed complete graph. Standalone WAV export and probe runners still call the importer directly. Explicit audio-book conversion uses the interactive file intake and grants range credit until EOF. An injected importer is a controllable test/legacy adapter on the caller isolate. Runtime realization and cast-aware chunk planning run in the resident planning worker with separate playback/export owners and bounded returned windows. Framework HTML layout remains on Flutter. Current native launch, emitted continuity and human listening remain separate acceptance under #83 and #90.

## Shared document encoding (S9 C05)

`ReaderDocumentSerializationService.encodeEnvelope` creates a fresh data-only
current-schema envelope. Normal `.radoc` encoding, explicit range assembly and
inspection encoding use this mapping. Inspection passes `includePdfData: false`
so no PDF base64 bytes are allocated and no JSON encode/decode round trip is
needed. Canonical directions, analysis records and character identity remain in
the mapping. The normal format/version and separate `.radoc-v2` inspection
format do not change; decoder validation, worker snapshots, repository generations
and stale-write/atomic-publication ownership remain distinct. Large encodes stay
on their existing admitted workers. This is encoding/parity evidence, not native
reopen or listening acceptance. Source and tests: `reader_document_serialization_service.dart`,
`instrumented_document_artifact_codec.dart` and their tests; #151 / #114 ACD-D1 R1.

## Incremental whole-document display

The transport's `ReaderController.document` remains the active audio fragment;
it is not the whole displayed book. `RangeDocumentSurface` presents all published
ranges through a lazy variable-height `SuperListView`, preserving document styles
with inline `DocumentSurface` cells. The maintained list supplies native scrollbar
and index-based follow/recenter behavior; an ordinary ListView cannot reliably
recenter an unmounted variable-height range. A trailing viewport cell requests the
next range as the user scrolls, so display demand can advance preparation without
Play. EOF has an explicit end-of-document marker and cumulative word count.
The HTML reader uses one selection area across mounted prepared ranges, so
the normal copy action can copy a selected passage across cell boundaries.
Selecting text suspends automatic follow so playback cannot scroll the
reader away from the selection.

`readPreparedRange` coalesces identical requests and admits at most eight reads.
It reuses resident publications or reads a committed immutable checkpoint on a
repository worker. Only an active request revision can return data. Viewport
cells cancel their waits on disposal; already admitted immutable IO may finish,
while replacement/shutdown invalidates the result and wakes waiters. The eight
resident preparation fragments remain bounded: viewport demand releases producer
credit, and playback can retrieve evicted ranges from the same checkpoint. The
publication owner signals when credit becomes available as well as when a range
arrives, avoiding a demand-before-credit lost wakeup. Lightweight list/key/index
metadata may grow with published range count; whole semantic graphs/HTML widgets
are not retained for every page. Single-snapshot/legacy imports retain their
existing surface and are not novel-scale virtualization evidence.

The R6 signed native text probe checks rendered tail text plus a visible EOF
marker, rather than treating prepared-range counts as display proof. Viscera's
six ranges/3,456 words and a 139-range/90,005-word synthetic novel reached their
actual displayed ending with no speech request. This does not qualify every
format, full-novel acoustic continuity or universal launch-to-speech timing.

## Source and tests

- [document_preparation_supervisor.dart](../../lib/src/services/document_preparation_supervisor.dart)
- [document_preparation_supervisor_test.dart](../../test/document_preparation_supervisor_test.dart)
- [document_import_service.dart](../../lib/src/services/document_import_service.dart)
- [reader_controller.dart](../../lib/src/controllers/reader_controller.dart)
- [chunk_planner_service.dart](../../lib/src/services/chunk_planner_service.dart)
- [reader_document_serialization_service.dart](../../lib/src/services/reader_document_serialization_service.dart)
- [reader_document_repository.dart](../../lib/src/services/reader_document_repository.dart)
- [file_source_revision.dart](../../lib/src/services/file_source_revision.dart)
- [reader_document_repository_test.dart](../../test/reader_document_repository_test.dart)
- [file_source_revision_test.dart](../../test/file_source_revision_test.dart)
- [instrumented_document_artifact_codec.dart](../../lib/src/services/instrumented_document_artifact_codec.dart)
- [document_import_service_test.dart](../../test/document_import_service_test.dart)
- [chunk_planner_service_test.dart](../../test/chunk_planner_service_test.dart)
- [reader_document_serialization_service_test.dart](../../test/reader_document_serialization_service_test.dart)
- [instrumented_document_artifact_codec_test.dart](../../test/instrumented_document_artifact_codec_test.dart)
- [performance_intent_test.dart](../../test/performance_intent_test.dart)

The focused preparation tests cover worker artifact equality, nested immutability, PDF handoff, queue bounds, timeout, exit, native drain and caller event-loop progress. Controller tests cover overlapping success/failure, readiness, stale publication after engine stop and cancelled watcher installation. Exact run/native evidence is recorded in [P1](https://github.com/kellyjanderson/readaloud/issues/50); use the pinned native arm64 SDK documented in development guidance.

## Design and remaining acceptance

See [prepared document runtime ACD](https://github.com/kellyjanderson/readaloud/issues/48) and its [implementation plan](https://github.com/kellyjanderson/readaloud/issues/48). Historical design prose is preserved in the [architecture snapshot](../archive/architecture/2026-10-24/document-speech-pipeline.md).

## Retained child contracts

These legacy contracts describe intended behavior and acceptance; `final` denotes refinement, not verified implementation. New changes use GitHub design and slice issues; final architecture stays in this repository.

- [audio export assembly](../specifications/audio-export-assembly.md)
- [boundary candidate metadata contract](../specifications/boundary-candidate-metadata-contract.md)
- [boundary corrected chunk output and reuse](../specifications/boundary-corrected-chunk-output-and-reuse.md)
- [boundary intent realization](../specifications/boundary-intent-realization.md)
- [boundary silence thresholds](../specifications/boundary-silence-thresholds.md)
- [chunk planning](../specifications/chunk-planning.md)
- [command line mode selection](../specifications/command-line-mode-selection.md)
- [discourse role annotation model](../specifications/discourse-role-annotation-model.md)
- [display document](../specifications/display-document.md)
- [document time pronunciation planner](../specifications/document-time-pronunciation-planner.md)
- [docx document normalization](../specifications/docx-document-normalization.md)
- [emphasis candidate model](../specifications/emphasis-candidate-model.md)
- [emphasis intent realization](../specifications/emphasis-intent-realization.md)
- [engine intent translation policy](../specifications/engine-intent-translation-policy.md)
- [engine pronunciation translation policy](../specifications/engine-pronunciation-translation-policy.md)
- [epub document normalization](../specifications/epub-document-normalization.md)
- [generated audio cache](../specifications/generated-audio-cache.md)
- [headless synthesis session](../specifications/headless-synthesis-session.md)
- [html document normalization](../specifications/html-document-normalization.md)
- [import diagnostics taxonomy](../specifications/import-diagnostics-taxonomy.md)
- [import failure and partial success semantics](../specifications/import-failure-and-partial-success-semantics.md)
- [import source acquisition and fingerprinting](../specifications/import-source-acquisition-and-fingerprinting.md)
- [import structural cleanup and visible content preservation](../specifications/import-structural-cleanup-and-visible-content-preservation.md)
- [in app audio export workflow](../specifications/in-app-audio-export-workflow.md)
- [initial and resumed boundary handling](../specifications/initial-and-resumed-boundary-handling.md)
- [line wrap and paragraph recovery](../specifications/line-wrap-and-paragraph-recovery.md)
- [lossy text common heuristic grouping](../specifications/lossy-text-common-heuristic-grouping.md)
- [markup and archive common structural normalization](../specifications/markup-and-archive-common-structural-normalization.md)
- [narration state](../specifications/narration-state.md)
- [normalized import result envelope](../specifications/normalized-import-result-envelope.md)
- [normalized layer compatibility and migration](../specifications/normalized-layer-compatibility-and-migration.md)
- [normalized layer shared identity and metadata](../specifications/normalized-layer-shared-identity-and-metadata.md)
- [pause and break taxonomy](../specifications/pause-and-break-taxonomy.md)
- [pdf extracted text normalization](../specifications/pdf-extracted-text-normalization.md)
- [plain and shared text normalization](../specifications/plain-and-shared-text-normalization.md)
- [playback coordination](../specifications/playback-coordination.md)
- [playback progress and jump mapping](../specifications/playback-progress-and-jump-mapping.md)
- [playback quality instrumentation](../specifications/playback-quality-instrumentation.md)
- [position map](../specifications/position-map.md)
- [pronunciation artifact model](../specifications/pronunciation-artifact-model.md)
- [pronunciation candidate model](../specifications/pronunciation-candidate-model.md)
- [pronunciation fallback and traceability](../specifications/pronunciation-fallback-and-traceability.md)
- [pronunciation realization precedence](../specifications/pronunciation-realization-precedence.md)
- [realization window policy](../specifications/realization-window-policy.md)
- [rtf flattened text normalization](../specifications/rtf-flattened-text-normalization.md)
- [say as candidate model](../specifications/say-as-candidate-model.md)
- [speech annotation envelope model](../specifications/speech-annotation-envelope-model.md)
- [speech document](../specifications/speech-document.md)
- [speech qa debug tooling](../specifications/speech-qa-debug-tooling.md)
- [speech worker pipeline](../specifications/speech-worker-pipeline.md)
- [trim and cap join correction](../specifications/trim-and-cap-join-correction.md)
- [tts runtime chunk request derivation](../specifications/tts-runtime-chunk-request-derivation.md)
- [voice session pronunciation realization](../specifications/voice-session-pronunciation-realization.md)
- [voice session realization envelope](../specifications/voice-session-realization-envelope.md)

## Durable linguistic evidence

`ReaderDocumentRepository.analysis` owns the incremental book's immutable analysis
records in Application Support, under `prepared-documents/analysis`. Record keys
include source revision, exact bounded normalized text, upstream/model/adapter
identity and window policy; per-session request IDs are rebound on restore and
are never persisted as reusable identity. Each record has a checksum and bounded
schema validation. `ModernBookNlpAnalysis` checks embedded/imported records and then
the working store before creating or loading a provider. A corrupt record is a miss
and is replaced only after a new valid result succeeds; file-system failures remain
actionable. Older dependency records remain exportable evidence but are not reused.

The supervisor owns one current exchange and latest pending demand, including
persistence, so there is no additional writer queue. Encoding, checksums, validation,
file I/O and restored-result decoding run in isolates. The UI owner admits an atomic
rename only while the source/session is current and checks again before publishing
completion. A replacement during the admitted rename can leave an immutable record
for the old book, never publish its result into the new book. Stop/shutdown drain the
finite save operation; they do not kill a filesystem worker mid-write. A failed or
cancelled stage is removed. Multi-process writers to the same book are not qualified.

`.radoc-v4` serializes the same evidence alongside Character selections and prepared
input; v1–v3 readers remain supported. Explicit export collects committed records for
the current source and merges embedded records, and rejects duplicate or nonmatching
window text on import. A copied artifact can restore a saved window without model
assets or a provider runtime. Whole portable decoding/export still materializes the
book graph on a worker; it is not a paged container or portable rendered audio.
With Chapter Analysis enabled, the reader starts an ordered chapter pass on source
open. The cursor pulls committed text ranges through the same bounded demand
interface as playback and the viewport. It joins source-normalized segments at
their mapped paragraph breaks, recognizes chapter labels and EPUB spine changes,
and carries quotation state over fragments. A chapter input that fits the
provider limit stays intact. Larger chapters use complete sentence or paragraph
partitions with bounded neighboring context when it fits. An indivisible source
unit that exceeds admission reports an analysis failure. The reader publishes
chapter coverage after the final partition is saved and projected.

The `chapter-context-v1` policy keeps older window evidence distinct. A valid
source record restores before provider creation. After an edit, the repository
can attach an unchanged exact input and its pinned model evidence to the new
revision, then project the result through the new source anchors. Changed
context requires fresh inference. Portable audio book ranges retain their
source locator and fragment join metadata. Legacy flat snapshots keep
their compatible positional records for the legacy analysis path.

With chapter analysis enabled, Fish source playback waits for committed analysis
before speaking the requested chapter. This also applies to seek and to later
prepared ranges. The transport exposes Cancel as soon as it waits. Cancelling
playback invalidates that intent immediately while chapter analysis can finish
for the current source. Verified saved audio retains its existing replay path.
The 2 s launch requirement and post-startup load limits remain open on the
measured source cases. [R1 #158](https://github.com/kellyjanderson/readaloud/issues/158)
· [Opening policy decision](https://github.com/kellyjanderson/readaloud/issues/158#issuecomment-7057328816)

The book owns semantic content anchors independently of a voice rendition. Shared
continuous-period integration, explicit temporal referents, rendition alignment and
portable media/audio manifests remain proposed in [R19](https://github.com/kellyjanderson/readaloud/issues/110#issuecomment-6670899379)
and [R20](https://github.com/kellyjanderson/readaloud/issues/110#issuecomment-6671095679).
The separate C++17/C ABI interval stub has Python/Dart bindings; Read Aloud does not
yet link it. NLP offsets must never be treated as emitted-audio timestamps.

## S6 portable audio books

The normal intake route recognizes the `read-aloud-audio-book` ZIP envelope
(`radoc-v5`) before reading legacy JSON. `RadocAudioPackage` validates a bounded
manifest and archive directory on its worker. Opening a book verifies and
materializes its first prepared range using that same index, before the
controller installs the session. It then materializes later prepared ranges,
analysis records and WAV members on demand. The opening request uses the
package's existing single-operation lane, deadline and revision checks. The
controller holds the private file through worker decoding and rejects obsolete
results before publishing a range. Member hashes, sizes, names,
coverage and PCM formats are checked; unknown versions and corrupt demanded
members fail visibly. Legacy v1–v4 JSON remains readable.

The saved-range adapters for [D03](https://github.com/kellyjanderson/readaloud/issues/173)
expose this content as `CanonicalPreparedRange`. An indexed reader borrows one
opened package, admits one read at a time with no queue, and materializes only
the requested prepared member. The package owns archive verification, deadline,
and private files. The caller keeps the package open until the read drains.
Decode and range construction run on a short-lived isolate. Obsolete requests
discard both success and failure at the handoff. A member failure leaves other
members available. The v5 index supplies global word bounds and the original
locator when present. Its source and segment coordinates stay within the named
member. Cast IDs, voice choices, display mappings, and authored directions
come from the existing snapshot codec. An audio reference in the index leaves
audio coverage unknown until a consumer verifies that audio separately.

The legacy adapter decodes one monolithic v1–v4 JSON snapshot on a worker. Its
anchor is derived from the JSON bytes, so renaming the saved file preserves the
anchor. The checkpoint adapter reads one verified committed range, rechecks
file-generation receipts before and after demand, and uses the same opaque
canonical anchor revision as a v5 book carrying that receipt. Corruption
revokes only the affected checkpoint generation. Partial checkpoint coverage
still represents only the requested window.

[D04](https://github.com/kellyjanderson/readaloud/issues/174) hands the canonical
opening publication directly to the reader session. Viewport demand, seek and
speech continuation consume the same typed publication for source fragments,
verified checkpoints, indexed members and the single legacy JSON snapshot.
The controller owns the bounded demand window on Flutter's main isolate and
checks the document epoch, source revision and requested sequence before
delivering a range. Replacement revokes that epoch and wakes pending demand.
A seek also revokes playback intent, so a previously planned activation cannot
move the selection or start speech. An obsolete read may drain its worker but
its result and error cannot enter the replacement session.

Explicit WAV export assembles its text input from verified canonical ranges on
the existing sequential export lane. Checkpoints retain their global source
and segment coordinates. Indexed books validate their global word coverage and
use member-local source and segment coordinates during assembly. The reader
uses the package's verified opening member and materializes later members on
demand. Its software checks cover normal Open, saved reopen, seek and stale
range delivery independently of native playback and human listening.

A book session retains its security-scoped input lease and private materialized
files until player stop and package/boundary worker drain. The controller keeps
at most eight prepared ranges. Later ranges merge their Character evidence into
the existing WorkCharacterStore without replacing newer local selections; an
explicit republish also merges unread ranges before serializing their registry.
Analysis records remain separately loadable through the existing analysis owner.

Normal app startup keeps synthesis deferred while intake is unresolved, while
the idle sample is visible and after passive restore of the remembered document.
A Play request during import stays pending until
the current document is prepared. Complete rendered books enter the existing
player's rendered-audio capability without model initialization, voice loading,
binding preparation or inference. The book also defers optional chapter analysis
until an explicit synthesis path needs chapter evidence. A source supplied as
explicit launch input can warm the engine after intake. If a rendered book
replaces that source, the single engine startup attempt may drain, with its
model activity retained as nonblocking history. Its late result cannot change
the book's voice selection or publish a reader startup failure. Model demand
from the book waits for the old attempt to settle and captures its own voice
intent if the document and Play request are still current. A missing or invalid
scene demands the
existing bounded export/synthesis path. [R04 evidence](https://github.com/kellyjanderson/readaloud/issues/158)
Validated incremental audio packets can enter playback before that scene's final
publication; the controller awaits completion before returning to saved-scene
resolution. When the opening passage needs synthesis, the same serial continuation
collects contiguous, onset-corrected playable audio before native playback. It
admits when four seconds of playable lead are available, the 64-source opening
playlist is full, or verified end-of-book leaves a shorter prefix. A demanded
engine handoff may admit earlier so the player can prove native consumption before
the handoff. A long streaming scene can reach the lead target before publication.
Ordinary published openings retain their existing admission and missing-scene
lookahead behavior. Valid following scenes are reused.

The rendered playback generation owns this prefix and uses the existing per-scene
pull, format and source-span checks, render lane and cancellation signal. Pending
playback reports the measured playable duration while the total source count is
unknown, and neither activates a range nor acknowledges readiness until native
installation. Cancellation before installation releases tentative playback pins.
Failure surfaces through the existing playback error path and preserves the
opening anchor for retry and any completed scene publications for reuse. Opening
admission bounds work ahead of playback. Emitted-audio evidence is still required
for scene joins and slow synthesis can still drain a playing queue. [R08](https://github.com/kellyjanderson/readaloud/issues/152)

A saved scene can cover adjoining prepared members. Playback checks only the
members intersecting its global word span, within the eight-range preparation
capacity. It checks the joined source projection, canonical directions and
applicable voice ownership before admission. A missing interval or a split word
at a member join prevents reuse. The player keeps one audio request per saved
scene. Global word progress switches the active member at its first spoken word
and resolves display positions in that member. The scene and member activation
remain fenced by the original playback intent. Highlighting follows estimated
source-word progress. [R09 #224](https://github.com/kellyjanderson/readaloud/issues/224)

Scoped regeneration composes those same prepared members on a worker and
plans with member-local graph data rebased to the scene's planning span. The
controller preserves the global audio span and requires a whole-segment plan
that covers the original crossing. It uses the same worker composition when
updated predecessor audio requires republishing a crossing successor's
boundary derivative from its retained raw PCM. The S6 acceptance authority is
[#137](https://github.com/kellyjanderson/readaloud/issues/137).

Finalized Fish separate-turn publications retain a canonical single-turn envelope
with the actual cast, voice and prepared binding, independently of the native
worker's scene envelope. This does not enable multi-speaker inference on a
checkpoint or alter synthesis requests. Character edits compare only owners used
by each saved scene. Historical Fish books with empty turn metadata recover
ownership from complete saved prepared attribution plus the one captured
provenance binding, retaining its model/resource digests and requiring matching
document, engine, engine version and capability scope. They do not borrow another
precision's resolutions or infer speakers from text. Missing or ambiguous evidence
fails visibly and asks for renewed preparation from the original document;
unrelated scenes are not broadly rerendered. Dependency digest, source text and
canonical-direction validation still apply. This recovery uses the existing
bounded prepared-range reader and playback revision checks; it adds no producer
or queue. Source regression covers the historical seven-scene synthetic book,
selective Mara edits and save/reopen; native emitted-audio and listening evidence
remain separate acceptance gates owned by [S11 #152](https://github.com/kellyjanderson/readaloud/issues/152).

A later missing scene uses the opening-gap policy for the published engine when
the app's selection has not changed since opening the book. The continuation
retires its playback intent and queues the existing Play driver at that exact
gap; it does not await engine shutdown from inside the old engine's consumer.
The player invokes `TtsRenderedAudioContinuation.demandNext` with a consumption
barrier owned by that exact preceding request and playback generation. Both
production rendered-demand sites use this route. Ordinary prefetch does not
wait. Before retiring an engine, the controller awaits actual native completed
state at the final queued chunk with the same scene identity, then rechecks
cancellation and playback/document identity. Final synthesis publication,
readiness, estimated word position and duration are not consumption evidence.
Existing player events and buffer signals own the wait, bounded by queued audio
duration at player speed plus thirty seconds; Pause/shutdown invalidate it.
The legacy two-argument `next` remains usable for ordinary demand, but a
controller handoff through it fails explicitly without consumption evidence.
One session-owned predecessor descriptor retains boundary context through this
handoff. Pause, document replacement and newer selections fence its replacement
and resume. An explicit engine change after opening keeps precedence.
Changed predecessors may republish the immediate following scene's finalized
boundary derivative from retained raw PCM, without another inference. This
publication preserves the source scene's captured intent, engine and resource
identity, rather than labeling old raw audio with current synthesis choices.

Republishing an imported v5 book keeps its published engine when the reader's
engine preference has not been deliberately changed during that book session.
Offline Open and Save can therefore share the original engine's catalogue across
its compacted scenes without preparing a model. Narrator, Character, multi-voice
and rate edits update root intent independently. A deliberate engine change
sets the publication root even when returning to the preference active at Open.
The original shared voice descriptions remain available to retained scenes
when a same-engine model load refreshes profile metadata. Newly rendered scenes
retain their own descriptions when they differ. A selected voice absent from
the original catalogue adds its description to the root when available from the
same engine. Retained scenes preserve their captured intent and dependency digests.
[Offline republication evidence](https://github.com/kellyjanderson/readaloud/issues/222)

The macOS Save Audio Book path obtains only the chosen destination through the
native Save panel. A utility-queue Foundation `itemReplacementDirectory` request
allocates private staging on the destination volume; it does not require access
to arbitrary siblings. Package cancellation/deadline ownership begins before that
request, and stale returned directories are cleaned. The existing archive worker
flushes output, obtains current-owner commit admission and renames atomically;
it never falls back to cross-device copying. Native allocation and publication
errors propagate to the controller's diagnostics and visible failure state.

When saved audio is playing, a missing scene may prepare its model bindings and
enter the existing native export owner. Rendered playback does not occupy the
synthesis lane; treating it as ordinary synthesis previously prevented this work
from starting. Ordinary synthesized playback still retains its existing resource
and low-water admission policy. The export completion metric records the actual
source span, cache-hit result and raw artifact identity for native qualification.

Scene source validation uses the planner's whitespace-joined textual projection:
prepared paragraph breaks and native segment-joining spaces are equivalent.
Words, punctuation, span coverage and canonical speech directions are still
checked independently. This prevents a successfully regenerated paragraph-spanning
scene from being rejected when it returns to saved-scene resolution.

If a saved scene descriptor is absent, regeneration ends at the next saved
scene's start within that prepared range. It does not extend to the whole range
and overlap valid following audio. An existing invalid scene retains its own
source bounds. This preserves the next scene for ordinary saved-scene resolution.

The controller owns one render stream per demanded scene, using Dart's existing
stream/iterator primitives rather than another scheduler. Packet callbacks await
consumer admission; document/session replacement cancels and drains the render
owner before releasing its files. Every packet retains its complete parent scene
source span. Unknown duration reports the scene anchor; it does not invent word
timestamps. Final duration and completion permit the source ending to advance.
Only a finalized scene enters the reusable scene repository or portable package.
Late success/failure from a retired session cannot start speech or complete a new
session. The original Play timestamp survives resource preparation, so readiness
does not restart startup accounting.
