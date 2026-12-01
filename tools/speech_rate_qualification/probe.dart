import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:read_aloud/src/app.dart';
import 'package:read_aloud/src/controllers/reader_controller.dart';
import 'package:read_aloud/src/models/spoken_chunk_record.dart';
import 'package:read_aloud/src/services/kokoro_tts_engine.dart';
import 'package:read_aloud/src/services/playback_instrumentation_service.dart';

Future<void> waitFor(String reason, bool Function() ready) async {
  final time = Stopwatch()..start();
  while (!ready()) {
    if (time.elapsed > const Duration(seconds: 50)) {
      throw StateError('Wait timed out: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<Map<String, Object?>> rawSnapshot() async {
  final support = await getApplicationSupportDirectory();
  final root = Directory('${support.path}/generated-audio/raw-v1');
  final entries = <String, Object?>{};
  if (await root.exists()) {
    await for (final entry in root.list(recursive: true)) {
      if (entry is! File) continue;
      final stat = await entry.stat();
      entries[entry.path.substring(root.path.length + 1)] = {
        'size': stat.size,
        'modified': stat.modified.toUtc().toIso8601String(),
      };
    }
  }
  return entries;
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (args.length != 1) throw StateError('Expected the isolated output path');
  final io = args.single;
  final player = AudioPlayer(
    useLazyPreparation: false,
    readAloudFiniteLocalWavQueue: true,
  );
  final engine = KokoroTtsEngine(player: player);
  final controller = ReaderController(
    ttsEngine: engine,
    deferInitialSynthesis: true,
  );
  runApp(ReadAloudApp(controller: controller));
  final events = <Map<String, Object?>>[];
  final instrumentation = PlaybackInstrumentationService.instance;
  final metrics = <Map<String, Object?>>[];
  final passes = <Map<String, Object?>>[];
  final exports = <Map<String, Object?>>[];
  void note(String event) {
    events.add({
      'event': event,
      'unixMicros': DateTime.now().microsecondsSinceEpoch,
      'state': controller.playbackState.name,
      'playerSpeed': player.speed,
      'word': controller.currentWordIndex,
    });
  }

  instrumentation.observer = (metric) => metrics.add(metric.toMap());
  String? failure;
  try {
    await waitFor(
      'native Open and full preparation',
      () =>
          controller.currentDocumentWindowLabel == 'passage.txt' &&
          controller.isPreparationComplete &&
          !controller.isInitializing,
    );
    File('$io/opened').writeAsStringSync(controller.windowTitle);
    await waitFor('prime', () => File('$io/prime').existsSync());
    await player.setAudioSource(AudioSource.file('$io/silence.wav'));
    unawaited(player.play());
    await waitFor('go', () => File('$io/go').existsSync());
    await player.stop();
    await player.clearAudioSources();
    await controller.retryInitialization().timeout(const Duration(seconds: 40));
    if (controller.runningTtsEngineId != 'kokoro' ||
        controller.selectedVoice == null) {
      throw StateError(
        controller.startupError ?? 'Kokoro voice failed to initialize',
      );
    }
    final before = await rawSnapshot();
    if (before.isNotEmpty) throw StateError('Unexpected warm cache');
    for (final (index, rate) in [0.75, 1.35, 0.75].indexed) {
      await controller.setVoiceSpeed(rate);
      final startMetric = metrics.length;
      final startEvent = events.length;
      note('playRequest');
      await controller.startPlayback().timeout(const Duration(seconds: 45));
      await waitFor('speech passes through EOF', () {
        if (controller.playbackState == ReaderPlaybackPrimaryState.failed) {
          throw StateError(controller.statusMessage ?? 'Playback failed');
        }
        return controller.playbackState == ReaderPlaybackPrimaryState.completed;
      });
      note('eof');
      passes.add({
        'index': index,
        'rate': controller.currentSpeed,
        'voice': controller.selectedVoice!.id,
        'events': events.sublist(startEvent),
        'metrics': metrics.sublist(startMetric),
        'raw': await rawSnapshot(),
      });
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    File('$io/playback-complete').writeAsStringSync('EOF');
    for (final (index, rate) in [0.75, 1.35].indexed) {
      await controller.setVoiceSpeed(rate);
      final target = '$io/rate-$index.wav';
      final exported = await controller
          .exportAudioToPath(target)
          .timeout(const Duration(seconds: 35));
      if (exported == null || !File(target).existsSync()) {
        throw StateError(controller.statusMessage ?? 'WAV export failed');
      }
      exports.add({'rate': rate, 'file': 'rate-$index.wav'});
    }
    final book = await controller
        .exportDocumentToPath('$io/saved.radoc', audioBook: true)
        .timeout(const Duration(seconds: 30));
    if (book == null || !await book.exists()) {
      throw StateError(controller.statusMessage ?? 'Audio book export failed');
    }
  } catch (error, stack) {
    failure = '$error';
    stderr.writeln('$error\n$stack');
  } finally {
    instrumentation.observer = null;
    await player.stop();
    File('$io/receipt.json').writeAsStringSync(
      jsonEncode({
        'error': failure,
        'passes': passes,
        'exports': exports,
        'bookBytes': await File('$io/saved.radoc').exists()
            ? await File('$io/saved.radoc').length()
            : null,
      }),
    );
  }
}
