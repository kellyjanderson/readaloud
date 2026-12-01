import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/controllers/reader_controller.dart';
import 'package:read_aloud/src/models/document_preparation.dart';
import 'package:read_aloud/src/models/radoc_audio_manifest.dart';
import 'package:read_aloud/src/models/voice_profile.dart';
import 'package:read_aloud/src/services/audio_artifact_store.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/playback_instrumentation_service.dart';
import 'package:read_aloud/src/services/radoc_audio_package.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';
import 'package:read_aloud/src/services/reader_document_serialization_service.dart';
import 'package:read_aloud/src/services/rendered_scene_repository.dart';
import 'package:read_aloud/src/services/synthesis_boundary_policy.dart';
import 'package:read_aloud/src/services/tts_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late _RecordingEngine engine;
  late ReaderController controller;
  late RenderedSceneRepository repository;
  late File output;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('reader-book-wav-');
    output = File('${temp.path}/export.wav');
    engine = _RecordingEngine();
    repository = RenderedSceneRepository(Directory('${temp.path}/scenes'));
    controller = ReaderController(
      ttsEngine: engine,
      deferInitialSynthesis: true,
      enablePlatformIntakeChannels: false,
      renderedSceneRepository: repository,
    );
    await controller.initialize();
  });

  tearDown(() async {
    await controller.shutdownPreparation();
    controller.dispose();
    await temp.delete(recursive: true);
  });

  test(
    'Save Audio admits every book range and its saved voice choices',
    () async {
      final book = await _writeBook(temp);
      await controller.importFilePaths([book.path]);
      expect(controller.hasCompleteDocumentSnapshot, isTrue);
      expect(controller.canExportAudio, isTrue);
      final opening = controller.document;
      expect(controller.preparedRangeCount, _texts.length);
      expect(controller.preparedRanges.single.fragment, same(opening));

      final progress = <PreparationProgress>[];
      final failures = <Object?>[];
      PlaybackInstrumentationService.instance.observer = (metric) {
        if (metric.metric == 'audioExportFailed') failures.add(metric.value);
      };
      addTearDown(
        () => PlaybackInstrumentationService.instance.observer = null,
      );
      controller.addListener(() {
        final report =
            controller.preparationProgress[PreparationStage.persistence];
        if (report?.scope == 'Save audio' && report?.unit == 'ranges') {
          progress.add(report!);
        }
      });
      final result = await controller.exportAudioToPath(output.path);

      expect(
        result?.outputPath,
        output.path,
        reason: '${controller.statusMessage} $failures',
      );
      final request = engine.requests.single;
      expect(request.text, _texts.join('\n\n'));
      expect(request.sourceWordOffset, 0);
      final speech = request.speechDocument!;
      expect(
        speech.segments.map((s) => s.ordinal),
        List.generate(_texts.length + 1, (i) => i),
      );
      expect(
        speech.segments.map((s) => s.wordCount).reduce((a, b) => a + b),
        speech.totalWordCount,
      );
      final context = request.planningContext!;
      expect(context.realization.voiceId, 'narrator');
      expect(context.realization.rate, 0.9);
      final routes = context.routes!;
      expect(
        routes.castVoiceAssignments.forCastId(_mara)?.effectiveVoiceId,
        'mara',
      );
      final dialogue = routes.documentVoiceAttribution.ranges.singleWhere(
        (r) => r.castId == _mara,
      );
      expect((dialogue.startWordIndex, dialogue.endWordIndex), (18, 20));
      expect(controller.document, same(opening));
      expect(controller.preparedRanges.single.fragment, same(opening));
      expect(engine.initializations, 0);
      expect(request.isCurrent!(), isFalse);
      expect(progress.map((p) => p.completed).toSet(), {
        for (var i = 0; i <= _texts.length; i++) i,
      });
      expect(
        progress
            .where((p) => p.completed == _texts.length)
            .every((p) => p.total == null),
        isTrue,
      );

      await controller.assignVoiceToCast(_mara, 'alternate');
      expect(await controller.exportAudioToPath(output.path), isNotNull);
      expect(
        engine.requests.last.planningContext!.routes!.castVoiceAssignments
            .forCastId(_mara)
            ?.effectiveVoiceId,
        'alternate',
      );
    },
  );

  test(
    'complete saved book exports the same PCM members as offline reopen',
    () async {
      final book = await _writeBook(temp, rendered: true);
      await controller.importFilePaths([book.path]);
      await controller.startPlayback();
      // Read the production controller's admitted package payloads in replay
      // order, using a consumer that never initializes synthesis or an audio sink.
      final replay = <int>[];
      final cancelled = Completer<void>();
      TtsRenderedAudioRequest? request = engine.playback.single;
      while (request != null) {
        replay.addAll(await _pcm(File(request.audioPath)));
        request = await request.continuation!.next(
          request.rangeSequence,
          cancelled.future,
        );
      }
      final result = await controller.exportAudioToPath(output.path);
      expect(result?.outputPath, output.path, reason: controller.statusMessage);
      expect(result?.chunkCount, _texts.length);
      expect(result?.engineId, 'kokoro');
      expect(await _pcm(output), replay);
      expect(replay, [
        for (var i = 0; i < _texts.length; i++) ..._sceneSamples(i),
      ]);
      expect(engine.requests, isEmpty);
      expect(engine.initializations, 0);
    },
  );

  test('saved WAV export projects a matching local FLAC replacement', () async {
    final book = await _writeBook(temp, rendered: true);
    final samples = List.generate(240, (i) => i - 120);
    final pcm = Int16List.fromList(samples).buffer.asUint8List();
    final wav = await File('${temp.path}/replacement.wav').writeAsBytes([
      ...encodePcmWavHeader(
        PcmFormat(sampleRate: 24000, channelCount: 1, bitsPerSample: 16),
        pcm.length,
      ),
      ...pcm,
    ]);
    final saved = await repository.publish(
      TtsFinalizedAudioScene(
        documentId: 'fixture',
        generationId: 'fixture',
        sceneId: 'fixture',
        text: _texts.first,
        engineSpeakText: _texts.first,
        startWordIndex: 0,
        endWordIndex: 2,
        startOffset: 0,
        sceneTurns: const [],
        preparedBindings: const [],
        audioPath: wav.path,
        duration: const Duration(milliseconds: 10),
        engineId: 'kokoro',
        engineVersion: 'v1',
        normalizationVersion: 'v1',
        capabilityProfileId: 'fixture',
        synthesisIdentity: 'fixture',
        translationSignature: 'fixture',
        synthesisRate: 0.9,
        assignmentRevision: 1,
        cancelled: Completer<void>().future,
        isCurrent: () => true,
        rawArtifactIdentity: 'raw-0',
        boundaryPolicyVersion: SynthesisBoundaryPolicy.version,
      ),
      sourceId: 'wav-fixture-source',
      intent: {
        'defaultVoiceId': 'narrator',
        'multiVoice': true,
        'rate': 0.9,
        'canonicalDirections': const [],
      },
    );
    expect(saved!.audioPath, endsWith('.flac'));
    await wav.delete();
    await controller.importFilePaths([book.path]);
    final result = await controller.exportAudioToPath(output.path);
    expect(result?.outputPath, output.path, reason: controller.statusMessage);
    expect(engine.requests, isEmpty);
    expect(engine.initializations, 0);
    expect(await _pcm(output), [
      ...samples,
      for (var i = 1; i < _texts.length; i++) ..._sceneSamples(i),
    ]);

    await File(saved.audioPath).writeAsBytes([0, 1, 2]);
    final fallback = await controller.exportAudioToPath(output.path);
    expect(fallback?.outputPath, output.path, reason: controller.statusMessage);
    expect(engine.requests, isEmpty);
    expect(await _pcm(output), [
      for (var i = 0; i < _texts.length; i++) ..._sceneSamples(i),
    ]);
  });

  test(
    'complete saved book can also publish with current conversion receipts',
    () async {
      final source = await _writeBook(temp, rendered: true);
      final sourceBytes = await source.readAsBytes();
      await controller.importFilePaths([source.path]);
      expect(await controller.exportAudioToPath(output.path), isNotNull);
      expect(
        engine.requests,
        isEmpty,
        reason: 'Ordinary WAV uses saved placements.',
      );
      expect(await _pcm(output), [
        for (var i = 0; i < _texts.length; i++) ..._sceneSamples(i),
      ]);

      engine.finalizeRendering = true;
      final work = await temp.createTemp('conversion-');
      final destination = File('${temp.path}/converted.radoc');
      final cancellation = Completer<void>();
      final updates = <String>[];
      final result = await controller.convertOfflineBook(
        input: source,
        output: destination,
        workDirectory: work,
        cancelled: cancellation.future,
        report: updates.add,
      );
      cancellation.complete();
      expect(result.path, destination.path);
      expect(engine.requests, hasLength(1));
      expect(updates, contains('Verified rendered scenes 1. Total unknown.'));
      expect(
        await work
            .list()
            .where(
              (entry) => entry.path
                  .split(Platform.pathSeparator)
                  .last
                  .startsWith('render-'),
            )
            .toList(),
        isEmpty,
        reason: 'The sub-minimum PCM stage retires after book publication.',
      );
      expect(await source.readAsBytes(), sourceBytes);
      expect(engine.playback, isEmpty);

      final package = RadocAudioPackage();
      try {
        final book = await package.open(result);
        expect(book.manifest.preparationComplete, isTrue);
        expect(book.manifest.renderingComplete, isTrue);
        expect(book.manifest.preparedRanges, hasLength(_texts.length));
        final scene = book.manifest.scenes.single;
        expect(scene.startWord, 0);
        expect(scene.endWord, book.manifest.totalWords);
        expect(
          await _pcm(await package.materializeMember(book, scene.audioMember)),
          _sceneSamples(100),
        );
      } finally {
        await package.dispose();
      }
    },
  );

  test(
    'explicit FLAC publishes complete saved placements without inference',
    () async {
      final book = await _writeBook(temp, rendered: true, repeats: 100);
      await controller.importFilePaths([book.path]);
      final destination = File('${temp.path}/export.FLAC');
      final progress = <PreparationProgress>[];
      controller.addListener(() {
        final report =
            controller.preparationProgress[PreparationStage.persistence];
        if (report?.scope == 'Save audio' && report?.unit == 'frames') {
          progress.add(report!);
        }
      });
      final result = await controller.exportAudioToPath(
        destination.path,
        format: AudioExportFormat.flac,
      );
      expect(
        result?.outputPath,
        destination.path,
        reason: controller.statusMessage,
      );
      expect(engine.requests, isEmpty);
      expect(engine.initializations, 0);
      expect(await output.exists(), isFalse);
      expect(await File('${temp.path}/export.json').exists(), isFalse);
      final expected = [
        for (var i = 0; i < _texts.length; i++)
          for (var repeat = 0; repeat < 100; repeat++) ..._sceneSamples(i),
      ];
      final metadata =
          jsonDecode(await File('${temp.path}/export.flac-json').readAsString())
              as Map;
      expect(metadata['frameCount'], expected.length);
      expect(metadata['chunkCount'], _texts.length);
      expect(metadata['outputPath'], destination.path);
      expect(
        progress.map((p) => p.waitingReason),
        containsAll([
          'Encoding FLAC',
          'Verifying FLAC samples',
          'Writing FLAC metadata sidecar',
          'Publishing FLAC and metadata',
        ]),
      );
      expect(progress.last.state, PreparationWorkState.complete);
      expect(progress.last.total, expected.length);
      expect(
        progress
            .where((p) => p.state == PreparationWorkState.working)
            .every((p) => p.total == null || p.completed < p.total!),
        isTrue,
      );
      final decoder = RadocFlacDecoder(
        destination,
        sampleRate: 24000,
        frameCount: expected.length,
      );
      try {
        final actual = <int>[];
        while (true) {
          final bytes = decoder.read(RadocFlacDecoder.readCapacityFrames);
          if (bytes.isEmpty) break;
          actual.addAll(Int16List.sublistView(bytes));
        }
        expect(actual, expected);
      } finally {
        decoder.close();
      }
    },
    skip: !RadocFlacDecoder.isSupported,
  );

  test(
    'saved export falls back when a boundary derivative has stale provenance',
    () async {
      final book = await _writeBook(
        temp,
        rendered: true,
        stalePredecessor: true,
      );
      await controller.importFilePaths([book.path]);
      expect(await controller.exportAudioToPath(output.path), isNotNull);
      expect(engine.requests, hasLength(1));
      expect(await output.exists(), isFalse);
    },
  );

  test(
    'document replacement during placed assembly preserves existing files',
    () async {
      final book = await _writeBook(temp, rendered: true);
      await controller.importFilePaths([book.path]);
      await output.writeAsString('previous WAV');
      final sidecar = await File(
        '${temp.path}/export.json',
      ).writeAsString('previous metadata');
      Future<void>? replacement;
      controller.addListener(() {
        final progress =
            controller.preparationProgress[PreparationStage.persistence];
        if (replacement == null &&
            progress?.waitingReason == 'Copying placed audio') {
          replacement = controller.loadDocument(
            DocumentImportService().importPastedText('Replacement document.'),
          );
        }
      });
      expect(await controller.exportAudioToPath(output.path), isNull);
      expect(replacement, isNotNull);
      await replacement;
      expect(engine.requests, isEmpty);
      expect(await output.readAsString(), 'previous WAV');
      expect(await sidecar.readAsString(), 'previous metadata');
    },
  );

  for (final incomplete in [false, true]) {
    test(
      '${incomplete ? 'Incomplete' : 'Corrupt'} book preserves existing WAV',
      () async {
        final book = await _writeBook(
          temp,
          incomplete: incomplete,
          corrupt: !incomplete,
        );
        await controller.importFilePaths([book.path]);
        await output.writeAsString('previous export');
        expect(controller.hasCompleteDocumentSnapshot, !incomplete);
        expect(await controller.exportAudioToPath(output.path), isNull);
        expect(engine.requests, isEmpty);
        expect(await output.readAsString(), 'previous export');
        expect(
          controller.statusMessage,
          contains(
            incomplete
                ? 'A complete document snapshot is required'
                : 'Reopen it',
          ),
        );
      },
    );
  }

  test('a replacement during book assembly retires the old export', () async {
    final book = await _writeBook(temp);
    await controller.importFilePaths([book.path]);
    final merging = Completer<void>();
    controller.addListener(() {
      final report =
          controller.preparationProgress[PreparationStage.persistence];
      if (report?.waitingReason == 'Combining prepared text ranges' &&
          !merging.isCompleted) {
        merging.complete();
      }
    });
    final exporting = controller.exportAudioToPath(output.path);
    await merging.future;
    await controller.loadDocument(
      DocumentImportService().importPastedText('Replacement document.'),
    );
    expect(await exporting, isNull);
    expect(engine.requests, isEmpty);
    expect(await output.exists(), isFalse);
    expect(controller.document.speakableText, 'Replacement document.');
  });
}

