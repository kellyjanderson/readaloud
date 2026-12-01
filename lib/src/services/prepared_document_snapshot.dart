import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/display_document.dart';
import '../models/document_preparation.dart';
import '../models/normalized_import_result.dart';
import '../models/position_map.dart';
import '../models/pronunciation_artifact.dart';
import '../models/reader_document.dart';
import '../models/speech_annotation.dart';
import '../models/speech_document.dart';
import 'file_source_revision.dart';

/// Identity supplied by the source or saved-book owner. A range-local
/// fingerprint and a playback request revision are separate identities.
extension type const PreparedSourceRevision(String value) {}

/// File-generation receipts can contain a local path. Keep exact revision
/// comparisons at the source owner and expose an opaque anchor identity.
PreparedSourceRevision canonicalPreparedSourceRevision(String value) =>
    PreparedSourceRevision(
      isFileSourceRevision(value)
          ? 'file-stat-v2-sha256:${sha256.convert(utf8.encode(value))}'
          : value,
    );

/// A stable start position in one source revision and coordinate space.
/// The locator can retain the containing member or page when available.
typedef PreparedRangeAnchor = ({
  PreparedSourceRevision revision,
  String sourceUnit,
  String? sourceLocator,
  int sourceOffset,
});

enum RangeCoverage {
  /// The producer has no coverage result for this window.
  unknown,

  /// The producer knows this window has no coverage for this domain.
  absent,
  partial,
  complete,
}

/// Each status describes just this window. A complete window can occur after
/// an unprepared prefix, and does not establish document EOF or publication.
typedef PreparedRangeCoverage = ({
  RangeCoverage text,
  RangeCoverage analysis,
  RangeCoverage audio,
});

/// Half-open UTF-16 offsets in a named display block's plain text or speech
/// segment's normalized text. The two texts can differ in length and content.
typedef PreparedTextSpan = ({String id, int startUtf16, int endUtf16});

/// Relates whole spans at the source map's confidence. It implies neither
/// character-to-character alignment nor a word-precise display position.
typedef PreparedTextMapping = ({
  String entryId,
  PreparedTextSpan display,
  PreparedTextSpan spoken,
  double confidence,
});

/// Common data-only preparation window for source, checkpoint and saved-book
/// producers. Each producer owns revision verification and session admission.
class CanonicalPreparedRange {
  factory CanonicalPreparedRange.fromFragment({
    required PreparedSourceRevision sourceRevision,
    required PreparedDocumentRange bounds,
    required ReaderDocument fragment,
    required PreparedRangeCoverage coverage,
  }) {
    if (sourceRevision.value.trim().isEmpty ||
        bounds.sourceUnit.trim().isEmpty ||
        bounds.sourceStart < 0 ||
        bounds.sourceEnd < bounds.sourceStart ||
        bounds.wordStart < 0 ||
        bounds.wordEnd - bounds.wordStart != fragment.wordCount ||
        bounds.segmentStart < 0 ||
        bounds.segmentEnd - bounds.segmentStart !=
            fragment.speechDocument.segments.length) {
      throw const FormatException('Invalid prepared range identity or bounds');
    }
    final display = {
      for (final block in fragment.displayDocument.blocks)
        block.blockId: block.plainText,
    };
    final segments = {
      for (final segment in fragment.speechDocument.segments)
        segment.segmentId: segment,
    };
    final mappings = [
      for (final entry in fragment.positionMap.entries)
        _preparedTextMapping(entry, display, segments),
    ];
    final directions = <SpeechAnnotation>[];
    for (final annotation in fragment.baseSpeechAnnotations.annotations) {
      if (annotation.source != SpeechAnnotationSource.explicitSourceMetadata &&
          annotation.source != SpeechAnnotationSource.userOverride) {
        continue;
      }
      final segment = segments[annotation.segmentId];
      if (segment == null || annotation.endWord > segment.wordCount) {
        throw const FormatException(
          'Direction is outside its prepared segment',
        );
      }
      directions.add(annotation);
    }
    return CanonicalPreparedRange._(
      anchor: (
        revision: sourceRevision,
        sourceUnit: bounds.sourceUnit,
        sourceLocator: bounds.sourceLocator,
        sourceOffset: bounds.sourceStart,
      ),
      bounds: bounds,
      fragment: freezePreparedDocument(fragment),
      coverage: coverage,
      mappings: List.unmodifiable(mappings),
      directions: List.unmodifiable(directions),
    );
  }

