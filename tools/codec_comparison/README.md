# C01 lossless audio comparison

Choose a standalone native FLAC stream carrying signed PCM16 for the first C02
book-asset candidate. Keep `STREAMINFO` and allow a bounded, asset-local seek
table. The `.radoc` manifest alone owns book frame placement, range-to-frame
mapping, rendition provenance and speech directions. FLAC tags are optional
display metadata. Standard ALAC in fast-start M4A is a fallback candidate if
FLAC fails a later package gate. This decision introduces no ALAC reader path.

The measured Apple FLAC path has exact PCM output and frame seeks with system
frameworks alone. Standard ALAC was 1.96% smaller on the fixture, and its Apple
mid-file and EOF seeks were faster. FLAC has a standardized streamable subset
and a documented built-in Android decoding path. Both formats produced the
same opening PCM from a partial nonseekable input. Use the existing WAV route
for v1–v5. [R1 persistent media](https://github.com/kellyjanderson/readaloud/blob/42bfff7d5496b1448546161cc3264827d522323c/project/interim/document-to-speakers-r1/architecture.md) ·
[FLAC specification](https://www.rfc-editor.org/rfc/rfc9639.html) ·
[Android codec matrix](https://developer.android.com/media/platform/supported-formats)

## Reproduce locally

Run on Apple Silicon with Xcode's macOS, iOS device and iOS Simulator SDKs,
Python 3.10 or later, `flac`, `ffmpeg`, `ffprobe`, `pkg-config`, and the FFmpeg
development libraries. Use the nearest environment's Python when one is
available. Pass the checkout containing the NAR reference server; the measured
revision is `6f56a436df285241cdeaa03c48204d84fcfc4f0c`. The command writes
structured results to stdout and generates its fixtures and native probe in a
temporary directory. [NARALAC v2.1 contract](https://github.com/kellyjanderson/nar/blob/6f56a436df285241cdeaa03c48204d84fcfc4f0c/docs/naralac/naralac-format-standard-v2.1.md)

```sh
python3 -B tools/codec_comparison/compare.py --nar-source '/path/to/nar'
```

The fixture uses the repository's `ava.wav` and `david.wav` synthetic references,
fixed gaps and signed sample sentinels. It contains 2,842,454 frames of mono
24 kHz PCM16 (118.44 seconds). Its raw PCM SHA-256 is
`3ffb7369b99a88aa23d369aa90388c799bc4fb85b22979657720daecc2b31e5b`.
FLAC uses level 5 with regular seek points and no padding. NARALAC wraps the
same 694 ALAC packets used in the fast-start M4A, including the short final
packet. [Voice fixture provenance](../../assets/voice_library/README.md)

## Observed on M5 Max

macOS 27.0.1, Xcode 27.2 (27B52), FFmpeg 8.1.1, FLAC 1.5.0, Python 3.12.14.
All five paths below reproduced every source byte and four 1,001-frame windows
starting at frames 1, 4,095, 1,421,364 and 2,841,453. The windows exercise an
unaligned start, a packet boundary, the middle and the final short packet.

| File | Bytes | Share of WAV | Metadata observed |
| --- | ---: | ---: | --- |
| WAV source | 5,684,952 | 100.0% | Fixture baseline |
| FLAC | 2,892,221 | 50.9% | Title, artist and arbitrary probe tag |
| ALAC in M4A | 2,835,451 | 49.9% | Title and artist. This muxing mode dropped the arbitrary probe tag |
| NARALAC v2.1 | 3,066,831 | 53.9% | Namespaced, skippable `META` preserved. Unknown skippable chunk accepted |
| NARALAC v2.1 without optional chunks | 3,066,671 | 53.9% | Missing `META` gave identical PCM |

Five fresh processes per path and window. Values are medians with the OS file
cache left alone. First PCM includes process startup, file open, any seek and
pipe delivery. CPU and peak RSS describe the decoder process, including its
runtime and loaded libraries. CPU resolution is 10 ms. These elapsed times are
diagnostic measurements under [R3](https://github.com/kellyjanderson/readaloud/issues/170#issuecomment-7242881337).

| Decoder path | First PCM, ms | Full wall, ms | Full user/sys CPU, ms | Full peak RSS, MiB | First PCM by seek window, ms |
| --- | ---: | ---: | ---: | ---: | --- |
| FLAC, AudioToolbox | 11.54 | 38.76 | 20 / 0 | 11.83 | 10.79 / 10.46 / 15.05 / 16.95 |
| ALAC, AudioToolbox | 11.66 | 57.14 | 40 / 0 | 11.67 | 12.66 / 10.22 / 10.61 / 12.06 |
| FLAC, FFmpeg | 22.15 | 41.71 | 40 / 10 | 14.98 | 22.72 / 22.64 / 22.92 / 23.58 |
| ALAC, FFmpeg | 23.49 | 80.81 | 70 / 10 | 15.08 | 24.03 / 23.59 / 23.70 / 22.22 |
| NARALAC, Python reference scan and native ALAC shim | 85.24 | 179.44 | 160 / 10 | 41.86 | 83.53 / 85.36 / 92.07 / 88.64 |

With only the first quarter available on a nonseekable pipe, FFmpeg decoded
the first 24,000 frames exactly in 21.58 ms for FLAC and 22.61 ms for fast-start
M4A (median of five, with process startup). The NAR reference route scans and
verifies the finalized archive and collects its packets before decoding. The
partial NAR input could not establish finalization. An indexed streaming NAR
decoder would require its own evidence. These measurements exercise one fixture
and the implementations named above.

## Deployment evidence

| Target | FLAC and standard ALAC | NARALAC |
| --- | --- | --- |
| macOS arm64, target 14.0 | AudioToolbox and CoreFoundation linked in one 34,624-byte command-line probe. Both codecs ran on macOS 27.0.1. FFmpeg provided independent PCM checks. | Local arm64 FFmpeg shim built and ran with the Python reference parser. |
| iOS arm64 device and simulator, target 16.0 | The same source linked into 50,600-byte device and 34,632-byte simulator Mach-O probes. Runtime and signed-bundle validation remain open. | Native mobile container integration and package evidence remain open. |
| Android | Platform FLAC is documented. ALAC has a documented Media3 FFmpeg extension route. APK and runtime evidence remain open. | Container integration and package evidence remain open. |
| Other Flutter platforms | Consider libFLAC for native targets without a suitable system decoder. Each target needs its own build and exact-frame runtime checks. | Container integration and package evidence remain open. |

The Apple probes link system frameworks. The local arm64 `libFLAC` 1.5.0 dylib
is 275,824 bytes plus its `libogg` dependency. The NAR ALAC shim is 34,688 bytes
plus Homebrew `libavcodec` at 9,644,128 bytes, `libavutil` at 641,120 bytes, and
their transitive dependencies. These are component sizes. The NAR reference
path additionally uses Python. A minimal licensed FFmpeg distribution would
need an independent build and size measurement. The device and simulator
results are SDK compile/link checks. [Apple Extended Audio File Services](https://developer.apple.com/documentation/audiotoolbox/extended-audio-file-services) ·
[Android Media3 formats](https://developer.android.com/media/media3/exoplayer/supported-formats)

## C02 handoff

After D03 and acceptance of this codec decision, C02 can implement the read path
behind the new negotiated manifest profile on macOS Apple Silicon. Use an
owned bounded decoder interface that probes format and frame count, seeks and
reads exact asset-local PCM16 frame windows on demand, and closes or cancels on
the owning revision. Start with AudioToolbox `ExtAudioFileSeek` and
`ExtAudioFileRead` over an independently verified seekable member. Bound
metadata and decode buffers. Check compressed member identity, valid sample
rate, channel count, PCM depth and frame count against the manifest, validate
seek and index bounds, and refuse or recover truthfully from corrupt members.
Resolve frame offsets against the manifest without resampling or importing
timeline values from tags. If native FLAC cannot deliver exact bounded reads
or a target cannot deploy it, test a maintained decoder behind this interface
before admitting another codec profile. [C02](https://github.com/kellyjanderson/readaloud/issues/196) ·
[D03](https://github.com/kellyjanderson/readaloud/issues/173)

C01 measured mono PCM16 at 24 kHz. C02 must qualify every additional channel
and sample-rate profile it admits, optional and corrupt metadata, bounded
memory on larger members, cancellation, and old-book compatibility. C03 owns
atomic writing, offline reopen and frame-placement parity. Signed app builds,
emitted continuity, and human listening remain open. [C03](https://github.com/kellyjanderson/readaloud/issues/197)

## NARALAC book-relative proposal

Do not admit NARALAC v2.1 as a book asset. Its recording contract binds
`FMDT` and `FEND` to a UTC segment window and recording timezone. `PIDX` and
NAR3 include recorder packet identity and capture timing or unavailable-capture
sentinels. The reference wire profile accepts mono PCM16. The comparison fixture
used a real creation instant for the required segment origin and zero for
unavailable capture observation, uncertainty and sync generation. That fixture
window measures container overhead and reference-reader behavior only.

A future proposal needs a separately versioned and negotiated profile, with
the first asset frame at asset-local zero, explicit rate and frame count, and
index records containing each packet's first asset frame, frame count, byte
range and codec config identity. The `.radoc` manifest supplies placement in
the book. Generated media has no measured recorder capture time, clock offset,
sync generation or recording timezone. Use explicit absence or a profile's
documented unavailable sentinel, and keep any real generation timestamp
independent of media time. Refuse unsupported profile versions, and verify
index bounds and final integrity before admitting a member.

`META` can carry bounded namespaced display tags or duplicate descriptive
provenance. The manifest retains authoritative provenance. Skip absent or
unknown optional metadata with the same PCM, placement and permissions.
The test put `META` and an unknown skippable chunk before `INTE`, so the
reference verified their bytes while ignoring their meaning for audio. Keep
secrets and undeclared capture fields out of metadata. [NARALAC v2.1 contract](https://github.com/kellyjanderson/nar/blob/6f56a436df285241cdeaa03c48204d84fcfc4f0c/docs/naralac/naralac-format-standard-v2.1.md)
