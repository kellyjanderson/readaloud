# Developer tools

Run commands from the repository root. Use `tools/flutter`, which bootstraps the
pinned writable SDK. Start with [development and verification](../docs/development.md)
or [MLX setup](../docs/mlx-tts-engines.md) for prerequisites and complete commands.

| Task | Entry points |
| --- | --- |
| Launch, build, analyze or test Flutter | `flutter`; `flutter_bootstrap.rb` is its implementation |
| Validate documentation / retrieve bounded GitHub context | `check_docs.rb`, `read_issue_context.rb` |
| Install/package the MLX Python runtime | `install_mlx_tts_runtime.sh`, `embed_mlx_runtime.sh`; pinned dependencies in `mlx_tts_requirements.txt` |
| Prepare and run isolated MLX playback | `prepare_mlx_playback_test_app.sh`, `run_mlx_playback_smoke.rb`, `mlx_playback_smoke.dart` |
| Probe Drama settings or document preparation | `drama_settings_smoke.dart`, `document_preparation_smoke.dart` |
| Check MLX worker behavior or benchmark synthesis | `mlx_tts_worker_test.py`, `mlx_tts_benchmark.py` |
| Maintain bundled reference voices | `build_voice_library.py`, `analyze_voice_library.py`, `qualify_voice_library.py` |
| Build, inspect and package macOS candidates | `build_macos_release.sh`, `package_macos_candidate.rb`, `verify_macos_release_entitlements.rb`, `release_notices.rb` |
| Summarize startup timing | `rc2_timing_report.rb` |
| Guide human acceptance and export observations | [human acceptance runner](human_acceptance_runner/README.md) |

## Retained native qualification probes

The P0–P4 names identify prepared-document implementation stages, not alternative
application entry points for daily use. They remain useful for reproducing linked
evidence and targeted regressions:

- `run_native_baseline.rb`: isolated native export baseline.
- `p2_native_probe.dart`, `run_p2_native_probe.rb`: resident session/tensor lifetime.
- `p2_native_failure_probe.dart`, `run_p2_native_failure_probe.rb`: failure paths.
- `p3_native_playback_probe.dart`: worker/planning playback boundary.
- `p4_native_assignment_probe.dart`, `p4_native_supplement_probe.dart`,
  `p4_resource_cache_probe.dart`, `p4_listening_app.dart`: assignment, cache,
  supplemental native and listening scenarios.

Read the relevant development/engine guide and issue acceptance contract before
running a probe. Native runs can require model assets, separate bundle identities
and isolated output directories. Preserve those boundaries and quit any owned
test app when finished. A probe result is not general audible-product acceptance.

Ruby `*_test.rb` files exercise their adjacent tool. Run Python tooling using the
managed environment documented in the MLX guide. Voice-generation and runtime
installation tools modify assets or environments; they are not cleanup commands.

`character_storage_smoke.dart` exercises the real macOS preferences/path-provider
plugins and per-work migration without loading speech models. Build it as a target
with `build_macos_release.sh`, copy the result, give the copy a fresh bundle ID
containing `characterStorageTest`, and re-sign with `Runner/Release.entitlements`.
Never run this target with the production identity. Pass one sandbox-writable JSON
receipt path to its executable; it refuses existing work storage. It seeds two
synthetic works, migrates, resets/reopens, removes one work file and verifies the
other work and global engine are unchanged. After the receipt, use normal Quit and
verify exit. This proves storage behavior, not attribution or audible Fish switching.

The optional [ModernBookNLP provider guide](../docs/modernbooknlp-provider.md) covers
`install_modernbooknlp_runtime.sh`, `prepare_modernbooknlp_assets.py`,
`evaluate_modernbooknlp.py` and `modernbooknlp_worker_test.py`. These use a separate
Python environment and persistent asset directory. `embed_modernbooknlp_runtime.sh`
packages that code; `modernbooknlp_app_smoke.dart` checks the opt-in background path
in an isolated `residentNlpTest` sandbox with silent speech. It must be followed by
normal Quit and app/child exit verification. Diagnostic analysis does not change
voices or dialogue, and none of these tools modifies the MLX runtime.