  const CanonicalPreparedRange._({
    required this.anchor,
    required this.bounds,
    required this.fragment,
    required this.coverage,
    required this.mappings,
    required this.directions,
  });

  final PreparedRangeAnchor anchor;

  /// Global half-open source, word and segment coordinates. Character offsets
  /// in [mappings] and word offsets in [directions] remain fragment-local.
  final PreparedDocumentRange bounds;
  final ReaderDocument fragment;
  final PreparedRangeCoverage coverage;
  final List<PreparedTextMapping> mappings;
  final List<SpeechAnnotation> directions;

  bool containsWord(int documentWord) =>
      bounds.wordStart <= documentWord && documentWord < bounds.wordEnd;
}

/// One canonical range alongside the existing operation and credit envelope.
/// Construct on the preparation or checkpoint worker before publication.
class CanonicalPreparationPublication extends DocumentPreparationPublication {
  CanonicalPreparationPublication(DocumentPreparationPublication publication)
    : this._(
        publication,
        CanonicalPreparedRange.fromFragment(
          sourceRevision: canonicalPreparedSourceRevision(
            publication.request.effectiveSourceRevision,
          ),
          bounds: publication.range,
          fragment: publication.fragment,
          coverage: (
            text:
                publication.coverage.containsAll(const {
                  PreparationStage.normalization,
                  PreparationStage.mapping,
                })
                ? RangeCoverage.complete
                : RangeCoverage.unknown,
            analysis: publication.coverage.contains(PreparationStage.analysis)
                ? RangeCoverage.complete
                : RangeCoverage.unknown,
            audio: RangeCoverage.absent,
          ),
        ),
      );

  /// Saved documents already carry canonical bounds, mappings and coverage.
  /// Attach the current reader's demand identity without rebuilding the range.
  CanonicalPreparationPublication.saved({
    required DocumentPreparationRequest request,
    required super.sequence,
    required this.canonicalRange,
    required super.isLast,
  }) : super(
         request: request.identityOnly,
         range: canonicalRange.bounds,
         fragment: canonicalRange.fragment,
         coverage: const {
           PreparationStage.normalization,
           PreparationStage.mapping,
           PreparationStage.analysis,
           PreparationStage.pronunciation,
         },
         progress: const [],
       );

  CanonicalPreparationPublication._(
    DocumentPreparationPublication publication,
    this.canonicalRange,
  ) : super(
        request: publication.request,
        sequence: publication.sequence,
        range: canonicalRange.bounds,
        fragment: canonicalRange.fragment,
        coverage: publication.coverage,
        progress: publication.progress,
        isLast: publication.isLast,
        serializedFragment: publication.serializedFragment,
      );

  final CanonicalPreparedRange canonicalRange;
}

PreparedTextMapping _preparedTextMapping(
  PositionMapEntry entry,
  Map<String, String> display,
  Map<String, SpeechSegment> segments,
) {
  final displayText = display[entry.displayBlockId];
  final segment = segments[entry.speechSegmentId];
  if (displayText == null ||
      segment == null ||
      entry.speechStartWord < 0 ||
      entry.speechStartWord >= entry.speechEndWord ||
      entry.speechEndWord > segment.wordSpans.length ||
      !entry.confidence.isFinite ||
      entry.confidence < 0 ||
      entry.confidence > 1) {
    throw const FormatException('Invalid prepared position mapping');
  }
  return (
    entryId: entry.entryId,
    display: _checkedTextSpan(
      entry.displayBlockId,
      displayText,
      entry.displayStart,
      entry.displayEnd,
    ),
    spoken: _checkedTextSpan(
      entry.speechSegmentId,
      segment.normalizedText,
      segment.wordSpans[entry.speechStartWord].startUtf16,
      segment.wordSpans[entry.speechEndWord - 1].endUtf16,
    ),
    confidence: entry.confidence,
  );
}

PreparedTextSpan _checkedTextSpan(String id, String text, int start, int end) {
  if (start < 0 ||
      end < start ||
      end > text.length ||
      _splitsSurrogatePair(text, start) ||
      _splitsSurrogatePair(text, end)) {
    throw const FormatException('Invalid prepared UTF-16 span');
  }
  return (id: id, startUtf16: start, endUtf16: end);
}

