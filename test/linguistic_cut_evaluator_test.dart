import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/chunk_plan.dart';
import 'package:read_aloud/src/models/reader_document.dart';
import 'package:read_aloud/src/services/document_analysis_record.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/modernbooknlp_chapters.dart';
import 'package:read_aloud/src/services/modernbooknlp_character_adapter.dart';
import 'package:read_aloud/src/services/modernbooknlp_provider.dart';
import 'package:read_aloud/src/services/modernbooknlp_window.dart';

const _fixtures = 'test/fixtures';
const _tightRelations = {
  'amod',
  'aux',
  'auxpass',
  'case',
  'compound',
  'det',
  'fixed',
  'mark',
  'neg',
  'poss',
  'prt',
};

void main() {
  final fixtures = _json('linguistic_cuts/labels.json');
  for (final passage in fixtures.keys) {
    test(
      '$passage compares saved CPU evidence with provisional Dart cuts',
      () async {
        final source = File(
          '$_fixtures/rc2_prose/text/$passage.txt',
        ).readAsStringSync();
        final oracle = _json('rc2_prose/oracles/$passage.json');
        final archive = File(
          '$_fixtures/modernbooknlp/$passage-record.json',
        ).readAsStringSync();
        final record = DocumentAnalysisRecord.fromJson(jsonDecode(archive));
        expect(record.reusable, isTrue);
        expect(record.sourceRevision, DocumentAnalysisRecord.digest(source));
        expect(record.sourceRevision, oracle['sourceSha256']);

        final doc = DocumentImportService().importPastedText(source);
        final window = ModernBookNlpWindow.at(doc, wordIndex: 0)!;
        expect(
          window.text,
          record.text,
          reason: 'both candidates see identical text',
        );
        final bounds = (0, window.text.length);
        final request = ModernBookNlpRequest(
          requestId: passage,
          ownerId: 'cut-test',
          workId: passage,
          sourceRevision: record.sourceRevision,
          analysisRevision: 1,
          sequence: 1,
          text: window.text,
          windowPolicy: record.windowPolicy,
        );
        final dartClock = Stopwatch()..start();
        final dart = _dartCuts(window, bounds);
        dartClock.stop();
        final savedClock = Stopwatch()..start();
        final savedResult = DocumentAnalysisRecord.fromJson(
          jsonDecode(archive),
        ).forRequest(request);
        final provider = _ProviderCuts(window, savedResult);
        final projected = provider.inWindow(bounds);
        savedClock.stop();

        final labels = fixtures[passage] as Map<String, dynamic>;
        final accepted = (labels['acceptable'] as List).cast<String>();
        final forbidden = (labels['forbidden'] as List).cast<String>();
        final offsets = {
          for (final anchor in [...accepted, ...forbidden])
            anchor: _anchor(window.text, anchor),
        };
        expect(offsets.values.toSet(), hasLength(offsets.length));
        final dartScore = _score(dart, accepted, forbidden, offsets);
        final rawScore = _score(
          provider.rawInWindow(bounds),
          accepted,
          forbidden,
          offsets,
        );
        final providerScore = _score(projected, accepted, forbidden, offsets);
        expect(dartScore['forbidden'], isEmpty);
        expect(dartScore['correct'], passage == 'rain' ? 8 : 13);
        expect(rawScore['forbidden'], hasLength(passage == 'rain' ? 2 : 0));
        expect(providerScore['correct'], accepted.length);
        expect(providerScore['forbidden'], isEmpty);

        if (passage == 'rain') {
          final inside = _anchor(window.text, 'Your arms are shaking.');
          final close = _anchor(window.text, '"\n\nA key scraped');
          expect(dart, isNot(contains(inside)));
          expect(projected, contains(inside));
          expect(provider.rawInWindow(bounds), contains(close));
          expect(projected, isNot(contains(close)));
          expect(
            provider.crossingRelations(
              _anchor(window.text, 'arms are shaking.'),
            ),
            contains('poss'),
          );

          // The production #158 projection only classifies existing segment starts.
          final chapter = ModernBookNlpChapterWindow(1, true, true, window, {});
          final classes = await projectFishSceneBoundaries(
            chapter,
            savedResult,
          );
          final chapterCuts = {
            for (final slice in window.slices)
              if (classes[slice.segment.segmentId] ==
                  FishSceneBoundary.sentence)
                slice.offset,
          };
          expect(chapterCuts, isNot(contains(inside)));
        }

        final speakers = await _scoreSpeakers(
          doc,
          window,
          request,
          savedResult,
          source,
          oracle,
        );
        expect(speakers.dart, speakers.total);
        expect(speakers.provider, speakers.total);

        _report({
          'passage': passage,
          'dartCuts': dartScore,
          'rawProviderCuts': rawScore,
          'filteredProviderCuts': providerScore,
          'speakers': {
            'dart': speakers.dart,
            'provider': speakers.provider,
            'total': speakers.total,
          },
          'diagnosticMicroseconds': {
            'dartFromMappedWindow': dartClock.elapsedMicroseconds,
            'validatedSavedProviderFromMappedWindow':
                savedClock.elapsedMicroseconds,
          },
        });
      },
    );
  }

  test(
    'cropped saved coverage excludes edge cuts and incomplete quotations',
    () {
      final record = DocumentAnalysisRecord.fromJson(
        _json('modernbooknlp/rain-record.json'),
      );
      final doc = DocumentImportService().importPastedText(
        File('$_fixtures/rc2_prose/text/rain.txt').readAsStringSync(),
      );
      final window = ModernBookNlpWindow.at(doc, wordIndex: 0)!;
      expect(window.text, record.text);
      final provider = _ProviderCuts(
        window,
        record.toJson()['output'] as Map<String, dynamic>,
      );
      final opening = _anchor(window.text, '"Put the tin');
      final interior = _anchor(window.text, 'Your arms are shaking.');
      final narration = _anchor(window.text, 'He held the rack');
      final later = _anchor(window.text, 'The sound came');
      final safe = _anchor(window.text, 'At the back door');
      final bounds = (_anchor(window.text, 'tin here, Bea.'), later);

      expect(provider.rawInWindow(bounds), containsAll([interior, narration]));
      expect(provider.inWindow(bounds), isNot(contains(interior)));
      // The cut directly after the clipped turn is still a quote transition.
      expect(provider.inWindow(bounds), isNot(contains(narration)));
      expect(provider.inWindow(bounds), contains(safe));
      expect(provider.inWindow(bounds), isNot(contains(later)));
      expect(provider.inWindow((opening, interior)), isEmpty);
      expect(provider.inWindow((opening, later)), contains(interior));
      expect(provider.inWindow((opening, later)), isNot(contains(opening)));
      expect(_dartCuts(window, (opening, later)), isNot(contains(opening)));
    },
  );

  test(
    'provider codepoint token and dependency spans map across an astral character',
    () {
      const text = '🌙 the lamp.';
      const tsv =
          'token_ID_within_document\tsentence_ID\tword\tbyte_onset\tbyte_offset\tdependency_relation\tsyntactic_head_ID\n'
          '0\t0\t🌙\t0\t1\tdep\t2\n'
          '1\t0\tthe\t2\t5\tdet\t2\n'
          '2\t1\tlamp\t6\t10\tROOT\t2\n'
          '3\t1\t.\t10\t11\tpunct\t2\n';
      final tokens = _tokens(text, tsv);
      expect(tokens[0].span, (0, 2));
      expect(tokens[1].span, (3, 6));
      expect(tokens[2].span, (7, 11));
      expect(_crossingRelations(tokens, 7), contains('det'));
      final doc = DocumentImportService().importPastedText(text);
      final window = ModernBookNlpWindow.at(doc, wordIndex: 0)!;
      expect(window.text, text);
      final provider = _ProviderCuts(window, {
        'quotes': [],
        'linguisticArtifacts': {
          'coordinateSystem': 'python-codepoint',
          'files': {'tokens': tsv},
        },
      });
      expect(provider.rawInWindow((0, text.length)), {7});
      expect(provider.inWindow((0, text.length)), isEmpty);
      expect(
        () => _tokens(text, tsv.replaceFirst('lamp', 'xxxx')),
        throwsFormatException,
      );
    },
  );
}