`modernbooknlp_persistence_smoke.dart` checks native analysis persistence, A/B/A
reuse and portable `.radoc` reopen without a model in a fresh working store. It
uses silent speech; follow the isolated bundle and normal-Quit instructions in the
[provider guide](../docs/modernbooknlp-provider.md#saved-book-analysis).

## Portable audio-book qualification

`tools/s6_acceptance_smoke.dart` combines two native entry points in one isolated
build: `BOOK.radoc RECEIPT.json` runs model-forbidden saved playback;
`fish_drama3 RECEIPT.json` runs real scene regeneration. Build with
`sh tools/build_macos_release.sh tools/s6_acceptance_smoke.dart`, then copy and
re-sign a separate QA bundle identity before running either probe. Restore
`lib/main.dart` for a normal application build.

`run_radoc_playback_smoke.rb APP_EXECUTABLE BOOK NEW_OUTPUT_DIRECTORY` checks
copied-book playback, publication/reopen, transport and resource shutdown.
`run_radoc_regeneration_smoke.rb APP_BUNDLE NEW_OUTPUT_DIRECTORY CAPTURE_EXECUTABLE`
checks a four-scene fixture, one Character voice edit, saved reuse and a missing
middle scene. It needs a working local Fish model/runtime and two distinct Fish
voices; `READALOUD_REGEN_VOICE_BEFORE` and `READALOUD_REGEN_VOICE_AFTER` select them.
Use a fresh output directory inside the QA sandbox container. The regeneration
probe isolates its Character and rendered-scene repositories. Both runners
request normal Quit and verify their owned processes have exited, including
failure paths.

Compile `capture_macos_app_audio.swift` for the capture executable. The runner
starts a separate app-only capture before each Play gate and stops it at source
completion. Compare emitted audio with the exact queued WAVs using
`compare_captured_dialogue.py` and the managed MLX Python. Internal source-end,
package hashes, native waveform comparison and human listening are distinct
checks. Controlled Play gates do not measure first-launch performance; the
ungated offline runner retains opening-to-native-position timestamps separately,
and those timestamps alone do not establish audible onset. Current acceptance
and remaining gates live in [S6 #137](https://github.com/kellyjanderson/readaloud/issues/137).

For opening-to-emitted-speech measurement, pass the compiled capture executable
as the offline runner's optional fourth argument. It starts app-only capture
immediately after launch and introduces no Play gate. Compare the capture with
the exact queued WAVs, then run
`ruby tools/summarize_startup_audio.rb NATIVE_OUTPUT_DIRECTORY COMPARISON_JSON NEW_RESULT_JSON`.
The report aligns the first captured signal with the expected speech and compares
its callback receipt against the process launch using `CLOCK_MONOTONIC_RAW`.
This supplies a conservative upper bound for app-emitted speech, not physical
speaker latency. Verify a complete candidate and fresh-profile provenance
separately; a diagnostic build missing required runtimes cannot pass acceptance.

Full candidates require both schema-2 packaged Python manifests, data ZIPs and
native roots. Embed scripts classify Mach-O by content, sign all native code,
retain adjacent Metal libraries in `Resources/python-runtimes/<id>-native/`,
and archive only Python/data. The manifest binds exact post-sign code and data;
the installer publishes a version-2 immutable data home with explicit links to
the verified bundle. Each Python child receives only its own `PYTHONHOME`.
No executable code is extracted or re-signed in Application Support. Source
packaging checks remain separate from real sandboxed MLX/BookNLP qualification
and fresh opening-to-emitted-speech timing.

The combined target also accepts `runtime-cancel RUNTIME_ID RECEIPT.json` and
`booknlp RECEIPT.json`. Use `run_packaged_runtime_smoke.rb APP_BUNDLE NEW_OUTPUT_DIRECTORY runtime-cancel mlx`
(or `modernbooknlp`) to cancel real first-use extraction in an isolated sandbox.
The probe uses its own support directory and verifies consumer cancellation,
staging cleanup, progress suppression and resource drain; it launches no model.
Use the runner's `booknlp` mode with the existing `residentNlpTest` QA identity
and qualified local analysis models for the real persistence/reuse scenario.
These probes require normal Quit and process cleanup even on failure.

For the ordinary macOS opening path, use
`ruby tools/run_radoc_launch_services_smoke.rb APP_BUNDLE BOOK NEW_OUTPUT_DIRECTORY CAPTURE_EXECUTABLE`.
This launches the same offline target with `open -g -W -n`, starts the clock before
LaunchServices, discovers the new app process before Dart readiness, and starts
app-only capture without delaying Play. It tracks app descendants and requires
normal Quit and verified process exit. LaunchServices owns the app's exit status;
the receipt records the launcher's exit separately and never invents an app exit
code. Use the same waveform comparison/startup summarizer as the direct runner.
Both launch methods report the two-second goal and the five-second reusable-`.radoc` hard limit. The startup summarizer accepts an optional final `first-load` argument for a first load requiring preparation or synthesis, applying its ten-second hard limit. Its default class is `radoc` for these offline saved-book probes. Classification depends on the document reuse state, independently of cold/warm process state. The report records goal and hard-limit outcomes separately. `rc2_timing_report.rb` accepts `load_class: radoc|first-load` per case, independently of its process condition. Legacy `condition: radoc` selects the reusable-book limit; other legacy conditions select the first-load limit. Set `load_class` explicitly when cold/warm process state and document reuse differ.

### Dedicated desktop for macOS QA

Set up a dedicated Mission Control desktop once per Mac user:

```sh
ruby tools/open_blackhole_qa.rb --setup-desktop
```

Setup opens Mission Control. On a single display it tries the Add Desktop button
using any existing Accessibility grant. If setup asks, click **+** once. Press
**Escape** to return to your current desktop. Setup remembers the new desktop by UUID and shares that
selection across QA builds and checkouts. Reordering desktops preserves the
assignment. Repeat setup if you delete the QA desktop.

The native smoke and diagnostic runners use this desktop by default. Start
them from a different desktop using a Read Aloud build with QA desktop routing.
The LaunchServices runners request background launch. Direct runners pass the
desktop setting to a background-only app instance. The app verifies window
placement before revealing its window. A missing or currently visible QA
desktop prevents launch.

For a native test target without its own runner, pass the test executable
and its arguments through the desktop launcher:

```sh
ruby tools/qa_desktop.rb /path/to/test.app/Contents/MacOS/read_aloud ARGUMENTS
```

When you supervise one of these launches, send the app its normal Quit event
and verify the app and its children exit. Use a separate QA bundle for test data. Give the bundle a distinct identifier so subsequent document opens can verify the running QA instance.

### Optional BlackHole 16ch capture

Launch the ordinary QA app on that desktop with BlackHole selected:

```sh
ruby tools/open_blackhole_qa.rb /path/to/read_aloud.app /path/to/book.radoc
```

With no arguments the launcher uses the Release build in its own checkout. To open another document in the running instance, use
`ruby tools/open_blackhole_qa.rb --open-document /path/to/read_aloud.app /path/to/next.radoc`.
It passes the same launch settings if the original QA instance has exited. The launcher checks
the bundle's routing capability and the installed driver before starting the app.
Each QA player checks the requested Core Audio device before load and Play and sets
its AVQueuePlayer output before enqueuing audio. Other Mac apps keep their usual
output. QA desktop placement also works with the runner's usual audio and capture
options.

For automated playback and capture, use the **offline playback test target**
described above. Put the new output directory inside that app's sandbox:

```sh
ruby tools/run_radoc_launch_services_smoke.rb --blackhole /path/to/test.app book.radoc /path/to/new-output
```

The runner starts FFmpeg with BlackHole as its input, then launches the test in
the background. It writes `capture.wav` at the device rate. Channels 1 and 2
carry left and right. AVQueuePlayer can send mono narration to center on
channel 3, so the recorder mixes center into both sides at −3 dB. Reserve those
three channels for the test. The runner fails on recorder errors or digital
silence and records the peak level in `runner.json`. Compare the WAV with the
source speech for content evidence. The virtual recording has no physical
speaker-onset measurement. Dipper can also record the virtual output manually.

The [engine support matrix](../docs/mlx-tts-engines.md#support-and-evidence) indexes the later S7/S8 M5 qualification and its limits. The R5 receipt below is retained historical evidence, not current-candidate certification.

Runtime packaging accepts empty Python package markers as data. Universal native
dependencies are thinned to arm64 in the build-owned staging copy before signing
and manifest hashing; the original managed runtimes are preserved. Current R5
native evidence and its remaining startup/continuity/listening failures are in
the [qualification receipt](../project/test-artifacts/s6-finish-checks-20261107/r5-native-qualification.json).

## S7 model qualification

`tools/s7_variant_qualification.dart` is an isolated signed-app entry point for
60-second offline bf16/8bit/4bit reading, qualified default selection, short
A/B/A/rapid replacement and explicit online Cancel/Retry. Its Ruby runner owns
app-only capture, sampled process ownership and normal Quit; online mode requires
`READALOUD_S7_ALLOW_DOWNLOAD=1`. It must run in the separate mlxPlaybackTest
profile with prepared fixtures, never an installed user app.

`analyze_s7_variants.py` verifies complete waveform identity, ordered packet joins
and at least 50 seconds of non-silent reference coverage. `analyze_s7_switches.py`
checks the short switch routes separately, including guarded inter-Play silence.
Use the managed MLX Python with `-B`. These are distinct from human listening,
physical-speaker timing, first-load clocks and M3 qualification.

`fish_catalog_refresh_probe.dart` checks real fixed-origin HTTPS refresh,
offline reopening and failed-refresh retention without model loading.
`probe_model_cache_repair.py` deliberately corrupts only a config in a verified
isolated QA cache, restores it on failure, and requires every non-config file
identity to stay unchanged after actual repair. Model weights and captured WAVs
remain private; checked-in receipts identify them by exact paths and hashes.

The [final S7/S8 receipt](https://github.com/kellyjanderson/readaloud/issues/112#issuecomment-6816503511)
records bounded M5 software results and failed/diagnostic controls separately;
[integration](https://github.com/kellyjanderson/readaloud/issues/112#issuecomment-6827533847)
preserved the exact qualified S8 tree. This does not qualify subsequent source,
physical M3, current human listening or distribution. Use the explicit post-startup
load boundary for five-/ten-second hard limits; retain separate startup and total
launch-to-emission fields for the two-second goal. The measured first launch still
misses that goal. Final candidate onboarding/package checks remain open.
