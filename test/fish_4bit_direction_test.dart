import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/chunk_plan.dart';
import 'package:read_aloud/src/models/engine_capability.dart';
import 'package:read_aloud/src/models/narration_state.dart';
import 'package:read_aloud/src/models/pronunciation_artifact.dart';
import 'package:read_aloud/src/models/reader_document.dart';
import 'package:read_aloud/src/models/speech_annotation.dart';
import 'package:read_aloud/src/models/voice_session_realization.dart';
import 'package:read_aloud/src/services/chunk_planner_service.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/fish_service_client.dart';
import 'package:read_aloud/src/services/kokoro_pronunciation_translation_service.dart';
import 'package:read_aloud/src/services/mlx_voice_library.dart';
import 'package:read_aloud/src/services/reader_document_serialization_service.dart';
import 'package:read_aloud/src/services/voice_session_realization_service.dart';

const _voiceAssignment = 'cast_narrator';
const _pronunciationId = 'v02-name-pronunciation';
const _pronunciationContext = SpeechAdjustmentContext.content(
  'v02:authored-name-pronunciation',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = _readJson('test/fixtures/v02_fish_direction.json');
  final engineId = fixture['engineId'] as String;
  final voiceId = fixture['voiceId'] as String;
  final modelId = fixture['modelId'] as String;
  final modelRevision = fixture['modelRevision'] as String;
  final capability = const EngineCapabilityRegistry().lookup(
    engineId: engineId,
    platformFamily: 'macos',
    modelId: modelId,
    modelRevision: modelRevision,
  );

  setUpAll(MlxVoiceLibrary.load);

  test('fixture pins the 4-bit checkpoint and selected reference metadata', () {
    final model = _readJson('assets/fish_drama_models.json')[engineId] as Map;
    expect(model['bits'], 4);
    expect(model['repo'], modelId);
    expect(model['revision'], modelRevision);
    expect(sharedNativeRuntimeFor(engineId), fixture['runtime']);

    final source = _readJson('test/fixtures/${fixture['sourceFixture']}');
    expect(
      (source['turns'] as List).singleWhere(
        (turn) =>
            turn['speaker'] == fixture['speaker'] &&
            turn['delivery'] == 'whispered',
      )['voice'],
      voiceId,
    );
    final reference = MlxVoiceLibrary.voice(voiceId).rawValue;
    expect(reference['sha256'], fixture['referenceSha256']);
    final transcript = reference['referenceText'] as String;
    expect(
      sha256.convert(utf8.encode(transcript)).toString(),
      fixture['referenceTranscriptSha256'],
    );

    expect(capability.supportsNativeScenes, isFalse);
    expect(
      capability.supportsDirectRepresentation('inline_delivery_cue'),
      isFalse,
    );
    expect(capability.supportsDirectRepresentation('phoneme_string'), isFalse);
    expect(capability.supportsApproximation('normalized_spoken_text'), isTrue);
  });

  test('neutral and directed use the same words and reference selection', () {
    final neutral = _prepare(_document(fixture), capability, voiceId);
    expect(neutral.realization.performanceIntents, isEmpty);
    expect(neutral.realization.emphasisIntents, isEmpty);
    expect(neutral.translated.speakText, fixture['expectedPayload']);

    for (final delivery in [DeliveryIntent.whispered, DeliveryIntent.shouted]) {
      final directed = _prepare(
        _document(fixture, delivery),
        capability,
        voiceId,
      );
      final intents = directed.realization.performanceIntents;
      expect(intents.map((intent) => intent.annotation.deliveryIntent), [
        delivery,
        null,
      ]);
      expect(intents.last.annotation.inflectionIntent, InflectionIntent.rising);
      expect(
        intents.map((intent) => intent.engineTreatment),
        everyElement('unsupported'),
      );
      expect(
        intents.map((intent) => intent.fallback),
        everyElement('engine_default'),
      );

      final emphasis = directed.realization.emphasisIntents.single;
      expect(emphasis.startWord, fixture['emphasisWord']);
      expect(emphasis.engineTreatment, 'deferred');
      expect(emphasis.diagnosticCodes, contains('emphasis.intent.deferred'));
      expect(directed.chunk.speakText, fixture['text']);
      expect(directed.chunk.voiceId, neutral.chunk.voiceId);
      expect(directed.chunk.startWordIndex, 0);
      expect(directed.chunk.endWordIndex, (fixture['words'] as List).length);
      expect(directed.translated.speakText, neutral.translated.speakText);
      final pronunciation = directed.translated.pronunciationArtifacts
          .singleWhere((artifact) => artifact.artifactId == _pronunciationId);
      expect(
        pronunciation.translationOutcome,
        KokoroPronunciationTranslationOutcome.approximated,
      );
      expect(pronunciation.representationValue, fixture['spokenForm']);
    }
  });

  test(
    'portable prepared file reopens with intent and pronunciation intact',
    () async {
      final document = _document(fixture, DeliveryIntent.whispered);
      final directory = await Directory.systemTemp.createTemp(
        'v02-fish-direction-',
      );
      addTearDown(() => directory.delete(recursive: true));
      const serialization = ReaderDocumentSerializationService();
      final file = await serialization.writeToFile(
        document: document,
        outputPath: '${directory.path}/direction.radoc',
        userVoiceAssignments: {_voiceAssignment: voiceId},
      );
      final portableFile = await file.rename(
        '${directory.path}/reopened.radoc',
      );
      final reopened = await serialization.readLegacyRange(portableFile);
      expect(reopened.userVoiceAssignments, {_voiceAssignment: voiceId});
      final savedVoiceId = reopened.userVoiceAssignments[_voiceAssignment]!;
      expect(
        MlxVoiceLibrary.voice(savedVoiceId).rawValue['sha256'],
        fixture['referenceSha256'],
      );

      final restored = reopened.range.fragment;
      expect(restored.speakableText, fixture['text']);
      expect(
        restored.speechDocument.segments.single.wordSpans.map(
          (span) => span.text,
        ),
        fixture['words'],
      );
      expect(
        restored.baseSpeechAnnotations.toJson(includePerformanceIntents: true),
        document.baseSpeechAnnotations.toJson(includePerformanceIntents: true),
      );
      final pronunciation = restored.basePronunciationArtifacts.artifacts
          .singleWhere((artifact) => artifact.artifactId == _pronunciationId);
      expect(pronunciation.source, PronunciationArtifactSource.userOverride);
      expect(pronunciation.startWord, fixture['pronunciationWord']);
      expect(pronunciation.endWord, pronunciation.startWord + 1);
      expect(
        pronunciation.representations.single.context.toMap(),
        _pronunciationContext.toMap(),
      );
      expect(
        pronunciation.representations.single.representationValue,
        fixture['spokenForm'],
      );
      expect(
        _prepare(restored, capability, savedVoiceId).translated.speakText,
        fixture['expectedPayload'],
      );
    },
  );
}