typedef _Span = (int, int);
typedef _Token = ({
  int id,
  int sentence,
  _Span span,
  String relation,
  int head,
});

Map<String, dynamic> _json(String relative) =>
    jsonDecode(File('$_fixtures/$relative').readAsStringSync())
        as Map<String, dynamic>;

int _anchor(String text, String phrase) {
  final start = text.indexOf(phrase);
  expect(start, isNonNegative, reason: 'missing source anchor $phrase');
  expect(
    text.indexOf(phrase, start + 1),
    -1,
    reason: 'ambiguous anchor $phrase',
  );
  return start;
}

bool _inside(int offset, _Span span) => span.$1 < offset && offset < span.$2;

Set<int> _dartCuts(ModernBookNlpWindow window, _Span bounds) => {
  for (final slice in window.slices)
    if (_inside(slice.offset, bounds)) slice.offset,
};

List<_Token> _tokens(String text, String tsv) {
  final utf16 = <int>[0];
  for (final rune in text.runes) {
    utf16.add(utf16.last + (rune > 0xffff ? 2 : 1));
  }
  final lines = tsv.trimRight().split('\n');
  final columns = lines.first.split('\t');
  return [
    for (final line in lines.skip(1))
      _token(text, utf16, columns, line.split('\t')),
  ];
}

