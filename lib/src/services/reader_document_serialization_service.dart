import 'document_analysis_record.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/character_cast_registry.dart';
import '../models/dialogue_attribution.dart';
import '../models/document_preparation.dart';
import '../models/display_document.dart';
import '../models/document_voice_attribution.dart';
import '../models/position_map.dart';
import '../models/pronunciation_artifact.dart';
import '../models/radoc_audio_manifest.dart';
import '../models/reader_document.dart';
import '../models/speech_document.dart';
import 'prepared_document_snapshot.dart';
import 'radoc_audio_package.dart';
import 'reader_document_codec.dart';
import 'character_codec.dart';

typedef SavedPreparedRange = ({
  CanonicalPreparedRange range,
  Map<String, String> userVoiceAssignments,
});

class ReaderDocumentSerializationService {
  const ReaderDocumentSerializationService();

  static const formatId = 'read-aloud-document';
  static const formatVersion = 'radoc-v4';

  ReaderDocument deserializeFromJsonString(String source) =>
      decodeReaderDocument(source);
  static const fileExtension = '.radoc';

  /// Legacy v1–v4 JSON has no range index. Decode the existing monolithic
  /// snapshot off the caller isolate and expose its single saved range.
  Future<SavedPreparedRange> readLegacyRange(
    File file, {
    bool Function()? isCurrent,
  }) => _whileSavedRangeCurrent(
    isCurrent,
    () => _readLegacyRangeOnWorker(file.path),
  );

  Future<SavedPreparedRange> readLegacyRangeBytes(
    List<int> bytes, {
    bool Function()? isCurrent,
  }) => _whileSavedRangeCurrent(
    isCurrent,
    () => _readLegacyRangeOnWorker(null, bytes: bytes),
  );

  String serializeToJsonString(
    ReaderDocument document, {
    Map<String, String> userVoiceAssignments = const {},
    CharacterCastRegistry? characters,
    List<DocumentAnalysisRecord>? analysisRecords,
  }) {
    const encoder = JsonEncoder.withIndent('  ');
    final envelope = encodeEnvelope(document);
    if (analysisRecords != null) {
      envelope['analysisRecords'] = analysisRecords
          .map((r) => r.toJson())
          .toList();
    }
    if (characters != null) {
      envelope['characterCastRegistry'] = _characterCastRegistryToMap(
        characters,
      );
    }
    if (userVoiceAssignments.isNotEmpty) {
      envelope['userVoiceAssignments'] = validateReaderDocumentVoiceAssignments(
        userVoiceAssignments,
        document,
      );
    }
    return encoder.convert(envelope);
  }

