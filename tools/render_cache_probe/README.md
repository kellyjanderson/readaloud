# C04a durable render cache comparison

These measurements describe the original C04a prototype. The later owner
decision made legacy generated WAVs misses and directed FLAC publication after
on-demand rendering. Current production-path fixtures are in
[generated_audio_cache_test.dart](../../test/generated_audio_cache_test.dart) and
[fish_service_client_test.dart](../../test/fish_service_client_test.dart).
[Owner decision](https://github.com/kellyjanderson/readaloud/issues/198#issuecomment-7322681187) · [C03](https://github.com/kellyjanderson/readaloud/pull/253)

The original [artifact store](../../lib/src/services/audio_artifact_store.dart)
returns validated canonical WAV paths to its callers. The
[rendered scene repository](../../lib/src/services/rendered_scene_repository.dart)
passes raw and final paths onward after verifying scene dependencies.
[Boundary correction](../../lib/src/services/synthesis_boundary_policy.dart)
consumes WAV for its sample processing. Existing
[artifact pins](../../project/architecture/audio-artifact-identity-and-lifetime.md)
retained paths through native playback and export drain.
Keeping a compatibility WAV alongside FLAC for the lifetime of those consumers
uses 151–152% of the present generation bytes on these fixtures. Deleting that
WAV safely requires a temporary-file policy that survives seek, cancel and
overlapping pins. Opening FLAC directly requires bounded reads and provenance
validation through the existing replay, correction and export owners. The
book encoder also covers only macOS arm64, mono PCM16 at 24 kHz and assets
of at least 192 frames. The cache has valid WAVs at other rates.

## Reproduce

Run from the repository root on macOS arm64 with the pinned Flutter SDK's Dart
after resolving packages.

```sh
tools/flutter pub get
dart tools/render_cache_probe/compare.dart
```

The CLI owns one temporary directory and processes one candidate at a time in
its own isolate. It uses the existing schema-1 WAV store and the C03 native
writer, and constructs a private FLAC cache-shaped generation for comparison.
The complete manifest binds identity, format, compressed byte length,
compressed and PCM SHA-256, and cache metadata. The stage is flushed before its
directory rename. The CLI owns the input path through encode and verification,
checks cancellation per C03 codec checkpoints and immediately before rename,
and deletes only its private stage on failure. All fixture data is removed on
exit. The probe uses [bundled synthetic references](../../assets/voice_library/README.md)
and performs no inference or application launch.

Both fixtures reproduced every canonical WAV byte on materialization, including
four exact 1,001-frame windows spanning the interior, a 4,096-frame block
boundary and EOF. Cancellation after encode work and verification work, and
immediately before publication left the candidate unpublished. The other
owner's stage and the original WAV path and metadata survived. Retry published a
verified generation. Manifest metadata and compressed payload corruption were
rejected separately while normal schema-1 WAV lookup continued to reuse the
original. The interruption checks inject cooperative cancellation and do not
simulate sudden power loss.

## Observed results

Apple Silicon, macOS 27.0.1 (26A434), Dart 3.11.3. The short fixture
is the 232,320-frame Ava reference. The 2,851,202-frame fixture alternates Ava
and David six times with 100 ms gaps and appends two signed sample sentinels.

| Fixture | WAV generation | FLAC generation | FLAC plus temporary WAV | WAV / FLAC publication |
| --- | ---: | ---: | ---: | ---: |
| 9.68 s | 465,608 B | 242,299 B (52.0%) | 706,983 B (151.8%) | 15.0 / 13.5 ms |
| 118.80 s | 5,703,377 B | 2,890,100 B (50.7%) | 8,592,548 B (150.7%) | 130.5 / 146.3 ms |

Generation bytes include metadata and report file lengths. Publication is one
completed write per case. The normal WAV store validates the published files.
The FLAC probe makes a verified stream, flushes it, hashes it and commits the
manifest. Full FLAC reconstruction includes fresh FLAC validation/open and
writing the compatibility WAV, without an explicit output fsync. Median
reconstruction was 4.56 ms and 43.20 ms. The untimed hash comparison then
verified byte equality.

The table reports the range of four per-position medians, each over 20 reads.
Fresh-handle numbers include open, full generation validation, seek and the
first 1,001 frames. The WAV lookup hashes WAV and PCM. The prototype checks the
compressed hash and FLAC metadata and trusts C03's verified publication. With an
already validated open handle, the timed operation is just seek and read. The
system file cache was left alone, so these are handle-cold and handle-warm
measurements with potentially cached files. Elapsed values are diagnostics
under [R3](https://github.com/kellyjanderson/readaloud/issues/170#issuecomment-7242881337).

| Fixture | Fresh WAV | Fresh FLAC | Warm WAV | Warm FLAC |
| --- | ---: | ---: | ---: | ---: |
| 9.68 s | 5.25–5.34 ms | 2.00–2.70 ms | 1 µs | 7–46 µs |
| 118.80 s | 62.76–63.25 ms | 16.76–22.19 ms | 1 µs | 17–41 µs |

These measurements describe tested local codec operations. Running-app cache
reuse, cancellation during replay and seek, emitted continuity across joins,
native/export drain and peak temporary disk use require their own guarded run.
Human listening, additional platforms and release acceptance remain separate.