_Token _token(
  String text,
  List<int> utf16,
  List<String> columns,
  List<String> row,
) {
  String at(String key) => row[columns.indexOf(key)];
  final span = (
    utf16[int.parse(at('byte_onset'))],
    utf16[int.parse(at('byte_offset'))],
  );
  if (text.substring(span.$1, span.$2) != at('word')) {
    throw const FormatException('Token text differs from its source span');
  }
  return (
    id: int.parse(at('token_ID_within_document')),
    sentence: int.parse(at('sentence_ID')),
    span: span,
    relation: at('dependency_relation'),
    head: int.parse(at('syntactic_head_ID')),
  );
}

Set<String> _crossingRelations(List<_Token> tokens, int cut) {
  final starts = {for (final token in tokens) token.id: token.span.$1};
  return {
    for (final token in tokens)
      if (starts[token.head] != null &&
          (token.span.$1 < cut) != (starts[token.head]! < cut))
        token.relation,
  };
}

class _ProviderCuts {
  _ProviderCuts(ModernBookNlpWindow window, Map<String, dynamic> output)
    : text = window.text,
      wordStarts = {
        for (final slice in window.slices)
          for (final word in slice.segment.wordSpans)
            if (slice.start <= word.startUtf16 && word.endUtf16 <= slice.end)
              slice.offset + word.startUtf16 - slice.start,
      },
      sourceTurns = {
        for (final turn in window.turns) (turn.startUtf16, turn.endUtf16),
      },
      quoteSpans = {
        for (final quote in output['quotes'] as List)
          (quote['startUtf16'] as int, quote['endUtf16'] as int),
      },
      tokens = _tokens(
        window.text,
        output['linguisticArtifacts']['files']['tokens'] as String,
      ) {
    expect(
      output['linguisticArtifacts']['coordinateSystem'],
      'python-codepoint',
    );
  }

  final String text;
  final Set<int> wordStarts;
  final Set<_Span> sourceTurns;
  final Set<_Span> quoteSpans;
  final List<_Token> tokens;

  Set<int> get sentences => {
    for (var i = 1; i < tokens.length; i++)
      if (tokens[i - 1].sentence != tokens[i].sentence) tokens[i].span.$1,
  };

  int _nextWord(int offset) {
    final whitespace = RegExp(r'\s*').matchAsPrefix(text, offset)!;
    return whitespace.end;
  }

