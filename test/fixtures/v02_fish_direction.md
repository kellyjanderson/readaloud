# Fish 4-bit direction fixture

The [V02 passage](v02_fish_direction.json) adapts Mira’s line and Sarah’s
reference selection from the [S3 scene](s3_whisper_shout_scene.json). It adds
`Niamh` to exercise an explicit `Neev` spoken-text override while preserving
the source spelling. The expected words and positions are frozen for alignment.
The fixture applies the same-text, independent speaker-evidence method in
[#160](https://github.com/kellyjanderson/readaloud/issues/160).

The [source test](../fish_4bit_direction_test.dart) checks the pinned model
and reference metadata, direction fallback, and a saved and reopened prepared
`.radoc` file. It resolves the saved voice ID against the catalog digest.
The catalog digest describes the reference. A later capture must also verify
the reference bytes used for rendering.

For emitted-audio qualification, record the same speaker and passage at rate
1 in a neutral baseline and in separately directed takes. Vary one of whisper,
shout, `close` emphasis, or rising `down` inflection per take. Keep the reference
audio and transcript, checkpoint, runtime, language, spoken-text override and
playback rate matched. Record the exact application build and render settings.
Use a separate neutral pair to isolate any change to the pronunciation override
or an independently supported accent control.

Align the emitted words monotonically against the fixture, flagging ambiguous
timings or words. Compare target-word stress, voiced pitch contours, and phrase
and pause durations. Report unvoiced pitch as unavailable. Use blinded listening
to check the intended cue, name pronunciation, speaker identity and intelligibility.
The current 4-bit adapter defers emphasis and uses engine-default delivery and
inflection. A neutral-equivalent payload documents that fallback. Any future
claim of audible control requires paired emitted audio and listening evidence.
