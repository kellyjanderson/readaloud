# Audio artifact identity and lifetime

The resident synthesis worker owns raw inference publication. Each request captures its expected prepared binding fingerprint and binding revision; both must match the resident document/voice context before lookup or inference. Assignment revision and document revision are distinct. The reusable fingerprint describes content, while request/session/generation guards describe ownership. Pending assignment behavior and native acceptance belong to [P4](https://github.com/kellyjanderson/readaloud/issues/53).

Raw identity canonically hashes model/voice content binding, engine version, exact effective double rate, normalization, capability and language, supplied tokenizer/profile synthesis identity, text, tokens and pronunciation realization. It does not trust a caller's rounded cache key. The planner also keeps the exact rate. Unchanged content can reuse a validated artifact across invocation revisions; changed bytes, tokens, profile or rate cannot alias it. Existing legacy artifacts are retained but are not accepted as new complete publications.

The MLX adapter uses its own `mlx-python-raw-v2` identity in the existing artifact
store. It includes native model/reference identities, ordered scene references,
each ordered turn's voice/text/directions,
exact rate, language, normalization/capability context, realized speak text
(including supported delivery controls), pronunciation artifacts and synthesis
identity. It excludes the caller's planner key because that key also carries
initial/resumed/continued boundary policy. The old inclusion caused a seek to
regenerate unchanged stochastic speech. Native binding validation still precedes
lookup for every scene turn; boundary derivatives still include their separate join/predecessor
context. Previously rendered v1 artifacts remain on disk; no migration deletes
or relabels them. Cache reuse proves the same rendered voice survives a replay,
not that independently generated turns have perceptually identical voices.

MLX publication passes the immutable synthesis-attempt path and expected sample
rate to the publication isolate. That worker checks the complete WAV, compares
the finalized PCM with streamed packets when present and stages FLAC. A
request-local cancellation port cooperatively interrupts file and codec blocks.
The attempt owner waits for publication to drain and suppresses obsolete
completion. A generation committed before cancellation remains reusable by
matching content. Production attempts use the operating-system temporary
directory. An exact verified FLAC or owned uncached output permits the attempt
owner to remove the finalized WAV even while packet files are still retained.

`ModelContentSnapshot` copies the mutable source to a private staging directory, hashes that copy, then publishes its digest-addressed directory. Native initialization opens the snapshot path whose bytes were hashed. A replacement of the source path cannot silently pair the old digest with newly opened model bytes. Voice vectors continue to be parsed and digested from the same byte buffer; the existing NumPy shape/type/finite validation remains in place. Snapshots are retained, and no automatic eviction is implemented.

`GeneratedAudioCache` serves Kokoro raw, native/Python MLX raw and live boundary
derivatives. Each schema-2 generation contains `audio.flac`, `audio.json` and a
complete manifest. It retains native-rate canonical mono PCM16 and verifies the
encoded stream against the input samples and FLAC STREAMINFO checksum through
EOF before an atomic directory rename. Lookup checks the compressed digest,
metadata and format. WAV readers validate the exact reconstructed PCM and WAV
digests. Concurrent identical PCM converges on one generation. A different
stochastic render or a repair of a corrupt generation takes a separate path.
Owners remove their own interrupted stages. Atomic publication does not prove
survival after sudden power loss.

Schema-1 generated WAV entries miss and regenerate when requested. Old WAV
generations are left in place while older processes could hold their paths.
Model files, user exports and portable WAV book members use separate owners.
Current FLAC encoding requires macOS arm64 and at least 192 frames. A valid raw
or corrected render outside the available native profile stays playable through
a private temporary WAV and receives no durable cache entry. The stored book
encoder keeps its separate 24 kHz admission rules.

The [C03 consumer migration](https://github.com/kellyjanderson/readaloud/issues/148)
uses the existing shared `PcmFormat`, bounded RIFF scanner and header writer in
`pcm_wav.dart`/`pcm_wav_io.dart`. Artifact validation keeps its narrower policy:
nonempty mono PCM16, exactly a 16-byte fmt followed by data, no extra chunks.
The scanner validates signatures, RIFF/chunk lengths, odd padding, integer PCM,
byte rate and frame alignment; this policy then requires data at byte 44 and
ending at EOF. Native sample rates remain unchanged. Export's broader metadata
and format support is not narrowed by artifact policy. No dependency or new
asynchronous owner is introduced; the existing bounded module and package
evaluation are described in [audio export](audio-export-and-headless-execution.md).

Kokoro retains its provider-specific clipped/rounded float-to-mono-PCM16
quantization in `encodeKokoroWav`, writes samples explicitly little endian and
delegates RIFF headers to the shared writer. Boundary correction likewise
rebuilds the canonical header through that writer after trimming, preserving
the exact retained sample bytes and existing versioned onset policy.

Boundary correction runs in the runtime's ordered compute slot. Its derivative
identity includes raw content, the versioned silence policy, initial/resumed or
break context, predecessor artifact identity and predecessor trailing silence.
The worker corrects a private WAV copy and returns verified FLAC or an owned
uncached WAV. Different join contexts receive separate generations. A failed
or cancelled predecessor clears context. Cancellation suppresses late consumer
handoff after the compute task drains. Committed immutable artifacts can remain
reusable. Non-packet playback uses the existing local progressive source and
packet playback keeps its bounded WAV frames. Standalone WAV assembly projects
one generated FLAC at a time inside the export stage and reclaims it after its
input handle closes.

`AudioArtifactPins` provides an injectable main-isolate registry and idempotent
release handles. The pipeline retains an uncached raw WAV through correction
drain. The runtime adopts an uncached corrected WAV before checking the current
generation. Its synchronous handoff lets playback and export acquire pins
before the producer releases its hold. Rejected or stale work releases its own
temporary audio. Native playback holds generation/chunk pins through removal or
clear acknowledgment, scene publication holds pins through worker drain, and
export holds pins through assembly/runtime/planner drain. The final temporary
pin reclaims its unique operating-system temporary directory. Durable FLAC and
historical paths have no automated eviction. The [historical P4 supplement](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6396165816)
observed 118 ordinary export pins retained during an imposed assembler wait and
released before replacement playback. That run predates FLAC cache adoption.

Source validation uses private temporary bytes only. Focused tests cover exact-rate/token/resource identity, request snapshots, expected binding mismatch, incomplete/corrupt manifests, immutable derivatives under distinct predecessors, simultaneous playback/export pins, model source replacement and owned failure cleanup. Shared runtime tests verify returned corrected paths and stale completion/drain handling. Additional private-byte checks cover corrupt model-snapshot reuse rejection and simultaneous real-isolate artifact publishers; engine ownership tests cover generation-specific pin release. These are source checks, not native drain proof. Source checks do not prove native transport, acoustic continuity, perceptual quality, or assignment UI behavior; those require the independently identified running-app evidence in P4 and FINAL.

The [accepted native resource run 2](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6395918850) used private fixture bytes at `25f1dfe`, a resource-harness copy repair with unchanged `295677e` product behavior. A after resident B was rejected before events/cache/inference; B reused unchanged content. Changed same-ID voice bytes missed and changed PCM; a valid appended unknown model field changed identity, loaded/inferred successfully and retained functional PCM. An incomplete publication regenerated and deliberate metadata corruption was rejected. Independent hash/RIFF/strict decoding checks and the [worker record](https://github.com/kellyjanderson/readaloud/issues/53#issuecomment-6395908697) establish those cases. Four native inferences, two session creates/closes and sixteen tensor releases ended at zero sessions/tensors with no native errors. The idle listening app overlapped untouched, so no isolated memory benchmark is claimed. Failed run 1 remains a copy-permission setup failure, with its unrun cases unclaimed. Playback/export-input and acoustic/FINAL acceptance remain separate.

Sources: [generated cache](../../lib/src/services/generated_audio_cache.dart), [raw identity](../../lib/src/services/kokoro_audio_identity.dart), [model snapshots](../../lib/src/services/model_content_snapshot.dart), [boundary policy](../../lib/src/services/synthesis_boundary_policy.dart), [runtime](../../lib/src/services/speech_runtime.dart), [cache fixtures](../../test/generated_audio_cache_test.dart).

## Durable scene publications

`RenderedSceneRepository` registers finalized native scenes through an awaited
engine callback while both raw and final artifact pins remain held. Its worker
stores final and raw rendered audio as verified, native-rate mono PCM16 FLAC.
The generated scene index is versioned independently of portable books. Old
schema-1 generated scenes miss and can be rendered on demand. Their files can
remain referenced by older readers, so the current reader leaves them on disk.
The owning isolate commits metadata only for the current document and assignment.
One active request is admitted with no waiting queue. Cancellation sends a
cooperative signal to the disposable worker, which closes its codec handles and
cleans its private stage before releasing artifact pins. Published versions are
immutable. A source/start-word index permits bounded opening lookup without
enumerating the book. Explicit publishing enumerates metadata sequentially.
Corrupt scene data fails validation. Playback can use a matching portable
member or regenerate the passage, and a newer valid receipt can supersede
damaged generated metadata.

Scene dependencies retain ordered turns, used content bindings, canonical source
directions, pronunciation/translation identity, exact rate and engine/capability
versions. Raw identity excludes ephemeral assignment revisions and predecessor
context; final derivatives retain the raw predecessor and boundary-policy version.
A changed predecessor can recalculate the next scene's derivative from retained
raw speech using the existing boundary policy, without another inference. Missing
raw/boundary evidence fails actionably. Package replay verifies content hashes;
matching IDs alone are not acoustic identity proof. No new eviction policy is
introduced. [S6 #137](https://github.com/kellyjanderson/readaloud/issues/137) owns current
native/offline/regeneration acceptance.

The open book's package worker projects a requested generated FLAC asset into a
private WAV and checks the exact source WAV digest, frames and native rate.
Boundary correction only demands raw audio when its predecessor changed. The
book owner retains playback and boundary projections until the player has
stopped and the package worker has drained. A valid scene outside the cache
encoder profile can play from the render's private staging for the current
session. It adds no durable receipt, and the book owner removes its staging
after playback drain.

`RadocAudioPackage` uses the shared random-access scanner for scene WAV
validation without loading PCM. Its separate canonical PCM16 policy retains
the manifest's rate and channel count (one through eight), rejects metadata or
reordered fmt/data chunks, and compares final scene frames with the manifest.
Raw scenes retain the existing exception to that frame comparison. Each bounded
scanner read checks the existing package worker's cancellation owner; the
validation caller closes its file handle in `finally`. The one-active-request,
zero-waiting-queue admission, timeout, stale publication rejection and private
stage cleanup remain with the package worker.

Focused source fixtures compare exact Kokoro PCM bytes and duration at
24/44.1/48 kHz; artifact/trim fixtures reject structurally valid noncanonical
layouts; boundary fixtures preserve retained PCM; package fixtures preserve
native rates and one/two/eight-channel PCM while rejecting malformed lengths,
alignment, duplicate data and noncanonical layouts. These are structural and
transformation checks, not emitted-audio, responsiveness or human listening
acceptance. Those running-app gates remain with the coordinator.

## Incremental playable packets

An opted-in MLX attempt publishes immutable mono PCM16 packet WAVs alongside its
incomplete scene WAV. `SpeechAudioPacket` carries session, generation, chunk,
binding and synthesis identities plus sequence, raw frame offset and format.
The processing isolate validates these before an awaited, nonterminal
`chunkPacketReady` event. Packet count is capped at 2048 and scene duration at
600 seconds; format and contiguous frame order cannot change mid-scene.
`chunkReady` remains the sole complete-scene event. Complete publication verifies
that the finalized raw WAV contains the same packet frames; it is not queued a
second time after streaming playback.

The existing engine owns packet admission for both ordinary playback and book
repair. Queue/pin identities distinguish packet files while progress, resume and
edit ownership retain the parent scene identity. Onset correction preserves raw
frame accounting; final scene metadata retains actual predecessor/boundary
context. Unknown trailing silence remains unknown until final evidence exists.
The versioned `boundary-native-rate-v3` policy clamps frame rounding to avoid
trimming audible frames. Older derivatives keep their historical identities.

Cancellation suppresses stale packets and terminal results, then drains producer
and native queue ownership. Streamed attempt spools use private operating-system
temporary storage. The existing packet owner retains those WAVs for native
consumers and has no spool eviction. The per-scene packet bound does not bound
total spool retention. These packet files are separate from committed FLAC
generations and the uncached WAVs released by the pin registry. Packet/source
tests alone do not establish emitted continuity, startup ceilings or human
listening acceptance. See #137 and #141.