const _mara = 'cast_character_mara';
const _voices = ['narrator', 'mara', 'alternate'];
const _texts = [
  'First paragraph.',
  'Second paragraph.',
  'Third paragraph.',
  'Fourth paragraph.',
  'Fifth paragraph.',
  'Sixth paragraph.',
  'Seventh paragraph.',
  'Eighth paragraph.',
  'Ninth paragraph.',
  '"Stay here," Mara said.',
];

Future<File> _writeBook(
  Directory temp, {
  bool incomplete = false,
  bool corrupt = false,
  bool rendered = false,
  bool stalePredecessor = false,
  int repeats = 1,
}) async {
  final package = RadocAudioPackage();
  try {
    final ranges = <RadocPreparedRange>[];
    final members = <String, File>{};
    final scenes = <RadocAudioScene>[];
    var start = 0;
    for (var i = 0; i < _texts.length; i++) {
      final text = _texts[i];
      final fragment = DocumentImportService().importPastedText(text);
      final member = 'prepared/$i.json';
      final path = '${temp.path}/range-$i.json';
      var prepared = const ReaderDocumentSerializationService()
          .serializeToJsonString(
            fragment,
            userVoiceAssignments: i == _texts.length - 1 ? {_mara: 'mara'} : {},
          );
      // Standalone imports restart their graph counters. Prepared ranges from
      // the incremental producer already carry distinct content identifiers.
      for (final id in [
        ...fragment.speechDocument.segments.map((s) => s.segmentId),
        ...fragment.displayDocument.blocks.map((b) => b.blockId),
        ...fragment.documentVoiceAttribution.ranges.map((r) => r.rangeId),
      ]) {
        prepared = prepared.replaceAll('"$id"', '"range${i}_$id"');
      }
      members[member] = await File(
        path,
      ).writeAsString(corrupt && i == 1 ? '{}' : prepared);
      ranges.add(
        RadocPreparedRange(
          member: member,
          startWord: start,
          endWord: start + fragment.wordCount,
        ),
      );
      if (rendered) {
        final audioMember = 'audio/$i.wav';
        final pcm = Int16List.fromList([
          for (var repeat = 0; repeat < repeats; repeat++) ..._sceneSamples(i),
        ]);
        final wav = BytesBuilder()
          ..add(
            encodePcmWavHeader(
              PcmFormat(sampleRate: 24000, channelCount: 1, bitsPerSample: 16),
              pcm.lengthInBytes,
            ),
          )
          ..add(pcm.buffer.asUint8List());
        members[audioMember] = await File(
          '${temp.path}/scene-$i.wav',
        ).writeAsBytes(wav.takeBytes());
        final predecessor = i == 0
            ? null
            : stalePredecessor && i == 1
            ? 'stale'
            : 'raw-${i - 1}';
        final dependencies = <String, dynamic>{
          'raw': {
            'engineId': 'kokoro',
            'engineVersion': 'v1',
            'normalizationVersion': 'v1',
            'synthesisRate': 0.9,
          },
          'predecessorRawArtifactIdentity': predecessor,
          'boundaryPolicyVersion': SynthesisBoundaryPolicy.version,
        };
        scenes.add(
          RadocAudioScene(
            sceneId: 'scene-$i',
            startWord: start,
            endWord: ranges.last.endWord,
            audioMember: audioMember,
            dependencyDigest: artifactIdentity(dependencies),
            dependencies: dependencies,
            provenance: {
              'text': text,
              'rawArtifactIdentity': 'raw-$i',
              'predecessorRawArtifactIdentity': predecessor,
              'boundaryPolicyVersion': SynthesisBoundaryPolicy.version,
            },
            sampleRate: 24000,
            channels: 1,
            frameCount: pcm.length,
          ),
        );
      }
      start = ranges.last.endWord;
    }
    final book = File('${temp.path}/book.radoc');
    await package.export(
      destination: book,
      manifest: RadocAudioManifest(
        documentId: 'wav-fixture-book',
        sourceId: 'wav-fixture-source',
        preparationComplete: !incomplete,
        totalWords: start + (incomplete ? 1 : 0),
        preparedRanges: ranges,
        analysisMembers: const [],
        scenes: scenes,
        intent: {
          'defaultVoiceId': 'narrator',
          'multiVoice': true,
          'rate': 0.9,
          'voices': [
            for (final id in _voices) {'id': id, 'label': id},
          ],
        },
      ),
      members: members,
    );
    return book;
  } finally {
    await package.dispose();
  }
}

