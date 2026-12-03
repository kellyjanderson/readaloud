# Linguistic cut evaluation

Run the fixture using the repository Flutter SDK.

```sh
READALOUD_LINGUISTIC_CUT_REPORT=1 tools/flutter test test/linguistic_cut_evaluator_test.dart
```

The evaluator reuses the November 5 offline CPU [ModernBookNLP captures](../modernbooknlp/README.md) for Rain and Orchard and the independent [RC2 speaker oracles](../rc2_prose/README.md). It checks the raw prose hash and requires the Dart importer's normalized window to equal the captured request text exactly. Each capture records its provider, model, adapter and window policy. The captures used `paragraph-context-v2`. The evaluator also calls the existing chapter scene and speaker projections with these saved artifacts.

The text anchors in `labels.json` label selected UTF-16 offsets. Acceptable cuts begin a new sentence, paragraph, or complete quote or reporting turn. Forbidden cuts divide a phrase or attach an isolated closing mark to the following render. The cut labels were authored for this evaluator. Precision on tested cuts is correct divided by correct plus forbidden. Recall is correct divided by the number of acceptable labels. Other proposals are counted as unscored. Speaker scoring uses the independent labels and requires exact quote-part coverage and cast identity in the chapter projection.

The provisional Dart comparison uses imported speech-segment starts. Provider sentence starts come from the token TSV, whose upstream `byte_onset` and `byte_offset` are Python codepoint coordinates. The evaluator converts them to UTF-16 and validates every token against the input. Provider quote spans already use UTF-16. The filtered comparison requires imported word starts, protects starts and ends of incomplete quotes, excludes the evaluation window endpoints, and rejects sentence cuts that cross a tight dependency. Complete quote transitions are corroborated by the Dart source bindings and evaluated as a distinct candidate type. Cropped windows replay the full capture with narrower evidence coverage to test projection. A synthetic TSV tests the astral-codepoint and dependency-crossing case.

## Provider selection

The observed additions are sentence starts inside a complete, source-corroborated quote. An opt-in planner experiment can consider those as optional cuts at canonical word boundaries when the current evidence matches source, target coverage and revisions, no tight dependency crosses the boundary, and current voice and authored directions remain in force. Only future uncommitted spans are eligible. The engine still owns render-budget limits. Preserve the provisional rules when the optional evidence is unavailable, stale, ambiguous, outside coverage, or has a clipped quote. Keep the existing chapter admission policy.

The comparison leaves dependency-only clause proposals, new provider-derived quote transitions, provider-driven voice changes, and cutoff inside a word or clipped quote outside the candidate adoption evidence. General adoption requires broader authored/Unicode and chapter-window cases, actual `chapter-context-v1` inference, and same-passage cadence and emitted continuity on the applicable engine profiles. The offline fixture's stage timings start after the normalized window exists, so first-ready fetch, worker/model startup and inference require separate measurement. Earlier first-chapter publication and saved restoration timings were diagnostic on their recorded candidate. [#158 timing receipt](https://github.com/kellyjanderson/readaloud/issues/158#issuecomment-7056846526)