  Future<File> writeToFile({
    required ReaderDocument document,
    required String outputPath,
    bool Function()? isCurrent,
    Map<String, String> userVoiceAssignments = const {},
    CharacterCastRegistry? characters,
    List<DocumentAnalysisRecord>? analysisRecords,
    String? sourcePath,
  }) async {
    await requirePreservedDocumentExportPath(
      outputPath,
      sourcePath: sourcePath,
    );
    final file = File(outputPath);
    await file.parent.create(recursive: true);
    final temporary = File(
      '$outputPath.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      final serialized = await _serializeDocumentOnWorker(
        document,
        Map.unmodifiable(userVoiceAssignments),
        characters,
        analysisRecords,
      );
      if (isCurrent != null && !isCurrent()) {
        throw StateError('Document export cancelled');
      }
      await temporary.writeAsString(serialized, flush: true);
      if (isCurrent != null && !isCurrent()) {
        throw StateError('Document export cancelled');
      }
      return await temporary.rename(outputPath);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  /// Explicit export work only. Call on a worker: merging derived graphs must
  /// never accumulate or re-analyse a growing book on the opening isolate.
  ReaderDocument combinePreparedRanges(
    List<DocumentPreparationPublication> ranges, {
    required String documentId,
  }) => _combinePreparedRanges(ranges, documentId, completeCheckpoint: true);

  /// Assemble complete saved-book input for explicit WAV export. The v5 index
  /// has global word coverage, but source and segment positions are local to
  /// each member.
  ReaderDocument combineCompleteBookRanges(
    List<CanonicalPreparationPublication> ranges, {
    required String documentId,
  }) => _combinePreparedRanges(
    ranges,
    documentId,
    completeCheckpoint: true,
    memberLocalCoordinates: true,
  );

  /// Compose the already verified members needed for one saved scene. Book
  /// members carry global word positions and member-local source and segment
  /// positions. The resulting planning graph has positions local to the span.
  ReaderDocument combineBookSceneRanges(
    List<DocumentPreparationPublication> ranges, {
    required String documentId,
  }) => _combinePreparedRanges(ranges, documentId, completeCheckpoint: false);

  ReaderDocument _combinePreparedRanges(
    List<DocumentPreparationPublication> ranges,
    String documentId, {
    required bool completeCheckpoint,
    bool memberLocalCoordinates = false,
  }) {
    if (ranges.isEmpty || completeCheckpoint && !ranges.last.isLast) {
      throw const FormatException('A complete checkpoint is required');
    }
    final first = ranges.first.fragment;
    final output = encodeEnvelope(first);
    final maps = ranges.map((p) => encodeEnvelope(p.fragment)).toList();
    var sourceEnd = 0;
    var wordEnd = 0;
    var segmentEnd = 0;
    var blockEnd = 0;
    var paragraphEnd = 0;
    final firstSequence = completeCheckpoint ? 1 : ranges.first.sequence;
    final firstWord = completeCheckpoint ? 0 : ranges.first.range.wordStart;
    final cast = <String, Map<String, Object?>>{};
    final redirects = <String, String>{};
    Map<String, Object?> graph(Map<String, Object?> m, String name) =>
        m[name] as Map<String, Object?>;
    List<Map<String, Object?>> rows(
      Map<String, Object?> m,
      String g,
      String k,
    ) => (graph(m, g)[k] as List).cast<Map<String, Object?>>();
    const lists = {
      'displayDocument': 'blocks',
      'speechDocument': 'segments',
      'positionMap': 'entries',
      'baseSpeechAnnotations': 'annotations',
      'dialogueAttributions': 'outcomes',
      'documentVoiceAttribution': 'ranges',
      'basePronunciationArtifacts': 'artifacts',
      'normalizedImportResult': 'diagnostics',
    };
    for (var index = 0; index < ranges.length; index++) {
      final publication = ranges[index];
      final r = publication.range;
      if (publication.sequence != firstSequence + index ||
          publication.request.effectiveSourceRevision !=
              ranges.first.request.effectiveSourceRevision ||
          (completeCheckpoint &&
              !memberLocalCoordinates &&
              (r.sourceStart != sourceEnd || r.segmentStart != segmentEnd)) ||
          (!completeCheckpoint && index > 0 && r.continuesWord) ||
          r.wordStart != firstWord + wordEnd ||
          r.sourceEnd < r.sourceStart ||
          r.wordEnd - r.wordStart != publication.fragment.wordCount ||
          r.segmentEnd - r.segmentStart !=
              publication.fragment.speechDocument.segments.length ||
          !publication.isPreparationReady) {
        throw const FormatException('Incomplete or unordered export coverage');
      }
      final m = maps[index];
      // These producer-local counters reset for each fragment. Their references
      // are contained within that fragment, unlike stable segment/cast IDs.
      for (final annotation in rows(
        m,
        'baseSpeechAnnotations',
        'annotations',
      )) {
        annotation['annotationId'] =
            'range${publication.sequence}:${annotation['annotationId']}';
      }
      for (final artifact in rows(
        m,
        'basePronunciationArtifacts',
        'artifacts',
      )) {
        artifact['artifactId'] =
            'range${publication.sequence}:${artifact['artifactId']}';
        for (final representation
            in (artifact['representations'] as List)
                .cast<Map<String, Object?>>()) {
          representation['representationId'] =
              'range${publication.sequence}:${representation['representationId']}';
        }
      }
      if (publication.fragment.speechDocument.normalizationVersion !=
              first.speechDocument.normalizationVersion ||
          publication.fragment.positionMap.mappingVersion !=
              first.positionMap.mappingVersion) {
        throw const FormatException('Incompatible export dependencies');
      }
      final blocks = rows(m, 'displayDocument', 'blocks');
      for (var i = 0; i < blocks.length; i++) {
        blocks[i]['ordinal'] = blockEnd + i;
      }
      blockEnd += blocks.length;
      final segments = rows(m, 'speechDocument', 'segments');
      var paragraphs = 0;
      for (var i = 0; i < segments.length; i++) {
        final segment = segments[i];
        segment['ordinal'] = segmentEnd + i;
        final localParagraph = segment['paragraphIndex'] as int;
        if (localParagraph + 1 > paragraphs) paragraphs = localParagraph + 1;
        segment['paragraphIndex'] = paragraphEnd + localParagraph;
      }
      paragraphEnd += paragraphs;
      for (final range in rows(m, 'documentVoiceAttribution', 'ranges')) {
        range['startWordIndex'] = (range['startWordIndex'] as int) + wordEnd;
        range['endWordIndex'] = (range['endWordIndex'] as int) + wordEnd;
      }
      for (final entry in rows(m, 'characterCastRegistry', 'entries')) {
        cast[entry['castId'] as String] = entry;
      }
      redirects.addAll(
        (graph(m, 'characterCastRegistry')['castIdRedirects'] as Map)
            .cast<String, String>(),
      );
      sourceEnd += r.sourceEnd - r.sourceStart;
      wordEnd += r.wordEnd - r.wordStart;
      segmentEnd += r.segmentEnd - r.segmentStart;
    }
    for (final item in lists.entries) {
      graph(output, item.key)[item.value] = [
        for (final m in maps) ...rows(m, item.key, item.value),
      ];
    }
    graph(output, 'displayDocument')['assets'] = {
      for (final m in maps)
        ...(graph(m, 'displayDocument')['assets'] as Map<String, Object?>),
    };
    final segments = rows(output, 'speechDocument', 'segments');
    graph(output, 'speechDocument')['totalWordCount'] = wordEnd;
    graph(output, 'speechDocument')['segmentIndexById'] = {
      for (var i = 0; i < segments.length; i++) segments[i]['segmentId']!: i,
    };
    String canonicalCast(String id) {
      final seen = <String>{};
      while (redirects.containsKey(id)) {
        if (!seen.add(id)) throw const FormatException('Cyclic cast redirect');
        id = redirects[id]!;
      }
      return id;
    }

    for (final range in rows(output, 'documentVoiceAttribution', 'ranges')) {
      range['castId'] = canonicalCast(range['castId'] as String);
    }
    graph(output, 'characterCastRegistry')['entries'] = [
      for (final entry in cast.entries)
        if (canonicalCast(entry.key) == entry.key) entry.value,
    ];
    graph(output, 'characterCastRegistry')['castIdRedirects'] = redirects;
    for (final name in [...lists.keys, 'characterCastRegistry']) {
      graph(output, name)['documentId'] = documentId;
    }
    graph(output, 'normalizedImportResult')['sourceFingerprint'] =
        'prepared-snapshot:${ranges.first.request.effectiveSourceRevision}';
    output['speakableText'] = ranges
        .map((p) => p.fragment.speakableText)
        .join('\n\n');
    output['displayHtml'] = ranges
        .map((p) => p.fragment.displayHtml)
        .join('\n');
    if (completeCheckpoint) {
      output['sourceDescription'] =
          'Complete prepared document ($sourceEnd source units)';
    }
    output['attachments'] = [
      for (final m in maps) ...(m['attachments'] as List),
    ];
    // Decode validates graph identity, unique speech IDs and exact word coverage
    // without invoking an importer, attribution or annotation inference.
    return decodeReaderDocument(jsonEncode(output));
  }

  /// Data-only encoding for the current [formatVersion]. Call on the existing
  /// preparation/persistence worker for large documents. Each call returns a
  /// fresh envelope; restoration validation and publication remain separate.
  /// Inspection artifacts omit PDF data before any base64 allocation occurs.
  Map<String, Object?> encodeEnvelope(
    ReaderDocument document, {
    bool includePdfData = true,
  }) {
    return <String, Object?>{
      'formatId': formatId,
      'formatVersion': formatVersion,
      'analysisRecords': document.analysisRecords
          .map((r) => r.toJson())
          .toList(),
      'title': document.title,
      'documentType': document.type.name,
      'presentation': document.presentation.name,
      if (includePdfData)
        'pdfDataBase64': document.pdfData == null
            ? null
            : base64Encode(document.pdfData!),
      'sourceDescription': document.sourceDescription,
      'displayHtml': document.displayHtml,
      'speakableText': document.speakableText,
      'normalizedImportResult': <String, Object?>{
        'documentId': document.normalizedImportResult.documentId,
        'sourceType': document.normalizedImportResult.sourceType,
        'bestAvailableTitle':
            document.normalizedImportResult.bestAvailableTitle,
        'sourceUri': document.normalizedImportResult.sourceUri?.toString(),
        'sourceFingerprint': document.normalizedImportResult.sourceFingerprint,
        'normalizationVersion':
            document.normalizedImportResult.normalizationVersion,
        'mappingVersion': document.normalizedImportResult.mappingVersion,
        'diagnostics': document.normalizedImportResult.diagnostics
            .map(
              (diagnostic) => <String, Object?>{
                'severity': diagnostic.severity.name,
                'code': diagnostic.code,
                'message': diagnostic.message,
                'relatedBlockId': diagnostic.relatedBlockId,
                'sourceLocator': diagnostic.sourceLocator,
              },
            )
            .toList(growable: false),
      },
      'displayDocument': _displayDocumentToMap(document.displayDocument),
      'speechDocument': _speechDocumentToMap(document.speechDocument),
      'positionMap': _positionMapToMap(document.positionMap),
      'baseSpeechAnnotations': document.baseSpeechAnnotations.toJson(
        includePerformanceIntents: true,
      ),
      'dialogueAttributions': _dialogueAttributionsToMap(
        document.dialogueAttributions,
      ),
      'characterCastRegistry': _characterCastRegistryToMap(
        document.characterCastRegistry,
      ),
      'documentVoiceAttribution': _documentVoiceAttributionToMap(
        document.documentVoiceAttribution,
      ),
      'basePronunciationArtifacts': _pronunciationArtifactsToMap(
        document.basePronunciationArtifacts,
      ),
      'attachments': document.attachments
          .map(
            (attachment) => <String, Object?>{
              'label': attachment.label,
              'type': attachment.type.name,
              'source': attachment.source,
            },
          )
          .toList(growable: false),
    };
  }

  Map<String, Object?> _displayDocumentToMap(DisplayDocument document) {
    return <String, Object?>{
      'documentId': document.documentId,
      'sourceType': document.sourceType,
      'sourceUri': document.sourceUri?.toString(),
      'title': document.title,
      'normalizationVersion': document.normalizationVersion,
      'metadata': document.metadata,
      'blocks': document.blocks
          .map(
            (block) => <String, Object?>{
              'blockId': block.blockId,
              'kind': block.kind.name,
              'ordinal': block.ordinal,
              'assetId': block.assetId,
              'parentBlockId': block.parentBlockId,
              'attributes': block.attributes,
              'inlines': block.inlines
                  .map(
                    (inline) => <String, Object?>{
                      'kind': inline.kind.name,
                      'text': inline.text,
                      'attributes': inline.attributes,
                    },
                  )
                  .toList(growable: false),
            },
          )
          .toList(growable: false),
      'assets': <String, Object?>{
        for (final entry in document.assets.entries)
          entry.key: <String, Object?>{
            'assetId': entry.value.assetId,
            'kind': entry.value.kind.name,
            'resolvedUri': entry.value.resolvedUri.toString(),
            'mimeType': entry.value.mimeType,
            'metadata': entry.value.metadata,
          },
      },
    };
  }

  Map<String, Object?> _speechDocumentToMap(SpeechDocument document) {
    return <String, Object?>{
      'documentId': document.documentId,
      'sourceType': document.sourceType,
      'languageTag': document.languageTag,
      'normalizationVersion': document.normalizationVersion,
      'totalWordCount': document.totalWordCount,
      'segmentIndexById': document.segmentIndexById,
      'segments': document.segments
          .map(
            (segment) => <String, Object?>{
              'segmentId': segment.segmentId,
              'blockId': segment.blockId,
              'ordinal': segment.ordinal,
              'paragraphIndex': segment.paragraphIndex,
              'sentenceIndex': segment.sentenceIndex,
              'normalizedText': segment.normalizedText,
              'wordCount': segment.wordCount,
              'sourceRange': segment.sourceRange == null
                  ? null
                  : <String, Object?>{
                      'startOffset': segment.sourceRange!.startOffset,
                      'endOffset': segment.sourceRange!.endOffset,
                      'coordinateSpace': segment.sourceRange!.coordinateSpace,
                    },
              'displayAnchor': segment.displayAnchor == null
                  ? null
                  : <String, Object?>{
                      'blockId': segment.displayAnchor!.blockId,
                      'startInlineOffset':
                          segment.displayAnchor!.startInlineOffset,
                      'endInlineOffset': segment.displayAnchor!.endInlineOffset,
                    },
              'wordSpans': segment.wordSpans
                  .map(
                    (span) => <String, Object?>{
                      'wordIndexWithinSegment': span.wordIndexWithinSegment,
                      'startUtf16': span.startUtf16,
                      'endUtf16': span.endUtf16,
                      'text': span.text,
                    },
                  )
                  .toList(growable: false),
            },
          )
          .toList(growable: false),
    };
  }

  Map<String, Object?> _positionMapToMap(PositionMap positionMap) {
    return <String, Object?>{
      'documentId': positionMap.documentId,
      'mappingVersion': positionMap.mappingVersion,
      'entries': positionMap.entries
          .map(
            (entry) => <String, Object?>{
              'entryId': entry.entryId,
              'displayBlockId': entry.displayBlockId,
              'speechSegmentId': entry.speechSegmentId,
              'displayStart': entry.displayStart,
              'displayEnd': entry.displayEnd,
              'speechStartWord': entry.speechStartWord,
              'speechEndWord': entry.speechEndWord,
              'confidence': entry.confidence,
              'recoveryAnchor': entry.recoveryAnchor == null
                  ? null
                  : <String, Object?>{
                      'exact': entry.recoveryAnchor!.exact,
                      'prefix': entry.recoveryAnchor!.prefix,
                      'suffix': entry.recoveryAnchor!.suffix,
                    },
              'sourceAnchor': _sourceAnchorToMap(entry.sourceAnchor),
            },
          )
          .toList(growable: false),
    };
  }

  Map<String, Object?>? _sourceAnchorToMap(SourceAnchor? sourceAnchor) {
    if (sourceAnchor == null) {
      return null;
    }
    return switch (sourceAnchor) {
      EpubSourceAnchor() => <String, Object?>{
        'kind': 'epub',
        'spineItemId': sourceAnchor.spineItemId,
        'cfi': sourceAnchor.cfi,
      },
      PdfSourceAnchor() => <String, Object?>{
        'kind': 'pdf',
        'pageIndex': sourceAnchor.pageIndex,
        'sourceBlockId': sourceAnchor.sourceBlockId,
      },
      HtmlSourceAnchor() => <String, Object?>{
        'kind': 'html',
        'cssSelector': sourceAnchor.cssSelector,
      },
    };
  }

  Map<String, Object?> _dialogueAttributionsToMap(
    DialogueAttributionSet attributions,
  ) {
    return <String, Object?>{
      'documentId': attributions.documentId,
      'attributionVersion': attributions.attributionVersion,
      'providerId': attributions.providerId,
      'providerVersion': attributions.providerVersion,
      'outcomes': attributions.outcomes
          .map(
            (outcome) => <String, Object?>{
              'attributionId': outcome.attributionId,
              'dialogueSpanId': outcome.dialogueSpanId,
              'resolution': outcome.resolution.name,
              'confidence': outcome.confidence,
              'provenance': outcome.provenance.name,
              'ruleUsed': outcome.ruleUsed.name,
              'evidenceSpan': outcome.evidenceSpan == null
                  ? null
                  : <String, Object?>{
                      'segmentId': outcome.evidenceSpan!.segmentId,
                      'startUtf16': outcome.evidenceSpan!.startUtf16,
                      'endUtf16': outcome.evidenceSpan!.endUtf16,
                      'text': outcome.evidenceSpan!.text,
                    },
              'speakerReference': outcome.speakerReference == null
                  ? null
                  : <String, Object?>{
                      'referenceId': outcome.speakerReference!.referenceId,
                      'displayLabel': outcome.speakerReference!.displayLabel,
                      'normalizedLabel':
                          outcome.speakerReference!.normalizedLabel,
                    },
            },
          )
          .toList(growable: false),
    };
  }

  Map<String, Object?> _characterCastRegistryToMap(
    CharacterCastRegistry registry,
  ) => {
    'documentId': registry.documentId,
    'registryVersion': registry.registryVersion,
    'castIdRedirects': registry.castIdRedirects,
    'entries': registry.entries.map(encodeCharacter).toList(),
  };

  Map<String, Object?> _documentVoiceAttributionToMap(
    DocumentVoiceAttributionSet attribution,
  ) {
    return <String, Object?>{
      'documentId': attribution.documentId,
      'attributionVersion': attribution.attributionVersion,
      'ranges': attribution.ranges
          .map(
            (range) => <String, Object?>{
              'rangeId': range.rangeId,
              'segmentIds': range.segmentIds,
              'startSegmentId': range.startSegmentId,
              'endSegmentId': range.endSegmentId,
              'startWordIndex': range.startWordIndex,
              'endWordIndex': range.endWordIndex,
              'castId': range.castId,
              'kind': range.kind.name,
              'dialogueSpanId': range.dialogueSpanId,
            },
          )
          .toList(growable: false),
    };
  }

  Map<String, Object?> _pronunciationArtifactsToMap(
    BasePronunciationArtifactSet artifacts,
  ) {
    return <String, Object?>{
      'documentId': artifacts.documentId,
      'artifactVersion': artifacts.artifactVersion,
      'normalizationVersion': artifacts.normalizationVersion,
      'pronunciationProfileId': artifacts.pronunciationProfileId,
      'artifacts': artifacts.artifacts
          .map(
            (artifact) => <String, Object?>{
              'artifactId': artifact.artifactId,
              'segmentId': artifact.segmentId,
              'startWord': artifact.startWord,
              'endWord': artifact.endWord,
              'surfaceText': artifact.surfaceText,
              'normalizedSurfaceText': artifact.normalizedSurfaceText,
              'artifactClass': artifact.artifactClass.name,
              'source': artifact.source.name,
              'confidence': artifact.confidence,
              'diagnosticCodes': artifact.diagnosticCodes,
              'representations': artifact.representations
                  .map(
                    (representation) => <String, Object?>{
                      'representationId': representation.representationId,
                      'representationType': representation.representationType,
                      'representationValue': representation.representationValue,
                      'accentFamily': representation.accentFamily,
                      'priority': representation.priority,
                      'context': representation.context.toMap(),
                    },
                  )
                  .toList(growable: false),
            },
          )
          .toList(growable: false),
    };
  }
}

Future<SavedPreparedRange> _readLegacyRangeOnWorker(
  String? path, {
  List<int>? bytes,
}) => Isolate.run(() {
  final input = bytes ?? File(path!).readAsBytesSync();
  final restored = decodeReaderDocumentWithPreferences(utf8.decode(input));
  final document = restored.document;
  return (
    range: CanonicalPreparedRange.fromFragment(
      sourceRevision: PreparedSourceRevision(
        'radoc-json:${sha256.convert(input)}',
      ),
      bounds: PreparedDocumentRange(
        sourceStart: 0,
        sourceEnd: document.speakableText.length,
        sourceUnit: 'radoc-spoken-utf16',
        wordStart: 0,
        wordEnd: document.wordCount,
        segmentStart: 0,
        segmentEnd: document.speechDocument.segments.length,
      ),
      fragment: document,
      coverage: (
        text: RangeCoverage.complete,
        analysis: RangeCoverage.unknown,
        audio: RangeCoverage.absent,
      ),
    ),
    userVoiceAssignments: restored.userVoiceAssignments,
  );
});

/// One demand lane for an already opened, indexed v5 book. The caller owns
/// [package] and must keep it alive until the admitted read drains. Package
/// materialization checks the exact manifest and member bytes on every demand.
class IndexedSavedPreparedRanges {
  IndexedSavedPreparedRanges(this.package, this.book);