  Set<int> rawInWindow(_Span bounds) => {
    for (final offset in sentences)
      if (_inside(offset, bounds)) offset,
    for (final (start, end) in quoteSpans) ...[
      if (_inside(start, bounds)) start,
      if (_inside(_nextWord(end), bounds)) _nextWord(end),
    ],
  };

  Set<String> crossingRelations(int cut) => _crossingRelations(tokens, cut);

  Set<int> inWindow(_Span bounds) {
    final completeQuotes = quoteSpans
        .intersection(sourceTurns)
        .where((quote) => bounds.$1 <= quote.$1 && quote.$2 <= bounds.$2)
        .toSet();
    final incompleteQuotes = sourceTurns.difference(completeQuotes);
    bool eligible(int offset) =>
        _inside(offset, bounds) &&
        wordStarts.contains(offset) &&
        !incompleteQuotes.any(
          (quote) =>
              _inside(offset, quote) ||
              offset == quote.$1 ||
              offset == _nextWord(quote.$2),
        );
    return {
      for (final cut in sentences)
        if (eligible(cut) &&
            !crossingRelations(cut).any(_tightRelations.contains))
          cut,
      for (final (start, end) in completeQuotes) ...[
        if (eligible(start)) start,
        if (eligible(_nextWord(end))) _nextWord(end),
      ],
    };
  }
}

Map<String, Object> _score(
  Set<int> proposals,
  List<String> accepted,
  List<String> forbidden,
  Map<String, int> offsets,
) => {
  'correct': accepted
      .where((label) => proposals.contains(offsets[label]))
      .length,
  'forbidden': forbidden
      .where((label) => proposals.contains(offsets[label]))
      .toList(),
  'missed': accepted
      .where((label) => !proposals.contains(offsets[label]))
      .toList(),
  'unscored': proposals.difference(offsets.values.toSet()).length,
};

Future<({int dart, int provider, int total})> _scoreSpeakers(
  ReaderDocument doc,
  ModernBookNlpWindow window,
  ModernBookNlpRequest request,
  Map<String, dynamic> result,
  String source,
  Map<String, dynamic> oracle,
) async {
  final (delta, _) = await projectChapterCharacters(
    request,
    result,
    doc.characterCastRegistry,
    window,
  );
  final targets = {
    for (final turn in window.turns) turn.dialogue.dialogueSpanId: turn,
  }.values.toList()..sort((a, b) => a.startUtf16.compareTo(b.startUtf16));
  final labels = (oracle['dialogue'] as List).cast<Map<String, dynamic>>();
  expect(targets, hasLength(labels.length));
  var dart = 0, provider = 0;
  for (var i = 0; i < labels.length; i++) {
    final label = labels[i];
    final target = targets[i];
    final text = source.substring(
      label['startUtf16'] as int,
      label['endUtf16'] as int,
    );
    expect(text, label['text']);
    expect(
      window.text.substring(target.startUtf16, target.endUtf16),
      '"$text"',
    );
    final expectedParts = window.turns
        .where(
          (turn) =>
              turn.dialogue.dialogueSpanId == target.dialogue.dialogueSpanId,
        )
        .map((turn) => turn.dialogue)
        .toList();
    final correct = expectedParts.every((part) {
      final matches = delta.dialogues.where(
        (ref) =>
            ref.quoteAuthority &&
            ref.segmentId == part.segmentId &&
            ref.startWord == part.startWord &&
            ref.endWord == part.endWord,
      );
      return matches.length == 1 && matches.single.castId == label['castId'];
    });
    if (correct) provider++;
    final attribution = target.dialogue.attributionId;
    final matches = doc.characterCastRegistry.characterEntries.where(
      (entry) => entry.attributionIds.contains(attribution),
    );
    if (matches.length == 1 && matches.single.castId == label['castId']) dart++;
  }
  return (dart: dart, provider: provider, total: labels.length);
}

void _report(Map<String, Object> row) {
  if (Platform.environment['READALOUD_LINGUISTIC_CUT_REPORT'] == '1') {
    stdout.writeln(jsonEncode(row));
  }
}
