# Independent-generation join qualification

This diagnostic covers one Qwen3-TTS Base utterance via the A02 finite native queue
in [#193](https://github.com/kellyjanderson/readaloud/issues/193). Use the existing
local Qwen Base bf16 snapshot pinned in [render.py](render.py), the repository’s
synthetic voice library, and the managed MLX Python. The renderer accepts an
explicit local snapshot and writes generated audio to a new output directory.
Run it with network and model-cache writes denied.

```sh
/usr/bin/sandbox-exec -D "MODEL_HUB=$local_model_hub" \
  -p '(version 1) (allow default) (deny network*) (deny file-write* (subpath (param "MODEL_HUB")))' \
  "$mlx_python" tools/generation_join_qualification/render.py "$local_qwen_snapshot" "$fixture_dir"
```

The expected utterance is “Before dawn, Clara unlocked the observatory. Outside,
the wind carried the sound of distant bells.” Render the two parts independently
using the Clara reference. Re-render only the right part once using the generated
left audio and its transcript as the Qwen reference, with the same right text
and seed. Use the Hugo reference on the same right text and seed for the
incompatible-voice control. The right-part substitution leaves the left
render unchanged.

Remove the period from the left synthesis prompt so the fixture owns timing at
that boundary. The fixture removes only contiguous edge samples at or below
64 PCM16 counts and retains up to 480 such samples at each trimmed edge. It keeps
speech and the remaining encoded tails and records all cuts. At the boundary the
fixture inserts exactly 5,760 silent 24 kHz frames. Each case writes the left,
pause and right as three files and also writes their unmodified concatenation
as one WAV for a transport control. The joined diagnostic uses zero overlap.

## Signed replay and scoring

Build a dedicated arm64 QA app from the A02 base with the #221 desktop and
per-app output hooks compiled in. The signed A02 harness described in the
[placement receipt](https://github.com/kellyjanderson/readaloud/issues/192#issuecomment-7311931229)
can replay the fixture through `KokoroTtsEngine.playRendered`. Adjust its source
metadata to the 15 words above, and copy the case directory’s files into each
run’s isolated input directory. Calculate the opening trim for completion with
`SynthesisBoundaryPolicy` and report it as `fixture.onsetTrimFrames`. The scorer
requires that both modes emit the same opening trim and one authored pause.
The native packet stream has a common playback
session and consecutive frame offsets. The render ledger tracks the distinct
synthesis calls and conditioning inputs.

Launch on the configured QA desktop in the background with an armed activation
guard and a unique signed identity. Open the fixture document separately. Only
an all-zero prime is permitted before the process output route and tap are
confirmed. Permit fixture speech after the route is verified as BlackHole 16ch.
Capture the single-file control and three-packet replay at 48 kHz in distinct
runs. Perform normal Quit and verify reader and child cleanup at the end of
each case. The scorer expects the A02 runner’s `runner.json`, `capture.wav`
and route/lifecycle fields.

```sh
"$mlx_python" tools/generation_join_qualification/score.py \
  "$fixture_dir" "$local_qwen_snapshot" "$local_whisper_model" \
  --case independent "$independent_control" "$independent_join" \
  --case context "$context_control" "$context_join" \
  --case other-voice "$other_voice_control" "$other_voice_join"
```

The scorer locates both speech clips independently. It measures any additional
frames before the right clip, peak absolute amplitude inside the authored
pause, and sample differences against the single-file capture across the whole
render. CPU whisper.cpp compares the raw clips and emitted words in order.
The CPU Qwen speaker encoder ranks each emitted clip against the two synthetic
references by cosine similarity. Pitch uses the median of voiced 40 ms windows
from the final and initial 750 ms respectively. These measurements apply to the
fixed passage, voice pair, and sink. Human listening for join naturalness is a
separate acceptance step.
