import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/document_preparation.dart';
import 'package:read_aloud/src/models/position_map.dart';
import 'package:read_aloud/src/models/reader_document.dart';
import 'package:read_aloud/src/models/speech_annotation.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/prepared_document_snapshot.dart';
import 'package:read_aloud/src/services/reader_document_serialization_service.dart';

const _prefix = 'Read this first.\n\n';
const _seekText = '🚀 Cafe\u0301 rose. Déjà vu.';
const _revision = PreparedSourceRevision('verified-book-revision');
const _coverage = (
  text: RangeCoverage.complete,
  analysis: RangeCoverage.partial,
  audio: RangeCoverage.absent,
);

void main() {
  test('restored Unicode seek window matches the source range', () {
    const codec = ReaderDocumentSerializationService();
    final importer = DocumentImportService();
    final prefix = importer.importTextFragment(
      text: _prefix,
      title: 'Book',
      sessionId: 'fresh-open',
      sourceStart: 0,
    );
    final fragment = _withDirections(_importWindow(importer));
    final open = _window(fragment, prefix.wordCount);
    final saved = codec.serializeToJsonString(open.fragment);
    final restored = _window(
      codec.deserializeFromJsonString(saved),
      prefix.wordCount,
    );

    expect(restored.anchor, open.anchor);
    expect(restored.anchor.revision, _revision);
    expect(restored.anchor.sourceOffset, _prefix.length);
    expect(restored.anchor.sourceLocator, 'chapter-02');
    expect(restored.bounds.sourceEnd, _prefix.length + _seekText.length);
    expect(restored.bounds.segmentStart, 1);
    expect(restored.bounds.segmentEnd, 3);
    expect(restored.containsWord(prefix.wordCount - 1), isFalse);
    expect(restored.containsWord(prefix.wordCount), isTrue);
    expect(restored.containsWord(restored.bounds.wordEnd - 1), isTrue);
    expect(restored.containsWord(restored.bounds.wordEnd), isFalse);

    expect(restored.mappings, open.mappings);
    final first = restored.mappings.first;
    expect(first.display.startUtf16, 0);
    expect(first.display.endUtf16, 14);
    final next = restored.mappings.last;
    expect(next.display.startUtf16, 15);
    expect(next.spoken.startUtf16, 0);
    expect(next.spoken.endUtf16, 'Déjà vu.'.length);
    final block = restored.fragment.displayDocument.blocks.single.plainText;
    expect(
      block.substring(first.display.startUtf16, first.display.endUtf16),
      '🚀 Cafe\u0301 rose.',
    );
    expect(
      block.substring(next.display.startUtf16, next.display.endUtf16),
      'Déjà vu.',
    );
    expect(
      restored.directions.map((value) => value.toJson()),
      open.directions.map((value) => value.toJson()),
    );
    expect(restored.directions.first.deliveryIntent, DeliveryIntent.whispered);
    expect(restored.directions.last.inflectionIntent, InflectionIntent.rising);
    expect(restored.directions.first.confidence, 0.8);
    expect(restored.coverage, _coverage);
    expect(codec.serializeToJsonString(restored.fragment), saved);
  });

  test(
    'text, analysis and audio coverage describe the window independently',
    () {
      final fragment = _importWindow(DocumentImportService());
      final prepared = _window(fragment, 3);
      final rendered = _window(
        fragment,
        3,
        coverage: (
          text: RangeCoverage.complete,
          analysis: RangeCoverage.unknown,
          audio: RangeCoverage.complete,
        ),
      );
      final revised = _window(
        fragment,
        3,
        sourceRevision: const PreparedSourceRevision('different-generation'),
      );

      expect(rendered.anchor, prepared.anchor);
      expect(rendered.mappings, prepared.mappings);
      expect(rendered.coverage.analysis, RangeCoverage.unknown);
      expect(rendered.coverage.audio, RangeCoverage.complete);
      expect(prepared.coverage.analysis, RangeCoverage.partial);
      expect(prepared.coverage.audio, RangeCoverage.absent);
      expect(revised.anchor, isNot(prepared.anchor));
      expect(() => prepared.mappings.clear(), throwsUnsupportedError);
    },
  );

  test('rejects a mapping that splits a UTF-16 surrogate pair', () {
    final fragment = _importWindow(DocumentImportService());
    final entry = fragment.positionMap.entries.first;
    fragment.positionMap.entries[0] = PositionMapEntry(
      entryId: entry.entryId,
      displayBlockId: entry.displayBlockId,
      speechSegmentId: entry.speechSegmentId,
      displayStart: 1,
      displayEnd: entry.displayEnd,
      speechStartWord: entry.speechStartWord,
      speechEndWord: entry.speechEndWord,
      confidence: entry.confidence,
    );

    expect(() => _window(fragment, 3), throwsFormatException);
  });
}

ReaderDocument _importWindow(DocumentImportService importer) =>
    importer.importTextFragment(
      text: _seekText,
      title: 'Book',
      sessionId: 'fresh-open',
      sourceStart: _prefix.length,
    );

CanonicalPreparedRange _window(
  ReaderDocument fragment,
  int wordStart, {
  PreparedSourceRevision sourceRevision = _revision,
  PreparedRangeCoverage coverage = _coverage,
}) => CanonicalPreparedRange.fromFragment(
  sourceRevision: sourceRevision,
  bounds: PreparedDocumentRange(
    sourceStart: _prefix.length,
    sourceEnd: _prefix.length + _seekText.length,
    wordStart: wordStart,
    wordEnd: wordStart + fragment.wordCount,
    segmentStart: 1,
    segmentEnd: 1 + fragment.speechDocument.segments.length,
    sourceLocator: 'chapter-02',
  ),
  fragment: fragment,
  coverage: coverage,
);

ReaderDocument _withDirections(ReaderDocument source) {
  final annotations = source.baseSpeechAnnotations;
  final segments = source.speechDocument.segments;
  return ReaderDocument.fromNormalized(
    title: source.title,
    type: source.type,
    normalizedImportResult: source.normalizedImportResult,
    baseSpeechAnnotations: BaseSpeechAnnotationSet(
      documentId: annotations.documentId,
      annotationVersion: annotations.annotationVersion,
      annotations: [
        ...annotations.annotations,
        SpeechAnnotation(
          annotationId: 'authored-whisper',
          segmentId: segments.first.segmentId,
          kind: SpeechAnnotationKind.deliveryIntent,
          startWord: 0,
          endWord: 2,
          confidence: 0.8,
          source: SpeechAnnotationSource.explicitSourceMetadata,
          deliveryIntent: DeliveryIntent.whispered,
        ),
        SpeechAnnotation(
          annotationId: 'reader-rising',
          segmentId: segments.last.segmentId,
          kind: SpeechAnnotationKind.inflectionIntent,
          startWord: 0,
          endWord: 2,
          confidence: 1.0,
          source: SpeechAnnotationSource.userOverride,
          inflectionIntent: InflectionIntent.rising,
        ),
      ],
    ),
    dialogueAttributions: source.dialogueAttributions,
    characterCastRegistry: source.characterCastRegistry,
    documentVoiceAttribution: source.documentVoiceAttribution,
    basePronunciationArtifacts: source.basePronunciationArtifacts,
  );
}