List<int> _sceneSamples(int i) => [100 + i, -100 - i, 0, 0, 200 + i];

Future<List<int>> _pcm(File file) async {
  final wav = await file.readAsBytes();
  final layout = decodePcmWav(wav);
  return Int16List.sublistView(
    Uint8List.sublistView(
      wav,
      layout.dataOffset,
      layout.dataOffset + layout.dataLength,
    ),
  );
}

/// Records the request at the existing engine boundary. This suite exercises
/// document admission, while the exporter and native tests cover emitted PCM.
class _RecordingEngine
    implements TtsEngine, AudioExportCapable, RenderedAudioPlaybackCapable {
  final requests = <TtsExportRequest>[];
  final playback = <TtsRenderedAudioRequest>[];
  var initializations = 0;
  var finalizeRendering = false;

  @override
  Future<void> initialize() async {
    initializations++;
  }

  @override
  Future<List<VoiceProfile>> loadVoices() async => [];
  @override
  Future<void> selectVoice(VoiceProfile voice) async {}
  @override
  Future<void> setSpeechRate(double multiplier) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> speak(TtsSpeakRequest request) async =>
      fail('Playback was not requested');
  @override
  Future<void> playRendered(TtsRenderedAudioRequest request) async {
    playback.add(request);
    request.onPlaybackReady?.call(
      RenderedAudioPlaybackAcknowledgment(
        documentId: request.documentId,
        manifestIdentity: request.manifestIdentity,
        intentRevision: request.intentRevision,
        generationId: 'book-test-replay',
      ),
    );
  }

  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  void dispose() {}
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
  Future<TtsExportResult> exportAudio(TtsExportRequest request) async {
    requests.add(request);
    expect(request.isCurrent!(), isTrue);
    if (finalizeRendering) {
      const sampleRate = 24000;
      final pcm = Int16List.fromList(_sceneSamples(100));
      final wav = BytesBuilder(copy: false)
        ..add(
          encodePcmWavHeader(
            PcmFormat(
              sampleRate: sampleRate,
              channelCount: 1,
              bitsPerSample: 16,
            ),
            pcm.lengthInBytes,
          ),
        )
        ..add(pcm.buffer.asUint8List());
      final file = await File(request.outputPath).writeAsBytes(wav.takeBytes());
      final realization = request.planningContext!.realization;
      await request.onRenderedScene!(
        TtsFinalizedAudioScene(
          documentId: request.documentId!,
          generationId: request.sessionId!,
          sceneId: 'conversion-scene',
          text: request.text,
          engineSpeakText: request.text,
          startWordIndex: 0,
          endWordIndex: request.speechDocument!.totalWordCount,
          startOffset: 0,
          sceneTurns: const [],
          preparedBindings: const [],
          audioPath: file.path,
          duration: Duration(
            microseconds: (pcm.length * 1000000 / sampleRate).round(),
          ),
          engineId: 'kokoro',
          engineVersion: 'test',
          normalizationVersion: request.normalizationVersion!,
          capabilityProfileId: 'test',
          synthesisIdentity: 'test',
          translationSignature: 'test',
          synthesisRate: realization.rate,
          assignmentRevision: request.assignmentRevision,
          cancelled: request.cancelled!,
          isCurrent: request.isCurrent!,
        ),
      );
    }
    return TtsExportResult(
      outputPath: request.outputPath,
      sidecarPath: '${request.outputPath}.json',
      duration: Duration.zero,
      chunkCount: 0,
      voiceId: request.planningContext!.realization.voiceId,
      rate: request.planningContext!.realization.rate,
      engineId: 'test',
      engineVersion: 'test',
    );
  }
}
