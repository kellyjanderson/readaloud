// Signed QA entry point. The external runner owns the app, tap, and normal Quit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:read_aloud/src/app.dart';
import 'package:read_aloud/src/controllers/reader_controller.dart';
import 'package:read_aloud/src/models/spoken_chunk_record.dart';
import 'package:read_aloud/src/services/kokoro_tts_engine.dart';
import 'package:read_aloud/src/services/playback_instrumentation_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _cuts = bool.fromEnvironment('READALOUD_QUALIFIED_FISH_CUTS');
const _sharedBf16 = bool.fromEnvironment('READALOUD_NATIVE_FISH_BF16');
const _opening = 'Put the tin here';
const _target = 'Your arms are shaking';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (args.length != 1 ||
      _sharedBf16 ||
      Platform.environment['HF_HUB_OFFLINE'] != '1') {
    throw StateError('Use the isolated offline grouped-bf16 runner.');
  }
  // The isolated test profile should never restore a document or preferences.
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({});
  final area = Directory(args.single);
  File sentinel(String name) => File('${area.path}/$name');
  final player = AudioPlayer(useLazyPreparation: false);
  final engine = KokoroTtsEngine(player: player, engineId: 'fish_drama3');
  final controller = ReaderController(
    ttsEngine: engine,
    deferInitialSynthesis: true,
  );
  final instrumentation = PlaybackInstrumentationService.instance;
  Map<String, Object?>? chapter;
  instrumentation.observer = (record) {
    if (record.metric == 'chapterAnalysisPublished') chapter = record.toMap();
  };
  runApp(ReadAloudApp(controller: controller));

  final receipt = <String, Object?>{'qualifiedCuts': _cuts, 'passed': false};
  final deadline = Stopwatch()..start();
  Future<void> waitFor(String state, bool Function() valid) async {
    while (!valid()) {
      if (controller.characterAnalysis.error case final error?) {
        throw StateError('Chapter analysis failed: $error');
      }
      if (controller.playbackState == ReaderPlaybackPrimaryState.failed) {
        throw StateError('Playback failed: ${controller.statusMessage}');
      }
      if (deadline.elapsed > const Duration(minutes: 4)) {
        throw TimeoutException('Waiting for $state');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  try {
    await controller.intakeReady;
    controller.characterAnalysis.enable();
    await controller.setMultiVoiceEnabled(true);
    await sentinel('ready-for-open').writeAsString('ready');
    await waitFor(
      'Rain through macOS Open',
      () =>
          controller.currentDocumentWindowLabel == 'rain.txt' &&
          controller.isPreparationComplete,
    );
    await sentinel('opened').writeAsString(controller.windowTitle);
    final document = controller.document;
    final targetOffset = document.speakableText.indexOf(_target);
    if (targetOffset < 0 ||
        document.speakableText.indexOf(_target, targetOffset + 1) >= 0) {
      throw StateError('Rain cadence anchor must occur exactly once.');
    }
    final word = document.wordIndexForOffset(targetOffset);
    if (document.charOffsetForWord(word) != targetOffset) {
      throw StateError('Rain cadence anchor is not the source word start.');
    }

    await waitFor('quiet tap prime', () => sentinel('prime').existsSync());
    await player.setAudioSource(AudioSource.file(sentinel('silence.wav').path));
    unawaited(player.play());
    await waitFor('armed tap', () => sentinel('go').existsSync());
    await player.stop();
    await player.clearAudioSources();

    await waitFor('live chapter admission', () => chapter != null);
    final analysis = controller.characterAnalysis.result;
    if (analysis == null ||
        analysis['providerId'] != 'modernbooknlp-joint' ||
        analysis['restoredFromBook'] == true ||
        analysis['reusedEditedContext'] == true ||
        chapter!['sessionId'] != analysis['requestId']) {
      throw StateError('Missing live matching chapter evidence.');
    }
    receipt['chapter'] = chapter;
    receipt['provider'] = {
      for (final name in [
        'providerId',
        'providerVersion',
        'modelIdentity',
        'adapterVersion',
        'sourceRevision',
        'tokenCount',
      ])
        name: analysis[name],
    };

    await controller.retryInitialization().timeout(const Duration(minutes: 2));
    receipt['engineVersion'] = engine.engineVersion;
    if (!engine.engineVersion.endsWith('-q0-native-scene-v2')) {
      throw StateError(controller.startupError ?? 'Grouped bf16 unavailable.');
    }
    receipt['narrator'] = controller.selectedVoice?.id;
    receipt['rate'] = controller.currentSpeed;
    await controller.startPlayback().timeout(const Duration(minutes: 2));

    await waitFor('playback after target scene', () {
      final records = controller.spokenChunkRecords;
      return records.any((r) => r.endWordIndex > word + 4 && r.completed) &&
          controller.currentWordIndex > word + 4;
    });
    final records = controller.spokenChunkRecords;
    final sceneIndex = records.indexWhere(
      (r) => r.startWordIndex <= word && word < r.endWordIndex,
    );
    if (sceneIndex < 0) throw StateError('Rain target scene was omitted.');
    final scene = records[sceneIndex];
    final targetTurn = scene.sceneTurns.singleWhere(
      (turn) => turn.startWord <= word && word < turn.endWord,
    );
    if (_cuts != (targetTurn.startWord == word) ||
        !targetTurn.text.contains(_target)) {
      throw StateError('Compiled cut mode did not produce the target turn.');
    }
    final openingTurn = scene.sceneTurns.singleWhere(
      (turn) => turn.text.contains(_opening),
    );
    if (openingTurn.voiceId != targetTurn.voiceId ||
        openingTurn.castId != targetTurn.castId ||
        openingTurn.bindingFingerprint != targetTurn.bindingFingerprint) {
      throw StateError('Rain cut changed the source quote voice binding.');
    }
    await waitFor('the following scene to finish', () {
      final after = controller.spokenChunkRecords;
      return after.length > sceneIndex + 1 &&
          after[sceneIndex + 1].completed &&
          (controller.currentWordIndex >= after[sceneIndex + 1].endWordIndex ||
              controller.playbackState == ReaderPlaybackPrimaryState.completed);
    });
    receipt['targetWord'] = word;
    receipt['targetSceneIndex'] = sceneIndex;
    receipt['scenes'] = [
      for (final record in controller.spokenChunkRecords.take(sceneIndex + 2))
        {
          'start': record.startWordIndex,
          'end': record.endWordIndex,
          'durationMicros': record.audioDuration.inMicroseconds,
          'turns': record.sceneTurns.map((turn) => turn.toMap()).toList(),
        },
    ];
    receipt['passed'] = true;
  } catch (error) {
    receipt['error'] = '$error';
  } finally {
    instrumentation.observer = null;
    receipt['peakAppAndWorkerFootprintBytes'] = engine.debugPeakMlxRuntimeBytes;
    receipt['status'] = controller.statusMessage;
    try {
      await controller.pausePlayback().timeout(const Duration(seconds: 5));
    } catch (error) {
      receipt['pauseError'] = '$error';
      receipt['passed'] = false;
    }
    final temporary = sentinel('receipt.tmp');
    await temporary.writeAsString(jsonEncode(receipt));
    await temporary.rename(sentinel('receipt.json').path);
  }
}
