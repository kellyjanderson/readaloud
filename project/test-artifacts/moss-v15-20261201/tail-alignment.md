# MOSS signed-reader tail alignment

The two clean-run tail failures in the [original signed-reader receipt](signed-reader.json) reproduce on the original 24 kHz comparison grid. The same capture and queued PCM pass the unchanged 0.94 cosine gate when the turn is aligned at the process tap's 48 kHz rate. The scorer chooses the offset using speech before the final 250 ms and reuses that offset for the entire turn.

| Capture | Legacy 24 kHz tails | 48 kHz offset from legacy, frames | Aligned 48 kHz tails |
| --- | --- | --- | --- |
| 85682, wrapper marker race | 0.991258, 0.999540, 0.995384 | 0, 0, 0 | 0.994698, 0.999717, 0.997170 |
| 86834, clean wrapper | 0.765229, 0.989879, 0.749162 | +1, +1, −1 | 0.991208, 0.999725, 0.994421 |

In the clean run, 50 ms windows on the legacy grid first scored below 0.94 at 400, 350 and 50 ms from the respective turn starts. Alignment restored those windows to 0.993474, 0.980896 and 0.994699. The two failed tails had more energy at frequencies where a 20.8 µs offset produces greater phase error. Rephasing the 24 kHz comparison alone also clears the inherited floor on all turns.

A separate control fit a 49-tap filter for each of the two output phases using only the first second of run 85682's opening turn. The unchanged filter predicted the clean run's three held-out tails with 0.2732%, 0.0466% and 0.2124% relative RMS residual. The observed-to-predicted gains were within 0.008% of unity. After alignment the last quiet samples in the queued audio and capture are within one 48 kHz frame at their respective −94 and −100 dBFS diagnostic thresholds. The captures report zero tap loss. The constant transfer accounts for the tail waveforms and levels, supporting the scoring-grid explanation. The 0.94 gate uses the directly aligned PCM.

[The replay receipt](tail-alignment.json) identifies both capture hashes, ordered packet hashes, tap timing and reader/runner receipts. The first run retains its original wrapper error. The recorded production source and signers remain in the original receipt.

Reproduce with the retained run directories and an environment with NumPy and SciPy. The tool reads the inputs and writes its report to standard output.

```sh
python tools/score_moss_tail.py --calibrate \
  --run /path/to/reader-run-85682 2e92334d29aa1a80751b152d8c2c0bc1c0db76f972b659b36e7e8956e3418a18 \
  --run /path/to/reader-run-86834 a83743ece08ff77dc513003df83af2dbd49dd67ce9a8df4f4212d1414097b963
python -m unittest discover -s tools -p score_moss_tail_test.py
```

The automated controls reproduce a false failure from a one-frame global offset and reject a one-frame shift confined to the higher-frequency test tail and an early cutoff. A separate gain control detects quieter tails that cosine alone accepts. In-memory controls on run 86834 also rejected a 50 ms cutoff and a one-frame tail-only shift on the two Audrey turns. Ben's lower-frequency tail passed both perturbations and failed the 200 ms cutoff and four-frame shift. The held-out transfer and endpoint comparisons provide additional evidence at that tail's actual spectrum and level.

A new signed run at the integration head can confirm current behavior and collect human listening separately. If an aligned tail fails, replay the same hashed queued WAVs through the same player as the control, capture the exact PID at 48 kHz and use identical quiet routing. Freeze the comparison offset using the turn body, retain the layer where the mismatch first appears and keep the 0.94 threshold. This replay covers the retained signed inputs. Current-head playback, broader fixture coverage, physical output and human listening remain open.