  final RadocAudioPackage package;
  final RadocAudioBook book;
  PreparedSourceRevision get sourceRevision =>
      canonicalPreparedSourceRevision(book.manifest.sourceId);
  bool _reading = false;

  Future<SavedPreparedRange> readRange(
    int sequence, {
    PreparedSourceRevision? expectedSourceRevision,
    bool Function()? isCurrent,
    void Function(RadocPackageProgress)? onProgress,
    bool reuseMaterializedOpeningMember = false,
  }) async {
    if (_reading) throw StateError('A saved range read is already active.');
    final manifest = book.manifest;
    if (expectedSourceRevision != null &&
        expectedSourceRevision != sourceRevision) {
      throw const FormatException('Saved book source revision does not match.');
    }
    RangeError.checkValidIndex(sequence - 1, manifest.preparedRanges);
    final descriptor = manifest.preparedRanges[sequence - 1];
    _reading = true;
    try {
      return await _whileSavedRangeCurrent(isCurrent, () async {
        final path =
            reuseMaterializedOpeningMember &&
                sequence == 1 &&
                book.openingRangePath != null
            ? book.openingRangePath!
            : (await package.materializeMember(
                book,
                descriptor.member,
                isCurrent: isCurrent,
                onProgress: onProgress,
              )).path;
        _requireSavedRangeCurrent(isCurrent);
        return _readIndexedRangeOnWorker(path, descriptor, manifest);
      });
    } finally {
      _reading = false;
    }
  }
}

Future<SavedPreparedRange> _readIndexedRangeOnWorker(
  String path,
  RadocPreparedRange descriptor,
  RadocAudioManifest manifest,
) => Isolate.run(() {
  final restored = decodeReaderDocumentWithPreferences(
    File(path).readAsStringSync(),
  );
  final document = restored.document;
  return (
    range: CanonicalPreparedRange.fromFragment(
      sourceRevision: canonicalPreparedSourceRevision(manifest.sourceId),
      bounds: PreparedDocumentRange(
        // V5 only indexes global words. Name the member's source coordinate
        // space separately and keep its segment offsets local to the member.
        sourceStart: 0,
        sourceEnd: document.speakableText.length,
        sourceUnit: 'radoc-member-spoken-utf16:${descriptor.member}',
        sourceLocator: descriptor.sourceLocator ?? descriptor.member,
        wordStart: descriptor.startWord,
        wordEnd: descriptor.endWord,
        segmentStart: 0,
        segmentEnd: document.speechDocument.segments.length,
        continuesParagraph: descriptor.continuesParagraph,
        continuesWord: descriptor.continuesWord,
      ),
      fragment: document,
      coverage: (
        text: RangeCoverage.complete,
        analysis: RangeCoverage.unknown,
        // An index reference alone has no verified audio coverage.
        audio:
            manifest.scenes.any(
              (scene) =>
                  scene.startWord < descriptor.endWord &&
                  descriptor.startWord < scene.endWord,
            )
            ? RangeCoverage.unknown
            : RangeCoverage.absent,
      ),
    ),
    userVoiceAssignments: restored.userVoiceAssignments,
  );
});

Future<T> _whileSavedRangeCurrent<T>(
  bool Function()? isCurrent,
  Future<T> Function() read,
) async {
  _requireSavedRangeCurrent(isCurrent);
  try {
    final result = await read();
    _requireSavedRangeCurrent(isCurrent);
    return result;
  } catch (_) {
    _requireSavedRangeCurrent(isCurrent);
    rethrow;
  }
}

void _requireSavedRangeCurrent(bool Function()? isCurrent) {
  if (isCurrent?.call() == false) throw const RadocPackageCancelled();
}

// Keep closures outside async scopes containing UI cancellation callbacks.
Future<String> _serializeDocumentOnWorker(
  ReaderDocument document,
  Map<String, String> userVoiceAssignments,
  CharacterCastRegistry? characters,
  List<DocumentAnalysisRecord>? analysisRecords,
) => Isolate.run(
  () => const ReaderDocumentSerializationService().serializeToJsonString(
    document,
    userVoiceAssignments: userVoiceAssignments,
    characters: characters,
    analysisRecords: analysisRecords,
  ),
);

/// Resolve an existing destination parent so directory symlinks cannot alias
/// original inputs or checkpoint files. Rename replaces a final symlink rather
/// than following it; the parent is the relevant publication destination.
Future<void> requirePreservedDocumentExportPath(
  String outputPath, {
  String? sourcePath,
  String? checkpointRoot,
}) async {
  Future<String> destination(String path) async {
    final absolute = p.normalize(p.absolute(path));
    try {
      final parent = await Directory(
        p.dirname(absolute),
      ).resolveSymbolicLinks();
      return p.join(parent, p.basename(absolute));
    } on FileSystemException {
      return absolute;
    }
  }

  final output = await destination(outputPath);
  if (sourcePath != null) {
    var source = await destination(sourcePath);
    try {
      source = await File(sourcePath).resolveSymbolicLinks();
    } on FileSystemException {
      // A source may have been moved since its complete checkpoint was made.
    }
    if (output == source || output == await destination(sourcePath)) {
      throw ArgumentError('Export must preserve the original source');
    }
  }
  if (checkpointRoot != null) {
    final root = await Directory(checkpointRoot).resolveSymbolicLinks();
    if (output == root || p.isWithin(root, output)) {
      throw ArgumentError('Export must preserve checkpoint files');
    }
  }
}
