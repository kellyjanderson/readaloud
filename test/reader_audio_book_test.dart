import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:read_aloud/src/app.dart';
import 'package:read_aloud/src/models/document_preparation.dart';
import 'package:read_aloud/src/models/character.dart';
import 'package:read_aloud/src/models/reader_operation.dart';
import 'package:read_aloud/src/models/character_cast_registry.dart';
import 'package:read_aloud/src/models/voice_profile.dart';
import 'package:read_aloud/src/models/native_speech_turn.dart';
import 'package:read_aloud/src/models/prepared_voice_binding.dart';
import 'package:read_aloud/src/models/chunk_plan.dart';
import 'package:read_aloud/src/models/reader_document.dart';
import 'package:read_aloud/src/models/speech_annotation.dart';
import 'package:read_aloud/src/models/spoken_chunk_record.dart';
import 'package:read_aloud/src/services/base_speech_annotation_inference_service.dart';
import 'package:read_aloud/src/services/document_preparation_supervisor.dart';
import 'package:read_aloud/src/services/reader_document_repository.dart';
import 'package:read_aloud/src/services/playback_instrumentation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import 'package:read_aloud/src/controllers/reader_controller.dart';
import 'package:read_aloud/src/models/radoc_audio_manifest.dart';
import 'package:read_aloud/src/services/audio_artifact_store.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/modernbooknlp_analysis.dart';
import 'package:read_aloud/src/services/prepared_document_snapshot.dart';
import 'package:read_aloud/src/services/radoc_audio_package.dart';
import 'package:read_aloud/src/services/reader_document_serialization_service.dart';
import 'package:read_aloud/src/services/tts_engine.dart';
import 'package:read_aloud/src/services/speech_audio_packet.dart';
import 'package:read_aloud/src/services/rendered_scene_repository.dart';
import 'package:read_aloud/src/services/synthesis_boundary_policy.dart';
import 'package:read_aloud/src/services/speech_planning_supervisor.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late _OfflineEngine engine;
  late ReaderController controller;
  late RenderedSceneRepository repository;
  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('read_aloud/document_access'),
          (call) async {
            if (call.method == 'createRadocExportStage') {
              return (await Directory.systemTemp.createTemp(
                'radoc-platform-stage-',
              )).path;
            }
            throw MissingPluginException();
          },
        );
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('reader-book-');
    engine = _OfflineEngine();
    repository = RenderedSceneRepository(Directory('${temp.path}/durable'));
    controller = ReaderController(
      ttsEngine: engine,
      deferInitialSynthesis: true,
      enablePlatformIntakeChannels: false,
      renderedSceneRepository: repository,
    );
    await controller.initialize();
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('read_aloud/document_access'),
          null,
        );
    await controller.shutdownPreparation();
    controller.dispose();
    await temp.delete(recursive: true);
  });
  Future<File> fixture({
    bool secondAudio = true,
    bool staleDirections = false,
    bool lateCharacter = false,
    bool paragraphBreak = false,
    bool changedSource = false,
    bool middleGap = false,
    bool crossingScene = false,
    bool ambiguousJoin = false,
    bool historicalEndInsideSegment = false,
    String? publishedEngine,
    String publishedNarrator = 'published',
    int? savedPrefixScenes,
  }) async {
    final service = RadocAudioPackage();
    final members = <String, File>{};
    final ranges = <RadocPreparedRange>[];
    final scenes = <RadocAudioScene>[];
    final texts = savedPrefixScenes == null
        ? [
            paragraphBreak ? 'Stay.\n\nClose.' : 'Stay close.',
            'Wait here.',
            if (middleGap || crossingScene) 'Keep quiet.',
            if (crossingScene) 'Stay still.',
          ]
        : [
            'Stay close.',
            ...List.filled(savedPrefixScenes - 1, 'Keep quiet.'),
            'Wait here.',
          ];
    final importer = DocumentImportService();
    var sourceStart = 0;
    for (var i = 0; i < texts.length; i++) {
      final doc = crossingScene
          ? importer.importTextFragment(
              text: texts[i],
              title: 'Crossing book',
              sessionId: 'synthetic-crossing',
              sourceStart: sourceStart,
            )
          : importer.importPastedText(middleGap ? texts.join(' ') : texts[i]);
      sourceStart += texts[i].length + 1;
      final name = 'prepared/$i.json';
      if (!middleGap || i == 0) {
        members[name] = await const ReaderDocumentSerializationService()
            .writeToFile(
              document: doc,
              outputPath: '${temp.path}/$i.json',
              characters: i != 1 || !lateCharacter
                  ? null
                  : CharacterCastRegistry(
                      documentId: doc.displayDocument.documentId,
                      registryVersion:
                          doc.characterCastRegistry.registryVersion,
                      entries: [
                        ...doc.characterCastRegistry.entries,
                        CastEntry(
                          castId: 'late-mara',
                          roleKind: CastEntryRoleKind.character,
                          displayLabel: 'Mara',
                          confidence: 1,
                          provenance: CastEntryProvenance.sourceMetadata,
                          characterState: CharacterState(
                            explicitGender: GenderEvidence(
                              value: CharacterGenderIdentityLabel.female,
                            ),
                            selectedVoice: const VoiceSelection(
                              mode: VoiceSelectionMode.explicit,
                              voiceId: 'other',
                              revision: 2,
                            ),
                          ),
                        ),
                      ],
                    ),
            );
        ranges.add(
          RadocPreparedRange(
            member: name,
            startWord: middleGap ? 0 : i * 2,
            endWord: middleGap ? 6 : i * 2 + 2,
            continuesWord: ambiguousJoin && i == 2,
          ),
        );
      }
      if (i == 1 && (!secondAudio || middleGap)) continue;
      if (i == savedPrefixScenes) continue;
      if (crossingScene && i == 2) continue;
      final audio = 'audio/$i.wav';
      members[audio] = await File(
        '${temp.path}/$i.wav',
      ).writeAsBytes(_wav(sample: crossingScene ? i + 1 : 0));
      final crosses = crossingScene && i == 1;
      final text = crosses ? '${texts[i]} ${texts[i + 1]}' : texts[i];
      final checkSource = crossingScene ? crosses : i == 0;
      final dependencies = <String, dynamic>{
        'text': text,
        'rate': 1.0,
        if (staleDirections && checkSource)
          'raw': {
            'canonicalDirections': [
              {'delivery': 'whispered'},
            ],
          },
      };
      scenes.add(
        RadocAudioScene(
          sceneId: 'scene-$i',
          startWord: i * 2,
          endWord: historicalEndInsideSegment && i == 0
              ? 1
              : i * 2 + (crosses ? 4 : 2),
          audioMember: audio,
          dependencyDigest: artifactIdentity(dependencies),
          dependencies: dependencies,
          provenance: {
            'text': changedSource && checkSource
                ? (crosses ? 'Wait here. Keep moving.' : 'Go close.')
                : text.replaceAll(RegExp(r'\s+'), ' '),
            'startOffset': 0,
          },
          sampleRate: 24000,
          channels: 1,
          frameCount: 240,
        ),
      );
    }
    final file = File('${temp.path}/book.radoc');
    await service.export(
      destination: file,
      manifest: RadocAudioManifest(
        documentId: 'book',
        sourceId: 'source',
        preparationComplete: true,
        totalWords: texts.length * 2,
        preparedRanges: ranges,
        analysisMembers: [],
        scenes: scenes,
        intent: {
          'engineId': ?publishedEngine,
          'defaultVoiceId': publishedNarrator,
          'multiVoice': true,
          'rate': 1.0,
          'voices': [
            {
              'id': publishedNarrator,
              'label': 'Published voice',
              'locale': 'en-US',
            },
            {'id': 'other', 'label': 'Other voice', 'locale': 'en-US'},
          ],
        },
      ),
      members: members,
    );
    await service.dispose();
    return file;
  }

  test(
    'unknown packet duration retains the initial parent source anchor',
    () async {
      await controller.importFilePaths([(await fixture()).path]);
      await controller.startPlayback();
      engine.onProgress!(
        const TtsProgressUpdate(
          startOffset: 0,
          endOffset: 2,
          word: 'Go',
          documentId: 'book',
          chunkId: 'scene-0',
          wordStartIndex: 0,
          wordEndIndex: 1,
          voiceId: 'published',
          rate: 1,
        ),
      );
      final pending = controller.spokenChunkRecords.single;
      expect(pending.startWordIndex, 0);
      expect(pending.audioDuration, Duration.zero);
      expect(pending.completed, false);
      engine.onProgress!(
        const TtsProgressUpdate(
          startOffset: 3,
          endOffset: 7,
          word: 'now',
          documentId: 'book',
          chunkId: 'scene-0',
          wordStartIndex: 1,
          wordEndIndex: 2,
          chunkAudioDuration: Duration(seconds: 1),
          elapsedInChunk: Duration(milliseconds: 900),
          voiceId: 'published',
          rate: 1,
        ),
      );
      final known = controller.spokenChunkRecords.single;
      expect(known.startWordIndex, 0);
      expect(known.endWordIndex, 2);
      expect(known.audioDuration, const Duration(seconds: 1));
    },
  );
  testWidgets(
    'idle app launch leaves model loading deferred when an offline book is opened',
    (tester) async {
      final book = (await tester.runAsync(fixture))!;
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(engine.modelCalls, 0);
      expect(engine.modelPreparations, 0);
      expect(controller.engineSession.phase.name, 'deferred');
      expect(find.textContaining('Preparing speech'), findsNothing);

      await tester.runAsync(() async {
        await controller.importFilePaths([book.path], surfaceErrors: true);
        await controller.startPlayback();
        final first = engine.requests.single;
        final cancellation = Completer<void>();
        final last = await first.continuation!.next(
          first.rangeSequence,
          cancellation.future,
        );
        expect(last?.startWordIndex, 2);
        expect(
          await last!.continuation!.next(
            last.rangeSequence,
            cancellation.future,
          ),
          isNull,
        );
        last.onRangeActive!();
        engine.onProgress!(
          TtsProgressUpdate(
            startOffset: 5,
            endOffset: 10,
            word: 'here.',
            documentId: last.documentId,
            chunkId: last.sceneId,
            wordStartIndex: 3,
            wordEndIndex: 4,
          ),
        );
        engine.onComplete!();
      });
      await tester.pumpAndSettle();
      expect(controller.playbackState.name, 'completed');
      expect(find.bySemanticsLabel('Play'), findsOneWidget);
      expect(engine.modelCalls, 0);
      expect(engine.modelPreparations, 0);
      expect(controller.startupError, isNull);
      expect(find.text('Retry speech'), findsNothing);
      expect(find.textContaining('No installed model'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('remembered text stays idle until explicit Play', (tester) async {
    const previousText = 'The previous source has no recorded audio.';
    final previous = File('${temp.path}/previous.txt')
      ..writeAsStringSync(previousText);
    SharedPreferences.setMockInitialValues({
      'reader.lastOpenedDocumentPath': previous.path,
      'reader.ttsEngineId': 'fish_drama3_8bit',
      'reader.chapterAnalysisEnabled': true,
    });
    final restoredEngine = _OfflineEngine();
    final restored = _RestoreTrackingController(restoredEngine);
    addTearDown(restored.dispose);
    Future<void> pumpUntil(bool Function() ready) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline) && !ready()) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(ready(), isTrue);
    }

    await tester.pumpWidget(ReadAloudApp(controller: restored));
    await pumpUntil(() => restored.restored);
    expect(
      restored.document.speakableText,
      previousText,
      reason:
          'Current title: ${restored.document.title}. '
          'Importing: ${restored.isImporting}. Status: ${restored.statusMessage}.',
    );
    await tester.pumpAndSettle();
    expect(restoredEngine.modelCalls, 0);

    final synthesizing = restored.startPlayback();
    await pumpUntil(() => restored.startupError != null);
    await synthesizing;
    await tester.pumpAndSettle();
    expect(restoredEngine.modelCalls, 1);
    expect(restored.startupError, contains('No installed model'));
    expect(find.text('Retry speech'), findsOneWidget);
    var drained = false;
    final shutdown = restored.shutdownPreparation().then((_) => drained = true);
    await pumpUntil(() => drained);
    await shutdown;
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'earlier explicit warmup cannot replace the opened book status',
    () async {
      final book = await fixture();
      final previous = await File(
        '${temp.path}/explicit.txt',
      ).writeAsString('This explicit launch input needs synthesis.');
      await controller.importFilePaths([previous.path]);
      final preparing = engine.holdModelPreparation();
      final warmup = controller.completeInitialIntake();
      await preparing.started.future;
      try {
        await controller.importOpenedUris([book.uri]);
        await controller.startPlayback();
        expect(engine.requests, hasLength(1));
        expect(controller.isPlaying, isTrue);
      } finally {
        preparing.finish.complete();
        await warmup;
      }
      expect(controller.startupError, isNull);
      expect(controller.speechResourceProgress, isNull);
      expect(controller.engineSession.phase.name, 'deferred');
      expect(controller.selectedVoice?.id, 'published');
      final modelFailure = controller.feedbackOperations.singleWhere(
        (p) => p.ownerKind == OperationOwnerKind.model,
      );
      expect(modelFailure.state, OperationState.failed);
      expect(modelFailure.readerBlocking, isFalse);
      expect(controller.isPlaying, isTrue);
    },
  );

  test('book render captures its own narrator after earlier warmup', () async {
    engine
      ..renderAvailable = true
      ..previousNarratorFirst = true;
    await controller.loadDocument(
      DocumentImportService().importPastedText('Previous source.'),
    );
    final old = engine.holdModelPreparation(fails: false);
    final warmup = controller.completeInitialIntake();
    await old.started.future;
    final missingAudio = await fixture(secondAudio: false);
    await controller.importOpenedUris([missingAudio.uri]);
    await controller.startPlayback();
    final first = engine.requests.single;
    final current = engine.holdModelPreparation(fails: false);
    final rendering = first.continuation!.next(0, Completer<void>().future);
    try {
      await _until(
        () =>
            controller.statusMessage?.contains('This passage needs audio') ==
            true,
      );
      expect(engine.modelCalls, 1);
      expect(engine.selectedVoices, ['other']);
      old.finish.complete();
      await current.started.future.timeout(const Duration(seconds: 5));
      expect(
        controller.feedbackOperations
            .singleWhere(
              (op) =>
                  op.ownerKind == OperationOwnerKind.model &&
                  op.state == OperationState.running,
            )
            .readerBlocking,
        isTrue,
      );
      expect(controller.selectedVoice?.id, 'published');
      expect(engine.selectedVoices, ['other', 'published']);
    } finally {
      if (!old.finish.isCompleted) old.finish.complete();
      current.finish.complete();
      await warmup;
      await rendering;
    }
    expect(engine.exports.single.chunkPlan!.chunks.single.voiceId, 'published');
  });

  test('Play during offline book intake waits for verified audio', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final book = await fixture();
    final checking = Completer<void>();
    final release = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('read_aloud/document_access'),
          (call) async {
            if (call.method == 'createPersistentRestoreToken' &&
                !checking.isCompleted) {
              checking.complete();
              await release.future;
            }
            throw MissingPluginException();
          },
        );
    final opening = controller.importFilePaths([
      book.path,
    ], surfaceErrors: true);
    try {
      await checking.future.timeout(const Duration(seconds: 5));
      await controller.startPlayback();
      expect(engine.modelCalls, 0);
      expect(engine.modelPreparations, 0);
      expect(controller.hasPendingPlaybackIntent, isTrue);
      expect(engine.requests, isEmpty);
    } finally {
      release.complete();
      await opening;
    }
    await _until(() => engine.requests.isNotEmpty);
    expect(engine.requests.single.startWordIndex, 0);
    expect(engine.modelCalls, 0);
    expect(engine.modelPreparations, 0);
    expect(controller.startupError, isNull);
  });

  test('a Kokoro book plays saved ranges without a model', () async {
    final book = await fixture(
      publishedEngine: 'kokoro',
      publishedNarrator: 'af_bella',
    );
    await controller.importFilePaths([book.path]);
    await controller.completeInitialIntake();
    expect(
      controller.hasPublishedAudio,
      isTrue,
      reason: controller.statusMessage,
    );
    await controller.startPlayback();
    final first = engine.requests.single;
    expect(first.startWordIndex, 0);
    expect(await File(first.audioPath).readAsBytes(), _wav());
    final canceled = Completer<void>();
    final second = await first.continuation!.next(
      first.rangeSequence,
      canceled.future,
    );
    expect(second!.startWordIndex, 2);
    expect(await File(second.audioPath).readAsBytes(), _wav());
    expect(
      await second.continuation!.next(second.rangeSequence, canceled.future),
      isNull,
    );
    expect(engine.modelCalls, 0);
    expect(engine.modelPreparations, 0);
    expect(engine.exports, isEmpty);
  });

  test(
    'copied complete book opens, advances and republishes without models',
    () async {
      final original = await fixture();
      final copied = await original.copy('${temp.path}/copied.radoc');
      await original.delete();
      await controller.importFilePaths([copied.path]);
      final openingOperation = controller.feedbackOperations.singleWhere(
        (p) => p.scope == 'Open audio book',
      );
      expect(openingOperation.state, OperationState.succeeded);
      expect(
        controller.hasPublishedAudio,
        true,
        reason: controller.statusMessage,
      );
      expect(controller.document.speakableText, 'Stay close.');
      await controller.completeInitialIntake();
      await controller.startPlayback();
      expect(engine.modelCalls, 0);
      expect(engine.requests, hasLength(1), reason: controller.statusMessage);
      final first = engine.requests.single;
      expect(await File(first.audioPath).exists(), true);
      expect(controller.isPlaying, true);
      final canceled = Completer<void>();
      final next = await first.continuation!.next(
        first.rangeSequence,
        canceled.future,
      );
      expect(next!.startWordIndex, 2);
      next.onRangeActive!();
      expect(controller.document.speakableText, 'Wait here.');
      expect(
        await next.continuation!.next(next.rangeSequence, canceled.future),
        isNull,
      );
      final output = await controller.exportDocumentToPath(
        '${temp.path}/published.radoc',
      );
      expect(
        controller.feedbackOperations
            .where((p) => p.scope == 'Save audio book')
            .single
            .state,
        OperationState.succeeded,
      );
      expect(
        controller.feedbackOperations.where(
          (p) => p.scope == 'Read audio book member',
        ),
        isNotEmpty,
      );
      expect(output, isNotNull, reason: controller.statusMessage);
      final check = RadocAudioPackage();
      final book = await check.open(output!);
      expect(book.manifest.renderingComplete, true);
      expect(book.manifest.preparedRanges, hasLength(2));
      expect(book.manifest.scenes, hasLength(2));
      await check.dispose();
      await controller.importFilePaths([output.path]);
      expect(
        controller.hasPublishedAudio,
        true,
        reason: controller.statusMessage,
      );
      await controller.startPlayback();
      expect(engine.requests, hasLength(2), reason: controller.statusMessage);
      expect(engine.modelCalls, 0);
    },
  );
  testWidgets(
    'saved-book Settings names deferred loading and explicitly loads without Play',
    (tester) async {
      await tester.runAsync(() async {
        await controller.importFilePaths([(await fixture()).path]);
        await controller.completeInitialIntake();
        // Finish the tiny fixture's real package read before fake-clock UI work.
        await controller.readPreparedRange(2);
      });
      expect(controller.engineSession.phase.name, 'deferred');
      expect(controller.isInitializing, isFalse);
      expect(controller.engineSession.active, isNull);
      expect(engine.modelCalls, 0);
      engine.renderAvailable = true;
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reader-overflow-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Speech model is not loaded yet.'),
        findsOneWidget,
      );
      expect(find.text('Cancel speech engine preparation'), findsNothing);
      final load = find.text('Load selected speech engine');
      expect(load, findsOneWidget);
      await tester.ensureVisible(load);
      await tester.tap(load);
      await tester.pumpAndSettle();
      expect(engine.modelCalls, 1);
      expect(controller.engineSession.phase.name, 'active');
      expect(controller.engineSession.active, isNotNull);
      expect(controller.hasPublishedAudio, isTrue);
      expect(controller.document.speakableText, 'Stay close.');
      expect(engine.requests, isEmpty);
      expect(engine.exports, isEmpty);
      expect(find.text('Load selected speech engine'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.shutdownPreparation);
    },
  );
  testWidgets(
    'failed Save has inline Clear, retains diagnostics and retries by identity',
    (tester) async {
      await tester.runAsync(() async {
        await controller.importFilePaths([(await fixture()).path]);
        final blocker = await File(
          '${temp.path}/not-a-directory',
        ).writeAsString('blocked');
        expect(
          await controller.exportDocumentToPath('${blocker.path}/book.radoc'),
          isNull,
        );
      });
      final failure = controller.feedbackOperations.singleWhere(
        (p) => p.scope == 'Save audio book',
      );
      expect(failure.state, OperationState.failed);
      expect(failure.error, isNotEmpty);
      expect(failure.recoveryActions, [OperationRecoveryAction.clear]);
      expect(controller.statusOwnedByInlineFailure, isTrue);
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pump();
      expect(find.byKey(const Key('clear-operation-failure')), findsOneWidget);
      expect(find.byKey(const Key('status-toast')), findsNothing);

      // Even identical text from another status owner remains a separate toast.
      final sameText = controller.statusMessage!;
      controller.showStatusMessage(sameText);
      await tester.pump();
      expect(controller.statusOwnedByInlineFailure, isFalse);
      expect(find.byKey(const Key('status-toast')), findsOneWidget);

      final readerPosition = tester.getTopLeft(
        find.byKey(const Key('reader-surface-shell')),
      );
      await tester.tap(find.byKey(const Key('clear-operation-failure')));
      await tester.pump();
      expect(find.byKey(const Key('clear-operation-failure')), findsNothing);
      expect(controller.statusMessage, sameText);
      expect(find.byKey(const Key('status-toast')), findsOneWidget);
      await controller.clearStatus();
      await tester.pump();
      expect(
        tester.getTopLeft(find.byKey(const Key('reader-surface-shell'))),
        readerPosition,
      );
      final cleared = controller.feedbackOperations.singleWhere(
        (p) => p.key == failure.key,
      );
      expect(cleared.state, OperationState.failed);
      expect(cleared.error, failure.error);
      expect(cleared.readerBlocking, isFalse);
      await tester.tap(find.byKey(const Key('toggle-activity')));
      await tester.pump();
      expect(
        find.text('Saving prepared document · Save audio book · failed'),
        findsOneWidget,
      );
      expect(find.text(failure.error!), findsOneWidget);

      // An old control callback cannot clear a newer attempt in the same lane.
      final retry = controller.beginReadingStage(
        PreparationStage.persistence,
        producerId: 'audio-book-package',
        scope: 'Save audio book',
      );
      controller.publishReadingStage(
        retry,
        const PreparationProgress(
          stage: PreparationStage.persistence,
          state: PreparationWorkState.failed,
          completed: 0,
          unit: 'members',
          error: 'New failure',
        ),
      );
      controller.clearFeedbackFailure(failure);
      expect(
        controller.feedbackOperations
            .singleWhere((p) => p.error == 'New failure')
            .readerBlocking,
        isTrue,
      );
      // A real Save retries with its own linked identity and succeeds.
      await tester.runAsync(() async {
        expect(
          await controller.exportDocumentToPath('${temp.path}/retried.radoc'),
          isNotNull,
        );
      });
      final successful = controller.feedbackOperations.singleWhere(
        (p) =>
            p.scope == 'Save audio book' && p.state == OperationState.succeeded,
      );
      expect(successful.operationId, isNot(failure.operationId));
      expect(successful.retryOf, isNotNull);
      expect(engine.modelCalls, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );
  for (final unrelatedStatus in [false, true]) {
    testWidgets(
      unrelatedStatus
          ? 'retry Save begins without clearing unrelated identical status'
          : 'retry Save without Clear retires its failure status before success',
      (tester) async {
        await tester.pumpWidget(ReadAloudApp(controller: controller));
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          await controller.importFilePaths([(await fixture()).path]);
          final blocker = await File(
            '${temp.path}/not-a-directory',
          ).writeAsString('blocked');
          expect(
            await controller.exportDocumentToPath('${blocker.path}/book.radoc'),
            isNull,
          );
        });
        final failure = controller.feedbackOperations.singleWhere(
          (operation) => operation.scope == 'Save audio book',
        );
        final failedStatus = controller.statusMessage!;
        expect(controller.statusOwnedByInlineFailure, isTrue);
        if (unrelatedStatus) controller.showStatusMessage(failedStatus);
        await tester.pump();

        late Completer<void> started;
        late Completer<void> release;
        await tester.runAsync(() async {
          started = Completer<void>();
          release = Completer<void>();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
                const MethodChannel('read_aloud/document_access'),
                (call) async {
                  if (call.method != 'createRadocExportStage') {
                    throw MissingPluginException();
                  }
                  started.complete();
                  await release.future;
                  return (await Directory(
                    '${temp.path}/retry-stage',
                  ).create()).path;
                },
              );
        });
        late Future<File?> retry;
        try {
          await tester.runAsync(() async {
            retry = controller.exportDocumentToPath(
              '${temp.path}/retried.radoc',
            );
            await started.future.timeout(const Duration(seconds: 3));
          });
          await tester.pump();
          final active = controller.feedbackOperations.singleWhere(
            (operation) =>
                operation.scope == failure.scope && !operation.state.isTerminal,
          );
          expect(active.operationId, isNot(failure.operationId));
          expect(active.retryOf, failure.operationId);
          expect(
            controller.statusMessage,
            unrelatedStatus ? failedStatus : null,
          );
          expect(
            find.byKey(const Key('status-toast')),
            unrelatedStatus ? findsOneWidget : findsNothing,
          );
          if (unrelatedStatus) {
            controller.showStatusMessage('A newer unrelated status.');
            await tester.pump();
            expect(controller.statusMessage, 'A newer unrelated status.');
          }
        } finally {
          release.complete();
          await tester.runAsync(() async {
            expect(await retry, isNotNull, reason: controller.statusMessage);
          });
        }
        await tester.pump();
        expect(
          controller.feedbackOperations
              .singleWhere(
                (operation) =>
                    operation.scope == failure.scope &&
                    operation.state == OperationState.succeeded,
              )
              .retryOf,
          failure.operationId,
        );
        // Successful Save retains its existing success notification policy.
        expect(
          controller.statusMessage,
          'Saved audio book to ${temp.path}/retried.radoc.',
        );
        expect(controller.statusMessage, isNot(failedStatus));
        expect(find.byKey(const Key('status-toast')), findsOneWidget);
        expect(engine.modelCalls, 0);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  test('native scene joins preserve paragraph source equivalence', () async {
    await controller.importFilePaths([
      (await fixture(paragraphBreak: true)).path,
    ]);
    expect(controller.document.speakableText, contains('\n'));
    await controller.startPlayback();
    expect(engine.requests, hasLength(1), reason: controller.statusMessage);
    expect(engine.modelCalls, 0);
  });
  test('changed source words still demand rendering', () async {
    await controller.importFilePaths([
      (await fixture(paragraphBreak: true, changedSource: true)).path,
    ]);
    await controller.startPlayback();
    expect(engine.requests, isEmpty);
    expect(engine.modelCalls, 1);
  });
  test('saved scene follows both prepared ranges and replays to EOF', () async {
    await controller.importFilePaths([
      (await fixture(crossingScene: true)).path,
    ]);
    await controller.startPlayback();
    final first = engine.requests.single;
    expect(controller.preparedRanges.map((range) => range.sequence), [1]);
    final cancelled = Completer<void>();
    final crossing = (await first.continuation!.next(0, cancelled.future))!;
    expect((crossing.startWordIndex, crossing.endWordIndex), (2, 6));
    expect(crossing.text, 'Wait here. Keep quiet.');
    expect(await File(crossing.audioPath).readAsBytes(), _wav(sample: 2));
    expect(controller.preparedRanges.map((range) => range.sequence), [1, 2, 3]);
    expect(controller.activePreparedRangeSequence, 1);

    void speakWord(TtsRenderedAudioRequest request, int word, String text) {
      // The native player may reissue activation before every progress event.
      request.onRangeActive!.call();
      engine.onProgress!(
        TtsProgressUpdate(
          startOffset: 50,
          endOffset: 50 + text.length,
          word: text,
          segmentId: 'scene-level-segment',
          chunkId: request.sceneId,
          documentId: request.documentId,
          wordStartIndex: word,
          wordEndIndex: word + 1,
          chunkAudioDuration: request.duration,
          voiceId: 'published',
          rate: 1,
        ),
      );
    }

    speakWord(crossing, 2, 'Wait');
    expect(controller.activePreparedRangeSequence, 2);
    speakWord(crossing, 4, 'Keep');
    expect(controller.activePreparedRangeSequence, 3);
    expect(controller.spokenSelection.speechStartWordIndex, 0);
    expect(
      controller.spokenSelection.segmentId,
      controller.document.speechDocument.segments.single.segmentId,
    );
    crossing.onRangeActive!.call();
    expect(controller.activePreparedRangeSequence, 3);
    speakWord(crossing, 5, 'quiet');
    expect(controller.spokenChunkRecords.last.endWordIndex, 6);
    expect(controller.spokenChunkRecords.last.wordCount, 4);

    final last = (await crossing.continuation!.next(1, cancelled.future))!;
    expect(await File(last.audioPath).readAsBytes(), _wav(sample: 4));
    speakWord(last, 7, 'still');
    expect(await last.continuation!.next(2, cancelled.future), isNull);
    engine.onComplete!();
    expect(controller.playbackState, ReaderPlaybackPrimaryState.completed);
    expect(controller.activePreparedRangeSequence, 4);
    expect(controller.currentWordIndex, 1);
    expect(engine.modelCalls, 0);
  });

  test(
    'indexed range demand and seek belong to the opened book revision',
    () async {
      final path = (await fixture(crossingScene: true)).path;
      await controller.importFilePaths([path]);
      final first = (await controller.readPreparedRange(1))!;
      final second = (await controller.readPreparedRange(2))!;
      expect(
        first.canonicalRange.anchor.revision,
        second.canonicalRange.anchor.revision,
      );
      expect(
        second.canonicalRange.anchor.sourceUnit,
        endsWith('prepared/1.json'),
      );
      expect(second.canonicalRange.coverage.audio, RangeCoverage.unknown);
      expect(second.range.wordStart, 2);
      await controller.seekToWord(1, document: second.fragment, range: second);
      expect(controller.document, same(second.fragment));

      final inFlight = controller.readPreparedRange(3);
      final reopening = controller.importFilePaths([path]);
      expect(await inFlight, isNull);
      await reopening;
      final newFirst = (await controller.readPreparedRange(1))!;
      expect(newFirst.canonicalRange.anchor, first.canonicalRange.anchor);
      expect(newFirst.request.revision, isNot(first.request.revision));
      await controller.seekToWord(1, document: second.fragment, range: second);
      expect(controller.document, same(newFirst.fragment));
      expect(controller.activePreparedRangeSequence, 1);
    },
  );

  test(
    'regeneration uses the full prepared span and reuses its neighbors',
    () async {
      engine.renderAvailable = true;
      await controller.importFilePaths([
        (await fixture(crossingScene: true, staleDirections: true)).path,
      ]);
      await controller.startPlayback();
      final first = engine.requests.single;
      final cancelled = Completer<void>();
      final rendered = (await first.continuation!.next(0, cancelled.future))!;
      expect((rendered.startWordIndex, rendered.endWordIndex), (2, 6));
      expect(rendered.text, 'Wait here. Keep quiet.');
      final export = engine.exports.single;
      expect(export.sourceWordOffset, 2);
      expect(export.speechDocument!.totalWordCount, 4);
      expect(await File(first.audioPath).readAsBytes(), _wav(sample: 1));
      final last = (await rendered.continuation!.next(1, cancelled.future))!;
      expect(await File(last.audioPath).readAsBytes(), _wav(sample: 4));
      expect(await last.continuation!.next(2, cancelled.future), isNull);
      expect(engine.exports, hasLength(1));
    },
  );

  for (final ambiguous in [false, true]) {
    test(
      'refuses a ${ambiguous ? 'split-word' : 'mismatched-text'} crossing',
      () async {
        await controller.importFilePaths([
          (await fixture(
            crossingScene: true,
            changedSource: !ambiguous,
            ambiguousJoin: ambiguous,
          )).path,
        ]);
        await controller.startPlayback();
        final first = engine.requests.single;
        await expectLater(
          first.continuation!.next(0, Completer<void>().future),
          throwsStateError,
        );
        expect(engine.exports, isEmpty);
        expect(controller.activePreparedRangeSequence, 1);
      },
    );
  }
  test(
    'missing middle scene stops at the next saved span in the same range',
    () async {
      engine.renderAvailable = true;
      await controller.importFilePaths([(await fixture(middleGap: true)).path]);
      await controller.startPlayback();
      final first = engine.requests.single;
      expect(engine.modelCalls, 0);
      expect(engine.modelPreparations, 0);
      final middle = await first.continuation!.next(
        0,
        Completer<void>().future,
      );
      expect(engine.modelCalls, 1);
      expect(engine.modelPreparations, 1);
      expect(engine.exports, hasLength(1));
      final chunk = engine.exports.single.chunkPlan!.chunks.single;
      expect(chunk.startWordIndex, 2);
      expect(chunk.endWordIndex, 4);
      expect(middle!.text, 'Wait here.');
      final last = await middle.continuation!.next(1, Completer<void>().future);
      expect(last!.text, 'Keep quiet.');
      expect(engine.exports, hasLength(1));
    },
  );
  test(
    'partial book gap cannot be reported as EOF and demands model on resume',
    () async {
      await controller.importFilePaths([
        (await fixture(secondAudio: false)).path,
      ]);
      await controller.startPlayback();
      final request = engine.requests.single;
      await expectLater(
        request.continuation!.next(0, Completer<void>().future),
        throwsStateError,
      );
      expect(engine.modelCalls, 1);
      await controller.startPlayback();
      expect(engine.modelCalls, 2);
      expect(controller.statusMessage, contains('needs rendering'));
      expect(engine.requests, hasLength(1));
    },
  );
  test(
    'republish preserves unread later Character evidence and explicit voice',
    () async {
      await controller.importFilePaths([
        (await fixture(lateCharacter: true)).path,
      ]);
      expect(controller.characterCastRegistry.forCastId('late-mara'), isNull);
      final output = await controller.exportDocumentToPath(
        '${temp.path}/unread-save.radoc',
      );
      expect(output, isNotNull, reason: controller.statusMessage);
      await controller.importFilePaths([output!.path]);
      final later = await controller.readPreparedRange(2);
      final character = later!.fragment.characterCastRegistry.forCastId(
        'late-mara',
      );
      expect(character, isNotNull);
      expect(
        character!.explicitGender.value,
        CharacterGenderIdentityLabel.female,
      );
      expect(character.selectedVoice.mode, VoiceSelectionMode.explicit);
      expect(character.selectedVoice.voiceId, 'other');
      expect(character.selectedVoice.revision, 2);
      expect(engine.modelCalls, 0);
    },
  );
  test(
    'changed direction renders one bounded scene and reuses following audio',
    () async {
      engine.renderAvailable = true;
      await controller.importFilePaths([
        (await fixture(staleDirections: true, paragraphBreak: true)).path,
      ]);
      await controller.startPlayback();
      expect(engine.exports, hasLength(1), reason: controller.statusMessage);
      final export = engine.exports.single;
      expect(export.chunkPlan!.chunks, hasLength(1));
      expect(export.chunkPlan!.nextSegmentId, isNull);
      expect(export.chunkPlan!.chunks.single.speakText, 'Stay. Close.');
      expect(engine.requests, hasLength(1), reason: controller.statusMessage);
      final first = engine.requests.single;
      final next = await first.continuation!.next(0, Completer<void>().future);
      expect(next!.text, 'Wait here.');
      expect(await File(next.audioPath).readAsBytes(), _wav());
      expect(engine.exports, hasLength(1));
      await controller.pausePlayback();
      engine.renderAvailable = false;
      await controller.importFilePaths([(await fixture()).path]);
      await controller.startPlayback();
      expect(engine.exports, hasLength(1));
    },
  );
  test(
    'historical boundary inside a prepared segment refuses rendering',
    () async {
      engine.renderAvailable = true;
      await controller.importFilePaths([
        (await fixture(historicalEndInsideSegment: true)).path,
      ]);
      await controller.startPlayback();
      expect(controller.statusMessage, contains('inside a prepared segment'));
      expect(engine.exports, isEmpty);
      expect(engine.requests, isEmpty);
      expect(controller.isPlaying, isFalse);
      expect(controller.hasPendingPlaybackIntent, isFalse);
      await controller.importFilePaths([(await fixture()).path]);
      await controller.startPlayback();
      expect(engine.exports, isEmpty);
      expect(engine.requests, hasLength(1));
      expect(engine.requests.single.isCurrent!(), isTrue);
    },
  );

  test('one Play survives the demanded published-engine handoff', () async {
    final old = _OfflineEngine();
    final replacement = _OfflineEngine()..renderAvailable = true;
    final c = ReaderController(
      ttsEngine: old,
      engineFactory: (id, _) {
        expect(id, 'fish_drama3');
        return replacement;
      },
      deferInitialSynthesis: true,
      enablePlatformIntakeChannels: false,
      renderedSceneRepository: RenderedSceneRepository(
        Directory('${temp.path}/handoff'),
      ),
    );
    try {
      await c.initialize();
      await c.importFilePaths([
        (await fixture(
          staleDirections: true,
          publishedEngine: 'fish_drama3',
        )).path,
      ]);
      await c.startPlayback();
      expect(replacement.exports, hasLength(1), reason: c.statusMessage);
      expect(replacement.requests, hasLength(1), reason: c.statusMessage);
      expect(old.modelCalls, 0);
      expect(c.runningTtsEngineId, 'fish_drama3');
    } finally {
      await c.shutdownPreparation();
      c.dispose();
    }
  });
  for (final terminal in ['pause', 'document', 'selection']) {
    test(
      'published engine handoff rejects later $terminal before readiness',
      () async {
        final held = _HeldBookEngine()..renderAvailable = true;
        final last = _OfflineEngine()..renderAvailable = true;
        final c = ReaderController(
          ttsEngine: _OfflineEngine(),
          engineFactory: (id, _) => id == 'fish_drama3' ? held : last,
          deferInitialSynthesis: true,
          enablePlatformIntakeChannels: false,
          renderedSceneRepository: RenderedSceneRepository(
            Directory('${temp.path}/handoff-$terminal'),
          ),
        );
        try {
          await c.initialize();
          await c.importFilePaths([
            (await fixture(
              staleDirections: true,
              publishedEngine: 'fish_drama3',
            )).path,
          ]);
          final play = c.startPlayback();
          await held.started.future;
          final cancellation = switch (terminal) {
            'pause' => c.pausePlayback(),
            'document' => c.importPastedText('Replacement document.'),
            _ => c.setTtsEngineId('fish_drama3_4bit'),
          };
          held.release.complete();
          await Future.wait([play, cancellation]);
          expect(held.exports, isEmpty);
          expect(held.requests, isEmpty);
          expect(last.exports, isEmpty);
          expect(last.requests, isEmpty);
        } finally {
          await c.shutdownPreparation();
          c.dispose();
        }
      },
    );
  }

  test('Save Audio Book produces v5 before any scene is rendered', () async {
    await controller.importPastedText('A book awaiting its first reading.');
    if (!controller.hasCompleteDocumentSnapshot) {
      final complete = Completer<void>();
      void changed() {
        if (controller.hasCompleteDocumentSnapshot && !complete.isCompleted) {
          complete.complete();
        }
      }

      controller.addListener(changed);
      try {
        await complete.future.timeout(const Duration(seconds: 3));
      } finally {
        controller.removeListener(changed);
      }
    }
    final output = await controller.exportDocumentToPath(
      '${temp.path}/unrendered.radoc',
      audioBook: true,
    );
    expect(output, isNotNull, reason: controller.statusMessage);
    final transport = RadocAudioPackage();
    try {
      final book = await transport.open(output!);
      expect(book.manifest.preparationComplete, true);
      expect(book.manifest.renderingComplete, false);
      expect(book.manifest.scenes, isEmpty);
      expect(book.manifest.totalWords, 6);
    } finally {
      await transport.dispose();
    }
    expect(engine.modelCalls, 0);
  });
  test('replacement rejects an old scene continuation', () async {
    final file = await fixture();
    await controller.importFilePaths([file.path]);
    await controller.startPlayback();
    final request = engine.requests.single;
    await controller.importFilePaths([file.path]);
    expect(request.isCurrent!(), false);
    await expectLater(
      request.continuation!.next(0, Completer<void>().future),
      throwsA(anything),
    );
    expect(engine.requests, hasLength(1));
  });
  test(
    'newly saved missing passage reopens without its source files or model',
    () async {
      final file = await fixture(secondAudio: false);
      final audio = await File('${temp.path}/new.wav').writeAsBytes(_wav());
      final saved = await repository.publish(
        TtsFinalizedAudioScene(
          documentId: 'ephemeral',
          generationId: 'ephemeral',
          sceneId: 'ephemeral',
          text: 'Wait here.',
          engineSpeakText: 'Wait here.',
          startWordIndex: 2,
          endWordIndex: 4,
          startOffset: 0,
          sceneTurns: [],
          preparedBindings: [],
          audioPath: audio.path,
          duration: const Duration(milliseconds: 10),
          engineId: 'fixture',
          engineVersion: 'fixture-v1',
          normalizationVersion: 'fixture-v1',
          capabilityProfileId: 'fixture-v1',
          synthesisIdentity: 'fixture',
          translationSignature: 'fixture',
          synthesisRate: 1,
          assignmentRevision: 1,
          cancelled: Completer<void>().future,
          isCurrent: () => true,
        ),
        sourceId: 'source',
        intent: {
          'defaultVoiceId': 'published',
          'multiVoice': true,
          'rate': 1.0,
        },
      );
      await audio.delete();
      await controller.importFilePaths([file.path]);
      await controller.startPlayback();
      final first = engine.requests.single;
      final next = await first.continuation!.next(0, Completer<void>().future);
      final projected = File(next!.audioPath);
      expect(saved!.audioPath, endsWith('.flac'));
      expect(projected.path, endsWith('.scene.wav'));
      expect(projected.path, isNot(startsWith(repository.root.path)));
      expect(await projected.readAsBytes(), _wav());
      expect(next.startWordIndex, 2);
      expect(
        await next.continuation!.next(1, Completer<void>().future),
        isNull,
      );
      expect(engine.modelCalls, 0);
      final published = await controller.exportDocumentToPath(
        '${temp.path}/with-repair.radoc',
        audioBook: true,
      );
      expect(published, isNotNull, reason: controller.statusMessage);
      final reader = RadocAudioPackage();
      try {
        final reopened = await reader.open(published!);
        final repaired = reopened.manifest.scenes.last;
        expect(repaired.audioMember, endsWith('.wav'));
        final archived = await reader.materializeMember(
          reopened,
          repaired.audioMember,
        );
        expect(await archived.readAsBytes(), _wav());
      } finally {
        await reader.dispose();
      }
      await controller.shutdownPreparation();
      expect(await projected.exists(), isFalse);
      expect(await File(saved.audioPath).exists(), isTrue);
    },
  );
  test(
    'changed canonical direction invalidates saved audio before admission',
    () async {
      await controller.importFilePaths([
        (await fixture(staleDirections: true)).path,
      ]);
      await controller.startPlayback();
      expect(engine.modelCalls, 1);
      expect(engine.requests, isEmpty);
      expect(controller.statusMessage, contains('needs rendering'));
    },
  );
  test('missing opening packet plays before complete publication', () async {
    engine.renderAvailable = true;
    engine.packetGate = Completer<void>();
    await controller.importFilePaths([
      (await fixture(staleDirections: true)).path,
    ]);
    await controller.startPlayback().timeout(const Duration(seconds: 3));
    final opening = engine.requests.single;
    expect(opening.audioPacket, isNotNull);
    expect(opening.startWordIndex, 0);
    expect(opening.endWordIndex, 2);
    expect(engine.packetGate!.isCompleted, false);
    expect(await repository.sceneStartingAt('source', 0), isNull);
    final next = opening.continuation!.next(0, Completer<void>().future);
    engine.packetGate!.complete();
    final saved = await next.timeout(const Duration(seconds: 3));
    expect(saved!.audioPacket, isNull);
    expect(saved.startWordIndex, 2);
    expect((await opening.sceneCompletion!).packetCount, 1);
  });
  test(
    'a short uncached repair plays exact temporary PCM and releases it on stop',
    () async {
      engine
        ..renderAvailable = true
        ..renderedFrames = 120;
      await controller.importFilePaths([
        (await fixture(secondAudio: false)).path,
      ]);
      await controller.startPlayback();
      final first = engine.requests.single;
      final repaired = await first.continuation!.next(
        0,
        Completer<void>().future,
      );
      final wav = File(repaired!.audioPath);
      expect(await wav.readAsBytes(), _wav(frames: 120));
      expect(repaired.startWordIndex, 2);
      expect(repaired.endWordIndex, 4);
      expect(repaired.duration, const Duration(milliseconds: 5));
      expect(await repository.sceneStartingAt('source', 2), isNull);
      await controller.shutdownPreparation();
      expect(await wav.exists(), isFalse);
    },
  );

  test(
    'later prepared range streams with global source bounds and gated EOF',
    () async {
      engine.renderAvailable = true;
      engine.packetGate = Completer<void>();
      await controller.importFilePaths([
        (await fixture(secondAudio: false)).path,
      ]);
      await controller.startPlayback();
      final prefix = engine.requests.single;
      final cancellation = Completer<void>();
      final missing = await prefix.continuation!
          .next(0, cancellation.future)
          .timeout(const Duration(seconds: 3));
      expect(missing!.audioPacket, isNotNull);
      expect(missing.startWordIndex, 2);
      expect(missing.endWordIndex, 4);
      final end = missing.continuation!.next(
        missing.rangeSequence,
        cancellation.future,
      );
      var ended = false;
      unawaited(end.then((_) => ended = true));
      await Future<void>.delayed(Duration.zero);
      expect(ended, false);
      engine.packetGate!.complete();
      expect(await end.timeout(const Duration(seconds: 3)), isNull);
    },
  );
  test(
    'late render failure cannot become packet EOF or persisted success',
    () async {
      engine.renderAvailable = true;
      engine.packetGate = Completer<void>();
      engine.failAfterPacket = true;
      await controller.importFilePaths([
        (await fixture(staleDirections: true)).path,
      ]);
      await controller.startPlayback();
      final opening = engine.requests.single;
      final next = opening.continuation!.next(0, Completer<void>().future);
      final rejected = expectLater(next, throwsStateError);
      engine.packetGate!.complete();
      await rejected;
      expect(await repository.sceneStartingAt('source', 0), isNull);
    },
  );

  test('replacement cancels and drains a held packet producer', () async {
    engine.renderAvailable = true;
    engine.packetGate = Completer<void>();
    final file = await fixture(staleDirections: true);
    await controller.importFilePaths([file.path]);
    await controller.startPlayback();
    final old = engine.requests.single;
    await controller
        .importFilePaths([file.path])
        .timeout(const Duration(seconds: 3));
    expect(old.isCurrent!(), false);
    expect(engine.requests, hasLength(1));
    expect(await repository.sceneStartingAt('source', 0), isNull);
  });

  test('changed default voice does not play the old saved identity', () async {
    await controller.importFilePaths([(await fixture()).path]);
    await controller.selectVoiceById('other');
    expect(engine.modelCalls, 0);
    await controller.startPlayback();
    expect(engine.modelCalls, 1);
    expect(engine.requests, isEmpty);
  });

  Future<File> legacyFishFixture({
    String? defect,
    bool compactCatalogue = false,
  }) async {
    const path = 'test/fixtures/s11_fish_legacy';
    final json =
        jsonDecode(await File('$path/manifest.json').readAsString())
            as Map<String, dynamic>;
    final members = <String, File>{
      'prepared/1.json': File('$path/prepared.json'),
    };
    if (defect == 'attribution') {
      final prepared =
          jsonDecode(await members['prepared/1.json']!.readAsString()) as Map;
      (prepared['documentVoiceAttribution'] as Map)['ranges'] = [];
      members['prepared/1.json'] = await File(
        '${temp.path}/no-attribution.json',
      ).writeAsString(jsonEncode(prepared));
    }
    String? predecessor;
    for (final (i, value) in (json['scenes'] as List).indexed) {
      final scene = value as Map<String, dynamic>;
      final bytes = _boundaryWav(sample: 1000 + i);
      // Long leading silence and an audible plateau exercise actual boundary
      // trimming after a changed predecessor, independently of speech quality.
      (scene['format'] as Map)['sampleRate'] = 24000;
      (scene['format'] as Map)['frameCount'] = (bytes.length - 44) ~/ 2;
      final rawId = 'wav-sha256:${sha256.convert(bytes)}';
      final provenance = scene['provenance'] as Map;
      if (compactCatalogue) (provenance['intent'] as Map).remove('voices');
      provenance['rawArtifactIdentity'] = rawId;
      provenance['predecessorRawArtifactIdentity'] = predecessor;
      provenance['trailingSilenceMicros'] = 100000;
      (scene['dependencies'] as Map)['predecessorRawArtifactIdentity'] =
          predecessor;
      scene['dependencyDigest'] = artifactIdentity(scene['dependencies']);
      predecessor = rawId;
      final audio = await File(
        '${temp.path}/legacy-$i.wav',
      ).writeAsBytes(bytes);
      members[scene['audioMember'] as String] = audio;
      members[scene['rawAudioMember'] as String] = audio;
      if (i == 0) {
        final provenance = scene['provenance'] as Map;
        if (defect == 'binding') provenance['bindings'] = [];
        if (defect == 'precision') {
          (provenance['intent'] as Map)['engineId'] = 'fish_drama3_4bit';
        }
        if (defect == 'catalogue') {
          ((provenance['intent'] as Map)['voices'] as List).first['label'] =
              'Historical published voice';
        }
        if (defect == 'raw-engine') {
          ((scene['dependencies'] as Map)['raw'] as Map)['engineId'] =
              'fish_drama3_4bit';
          scene['dependencyDigest'] = artifactIdentity(scene['dependencies']);
        }
      }
    }
    final package = RadocAudioPackage();
    try {
      final output = File('${temp.path}/legacy-fish.radoc');
      await package.export(
        destination: output,
        manifest: RadocAudioManifest.fromJson(json),
        members: members,
      );
      return output;
    } finally {
      await package.dispose();
    }
  }

  Future<ReaderController> fishController(
    _OfflineEngine owner, {
    String preference = 'fish_drama3_8bit',
    TtsEngine Function(String, int)? engineFactory,
    bool deferInitialSynthesis = true,
    ModernBookNlpAnalysis? characterAnalysis,
    DocumentPreparationSupervisor? preparationSupervisor,
    RenderedSceneRepository? renderedSceneRepository,
  }) async {
    SharedPreferences.setMockInitialValues({'reader.ttsEngineId': preference});
    final c = ReaderController(
      ttsEngine: owner,
      engineFactory: engineFactory,
      characterAnalysis: characterAnalysis,
      preparationSupervisor: preparationSupervisor,
      deferInitialSynthesis: deferInitialSynthesis,
      enablePlatformIntakeChannels: false,
      renderedSceneRepository:
          renderedSceneRepository ??
          RenderedSceneRepository(Directory('${temp.path}/fish-scenes')),
    );
    addTearDown(() async {
      await c.shutdownPreparation();
      c.dispose();
    });
    await c.initialize();
    return c;
  }

  test('saved voice and rate edits keep their imported engine scope', () async {
    final player = _ScopedOfflineEngine('kokoro');
    final c = await fishController(player, preference: 'kokoro');
    final input = await legacyFishFixture(compactCatalogue: true);
    await c.importFilePaths([input.path]);
    await c.selectVoiceById('library_fishhannah');
    await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
    await c.setVoiceSpeed(1.15);
    final output = await c.exportDocumentToPath(
      '${temp.path}/edited-voice-copy.radoc',
      audioBook: true,
    );
    expect(output, isNotNull, reason: c.statusMessage);
    final package = RadocAudioPackage();
    try {
      final before = (await package.open(input)).manifest;
      final after = (await package.open(output!)).manifest;
      expect(after.intent['engineId'], 'fish_drama3_8bit');
      expect(after.intent['defaultVoiceId'], 'library_fishhannah');
      expect(after.intent['characterSelections'], {
        'cast_character_mara': 'library_fishadrian',
      });
      expect(after.intent['rate'], 1.15);
      expect(
        after.scenes.map((s) => s.toJson()),
        before.scenes.map((s) => s.toJson()),
      );
      expect(player.modelCalls, 0);
    } finally {
      await package.dispose();
    }
  });

  test(
    'republication includes a newly selected profile absent from the source',
    () async {
      final player = _ScopedOfflineEngine('fish_drama3_8bit')
        ..renderAvailable = true;
      final c = await fishController(player);
      final input = await legacyFishFixture(compactCatalogue: true);
      await c.importFilePaths([input.path]);
      await c.retryInitialization();
      await c.selectVoiceById('other');
      final output = await c.exportDocumentToPath(
        '${temp.path}/new-profile.radoc',
        audioBook: true,
      );
      expect(output, isNotNull, reason: c.statusMessage);
      final package = RadocAudioPackage();
      try {
        final before = (await package.open(input)).manifest;
        final after = (await package.open(output!)).manifest;
        final originalCatalogue = before.intent['voices'] as List;
        expect(after.intent['defaultVoiceId'], 'other');
        expect(after.intent['voices'], [
          ...originalCatalogue,
          {'id': 'other', 'label': 'other', 'locale': 'en-US', 'gender': null},
        ]);
        for (final scene in after.scenes) {
          expect(
            (scene.provenance['intent'] as Map)['voices'],
            originalCatalogue,
          );
        }
      } finally {
        await package.dispose();
      }
    },
  );

  test(
    'republication uses an engine deliberately reselected after Open',
    () async {
      final c = await fishController(
        _ScopedOfflineEngine('kokoro'),
        preference: 'kokoro',
        engineFactory: (id, _) =>
            _ScopedOfflineEngine(id)..renderAvailable = true,
      );
      final input = await legacyFishFixture(compactCatalogue: true);
      await c.importFilePaths([input.path]);
      await c.setTtsEngineId('fish_drama3_4bit');
      await c.setTtsEngineId('kokoro');
      final output = await c.exportDocumentToPath(
        '${temp.path}/reselected-engine-copy.radoc',
        audioBook: true,
      );
      expect(output, isNotNull, reason: c.statusMessage);
      final package = RadocAudioPackage();
      try {
        final before = (await package.open(input)).manifest;
        final after = (await package.open(output!)).manifest;
        expect(after.intent['engineId'], 'kokoro');
        for (final (i, scene) in after.scenes.indexed) {
          final original = before.scenes[i];
          expect(scene.dependencies, original.dependencies);
          expect(scene.dependencyDigest, original.dependencyDigest);
          final captured = scene.provenance['intent'] as Map;
          expect(captured['engineId'], 'fish_drama3_8bit');
          expect(captured['voices'], before.intent['voices']);
        }
      } finally {
        await package.dispose();
      }
    },
  );

  test(
    'verified book audio defers chapter analysis until a missing scene',
    () async {
      var providerCalls = 0;
      final analysis = ModernBookNlpAnalysis(() async {
        providerCalls++;
        throw StateError('Offline playback opened the analysis provider');
      });
      final player = _ScopedOfflineEngine('fish_drama3_8bit');
      final reader = await fishController(player, characterAnalysis: analysis);
      analysis.enable();
      await reader.importFilePaths([
        (await fixture(publishedEngine: 'fish_drama3_8bit')).path,
      ]);
      await reader.startPlayback();
      final first = player.requests.single;
      final cancellation = Completer<void>();
      final last = await first.continuation!.next(
        first.rangeSequence,
        cancellation.future,
      );
      expect(last?.startWordIndex, 2);
      expect(
        await last!.continuation!.next(last.rangeSequence, cancellation.future),
        isNull,
      );
      expect(reader.preparationProgress[PreparationStage.analysis], isNull);
      expect(providerCalls, 0);
      expect(player.modelPreparations, 0);

      player.renderAvailable = true;
      await reader.importFilePaths([
        (await fixture(
          secondAudio: false,
          publishedEngine: 'fish_drama3_8bit',
        )).path,
      ]);
      await reader.startPlayback();
      expect(providerCalls, 1);
      final prefix = player.requests.last;
      await expectLater(
        prefix.continuation!.next(prefix.rangeSequence, cancellation.future),
        throwsStateError,
      );
      expect(providerCalls, 1);
      expect(player.modelPreparations, 1);
    },
  );

  test(
    'short Fish prefix waits for one repair and keeps its original anchor',
    () async {
      final player = _HeldScopedBookEngine()..renderAvailable = true;
      final reader = await fishController(player);
      await reader.importFilePaths([
        (await fixture(
          secondAudio: false,
          publishedEngine: player.engineId,
        )).path,
      ]);
      final starting = reader.startPlayback();
      try {
        await player.started.future.timeout(const Duration(seconds: 5));
        expect(reader.hasPendingPlaybackIntent, isTrue);
        expect(
          reader.preparationProgress[PreparationStage.synthesis]?.completed,
          0,
        );
        expect(player.requests, isEmpty);
        expect(player.exports, isEmpty);
      } finally {
        player.release.complete();
      }
      await starting;
      final first = player.requests.single;
      expect(first.startWordIndex, 0, reason: reader.statusMessage);
      expect(player.exports, hasLength(1));
      final cancellation = Completer<void>();
      final repaired = (await first.continuation!.next(
        0,
        cancellation.future,
      ))!;
      expect(repaired.text, 'Wait here.');
      expect(repaired.audioPacket, isNull);
      expect(await repaired.continuation!.next(1, cancellation.future), isNull);
      expect(player.exports, hasLength(1));
    },
  );

  test(
    'cancel during opening lookahead prevents playback and stale rendering',
    () async {
      final player = _HeldScopedBookEngine()..renderAvailable = true;
      final reader = await fishController(player);
      await reader.importFilePaths([
        (await fixture(
          secondAudio: false,
          publishedEngine: player.engineId,
        )).path,
      ]);
      final starting = reader.startPlayback();
      try {
        await player.started.future.timeout(const Duration(seconds: 5));
        await reader.pausePlayback();
        await starting.timeout(const Duration(seconds: 2));
        expect(reader.hasPendingPlaybackIntent, isFalse);
        expect(player.requests, isEmpty);
      } finally {
        player.release.complete();
      }
      await reader.startPlayback();
      expect(player.requests.single.startWordIndex, 0);
      expect(player.exports, hasLength(1));
      expect(player.modelCalls, 1);
    },
  );

  test(
    'Fish repair comes into lookahead while a longer prefix plays',
    () async {
      final player = _HeldScopedBookEngine()..renderAvailable = true;
      final reader = await fishController(player);
      await reader.importFilePaths([
        (await fixture(
          publishedEngine: player.engineId,
          savedPrefixScenes: 10,
        )).path,
      ]);
      await reader.startPlayback();
      expect(player.started.isCompleted, isFalse);
      var request = player.requests.single;
      final cancellation = Completer<void>();
      try {
        for (var i = 0; i < 2; i++) {
          request = (await request.continuation!.next(
            request.rangeSequence,
            cancellation.future,
          ))!;
        }
        await player.started.future.timeout(const Duration(seconds: 5));
        expect(request.startWordIndex, 4);
        expect(player.exports, isEmpty);
      } finally {
        player.release.complete();
      }
      while (request.endWordIndex < 22) {
        request = (await request.continuation!.next(
          request.rangeSequence,
          cancellation.future,
        ))!;
      }
      expect(request.text, 'Wait here.');
      expect(player.exports, hasLength(1));
    },
  );

  Future<void> loadFreshExportSource(ReaderController c) async {
    // Only the public fixture's source text is imported: no saved audio or
    // prepared book metadata supplies the scenes under test.
    final fixture =
        jsonDecode(
              await File(
                'test/fixtures/s11_fish_legacy/prepared.json',
              ).readAsString(),
            )
            as Map;
    await c.loadDocument(
      DocumentImportService().importPastedText(
        fixture['speakableText'] as String,
      ),
    );
  }

  test(
    '395-scene Fish book stays under 2 MiB when republished and replayed under Kokoro',
    () async {
      final catalogue = <VoiceProfile>[];
      for (final path in [
        'assets/voice_library/library.json',
        'assets/fish_voice_library.json',
      ]) {
        final json = jsonDecode(await File(path).readAsString()) as Map;
        for (final value in json['voices'] as List) {
          final voice = value as Map;
          catalogue.add(
            VoiceProfile(
              id: voice['id'] as String,
              label: voice['label'] as String,
              locale: voice['locale'] as String,
              gender: VoiceGender.values.byName(voice['gender'] as String),
              rawValue: const {},
            ),
          );
        }
      }
      expect(catalogue, hasLength(43));
      final texts = [
        for (var i = 0; i < 395; i++)
          'The ${i < 54 ? '' : 'patient '}reader watched morning sunlight '
              'cross the garden while a gentle breeze moved the old branches.',
      ];
      final owner = _ManifestScaleEngine(catalogue, texts);
      final c = await fishController(owner, deferInitialSynthesis: false);
      await c.loadDocument(
        DocumentImportService().importPastedText(texts.join('\n\n')),
      );
      owner.document = c.document;
      expect(c.document.wordCount, 6661);
      final exported = await c.exportAudioToPath('${temp.path}/whole.wav');
      expect(
        exported,
        isNotNull,
        reason:
            '${c.statusMessage} ${PlaybackInstrumentationService.instance.snapshot().where((m) => m.metric == 'audioExportFailed').lastOrNull?.value}',
      );
      final source = c.document.normalizedImportResult.sourceFingerprint;
      final store = RenderedSceneRepository(
        Directory('${temp.path}/fish-scenes'),
      );
      final stored = await store.scenesForSource(source);
      await store.dispose();
      expect(stored, hasLength(395));
      final output = await c.exportDocumentToPath(
        '${temp.path}/whole.radoc',
        audioBook: true,
      );
      expect(
        output,
        isNotNull,
        reason:
            '${c.statusMessage} ${c.feedbackOperations.map((op) => op.error).whereType<String>().join('; ')}',
      );
      final package = RadocAudioPackage();
      late final RadocAudioManifest manifest;
      try {
        final book = await package.open(output!);
        manifest = book.manifest;
        expect(manifest.renderingComplete, true);
        expect(manifest.scenes, hasLength(395));
        expect(manifest.intent['voices'], hasLength(43));
        final bytes = utf8.encode(jsonEncode(manifest.toJson())).length;
        expect(
          bytes,
          lessThanOrEqualTo(const RadocPackageLimits().maxManifestBytes),
        );
        // Reconstruct the prior writer's representation. This fixture must
        // actually trip the unchanged bound without catalogue deduplication.
        final previous = manifest.toJson();
        for (final value in previous['scenes'] as List) {
          final scene = value as Map;
          scene['provenance'] = {
            ...scene['provenance'] as Map,
            'intent': {
              ...(scene['provenance'] as Map)['intent'] as Map,
              'voices': manifest.intent['voices'],
            },
          };
        }
        expect(
          utf8.encode(jsonEncode(previous)).length,
          greaterThan(const RadocPackageLimits().maxManifestBytes),
        );
        for (final (i, scene) in manifest.scenes.indexed) {
          final saved = stored[i];
          expect(scene.dependencies, saved.dependencies);
          expect(scene.dependencyDigest, saved.dependencyDigest);
          expect(scene.provenance['bindings'], saved.provenance['bindings']);
          final expectedIntent = Map<String, dynamic>.from(saved.intent)
            ..remove('voices');
          expect(scene.provenance['intent'], expectedIntent);
          for (final member in [scene.audioMember, scene.rawAudioMember!]) {
            expect(
              manifest.members.singleWhere((m) => m.name == member).sha256,
              sha256.convert(_wav(sample: i + 1)).toString(),
            );
            if (i == 0 || i == 394) {
              final audio = await package.materializeMember(book, member);
              expect(await audio.readAsBytes(), _wav(sample: i + 1));
            }
          }
        }
      } finally {
        await package.dispose();
      }
      // A distinct repository and unavailable model force package-only replay.
      final offline = _ScopedOfflineEngine('kokoro');
      final reopened = await fishController(
        offline,
        preference: 'kokoro',
        renderedSceneRepository: RenderedSceneRepository(
          Directory('${temp.path}/offline-scenes'),
        ),
      );
      await reopened.importFilePaths([output.path]);
      expect(reopened.voices.map((v) => v.id), catalogue.map((v) => v.id));
      final copied = await reopened.exportDocumentToPath(
        '${temp.path}/reopened-copy.radoc',
        audioBook: true,
      );
      expect(
        copied,
        isNotNull,
        reason:
            '${reopened.statusMessage} ${reopened.feedbackOperations.map((op) => op.error).whereType<String>().join('; ')}',
      );
      final copyPackage = RadocAudioPackage();
      try {
        final copy = (await copyPackage.open(copied!)).manifest;
        expect(copy.renderingComplete, true);
        expect(copy.intent['engineId'], 'fish_drama3_8bit');
        expect(copy.intent['voices'], manifest.intent['voices']);
        expect(
          copy.scenes.map((s) => s.toJson()),
          manifest.scenes.map((s) => s.toJson()),
        );
        Map<String, String> audioHashes(RadocAudioManifest book) => {
          for (final member in book.members)
            if (member.name.endsWith('.wav')) member.name: member.sha256,
        };
        expect(audioHashes(copy), audioHashes(manifest));
      } finally {
        await copyPackage.dispose();
      }
      await reopened.importFilePaths([copied.path]);
      await reopened.startPlayback();
      expect(offline.requests, hasLength(1), reason: reopened.statusMessage);
      var playing = offline.requests.single;
      var count = 1;
      while (true) {
        final next = await playing.continuation!.next(
          count - 1,
          Completer<void>().future,
        );
        if (next == null) break;
        expect(next.startWordIndex, playing.endWordIndex);
        playing = next;
        count++;
      }
      expect(count, 395);
      expect(playing.endWordIndex, 6661);
      expect(offline.modelCalls, 0);
      expect(offline.exports, isEmpty);
      await reopened.pausePlayback();
    },
    // This fixture writes and verifies two complete books before replaying all
    // 395 scenes. Its deadline only guards against a stalled test.
    timeout: const Timeout(Duration(minutes: 4)),
  );

  for (final difference in ['catalogue', 'precision', 'raw-engine']) {
    test(
      'republishing retains the scene catalogue for $difference mismatch',
      () async {
        final input = await legacyFishFixture(defect: difference);
        final package = RadocAudioPackage();
        try {
          final original = await package.open(input);
          final captured = original.manifest.scenes.first;
          final c = await fishController(
            _ScopedOfflineEngine('fish_drama3_8bit'),
          );
          await c.importFilePaths([input.path]);
          final output = await c.exportDocumentToPath(
            '${temp.path}/different-$difference.radoc',
            audioBook: true,
          );
          expect(output, isNotNull, reason: c.statusMessage);
          final book = await package.open(output!);
          expect(book.manifest.scenes.first.toJson(), captured.toJson());
          expect(
            (book.manifest.scenes[1].provenance['intent'] as Map).containsKey(
              'voices',
            ),
            false,
            reason: 'Identical, exactly scoped imported catalogues are shared.',
          );
        } finally {
          await package.dispose();
        }
      },
    );
  }

  test(
    'cold plain-document Save Book discovers previously committed scenes',
    () async {
      SharedPreferences.setMockInitialValues({
        'reader.ttsEngineId': 'fish_drama3_8bit',
      });
      final owner = _WholeSourceExportEngine();
      final support = await getApplicationSupportDirectory();
      final first = ReaderController(
        ttsEngine: owner,
        enablePlatformIntakeChannels: false,
        renderedSceneRepository: RenderedSceneRepository(
          Directory('${support.path}/rendered-scenes'),
        ),
      );
      late ReaderDocument document;
      try {
        await first.initialize();
        await loadFreshExportSource(first);
        document = first.document;
        expect(
          await first.exportAudioToPath('${temp.path}/before-restart.wav'),
          isNotNull,
        );
      } finally {
        await first.shutdownPreparation();
        first.dispose();
      }
      final unavailable = _ScopedOfflineEngine('fish_drama3_8bit');
      final cold = ReaderController(
        ttsEngine: unavailable,
        deferInitialSynthesis: true,
        enablePlatformIntakeChannels: false,
      );
      addTearDown(() async {
        await cold.shutdownPreparation();
        cold.dispose();
      });
      await cold.initialize();
      await cold.loadDocument(document);
      final output = await cold.exportDocumentToPath(
        '${temp.path}/after-restart.radoc',
        audioBook: true,
      );
      expect(output, isNotNull, reason: cold.statusMessage);
      final package = RadocAudioPackage();
      try {
        final book = await package.open(output!);
        expect(book.manifest.renderingComplete, true);
        expect(book.manifest.scenes, hasLength(owner.exports.length));
        expect(book.manifest.scenes, isNotEmpty);
        expect(book.manifest.totalWords, document.wordCount);
        expect(unavailable.modelCalls, 0);
        expect(unavailable.exports, isEmpty);
        expect(unavailable.requests, isEmpty);
      } finally {
        await package.dispose();
      }
    },
  );

  for (final outcome in ['success', 'failure', 'cancel', 'shutdown']) {
    test(
      'playback and export share publication admission across $outcome',
      () async {
        final store = _HeldPublicationRepository(
          Directory('${temp.path}/overlap-scenes'),
        );
        final owner = _WholeSourceExportEngine()..holdAfterFirst = true;
        final c = await fishController(
          owner,
          deferInitialSynthesis: false,
          renderedSceneRepository: store,
        );
        await loadFreshExportSource(c);
        await c.startPlayback();
        final exporting = c.exportAudioToPath('${temp.path}/overlap.wav');
        await owner.held.future;
        final playback = owner.synthesisRequests.single;
        final export = owner.wholeRequests.single;
        final rendered = owner.exports.first;
        final chunk = rendered.chunkPlan!.chunks.single;
        final cancellation = Completer<void>();
        TtsFinalizedAudioScene scene(bool Function() current) =>
            TtsFinalizedAudioScene(
              documentId: export.documentId!,
              generationId: 'overlap',
              sceneId: 'overlap',
              text: chunk.speakText,
              engineSpeakText: chunk.speakText,
              startWordIndex: chunk.startWordIndex,
              endWordIndex: chunk.endWordIndex,
              startOffset: 0,
              sceneTurns: const [],
              preparedBindings: const [],
              audioPath: rendered.outputPath,
              duration: const Duration(milliseconds: 10),
              engineId: 'fish_drama3_8bit',
              engineVersion: 'test',
              normalizationVersion: export.normalizationVersion!,
              capabilityProfileId: 'test',
              synthesisIdentity: 'test',
              translationSignature: 'test',
              synthesisRate: 1,
              assignmentRevision: export.assignmentRevision,
              cancelled: cancellation.future,
              isCurrent: current,
            );
        final barrier = _PublicationBarrier();
        addTearDown(() {
          if (!barrier.release.isCompleted) barrier.release.complete();
          if (!owner.release.isCompleted) owner.release.complete();
        });
        store.next = barrier;
        try {
          final initialCalls = store.calls;
          final first = playback.onRenderedScene!(scene(playback.isCurrent!));
          final firstResult = expectLater(
            first,
            outcome == 'failure' ? throwsStateError : completes,
          );
          await barrier.entered.future;
          var secondDone = false;
          final second = export.onRenderedScene!(scene(export.isCurrent!))
              .whenComplete(() => secondDone = true);
          final secondResult = expectLater(
            second,
            outcome == 'shutdown'
                ? throwsA(isA<PlanningCancelled>())
                : completes,
          );
          await Future<void>.delayed(Duration.zero);
          expect(secondDone, false);
          expect(store.calls, initialCalls + 1);
          expect(store.peakCalls, 1);
          Future<void>? shuttingDown;
          var shutdownDone = false;
          if (['cancel', 'shutdown'].contains(outcome)) {
            if (outcome == 'shutdown') {
              shuttingDown = c.shutdownPreparation().whenComplete(
                () => shutdownDone = true,
              );
            } else {
              await c.selectVoiceById('other');
            }
            cancellation.complete();
            await secondResult.timeout(const Duration(seconds: 2));
            expect(
              secondDone,
              true,
              reason:
                  'Cancelled waiting work detaches before active disk work drains.',
            );
            expect(store.calls, initialCalls + 1);
            if (outcome == 'shutdown') expect(shutdownDone, false);
          }
          if (outcome == 'failure') {
            barrier.release.completeError(
              StateError('first producer write failed'),
            );
          } else {
            barrier.release.complete();
          }
          await firstResult;
          await secondResult;
          await shuttingDown;
          if (outcome == 'shutdown') expect(shutdownDone, true);
          expect(store.peakCalls, 1);
          expect(
            store.calls,
            initialCalls + (['cancel', 'shutdown'].contains(outcome) ? 1 : 2),
          );
          owner.release.complete();
          expect(await exporting, outcome == 'shutdown' ? isNull : isNotNull);
          await c.pausePlayback();
        } finally {
          if (!barrier.release.isCompleted) barrier.release.complete();
          if (!owner.release.isCompleted) owner.release.complete();
          await exporting;
        }
      },
    );
  }

  test(
    'fresh whole-source export persists every window into a reusable book',
    () async {
      final owner = _WholeSourceExportEngine();
      final c = await fishController(owner, deferInitialSynthesis: false);
      await loadFreshExportSource(c);
      final words = c.document.wordCount;
      final result = await c.exportAudioToPath('${temp.path}/fresh.wav');
      expect(result, isNotNull, reason: c.statusMessage);
      expect(
        owner.exports.length,
        greaterThan(3),
        reason: 'Exercise later planning windows.',
      );
      expect(owner.requests, isEmpty, reason: 'Saving must not start speech.');
      expect(owner.synthesisRequests, isEmpty);
      final request = owner.wholeRequests.single;
      expect(request.sourceWordOffset, 0);
      final output = await c.exportDocumentToPath(
        '${temp.path}/fresh.radoc',
        audioBook: true,
      );
      expect(output, isNotNull, reason: c.statusMessage);
      final package = RadocAudioPackage();
      try {
        final book = await package.open(output!);
        expect(book.manifest.renderingComplete, true);
        expect(book.manifest.scenes, hasLength(owner.exports.length));
        var end = 0;
        for (final (i, scene) in book.manifest.scenes.indexed) {
          final rendered = owner.exports[i];
          final chunk = rendered.chunkPlan!.chunks.single;
          expect(scene.startWord, end);
          expect(scene.endWord, chunk.endWordIndex);
          end = scene.endWord;
          expect(scene.rawAudioMember, isNotNull);
          final raw = await package.materializeMember(
            book,
            scene.rawAudioMember!,
          );
          final finalAudio = await package.materializeMember(
            book,
            scene.audioMember,
          );
          expect(
            await raw.readAsBytes(),
            await File('${rendered.outputPath}.raw.wav').readAsBytes(),
          );
          expect(
            await finalAudio.readAsBytes(),
            await File(rendered.outputPath).readAsBytes(),
          );
          expect(
            (scene.dependencies['raw'] as Map)['engineId'],
            'fish_drama3_8bit',
          );
          expect(
            scene.provenance['rawArtifactIdentity'],
            startsWith('wav-sha256:'),
          );
          expect(scene.provenance['bindings'], isNotEmpty);
          expect(
            (scene.provenance['intent'] as Map)['engineId'],
            'fish_drama3_8bit',
          );
          expect(
            (scene.provenance['sceneTurns'] as List).single['startWord'],
            scene.startWord,
          );
        }
        expect(end, words);
      } finally {
        await package.dispose();
      }
      final renderedCount = owner.exports.length;
      expect(
        request.assignmentRevision,
        c.voiceAssignmentState.requestedRevision,
      );
      expect(
        request.isCurrent!(),
        false,
        reason: 'A returned export has retired.',
      );
      await c.importFilePaths([output.path]);
      await c.startPlayback();
      var playing = owner.requests.last;
      var sequence = 0;
      while (true) {
        final next = await playing.continuation!.next(
          sequence++,
          Completer<void>().future,
        );
        if (next == null) break;
        playing = next;
      }
      expect(
        owner.exports,
        hasLength(renderedCount),
        reason: 'Reopen reuses every export scene.',
      );
      await c.pausePlayback();
      await c.assignVoiceToCast('cast_character_mara', 'other');
      await c.startPlayback();
      playing = owner.requests.last;
      sequence = 0;
      while (true) {
        final next = await playing.continuation!.next(
          sequence++,
          Completer<void>().future,
        );
        if (next == null) break;
        playing = next;
      }
      final regenerated = owner.exports.skip(renderedCount).toList();
      expect(
        regenerated.map(
          (r) => (
            r.chunkPlan!.chunks.single.startWordIndex,
            r.chunkPlan!.chunks.single.endWordIndex,
          ),
        ),
        [(8, 15), (26, 30)],
        reason: 'Fresh export metadata retains exact Character ownership.',
      );
      expect(
        regenerated.every((r) => r.chunkPlan!.chunks.single.voiceId == 'other'),
        true,
      );
      await c.pausePlayback();
      final edited = await c.exportDocumentToPath(
        '${temp.path}/fresh-edited.radoc',
        audioBook: true,
      );
      expect(edited, isNotNull, reason: c.statusMessage);
      final afterEdit = owner.exports.length;
      await c.importFilePaths([edited!.path]);
      await c.startPlayback();
      playing = owner.requests.last;
      sequence = 0;
      while (true) {
        final next = await playing.continuation!.next(
          sequence++,
          Completer<void>().future,
        );
        if (next == null) break;
        playing = next;
      }
      expect(
        owner.exports,
        hasLength(afterEdit),
        reason: 'Edited export scenes also survive save/reopen.',
      );
      await c.pausePlayback();
    },
  );

  for (final failure in ['cancel', 'disk', 'coverage']) {
    test(
      'offline conversion preserves output on $failure and can retry',
      () async {
        final owner = _WholeSourceExportEngine();
        final work = await temp.createTemp('offline-');
        final c = await fishController(
          owner,
          preparationSupervisor: DocumentPreparationSupervisor(
            repository: ReaderDocumentRepository('${work.path}/prepared'),
            resumeInterruptedFiles: true,
          ),
          renderedSceneRepository: RenderedSceneRepository(
            Directory('${work.path}/scenes'),
          ),
          deferInitialSynthesis: false,
        );
        final text = List.generate(
          36,
          (i) => 'Line $i. Ada stayed near the garden.',
        ).join('\n\n');
        final source = await File(
          '${temp.path}/source.txt',
        ).writeAsString(text);
        final output = File('${temp.path}/complete.radoc');
        final obstruction = Directory(output.path);
        final marker = File('${obstruction.path}/marker');
        if (failure == 'disk') {
          await obstruction.create();
          await marker.writeAsString('previous output');
        } else {
          await output.writeAsString('previous output');
        }
        final cancel = Completer<void>();
        var reachedPublication = false;
        owner.omitOpeningScene = failure == 'coverage';
        Future<File> convert(
          Future<void> cancelled,
          void Function(String) report,
        ) => c.convertOfflineBook(
          input: source,
          output: output,
          workDirectory: work,
          cancelled: cancelled,
          report: report,
        );
        await expectLater(
          convert(cancel.future, (message) {
            if (!message.startsWith('Publishing publication.')) return;
            reachedPublication = true;
            if (failure == 'cancel') cancel.complete();
          }),
          throwsA(anything),
        );
        expect(reachedPublication, failure != 'coverage');
        expect(await source.readAsString(), text);
        if (failure == 'disk') {
          expect(await marker.readAsString(), 'previous output');
          await obstruction.delete(recursive: true);
        } else {
          expect(await output.readAsString(), 'previous output');
        }
        expect(
          await temp.list().any((e) => e.path.contains('.radoc-stage-')),
          isFalse,
        );

        owner.omitOpeningScene = false;
        final retry = Completer<void>();
        final progress = <String>[];
        final published = await convert(retry.future, progress.add);
        retry.complete();
        if (!cancel.isCompleted) cancel.complete();
        expect(progress, contains('Text ranges 1. Reused 1.'));
        expect(
          progress.any((line) => line.startsWith('Analysis members ')),
          isTrue,
        );
        expect(
          owner.synthesisRequests,
          isEmpty,
          reason: 'The command never plays audio.',
        );
        final package = RadocAudioPackage();
        try {
          final book = await package.open(published);
          expect(book.manifest.preparationComplete, isTrue);
          expect(book.manifest.renderingComplete, isTrue);
          expect(book.manifest.analysisMembers, isEmpty);
          expect(book.manifest.totalWords, c.preparedWordCount);
        } finally {
          await package.dispose();
        }
      },
    );
  }

  test(
    'whole-source export from a later range keeps complete canonical coordinates',
    () async {
      final failures = <Object?>[];
      PlaybackInstrumentationService.instance.observer = (m) {
        if (m.metric == 'audioExportFailed') failures.add(m.value);
      };
      addTearDown(
        () => PlaybackInstrumentationService.instance.observer = null,
      );
      final owner = _WholeSourceExportEngine();
      final source = _DirectedRangeSource(
        ReaderDocumentRepository('${temp.path}/ranges'),
      );
      final c = await fishController(
        owner,
        preparationSupervisor: source,
        deferInitialSynthesis: false,
      );
      await c.importPastedText('Stay close. Wait here.');
      await c.startPlayback();
      final first = owner.synthesisRequests.single;
      final next = await first.continuation!.next(
        first.rangeSequence,
        Completer<void>().future,
      );
      next!.onRangeActive!();
      await next.continuation!.next(
        next.rangeSequence,
        Completer<void>().future,
      );
      await _until(() => c.hasCompleteDocumentSnapshot);
      expect(c.document.speakableText, 'Wait here.');
      await c.pausePlayback();
      expect(
        await c.exportAudioToPath('${temp.path}/all-ranges.wav'),
        isNotNull,
        reason: '${c.statusMessage} $failures',
      );
      expect(owner.wholeRequests.single.text, contains('Stay close.'));
      expect(owner.wholeRequests.single.text, contains('Wait here.'));
      expect(owner.wholeRequests.single.sourceWordOffset, 0);
      final reader = RenderedSceneRepository(
        Directory('${temp.path}/fish-scenes'),
      );
      try {
        final scenes = await reader.scenesForSource(
          source.request.effectiveSourceRevision,
        );
        expect(scenes.first.startWordIndex, 0);
        expect(scenes.last.endWordIndex, 4);
        final directions = scenes
            .expand(
              (s) => (s.intent['canonicalDirections'] as List).cast<Map>(),
            )
            .toList();
        expect(
          directions.map((d) => (d['startWord'], d['endWord'], d['delivery'])),
          [(0, 2, 'whispered'), (2, 4, 'shouted')],
        );
      } finally {
        await reader.dispose();
      }
    },
  );

  for (final fail in [false, true]) {
    test(
      'export scene count stays active until final publication ${fail ? 'fails' : 'succeeds'}',
      () async {
        final publication = Completer<void>();
        final owner = _WholeSourceExportEngine()
          ..finalCommitWait = publication.future;
        final c = await fishController(owner, deferInitialSynthesis: false);
        await loadFreshExportSource(c);
        final exporting = c.exportAudioToPath('${temp.path}/held-commit.wav');
        await owner.finalCommitEntered.future;
        final active = c.feedbackOperations.singleWhere(
          (op) => op.scope == 'Save audio',
        );
        expect(active.state, OperationState.running);
        expect(active.completedUnits, owner.exports.length);
        expect(active.completedUnits, greaterThan(3));
        expect(active.unit, 'scenes');
        expect(active.totalUnits, isNull);
        expect(active.fraction, isNull);
        expect(c.isExporting, true);
        if (fail) {
          publication.completeError(StateError('final WAV/JSON commit failed'));
        } else {
          publication.complete();
        }
        expect(await exporting, fail ? isNull : isNotNull);
        final terminal = c.feedbackOperations.singleWhere(
          (op) => op.key == active.key,
        );
        expect(
          terminal.state,
          fail ? OperationState.failed : OperationState.succeeded,
        );
        expect(terminal.completedUnits, active.completedUnits);
        expect(terminal.totalUnits, fail ? isNull : active.completedUnits);
      },
    );
  }

  test(
    'retired export cancellation cannot settle a successor progress generation',
    () async {
      final owner = _WholeSourceExportEngine();
      final c = await fishController(owner, deferInitialSynthesis: false);
      await loadFreshExportSource(c);
      expect(await c.exportAudioToPath('${temp.path}/first.wav'), isNotNull);
      final old = c.feedbackOperations.singleWhere(
        (op) => op.scope == 'Save audio',
      );
      final oldCancellation = owner.cancelled;
      owner.cancelled = Completer<void>();
      final commit = Completer<void>();
      owner.finalCommitWait = commit.future;
      final exporting = c.exportAudioToPath('${temp.path}/second.wav');
      await owner.finalCommitEntered.future;
      final active = c.feedbackOperations.singleWhere(
        (op) => op.scope == 'Save audio' && !op.state.isTerminal,
      );
      expect(active.key, isNot(old.key));
      oldCancellation.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        c.feedbackOperations.singleWhere((op) => op.key == active.key).state,
        OperationState.running,
      );
      commit.complete();
      expect(await exporting, isNotNull);
      expect(
        c.feedbackOperations.singleWhere((op) => op.key == active.key).state,
        OperationState.succeeded,
      );
    },
  );

  test(
    'same-document export cancellation keeps saved scene count when late assembly fails',
    () async {
      final publication = Completer<void>();
      final owner = _WholeSourceExportEngine()
        ..finalCommitWait = publication.future;
      final c = await fishController(owner, deferInitialSynthesis: false);
      await loadFreshExportSource(c);
      final exporting = c.exportAudioToPath(
        '${temp.path}/cancelled-commit.wav',
      );
      await owner.finalCommitEntered.future;
      final active = c.feedbackOperations.singleWhere(
        (op) => op.scope == 'Save audio',
      );
      owner.cancelled.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        c.feedbackOperations.singleWhere((op) => op.key == active.key).state,
        OperationState.cancelled,
      );
      await c.selectVoiceById('other');
      c.showStatusMessage('New voice owns status');
      publication.completeError(StateError('obsolete final commit failed'));
      expect(await exporting, isNull);
      final terminal = c.feedbackOperations.singleWhere(
        (op) => op.key == active.key,
      );
      expect(terminal.state, OperationState.cancelled);
      expect(terminal.completedUnits, active.completedUnits);
      expect(terminal.totalUnits, isNull);
      expect(c.statusMessage, 'New voice owns status');
    },
  );

  for (final terminal in ['document', 'voice', 'rate', 'cancel']) {
    test(
      'whole-source export rejects late $terminal scene and keeps committed prefix',
      () async {
        final owner = _WholeSourceExportEngine()..holdAfterFirst = true;
        final c = await fishController(owner, deferInitialSynthesis: false);
        await loadFreshExportSource(c);
        final source = c.document.normalizedImportResult.sourceFingerprint;
        final exporting = c.exportAudioToPath('${temp.path}/obsolete.wav');
        await owner.held.future;
        expect(owner.exports, hasLength(1));
        final progress = c.feedbackOperations.singleWhere(
          (op) => op.scope == 'Save audio',
        );
        expect(progress.state, OperationState.running);
        expect(progress.completedUnits, 1);
        expect(progress.totalUnits, isNull);
        switch (terminal) {
          case 'document':
            await c.loadDocument(
              DocumentImportService().importPastedText('New owner.'),
            );
          case 'voice':
            await c.selectVoiceById('other');
          case 'rate':
            await c.setVoiceSpeed(1.2);
          case 'cancel':
            owner.cancelled.complete();
        }
        c.showStatusMessage('New owner status');
        owner.release.complete();
        final capturedWavContinues = ['voice', 'rate'].contains(terminal);
        expect(await exporting, capturedWavContinues ? isNotNull : isNull);
        expect(
          c.feedbackOperations
              .where((op) => op.scope == 'Save audio')
              .last
              .state,
          capturedWavContinues
              ? OperationState.succeeded
              : OperationState.cancelled,
        );
        expect(
          c.feedbackOperations
              .where((op) => op.scope == 'Save audio')
              .last
              .completedUnits,
          1,
          reason: 'Skipped old-intent callbacks are not persisted scenes.',
        );
        if (terminal != 'cancel') expect(c.statusMessage, 'New owner status');
        expect(owner.requests, isEmpty);
        // The fake deliberately delivers an obsolete callback. The controller
        // writer and repository must independently reject it before admission.
        final reader = RenderedSceneRepository(
          Directory('${temp.path}/fish-scenes'),
        );
        try {
          final scenes = await reader.scenesForSource(source);
          expect(scenes, hasLength(1));
          expect(scenes.single.startWordIndex, 0);
        } finally {
          await reader.dispose();
        }
      },
    );
  }

  test(
    'legacy Fish character edit retains the original catalogue after a profile refresh',
    () async {
      final original =
          jsonDecode(
                await File(
                  'test/fixtures/s11_fish_legacy/manifest.json',
                ).readAsString(),
              )
              as Map;
      final originalCatalogue = (original['intent'] as Map)['voices'] as List;
      final refreshedCatalogue = [
        for (final voice in originalCatalogue.cast<Map>())
          {...voice, if (voice['id'] == 'library_fishfreya') 'locale': 'en-GB'},
      ];
      final owner = _ScopedOfflineEngine('fish_drama3_8bit')
        ..renderAvailable = true
        ..voiceProfiles = [
          for (final voice in refreshedCatalogue)
            VoiceProfile(
              id: voice['id'] as String,
              label: voice['label'] as String,
              locale: voice['locale'] as String,
              gender: VoiceGender.values.byName(voice['gender'] as String),
              rawValue: const {},
            ),
        ];
      final c = await fishController(
        owner,
        engineFactory: (id, _) =>
            _ScopedOfflineEngine(id)..renderAvailable = true,
      );
      await c.importFilePaths([(await legacyFishFixture()).path]);
      final compacted = await c.exportDocumentToPath(
        '${temp.path}/compacted-fish.radoc',
        audioBook: true,
      );
      expect(compacted, isNotNull, reason: c.statusMessage);
      await c.importFilePaths([compacted!.path]);
      await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
      await c.startPlayback();
      expect(owner.requests, hasLength(1), reason: c.statusMessage);
      var request = owner.requests.single;
      var sequence = 0;
      final admitted = <int>[];
      while (true) {
        admitted.add(request.startWordIndex);
        final next = await request.continuation!.next(
          sequence++,
          Completer<void>().future,
        );
        if (next == null) break;
        request = next;
      }
      expect(admitted, [0, 8, 15, 17, 24, 26, 30]);
      expect(
        owner.exports.map(
          (r) => (
            r.chunkPlan!.chunks.single.startWordIndex,
            r.chunkPlan!.chunks.single.endWordIndex,
          ),
        ),
        [(8, 15), (26, 30)],
      );
      expect(
        owner.exports.every(
          (r) => r.chunkPlan!.chunks.single.voiceId == 'library_fishadrian',
        ),
        true,
      );
      await c.pausePlayback();
      final output = await c.exportDocumentToPath(
        '${temp.path}/edited-fish.radoc',
        audioBook: true,
      );
      expect(output, isNotNull, reason: c.statusMessage);
      final package = RadocAudioPackage();
      try {
        final book = await package.open(output!);
        expect(
          (book.manifest.intent['characterSelections']
              as Map)['cast_character_mara'],
          'library_fishadrian',
        );
        expect(book.manifest.scenes, hasLength(7));
        expect(book.manifest.intent['voices'], originalCatalogue);
        for (final (i, scene) in book.manifest.scenes.indexed) {
          final file = await package.materializeMember(book, scene.audioMember);
          final raw = await package.materializeMember(
            book,
            scene.rawAudioMember!,
          );
          final rawBytes = _boundaryWav(
            sample: [1, 5].contains(i) ? 777 : 1000 + i,
          );
          expect(await raw.readAsBytes(), rawBytes);
          if ([0, 3, 4].contains(i)) {
            expect(await file.readAsBytes(), rawBytes);
          } else {
            expect(
              (await file.length()),
              lessThan(rawBytes.length),
              reason:
                  'Native boundary policy must trim the fixture\'s long onset.',
            );
          }
          final intent = scene.provenance['intent'] as Map;
          if ([1, 5].contains(i)) {
            expect(intent['voices'], refreshedCatalogue);
          } else {
            expect(intent, isNot(contains('voices')));
          }
          if ([2, 6].contains(i)) {
            final historical = (original['scenes'] as List)[i] as Map;
            expect(
              scene.dependencies['raw'],
              (historical['dependencies'] as Map)['raw'],
            );
            expect(
              scene.provenance['bindings'],
              (historical['provenance'] as Map)['bindings'],
            );
            expect({
              ...intent,
              'voices': book.manifest.intent['voices'],
            }, (historical['provenance'] as Map)['intent']);
            expect(
              scene.provenance['predecessorRawArtifactIdentity'],
              'wav-sha256:${sha256.convert(_boundaryWav(sample: 777))}',
            );
          }
        }
      } finally {
        await package.dispose();
      }
      await c.importFilePaths([output.path]);
      await c.startPlayback();
      request = owner.requests.last;
      sequence = 0;
      while (true) {
        final next = await request.continuation!.next(
          sequence++,
          Completer<void>().future,
        );
        if (next == null) break;
        request = next;
      }
      expect(
        owner.exports,
        hasLength(2),
        reason: 'Saved edited scenes must be reusable.',
      );
      final store = RenderedSceneRepository(
        Directory('${temp.path}/fish-scenes'),
      );
      try {
        final scenes = await store.scenesForSource('synthetic-s3-dialogue');
        expect(
          scenes.map((s) => s.startWordIndex),
          [8, 15, 26, 30],
          reason:
              'Only two syntheses and their two immediate boundary dependents are republished.',
        );
        for (final scene in scenes.where(
          (s) => [15, 30].contains(s.startWordIndex),
        )) {
          expect(
            scene.intent['voices'],
            hasLength(3),
            reason:
                'Boundary-only repair retains the original compacted catalogue.',
          );
        }
        expect(
          Directory('${temp.path}/fish-scenes/scenes-flac-v2')
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.json')),
          hasLength(4),
          reason: 'Reopen must not publish another derivative or synthesis.',
        );
      } finally {
        await store.dispose();
      }
      // Moving a compacted 8-bit scene under a new 4-bit root must preserve
      // its original catalogue, exact bindings and dependency scope.
      await c.setTtsEngineId('fish_drama3_4bit');
      final moved = await c.exportDocumentToPath(
        '${temp.path}/moved-fish.radoc',
        audioBook: true,
      );
      expect(moved, isNotNull, reason: c.statusMessage);
      final movedPackage = RadocAudioPackage();
      try {
        final before = await movedPackage.open(output);
        final after = await movedPackage.open(moved!);
        expect(after.manifest.intent['engineId'], 'fish_drama3_4bit');
        expect(after.manifest.intent['voices'], hasLength(5));
        for (final (i, scene) in after.manifest.scenes.indexed) {
          final prior = before.manifest.scenes[i];
          expect(scene.dependencies, prior.dependencies);
          expect(scene.provenance['bindings'], prior.provenance['bindings']);
          final captured = scene.provenance['intent'] as Map;
          expect(captured['engineId'], 'fish_drama3_8bit');
          expect(
            captured['voices'],
            [1, 5].contains(i) ? refreshedCatalogue : originalCatalogue,
          );
        }
        await c.importFilePaths([moved.path]);
        final repeated = await c.exportDocumentToPath(
          '${temp.path}/moved-again.radoc',
          audioBook: true,
        );
        expect(repeated, isNotNull, reason: c.statusMessage);
        final roundTrip = await movedPackage.open(repeated!);
        expect(
          roundTrip.manifest.scenes.map((s) => s.toJson()),
          after.manifest.scenes.map((s) => s.toJson()),
          reason: 'A subsequent save must not borrow the new root catalogue.',
        );
      } finally {
        await movedPackage.dispose();
      }
    },
  );

  for (final defect in ['binding', 'precision', 'attribution']) {
    test(
      'legacy Fish refuses missing or mismatched $defect ownership evidence',
      () async {
        final owner = _ScopedOfflineEngine('fish_drama3_8bit')
          ..renderAvailable = true;
        final c = await fishController(owner);
        await c.importFilePaths([
          (await legacyFishFixture(defect: defect)).path,
        ]);
        await c.startPlayback();
        expect(c.statusMessage, contains('lacks unambiguous voice ownership'));
        expect(owner.exports, isEmpty);
        expect(owner.requests, isEmpty);
      },
    );
  }

  for (final preference in ['kokoro', 'fish_drama3_4bit']) {
    test(
      'later legacy Fish demand hands $preference to published Fish8 with one Play',
      () async {
        final old = _ScopedOfflineEngine(preference)..renderAvailable = true;
        final replacement = _ScopedOfflineEngine('fish_drama3_8bit')
          ..renderAvailable = true;
        final c = await fishController(
          old,
          preference: preference,
          engineFactory: (id, _) {
            expect(id, 'fish_drama3_8bit');
            return replacement;
          },
        );
        await c.importFilePaths([(await legacyFishFixture()).path]);
        await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
        await c.startPlayback();
        expect(old.requests.single.startWordIndex, 0);
        expect(old.modelCalls, 0);
        final consumerExited = Completer<void>();
        final consumptionRequested = Completer<void>();
        final consumed = Completer<void>();
        old.consumerDrain = consumerExited.future;
        // Real engine shutdown joins its owned continuation. A handoff that
        // awaits replacement from inside that same continuation would deadlock.
        final demand = old.requests.single.continuation!
            .demandNext(
              0,
              Completer<void>().future,
              awaitConsumed: () {
                consumptionRequested.complete();
                return consumed.future;
              },
            )
            .whenComplete(() {
              if (!consumerExited.isCompleted) consumerExited.complete();
            });
        try {
          await consumptionRequested.future;
          expect(replacement.modelCalls, 0);
          expect(
            old.requests.single.isCurrent!(),
            isTrue,
            reason: 'Prefetch must not retire an inaudible prefix.',
          );
          consumed.complete();
          await expectLater(
            demand.timeout(const Duration(seconds: 3)),
            throwsA(isA<PlanningCancelled>()),
          );
        } finally {
          if (!consumerExited.isCompleted) consumerExited.complete();
        }
        await _until(() => replacement.requests.isNotEmpty);
        expect(replacement.requests.single.startWordIndex, 8);
        var request = replacement.requests.single;
        var sequence = 0;
        while (true) {
          final next = await request.continuation!.next(
            sequence++,
            Completer<void>().future,
          );
          if (next == null) break;
          request = next;
        }
        expect(old.exports, isEmpty);
        expect(
          replacement.exports.map(
            (r) => r.chunkPlan!.chunks.single.startWordIndex,
          ),
          [8, 26],
        );
        expect(
          replacement.exports.first.predecessorRawArtifactIdentity,
          'wav-sha256:${sha256.convert(_boundaryWav(sample: 1000))}',
        );
        expect(
          replacement.exports.first.predecessorTrailingSilence,
          const Duration(milliseconds: 100),
        );
        expect(c.runningTtsEngineId, 'fish_drama3_8bit');
        await c.pausePlayback();
        final output = await c.exportDocumentToPath(
          '${temp.path}/handoff-edited.radoc',
          audioBook: true,
        );
        expect(output, isNotNull, reason: c.statusMessage);
        await c.importFilePaths([output!.path]);
        await c.startPlayback();
        request = replacement.requests.last;
        sequence = 0;
        while (true) {
          final next = await request.continuation!.next(
            sequence++,
            Completer<void>().future,
          );
          if (next == null) break;
          request = next;
        }
        expect(
          replacement.exports,
          hasLength(2),
          reason: 'Handoff output must survive saving and reopening.',
        );
      },
    );
  }

  test(
    'explicit engine change after book open is not replaced by published engine',
    () async {
      final old = _ScopedOfflineEngine('kokoro');
      final explicit = _ScopedOfflineEngine('fish_drama3_4bit')
        ..renderAvailable = true;
      final selected = <String>[];
      final c = await fishController(
        old,
        preference: 'kokoro',
        engineFactory: (id, _) {
          selected.add(id);
          return explicit;
        },
      );
      await c.importFilePaths([(await legacyFishFixture()).path]);
      await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
      await c.setTtsEngineId('fish_drama3_4bit');
      await c.startPlayback();
      expect(selected, ['fish_drama3_4bit']);
      expect(
        explicit.exports.single.chunkPlan!.chunks.single.startWordIndex,
        0,
      );
      expect(c.runningTtsEngineId, 'fish_drama3_4bit');
    },
  );

  for (final terminal in ['pause', 'document', 'selection']) {
    test(
      'prefetched handoff rejects $terminal before prefix consumption',
      () async {
        final old = _ScopedOfflineEngine('kokoro');
        final target = _ScopedOfflineEngine('fish_drama3_8bit')
          ..renderAvailable = true;
        final explicit = _ScopedOfflineEngine('fish_drama3_4bit')
          ..renderAvailable = true;
        final selections = <String>[];
        final c = await fishController(
          old,
          preference: 'kokoro',
          engineFactory: (id, _) {
            selections.add(id);
            return id == 'fish_drama3_8bit' ? target : explicit;
          },
        );
        await c.importFilePaths([(await legacyFishFixture()).path]);
        await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
        await c.startPlayback();
        final entered = Completer<void>();
        final consumed = Completer<void>();
        final cancelled = Completer<void>();
        final demand = old.requests.single.continuation!.demandNext(
          0,
          cancelled.future,
          awaitConsumed: () {
            entered.complete();
            return consumed.future;
          },
        );
        final failure = expectLater(demand, throwsA(isA<PlanningCancelled>()));
        await entered.future;
        expect(selections, isEmpty);
        switch (terminal) {
          case 'pause':
            await c.pausePlayback();
          case 'document':
            await c.importPastedText('Replacement document.');
          case 'selection':
            await c.setTtsEngineId('fish_drama3_4bit');
        }
        if (terminal == 'pause') {
          cancelled.complete();
        } else {
          consumed.complete();
        }
        await failure;
        expect(
          selections,
          terminal == 'selection' ? ['fish_drama3_4bit'] : isEmpty,
        );
        expect(target.requests, isEmpty);
        expect(target.exports, isEmpty);
        expect(explicit.requests, isEmpty);
        expect(explicit.exports, isEmpty);
      },
    );

    test(
      'later published-engine handoff rejects $terminal during preparation',
      () async {
        final old = _ScopedOfflineEngine('kokoro');
        final held = _HeldScopedBookEngine()..renderAvailable = true;
        final last = _ScopedOfflineEngine('fish_drama3_4bit')
          ..renderAvailable = true;
        final c = await fishController(
          old,
          preference: 'kokoro',
          engineFactory: (id, _) => id == 'fish_drama3_8bit' ? held : last,
        );
        await c.importFilePaths([(await legacyFishFixture()).path]);
        await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
        await c.startPlayback();
        await expectLater(
          old.requests.single.continuation!.demandNext(
            0,
            Completer<void>().future,
            awaitConsumed: () async {},
          ),
          throwsA(isA<PlanningCancelled>()),
        );
        await held.started.future;
        final cancellation = switch (terminal) {
          'pause' => c.pausePlayback(),
          'document' => c.importPastedText('Replacement document.'),
          _ => c.setTtsEngineId('fish_drama3_4bit'),
        };
        held.release.complete();
        await cancellation;
        await _until(() => !c.isInitializing && !c.hasPendingPlaybackIntent);
        expect(held.exports, isEmpty);
        expect(held.requests, isEmpty);
        expect(last.exports, isEmpty);
        expect(last.requests, isEmpty);
      },
    );
  }

  test(
    'legacy two-argument consumer cannot hand off without playback evidence',
    () async {
      final old = _ScopedOfflineEngine('kokoro');
      final target = _ScopedOfflineEngine('fish_drama3_8bit')
        ..renderAvailable = true;
      final c = await fishController(
        old,
        preference: 'kokoro',
        engineFactory: (_, _) => target,
      );
      await c.importFilePaths([(await legacyFishFixture()).path]);
      await c.assignVoiceToCast('cast_character_mara', 'library_fishadrian');
      await c.startPlayback();
      await expectLater(
        old.requests.single.continuation!.next(0, Completer<void>().future),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('confirm consumed audio'),
          ),
        ),
      );
      expect(old.requests.single.isCurrent!(), true);
      expect(target.exports, isEmpty);
      expect(target.modelCalls, 0);
    },
  );
}