Map<String, dynamic> _readJson(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

ReaderDocument _document(
  Map<String, dynamic> fixture, [
  DeliveryIntent? delivery,
]) {
  final source = DocumentImportService().importPastedText(
    fixture['text'] as String,
  );
  final segment = source.speechDocument.segments.single;
  final emphasis = fixture['emphasisWord'] as int;
  final inflection = fixture['inflectionWord'] as int;
  final name = fixture['pronunciationWord'] as int;
  final annotations = source.baseSpeechAnnotations;
  final pronunciation = source.basePronunciationArtifacts;
  return ReaderDocument.fromNormalized(
    title: source.title,
    type: source.type,
    normalizedImportResult: source.normalizedImportResult,
    dialogueAttributions: source.dialogueAttributions,
    characterCastRegistry: source.characterCastRegistry,
    documentVoiceAttribution: source.documentVoiceAttribution,
    baseSpeechAnnotations: BaseSpeechAnnotationSet(
      documentId: annotations.documentId,
      annotationVersion: annotations.annotationVersion,
      annotations: [
        ...annotations.annotations,
        if (delivery != null) ...[
          SpeechAnnotation(
            annotationId: 'v02-delivery',
            segmentId: segment.segmentId,
            kind: SpeechAnnotationKind.deliveryIntent,
            startWord: 0,
            endWord: segment.wordCount,
            confidence: 1,
            source: SpeechAnnotationSource.explicitSourceMetadata,
            deliveryIntent: delivery,
          ),
          SpeechAnnotation(
            annotationId: 'v02-inflection',
            segmentId: segment.segmentId,
            kind: SpeechAnnotationKind.inflectionIntent,
            startWord: inflection,
            endWord: inflection + 1,
            confidence: 1,
            source: SpeechAnnotationSource.explicitSourceMetadata,
            inflectionIntent: InflectionIntent.rising,
          ),
          SpeechAnnotation(
            annotationId: 'v02-emphasis',
            segmentId: segment.segmentId,
            kind: SpeechAnnotationKind.emphasisCandidate,
            startWord: emphasis,
            endWord: emphasis + 1,
            confidence: 1,
            source: SpeechAnnotationSource.explicitSourceMetadata,
          ),
        ],
      ],
    ),
    basePronunciationArtifacts: BasePronunciationArtifactSet(
      documentId: pronunciation.documentId,
      artifactVersion: pronunciation.artifactVersion,
      normalizationVersion: pronunciation.normalizationVersion,
      pronunciationProfileId: pronunciation.pronunciationProfileId,
      artifacts: [
        ...pronunciation.artifacts.where(
          (artifact) => artifact.startWord != name,
        ),
        PronunciationArtifact(
          artifactId: _pronunciationId,
          segmentId: segment.segmentId,
          startWord: name,
          endWord: name + 1,
          surfaceText: 'Niamh',
          normalizedSurfaceText: 'niamh',
          artifactClass: PronunciationArtifactClass.resolvedLexicalCase,
          source: PronunciationArtifactSource.userOverride,
          confidence: 1,
          representations: [
            PronunciationRepresentation(
              representationId: 'v02-spoken-form',
              representationType: 'normalized_spoken_text',
              representationValue: fixture['spokenForm'] as String,
              priority: 1000,
              context: _pronunciationContext,
            ),
          ],
        ),
      ],
    ),
  );
}

({
  VoiceSessionRealization realization,
  ChunkSpec chunk,
  KokoroTranslatedChunk translated,
})
_prepare(
  ReaderDocument document,
  EngineCapabilityProfile capability,
  String voiceId,
) {
  final segmentId = document.speechDocument.segments.single.segmentId;
  final realization = const VoiceSessionRealizationService().realize(
    VoiceSessionRealizationInput(
      speechDocument: document.speechDocument,
      baseAnnotations: document.baseSpeechAnnotations,
      basePronunciationArtifacts: document.basePronunciationArtifacts,
      startSegmentId: segmentId,
      voiceId: voiceId,
      engineId: capability.engineId,
      rate: 1,
      narrationState: NarrationState.initial(),
    ),
  );
  final chunk = const ChunkPlannerService()
      .plan(
        ChunkPlannerInput(
          speechDocument: document.speechDocument,
          baseAnnotations: document.baseSpeechAnnotations,
          ttsArtifactSet: realization.ttsArtifactSet,
          startSegmentId: segmentId,
          voiceId: voiceId,
          rate: 1,
          engineId: capability.engineId,
          engineVersion: capability.modelRevision,
        ),
      )
      .chunks
      .single;
  final translated = const KokoroPronunciationTranslationService().translate(
    chunkId: chunk.chunkId,
    segments: chunk.ttsSegments,
    capabilityProfile: capability,
  );
  return (realization: realization, chunk: chunk, translated: translated);
}