bool _splitsSurrogatePair(String text, int offset) {
  if (offset == 0 || offset == text.length) return false;
  final previous = text.codeUnitAt(offset - 1);
  final current = text.codeUnitAt(offset);
  return previous >= 0xd800 &&
      previous <= 0xdbff &&
      current >= 0xdc00 &&
      current <= 0xdfff;
}

/// Runs on the preparation worker. Does not render, normalize or analyze again.
ReaderDocument freezePreparedDocument(ReaderDocument document) {
  final n = document.normalizedImportResult;
  final d = n.displayDocument;
  final s = n.speechDocument;
  final a = document.basePronunciationArtifacts;
  return ReaderDocument.preparedSnapshot(
    source: document,
    pdfData: document.pdfData == null
        ? null
        : Uint8List.fromList(document.pdfData!).asUnmodifiableView(),
    normalizedImportResult: NormalizedImportResult(
      documentId: n.documentId,
      sourceType: n.sourceType,
      bestAvailableTitle: n.bestAvailableTitle,
      sourceUri: n.sourceUri,
      sourceFingerprint: n.sourceFingerprint,
      normalizationVersion: n.normalizationVersion,
      mappingVersion: n.mappingVersion,
      diagnostics: List.unmodifiable(n.diagnostics),
      displayDocument: DisplayDocument(
        documentId: d.documentId,
        sourceType: d.sourceType,
        sourceUri: d.sourceUri,
        title: d.title,
        normalizationVersion: d.normalizationVersion,
        metadata: Map.unmodifiable(d.metadata),
        assets: Map.unmodifiable(
          d.assets.map(
            (key, value) => MapEntry(
              key,
              DisplayAsset(
                assetId: value.assetId,
                kind: value.kind,
                resolvedUri: value.resolvedUri,
                mimeType: value.mimeType,
                metadata: Map.unmodifiable(value.metadata),
              ),
            ),
          ),
        ),
        blocks: List.unmodifiable(
          d.blocks.map(
            (b) => DisplayBlock(
              blockId: b.blockId,
              kind: b.kind,
              inlines: List.unmodifiable(
                b.inlines.map(
                  (i) => DisplayInline(
                    kind: i.kind,
                    text: i.text,
                    attributes: Map.unmodifiable(i.attributes),
                  ),
                ),
              ),
              attributes: Map.unmodifiable(b.attributes),
              assetId: b.assetId,
              parentBlockId: b.parentBlockId,
              ordinal: b.ordinal,
            ),
          ),
        ),
      ),
      speechDocument: SpeechDocument(
        documentId: s.documentId,
        sourceType: s.sourceType,
        languageTag: s.languageTag,
        totalWordCount: s.totalWordCount,
        normalizationVersion: s.normalizationVersion,
        segmentIndexById: Map.unmodifiable(s.segmentIndexById),
        segments: List.unmodifiable(
          s.segments.map(
            (v) => SpeechSegment(
              segmentId: v.segmentId,
              blockId: v.blockId,
              ordinal: v.ordinal,
              paragraphIndex: v.paragraphIndex,
              sentenceIndex: v.sentenceIndex,
              normalizedText: v.normalizedText,
              wordCount: v.wordCount,
              sourceRange: v.sourceRange,
              displayAnchor: v.displayAnchor,
              wordSpans: List.unmodifiable(v.wordSpans),
            ),
          ),
        ),
      ),
      positionMap: PositionMap(
        documentId: n.positionMap.documentId,
        mappingVersion: n.positionMap.mappingVersion,
        entries: List.unmodifiable(n.positionMap.entries),
      ),
    ),
    basePronunciationArtifacts: BasePronunciationArtifactSet(
      documentId: a.documentId,
      artifactVersion: a.artifactVersion,
      normalizationVersion: a.normalizationVersion,
      pronunciationProfileId: a.pronunciationProfileId,
      artifacts: List.unmodifiable(
        a.artifacts.map(
          (v) => PronunciationArtifact(
            artifactId: v.artifactId,
            segmentId: v.segmentId,
            startWord: v.startWord,
            endWord: v.endWord,
            surfaceText: v.surfaceText,
            normalizedSurfaceText: v.normalizedSurfaceText,
            artifactClass: v.artifactClass,
            source: v.source,
            confidence: v.confidence,
            representations: List.unmodifiable(v.representations),
            diagnosticCodes: List.unmodifiable(v.diagnosticCodes),
          ),
        ),
      ),
    ),
  );
}
