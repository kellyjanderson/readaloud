# Kokoro speech-rate qualification

Use the probe as a custom Flutter entry point only in a signed, isolated
arm64 QA app with the repository's dedicated desktop and per-app quiet
routing. Use an existing local Kokoro model and an empty isolated cache.

The host launches the probe in the background with one argument, a writable
fixture directory. Send a separate macOS Open for `passage.txt` with this text.

> We followed the narrow path past the old stone bridge and watched the evening light settle across the river.

Wait for `opened`. The probe accepts a `prime` sentinel and plays a host-supplied
all-zero `silence.wav`. Publish `go` only after verifying the process-specific
quiet route and capture readiness under the activation guard. The probe uses
the reader controller's synthesis setting and Play routes at 0.75×, 1.35×
and 0.75×, waits for each EOF, then saves two WAVs and a `.radoc`. The host
stops the capture, performs normal Quit and verifies process exit.

Retain the exact app's process tap as `capture.wav` and a `runner.json` whose
`fixture` is the probe's `receipt.json` and whose `capture` is the tap timing
sidecar. Run `python score.py RUN_DIRECTORY` with NumPy and SciPy. The scorer
compares the tap with each WAV export across the full active passage and
first and last windows, measures duration and periodic-frame pitch, and checks
whether restoring the original rate regenerates audio or changes the raw cache.

This exercise covers one voice and passage through software output. Human
listening and physical speaker output need their own evidence.