class _RestoreTrackingController extends ReaderController {
  _RestoreTrackingController(TtsEngine engine)
    : super(
        ttsEngine: engine,
        deferInitialSynthesis: true,
        enablePlatformIntakeChannels: false,
      );

  bool restored = false;

  @override
  Future<bool> restoreLastOpenedDocument() async {
    restored = await super.restoreLastOpenedDocument();
    return restored;
  }
}

Future<void> _until(bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Timed out awaiting book owner');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _OfflineEngine
    implements
        TtsEngine,
        RenderedAudioPlaybackCapable,
        AudioExportCapable,
        ModelPreparationCapable,
        TtsResourceProgressCapable {
  int modelCalls = 0;
  int modelPreparations = 0;
  bool renderAvailable = false;
  int renderedFrames = 240;
  bool fishPublication = false;
  String fishEngineId = 'fish_drama3_8bit';
  Completer<void>? packetGate;
  bool failAfterPacket = false;
  bool previousNarratorFirst = false;
  final selectedVoices = <String>[];
  ({Completer<void> started, Completer<void> finish, bool fails})?
  _heldPreparation;
  ({Completer<void> started, Completer<void> finish, bool fails})
  holdModelPreparation({bool fails = true}) => _heldPreparation = (
    started: Completer<void>(),
    finish: Completer<void>(),
    fails: fails,
  );
  final exports = <TtsExportRequest>[];
  final requests = <TtsRenderedAudioRequest>[];
  @override
  void Function()? onStart;
  @override
  void Function(String?)? onStatus;
  @override
  void Function(TtsProgressUpdate)? onProgress;
  @override
  void Function()? onComplete;
  @override
  void Function(String)? onError;
  @override
  void Function(TtsPlaybackActivity)? onActivity;
  @override
  void Function(TtsDebugTraceSnapshot)? onDebugTrace;
  @override
  void Function(TtsResourceProgress?)? onResourceProgress;
  @override
  Future<void> initialize() async {
    modelCalls++;
    if (!renderAvailable && _heldPreparation == null) {
      throw StateError('No installed model');
    }
  }

  @override
  Future<void> prepareSelectedModel() async {
    modelPreparations++;
    final held = _heldPreparation;
    if (held == null) return;
    _heldPreparation = null;
    final operationId = 'model-test-$modelPreparations';
    final epoch = modelPreparations;
    onResourceProgress?.call(
      TtsResourceProgress(
        operationId: operationId,
        ownerEpoch: epoch,
        stage: 'modelLoad',
        message: 'Loading speech model',
      ),
    );
    held.started.complete();
    await held.finish.future;
    onResourceProgress?.call(
      TtsResourceProgress(
        operationId: operationId,
        ownerEpoch: epoch,
        stage: 'modelLoad',
        message: held.fails ? 'Model preparation failed' : 'Speech model ready',
        state: held.fails ? OperationState.failed : OperationState.succeeded,
        error: held.fails ? 'No installed model' : null,
      ),
    );
    if (held.fails) throw StateError('No installed model');
  }

  @override
  Future<List<VoiceProfile>> loadVoices() async => [
    for (final id in [
      if (previousNarratorFirst) 'other',
      'published',
      if (!previousNarratorFirst) 'other',
      'library_fishadrian',
      'library_fishfreya',
      'library_fishhannah',
    ])
      VoiceProfile(id: id, label: id, locale: 'en-US', rawValue: const {}),
  ];
  @override
  Future<void> selectVoice(VoiceProfile voice) async =>
      selectedVoices.add(voice.id);
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<TtsExportResult> exportAudio(TtsExportRequest request) async {
    exports.add(request);
    final chunk = request.chunkPlan!.chunks.single;
    final binding = PreparedVoiceBinding(
      voiceId: chunk.voiceId,
      voiceDigest: 'fixture-${chunk.voiceId}',
      modelDigest: 'fixture-$fishEngineId-model',
      engineVersion: _fishFixtureEngineVersion,
      pronunciationProfileId: 'en-us-core',
      bindingRevision: 1,
      documentId: request.documentId!,
    );
    File? rawFile;
    String? rawIdentity;
    var duration = Duration(
      microseconds: (renderedFrames * 1000000 / 24000).round(),
    );
    if (fishPublication) {
      final bytes = _boundaryWav(sample: 777);
      rawFile = await File('${request.outputPath}.raw.wav').writeAsBytes(bytes);
      rawIdentity = 'wav-sha256:${sha256.convert(bytes)}';
      final correction = const SynthesisBoundaryPolicy().correctWavFileSync(
        chunkId: chunk.chunkId,
        wavFilePath: rawFile.path,
        boundaryClass: chunk.boundaryClass,
        isInitialChunk: request.predecessorRawArtifactIdentity == null,
        isResumedChunk: false,
        previousArtifactIdentity: request.predecessorRawArtifactIdentity,
        previousTrailingSilence: request.predecessorTrailingSilence,
      );
      duration = correction.duration;
      await File(request.outputPath).writeAsBytes(
        await File(correction.audioPath ?? rawFile.path).readAsBytes(),
      );
    } else {
      await File(request.outputPath).writeAsBytes(_wav(frames: renderedFrames));
    }
    Completer<TtsRenderedSceneCompletion>? packetCompletion;
    if (packetGate != null) {
      packetCompletion = Completer<TtsRenderedSceneCompletion>();
      unawaited(
        packetCompletion.future.then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {},
        ),
      );
      await request.onPlayablePacket!(
        TtsPlayableAudioPacket(
          packet: SpeechAudioPacket(
            sessionId: request.sessionId!,
            generationId: 'export-test',
            chunkId: chunk.chunkId,
            audioPath: request.outputPath,
            packetIndex: 0,
            frameStart: 0,
            frameCount: 240,
            sampleRate: 24000,
          ),
          sceneId: chunk.chunkId,
          text: chunk.speakText,
          startWordIndex: request.sourceWordOffset + chunk.startWordIndex,
          endWordIndex: request.sourceWordOffset + chunk.endWordIndex,
          startOffset: 0,
          sceneTurns: const [],
          sceneCompletion: packetCompletion.future,
        ),
      );
      await Future.any([packetGate!.future, request.cancelled!]);
      if (request.isCurrent?.call() == false || failAfterPacket) {
        final error = StateError('Packet render failed or became obsolete.');
        packetCompletion.completeError(error);
        throw error;
      }
    }
    await request.onRenderedScene?.call(
      TtsFinalizedAudioScene(
        documentId: request.documentId!,
        generationId: 'export-test',
        sceneId: chunk.chunkId,
        text: chunk.speakText,
        engineSpeakText: chunk.speakText,
        startWordIndex: request.sourceWordOffset + chunk.startWordIndex,
        endWordIndex: request.sourceWordOffset + chunk.endWordIndex,
        startOffset: 0,
        sceneTurns: fishPublication
            ? [
                NativeSpeechTurn(
                  voiceId: chunk.voiceId,
                  text: chunk.speakText,
                  segmentIds: chunk.segmentIds,
                  startWord: request.sourceWordOffset + chunk.startWordIndex,
                  endWord: request.sourceWordOffset + chunk.endWordIndex,
                  bindingFingerprint: binding.fingerprint,
                  bindingRevision: 1,
                  castId: chunk.castId,
                ),
              ]
            : [],
        preparedBindings: fishPublication ? [binding] : [],
        audioPath: request.outputPath,
        duration: duration,
        engineId: fishPublication ? fishEngineId : 'kokoro',
        engineVersion: fishPublication ? _fishFixtureEngineVersion : '2',
        normalizationVersion: request.normalizationVersion!,
        capabilityProfileId: fishPublication
            ? '$fishEngineId:macos:v1'
            : 'test',
        synthesisIdentity: 'test',
        translationSignature: 'test',
        synthesisRate: 1,
        assignmentRevision: request.assignmentRevision,
        cancelled: request.cancelled!,
        isCurrent: request.isCurrent!,
        rawAudioPath: rawFile?.path,
        rawArtifactIdentity: rawIdentity,
        predecessorRawArtifactIdentity: request.predecessorRawArtifactIdentity,
        boundaryPolicyVersion: fishPublication
            ? SynthesisBoundaryPolicy.version
            : null,
        boundaryClass: fishPublication ? chunk.boundaryClass.name : null,
        trailingSilenceMicros: fishPublication ? 100000 : null,
      ),
    );
    packetCompletion?.complete(
      TtsRenderedSceneCompletion(
        sceneId: chunk.chunkId,
        frameCount: 240,
        packetCount: 1,
        duration: const Duration(milliseconds: 10),
        onsetTrimFrames: 0,
      ),
    );
    return TtsExportResult(
      outputPath: request.outputPath,
      sidecarPath: '${request.outputPath}.json',
      duration: const Duration(milliseconds: 10),
      chunkCount: 1,
      voiceId: 'published',
      rate: 1,
      engineId: 'kokoro',
      engineVersion: '2',
    );
  }

  @override
  Future<void> playRendered(TtsRenderedAudioRequest request) async {
    requests.add(request);
    request.onPlaybackReady?.call(
      RenderedAudioPlaybackAcknowledgment(
        documentId: request.documentId,
        manifestIdentity: request.manifestIdentity,
        intentRevision: request.intentRevision,
        generationId: 'test',
      ),
    );
    request.onRangeActive?.call();
    onStart?.call();
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> pause() async {}
  @override
  void dispose() {}
  @override
  dynamic noSuchMethod(Invocation invocation) {
    modelCalls++;
    throw StateError('Unexpected synthesis call ${invocation.memberName}');
  }
}

const _fishFixtureEngineVersion =
    'mlx-audio-0.6.3-mlx-0.32.4-complete-v3-q0-native-cast-v1';

Uint8List _boundaryWav({required int sample}) =>
    _wav(sample: sample, frames: 12000, leading: 7200, trailing: 2400);

Uint8List _wav({
  int sample = 0,
  int frames = 240,
  int leading = 0,
  int trailing = 0,
}) {
  final b = ByteData(44 + frames * 2);
  void tag(int i, String s) {
    for (var k = 0; k < s.length; k++) {
      b.setUint8(i + k, s.codeUnitAt(k));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, b.lengthInBytes - 8, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, 24000, Endian.little);
  b.setUint32(28, 48000, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, frames * 2, Endian.little);
  for (var i = 44; i < b.lengthInBytes; i += 2) {
    final frame = (i - 44) ~/ 2;
    b.setInt16(
      i,
      frame >= leading && frame < frames - trailing ? sample : 0,
      Endian.little,
    );
  }
  return b.buffer.asUint8List();
}

class _HeldBookEngine extends _OfflineEngine {
  final started = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> initialize() async {
    started.complete();
    await release.future;
    await super.initialize();
  }
}

class _ScopedOfflineEngine extends _OfflineEngine
    implements TtsEngineIdentityCapable {
  _ScopedOfflineEngine(String id) {
    fishEngineId = id;
    fishPublication = id.startsWith('fish_drama3');
  }
  @override
  String get engineId => fishEngineId;
  @override
  String get engineVersion => fishPublication ? _fishFixtureEngineVersion : '2';
  List<VoiceProfile>? voiceProfiles;
  @override
  Future<List<VoiceProfile>> loadVoices() async =>
      voiceProfiles ?? await super.loadVoices();
  Future<void>? consumerDrain;
  @override
  Future<void> stop() async => await consumerDrain;
}

class _HeldScopedBookEngine extends _ScopedOfflineEngine {
  _HeldScopedBookEngine() : super('fish_drama3_8bit');
  final started = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> initialize() async {
    started.complete();
    await release.future;
    await super.initialize();
  }
}

// Controller/repository plumbing evidence, not acoustic or native inference
// evidence. Reuse the existing per-scene WAV fixture and real bounded planner.
class _WholeSourceExportEngine extends _ScopedOfflineEngine {
  _WholeSourceExportEngine() : super('fish_drama3_8bit') {
    renderAvailable = true;
  }
  final wholeRequests = <TtsExportRequest>[];
  final synthesisRequests = <TtsSpeakRequest>[];
  var cancelled = Completer<void>();
  Future<void>? finalCommitWait;
  final finalCommitEntered = Completer<void>();
  final held = Completer<void>();
  final release = Completer<void>();
  bool holdAfterFirst = false;
  bool omitOpeningScene = false;
  @override
  Future<void> speak(TtsSpeakRequest request) async {
    synthesisRequests.add(request);
    request.onPlaybackReady?.call(
      TtsPlaybackAcknowledgment(
        documentId: request.documentId!,
        assignmentRevision: request.assignmentRevision,
        generationId: 'controller-test',
        bindingFingerprints: const {},
      ),
    );
  }

  @override
  Future<TtsExportResult> exportAudio(TtsExportRequest request) async {
    wholeRequests.add(request);
    final cancellation = cancelled;
    final planner = SpeechPlanningSupervisor();
    var plan = request.chunkPlan!;
    TtsExportResult? result;
    try {
      while (true) {
        for (final chunk in plan.chunks) {
          if (holdAfterFirst && exports.length == 1 && !held.isCompleted) {
            held.complete();
            await release.future;
          }
          result = await super.exportAudio(
            TtsExportRequest(
              text: chunk.speakText,
              outputPath: '${request.outputPath}.${exports.length}.wav',
              documentId: request.documentId,
              sessionId: request.sessionId,
              normalizationVersion: request.normalizationVersion,
              chunkPlan: ChunkPlan(planId: plan.planId, chunks: [chunk]),
              onRenderedScene: omitOpeningScene && chunk.startWordIndex == 0
                  ? null
                  : request.onRenderedScene,
              assignmentRevision: request.assignmentRevision,
              sourceWordOffset: request.sourceWordOffset,
              cancelled: cancellation.future,
              isCurrent: () =>
                  !cancellation.isCompleted &&
                  (request.isCurrent?.call() ?? true),
            ),
          );
          if (cancellation.isCompleted || request.isCurrent?.call() == false) {
            throw StateError('Export cancelled or superseded.');
          }
        }
        final next = plan.nextSegmentId;
        if (next == null) break;
        plan = (await planner.plan(
          request.planningContext!,
          startSegmentId: next,
        )).plan;
      }
      if (finalCommitWait case final wait?) {
        if (!finalCommitEntered.isCompleted) finalCommitEntered.complete();
        await wait;
      }
      return result!;
    } finally {
      await planner.shutdown();
    }
  }
}

// Scale the real publication/package path with small deterministic WAVs. This
// tests full-book metadata bounds, not generation quality or emitted audio.
class _ManifestScaleEngine extends _ScopedOfflineEngine {
  _ManifestScaleEngine(this.catalogue, this.texts) : super('fish_drama3_8bit') {
    renderAvailable = true;
  }
  final List<VoiceProfile> catalogue;
  final List<String> texts;
  late ReaderDocument document;
  @override
  Future<List<VoiceProfile>> loadVoices() async => catalogue;

  @override
  Future<TtsExportResult> exportAudio(TtsExportRequest request) async {
    exports.add(request);
    final voice = request.chunkPlan!.chunks.first.voiceId;
    final binding = PreparedVoiceBinding(
      voiceId: voice,
      voiceDigest: artifactIdentity('voice-$voice'),
      modelDigest: artifactIdentity('fish-8bit-model-content'),
      engineVersion: engineVersion,
      pronunciationProfileId: 'en-us-core',
      bindingRevision: 1,
      documentId: request.documentId!,
    );
    var word = 0;
    String? predecessor;
    for (final (i, text) in texts.indexed) {
      final end = word + text.split(' ').length;
      final bytes = _wav(sample: i + 1);
      final audio = await File(
        '${request.outputPath}.$i.wav',
      ).writeAsBytes(bytes);
      final rawIdentity = 'wav-sha256:${sha256.convert(bytes)}';
      await request.onRenderedScene!(
        TtsFinalizedAudioScene(
          documentId: request.documentId!,
          generationId: 'full-book-export',
          sceneId: 'public-scene-$i',
          text: text,
          engineSpeakText: text,
          startWordIndex: word,
          endWordIndex: end,
          startOffset: document.charOffsetForWord(word),
          sceneTurns: [
            NativeSpeechTurn(
              voiceId: voice,
              text: text,
              segmentIds: [document.segmentForWordIndex(word)!.segmentId],
              startWord: word,
              endWord: end,
              bindingFingerprint: binding.fingerprint,
              bindingRevision: 1,
              directions: const [
                {'delivery': 'whispered'},
              ],
            ),
          ],
          preparedBindings: [binding],
          audioPath: audio.path,
          rawAudioPath: audio.path,
          duration: const Duration(milliseconds: 10),
          engineId: engineId,
          engineVersion: engineVersion,
          normalizationVersion: request.normalizationVersion!,
          capabilityProfileId: '$engineId:macos:v1',
          synthesisIdentity: artifactIdentity('full-book-synthesis-$i'),
          translationSignature: artifactIdentity('canonical-translator-v1'),
          synthesisRate: 1,
          assignmentRevision: request.assignmentRevision,
          cancelled: request.cancelled ?? Completer<void>().future,
          isCurrent: request.isCurrent!,
          rawArtifactIdentity: rawIdentity,
          predecessorRawArtifactIdentity: predecessor,
          boundaryPolicyVersion: SynthesisBoundaryPolicy.version,
          boundaryClass: 'paragraph',
          trailingSilenceMicros: 0,
        ),
      );
      predecessor = rawIdentity;
      word = end;
    }
    await File(request.outputPath).writeAsBytes(_wav());
    return TtsExportResult(
      outputPath: request.outputPath,
      sidecarPath: '${request.outputPath}.json',
      duration: Duration(milliseconds: 10 * texts.length),
      chunkCount: texts.length,
      voiceId: voice,
      rate: 1,
      engineId: engineId,
      engineVersion: engineVersion,
    );
  }
}

class _PublicationBarrier {
  final entered = Completer<void>();
  final release = Completer<void>();
}

class _HeldPublicationRepository extends RenderedSceneRepository {
  _HeldPublicationRepository(super.root);
  _PublicationBarrier? next;
  int calls = 0;
  int activeCalls = 0;
  int peakCalls = 0;
  @override
  Future<StoredRenderedScene?> publish(
    TtsFinalizedAudioScene scene, {
    required String sourceId,
    required Map<String, dynamic> intent,
    ({Directory directory, void Function(TransientRenderedScene) accept})?
    fallback,
  }) async {
    ++calls;
    ++activeCalls;
    if (activeCalls > peakCalls) peakCalls = activeCalls;
    final barrier = next;
    next = null;
    try {
      if (barrier != null) {
        barrier.entered.complete();
        await barrier.release.future;
      }
      return await super.publish(
        scene,
        sourceId: sourceId,
        intent: intent,
        fallback: fallback,
      );
    } finally {
      --activeCalls;
    }
  }
}

// A two-range source seam with real immutable checkpoint commits. This keeps
// the offset regression small while exercising the production complete merge.
class _DirectedRangeSource extends DocumentPreparationSupervisor {
  _DirectedRangeSource(ReaderDocumentRepository repository)
    : super(repository: repository);
  late DocumentPreparationRequest request;
  @override
  Future<DocumentPreparationResult> prepareRanges(
    DocumentPreparationRequest request, {
    Future<Uint8List> Function()? acquireBytes,
    String? cacheKey,
    Future<void> Function(DocumentIdentityMigration)? onIdentityMigration,
    required Future<void> Function(DocumentPreparationPublication)
    onPublication,
    void Function(PreparationProgress)? onProgress,
    void Function(CharacterDiscoveryPublication)? onCharacterDiscovery,
    Future<void> Function()? acquireSource,
    Future<void> Function()? onDrained,
  }) async {
    this.request = request.identityOnly;
    final checkpoint = await repository!.begin(
      sourceKey: cacheKey!,
      request: request,
    );
    ReaderDocument? last;
    var sourceOffset = 0;
    for (final (i, text) in ['Stay close.', 'Wait here.'].indexed) {
      final doc = DocumentImportService().importPastedText(text);
      final segment = doc.speechDocument.segments.first;
      last = ReaderDocument.fromNormalized(
        title: doc.title,
        type: doc.type,
        normalizedImportResult: doc.normalizedImportResult,
        dialogueAttributions: doc.dialogueAttributions,
        characterCastRegistry: doc.characterCastRegistry,
        documentVoiceAttribution: doc.documentVoiceAttribution,
        basePronunciationArtifacts: doc.basePronunciationArtifacts,
        baseSpeechAnnotations: const BaseSpeechAnnotationInferenceService()
            .infer(
              speechDocument: doc.speechDocument,
              displayDocument: doc.displayDocument,
              explicitIntents: [
                SpeechAnnotation(
                  annotationId: 'direction-$i',
                  segmentId: segment.segmentId,
                  kind: SpeechAnnotationKind.deliveryIntent,
                  startWord: 0,
                  endWord: 2,
                  confidence: 1,
                  source: SpeechAnnotationSource.userOverride,
                  deliveryIntent: i == 0
                      ? DeliveryIntent.whispered
                      : DeliveryIntent.shouted,
                ),
              ],
            ),
      );
      const codec = ReaderDocumentSerializationService();
      var encoded = codec.serializeToJsonString(last);
      for (final segment in last.speechDocument.segments) {
        encoded = encoded.replaceAll(
          '"${segment.segmentId}"',
          '"range${i}_${segment.segmentId}"',
        );
      }
      for (final block in last.displayDocument.blocks) {
        encoded = encoded.replaceAll(
          '"${block.blockId}"',
          '"range${i}_${block.blockId}"',
        );
      }
      for (final range in last.documentVoiceAttribution.ranges) {
        encoded = encoded.replaceAll(
          '"${range.rangeId}"',
          '"range${i}_${range.rangeId}"',
        );
      }
      last = codec.deserializeFromJsonString(encoded);
      final publication = DocumentPreparationPublication(
        request: request.identityOnly,
        sequence: i + 1,
        fragment: last,
        range: PreparedDocumentRange(
          sourceStart: sourceOffset,
          sourceEnd: sourceOffset + text.length,
          wordStart: i * 2,
          wordEnd: i * 2 + 2,
          segmentStart: i,
          segmentEnd: i + 1,
        ),
        coverage: const {
          PreparationStage.normalization,
          PreparationStage.mapping,
          PreparationStage.analysis,
          PreparationStage.pronunciation,
        },
        progress: const [],
        isLast: false,
      );
      sourceOffset += text.length;
      await checkpoint.commit(publication);
      await onPublication(publication);
    }
    await checkpoint.complete();
    return DocumentPreparationResult(
      request: request.identityOnly,
      outcome: DocumentPreparationOutcome.ready,
      document: last,
    );
  }
}
