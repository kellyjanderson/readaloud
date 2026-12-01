// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../controllers/reader_controller.dart';
import 'app_launch_options.dart';
import 'document_preparation_supervisor.dart';
import 'headless_reader_session.dart';
import 'headless_session_result.dart';
import 'reader_document_repository.dart';
import 'reader_document_serialization_service.dart';
import 'reader_preferences_service.dart';
import 'rendered_scene_repository.dart';

Future<HeadlessSessionResult> runOfflineBookConversion(
  AppLaunchOptions options,
) async {
  // The speech adapters and installed voice discovery use this existing
  // process-level offline switch. A headless command has no approval surface.
  if (Platform.environment['HF_HUB_OFFLINE'] != '1') {
    print('Set HF_HUB_OFFLINE=1 and use an installed speech model.');
    return const HeadlessSessionResult(exitCode: 2, succeeded: 0, failed: 0);
  }
  var stopped = false;
  Completer<void>? active;
  final signals = [
    if (Platform.isMacOS || Platform.isLinux) ProcessSignal.sigint,
    if (Platform.isMacOS || Platform.isLinux) ProcessSignal.sigterm,
  ];
  final subscriptions = [
    for (final signal in signals)
      signal.watch().listen((_) {
        stopped = true;
        final attempt = active;
        if (attempt != null && !attempt.isCompleted) attempt.complete();
      }),
  ];
  var succeeded = 0;
  var failed = 0;
  final destinations = <String>{};
  try {
    print('Mode: offline audio book conversion');
    for (final path in options.inputPaths) {
      if (stopped) break;
      final input = File(path).absolute;
      final output = _outputFor(input, options);
      final cancellation = active = Completer<void>();
      print('Processing ${input.path}');
      try {
        if (!destinations.add(output.path)) {
          throw ArgumentError('Multiple sources resolve to ${output.path}.');
        }
        if (!await input.exists()) {
          throw FileSystemException('Source file does not exist.', input.path);
        }
        final published = await _convertOne(
          input,
          output,
          options,
          cancellation,
        );
        succeeded++;
        print('OK ${published.path}');
      } catch (error) {
        if (stopped) {
          print('Cancelled. Verified checkpoints remain available for retry.');
        } else {
          failed++;
          print('FAIL ${input.path}');
          print('  $error');
        }
      } finally {
        active = null;
        if (!cancellation.isCompleted) cancellation.complete();
      }
    }
  } finally {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
  }
  print('Summary: $succeeded succeeded, $failed failed.');
  return HeadlessSessionResult(
    exitCode: stopped
        ? 130
        : failed == 0
        ? 0
        : 1,
    succeeded: succeeded,
    failed: failed,
  );
}

File _outputFor(File input, AppLaunchOptions options) {
  final base = p.basenameWithoutExtension(input.path);
  final suffix = p.extension(input.path).toLowerCase() == '.radoc'
      ? '.converted.radoc'
      : '.radoc';
  final output =
      options.outputPath ??
      p.join(options.outputDirectory ?? input.parent.path, '$base$suffix');
  return File(
    p.normalize(
      p.absolute(
        p.extension(output).toLowerCase() == '.radoc'
            ? output
            : '$output.radoc',
      ),
    ),
  );
}

Future<File> _convertOne(
  File input,
  File output,
  AppLaunchOptions options,
  Completer<void> cancellation,
) async {
  await requirePreservedDocumentExportPath(output.path, sourcePath: input.path);
  final work = await Directory('${output.path}.work').create(recursive: true);
  final lock = await File(
    p.join(work.path, 'owner.lock'),
  ).open(mode: FileMode.append);
  try {
    await lock.lock();
    if (cancellation.isCompleted) throw StateError('Conversion cancelled.');
    final controller = ReaderController(
      preparationSupervisor: DocumentPreparationSupervisor(
        repository: ReaderDocumentRepository(p.join(work.path, 'prepared')),
        resumeInterruptedFiles: true,
      ),
      renderedSceneRepository: RenderedSceneRepository(
        Directory(p.join(work.path, 'scenes')),
      ),
      preferencesService: ReaderPreferencesService.ephemeral(),
      enablePlatformIntakeChannels: false,
    );
    final session = HeadlessReaderSession(controller: controller);
    var initializing = true;
    Future<void>? interrupt;
    unawaited(
      cancellation.future.then((_) {
        if (initializing) {
          interrupt = controller.cancelSpeechResourcePreparation();
        }
      }),
    );
    try {
      await session.initialize(const AppLaunchOptions());
      initializing = false;
      if (cancellation.isCompleted) throw StateError('Conversion cancelled.');
      if (controller.startupError case final error?) throw StateError(error);
      return await controller.convertOfflineBook(
        input: input,
        output: output,
        workDirectory: work,
        cancelled: cancellation.future,
        report: print,
        voiceId: options.voiceId,
        speechRate: options.speed,
      );
    } finally {
      initializing = false;
      try {
        try {
          await interrupt;
        } finally {
          await controller.shutdownOfflineBookConversion();
        }
      } finally {
        session.close();
      }
    }
  } finally {
    await lock.close();
  }
}
