import '../models/native_speech_turn.dart';
import 'audio_placement.dart';
import 'dart:async';
import 'dart:isolate';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, listEquals;

import 'pcm_wav.dart';
import 'pcm_wav_io.dart';
import 'generated_audio_cache.dart';
import 'radoc_export_staging.dart';
import 'radoc_flac_decoder.dart';
import 'tts_engine.dart';

class ExportedPronunciationArtifact {
  const ExportedPronunciationArtifact({
    required this.artifactId,
    required this.segmentId,
    required this.startWord,
    required this.endWord,
    required this.resolutionClass,
    required this.translationIntent,
    required this.translationOutcome,
    this.representationType,
    this.representationValue,
    this.diagnosticCodes = const <String>[],
  });

  final String artifactId;
  final String segmentId;
  final int startWord;
  final int endWord;
  final String resolutionClass;
  final String translationIntent;
  final String translationOutcome;
  final String? representationType;
  final String? representationValue;
  final List<String> diagnosticCodes;
}

class ExportedBoundaryMetadata {
  const ExportedBoundaryMetadata({
    required this.boundaryClass,
    required this.correctionApplied,
    required this.leadingSilenceBefore,
    required this.leadingSilenceAfter,
    required this.trailingSilenceBefore,
    required this.trailingSilenceAfter,
    required this.joinSilenceBefore,
    required this.joinSilenceAfter,
    required this.isInitialChunk,
    required this.isResumedChunk,
  });

  final String boundaryClass;
  final bool correctionApplied;
  final Duration leadingSilenceBefore;
  final Duration leadingSilenceAfter;
  final Duration trailingSilenceBefore;
  final Duration trailingSilenceAfter;
  final Duration joinSilenceBefore;
  final Duration joinSilenceAfter;
  final bool isInitialChunk;
  final bool isResumedChunk;
}

class ExportedAudioChunk {
  const ExportedAudioChunk({
    this.sceneTurns = const <NativeSpeechTurn>[],
    required this.chunkId,
    required this.cacheKey,
    required this.audioPath,
    required this.duration,
    required this.segmentIds,
    required this.startWordIndex,
    required this.endWordIndex,
    required this.voiceId,
    this.capabilityProfileId,
    this.missingFallbackWordCount = 0,
    this.pronunciationArtifacts = const <ExportedPronunciationArtifact>[],
    this.boundaryMetadata,
    this.routeId,
    this.castId,
    this.dialogueSpanId,
    this.placements,
  });

  final List<NativeSpeechTurn> sceneTurns;
  final String chunkId;
  final String cacheKey;
  final String audioPath;
  final Duration duration;
  final List<String> segmentIds;
  final int startWordIndex;
  final int endWordIndex;
  final String voiceId;
  final String? capabilityProfileId;
  final int missingFallbackWordCount;
  final List<ExportedPronunciationArtifact> pronunciationArtifacts;
  final ExportedBoundaryMetadata? boundaryMetadata;
  final String? routeId;
  final String? castId;
  final String? dialogueSpanId;

  /// Resolved output spans in timeline order. Asset spans refer to this
  /// chunk's [audioPath] and identify it by [chunkId]. A null list describes
  /// an already-finalized whole WAV, which needs no further boundary policy.
  final List<AudioPlacement>? placements;
}

class ExportedAudioAssemblyRequest {
  const ExportedAudioAssemblyRequest({
    required this.outputPath,
    required this.engineId,
    required this.engineVersion,
    required this.documentId,
    required this.documentTitle,
    required this.sourceDescription,
    required this.voiceId,
    required this.rate,
    required this.normalizationVersion,
    required this.chunks,
    this.format = AudioExportFormat.wav,
  });

  final String outputPath;
  final String engineId;
  final String engineVersion;
  final String documentId;
  final String documentTitle;
  final String sourceDescription;
  final String voiceId;
  final double rate;
  final String normalizationVersion;
  final List<ExportedAudioChunk> chunks;
  final AudioExportFormat format;
}

/// A small main-isolate notification; PCM and JSON work stay in the worker.
class ExportAssemblyProgress {
  const ExportAssemblyProgress(
    this.requestId,
    this.stage,
    this.workerName, {
    this.completedChunks,
  });
  final int requestId;
  final String stage;
  final String? workerName;
  final int? completedChunks;
}

class ExportAssemblyCancelled implements Exception {
  const ExportAssemblyCancelled();
  @override
  String toString() => 'Audio export assembly was cancelled.';
}

class UnsupportedFlacExport implements Exception {
  const UnsupportedFlacExport(this.message);
  final String message;

  @override
  String toString() => message;
}

/// One active request, no waiting queue. Shutdown rejects new intake and drains
/// file handles/temp-file cleanup. Cancellation is cooperative until commit.
class ExportedAudioAssembler {
  ExportedAudioAssembler({
    this.onProgress,
    this.timeout = const Duration(minutes: 5),
    RadocExportStaging? platformStaging,
  }) : _platformStaging =
           platformStaging ??
           (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS
               ? const RadocExportStaging()
               : null);
  final RadocExportStaging? _platformStaging;
  final void Function(ExportAssemblyProgress progress)? onProgress;
  final Duration timeout;
  _AssemblyJob? _active;
  bool _closed = false;
  int _sequence = 0;

  Future<TtsExportResult> assemble(
    ExportedAudioAssemblyRequest request, {
    bool Function()? isCurrent,
    FlacExportProgress? onFlacProgress,
  }) {
    if (_closed || _active != null) {
      return Future.error(
        StateError(
          _closed
              ? 'Audio assembler is shut down.'
              : 'Audio assembler already owns an active request.',
        ),
      );
    }
    final job = _AssemblyJob(++_sequence);
    _active = job;
    return _run(job, request, isCurrent, onFlacProgress);
  }

  void cancel() {
    final job = _active;
    if (job == null || job.committing) return;
    job.cancelled = true;
    job.commands?.send('cancel');
  }

  Future<void> shutdown() async {
    _closed = true;
    final job = _active;
    cancel();
    if (job != null) await job.drained.future;
  }

  Future<TtsExportResult> _run(
    _AssemblyJob job,
    ExportedAudioAssemblyRequest request,
    bool Function()? isCurrent,
    FlacExportProgress? onFlacProgress,
  ) async {
    final port = ReceivePort();
    Object? error;
    TtsExportResult? result;
    AudioExportStage? platformStage;
    Future<void>? publication;
    Object? publicationFailure;
    var terminal = false;
    final subscription = port.listen((message) {
      if (message == null) {
        if (!terminal) {
          error ??= StateError(
            'Audio assembly worker exited without a result.',
          );
        }
        if (!job.exited.isCompleted) job.exited.complete();
        return;
      }
      if (message is List) {
        error ??= StateError('Audio assembly worker failed: $message');
        return;
      }
      if (message is! Map || message['id'] != job.id) return;
      final stage = message['stage'] as String;
      if (stage == 'ready') {
        job.commands = message['commands'] as SendPort;
        if (job.cancelled) job.commands!.send('cancel');
      }
      if (stage == 'result') {
        terminal = true;
        result = message['result'] as TtsExportResult;
      } else if (stage == 'error') {
        terminal = true;
        final explanation = message['message'] as String;
        error ??= switch (message['kind']) {
          'cancelled' => const ExportAssemblyCancelled(),
          'unsupported-flac' => UnsupportedFlacExport(explanation),
          _ => StateError(explanation),
        };
      } else {
        try {
          if (isCurrent?.call() == false) cancel();
          onProgress?.call(
            ExportAssemblyProgress(
              job.id,
              stage,
              message['workerName'] as String?,
              completedChunks: message['completedChunks'] as int?,
            ),
          );
          if (message['totalFrames'] case final int total) {
            onFlacProgress?.call(
              stage,
              message['completedFrames'] as int,
              total,
            );
          }
          if (isCurrent?.call() == false) cancel();
        } catch (callbackError) {
          error ??= callbackError;
          job.cancelled = true;
          job.commands?.send('cancel');
        }
        if (stage == 'staged') {
          // This handshake gives cancellation an explicit pre-publication barrier.
          if (job.cancelled) {
            job.commands!.send('cancel');
          } else {
            job.committing = true;
            final nativeStage = platformStage;
            if (nativeStage == null) {
              job.commands!.send('commit');
            } else {
              // Admission is final at this staged/current-owner handshake.
              // Join native coordination before releasing this request's lane.
              publication = () async {
                try {
                  await _platformStaging!.publishAudioPair(nativeStage);
                  job.commands!.send('published');
                } catch (failure) {
                  publicationFailure = failure;
                  job.commands!.send(['publicationFailed', '$failure']);
                }
              }();
            }
          }
        }
      }
    });
    final deadline = Timer(timeout, () {
      if (!job.committing) {
        error ??= TimeoutException(
          'Audio assembly deadline exceeded.',
          timeout,
        );
        job.cancelled = true;
        job.commands?.send('cancel');
      }
    });
    try {
      if (!request.outputPath.toLowerCase().endsWith(
        '.${request.format.name}',
      )) {
        throw ArgumentError(
          'Audio export output must end in .${request.format.name}.',
        );
      }
      if (request.format == AudioExportFormat.flac &&
          !RadocFlacDecoder.isSupported) {
        throw const UnsupportedFlacExport(
          'FLAC export requires macOS on Apple Silicon. Choose WAV instead.',
        );
      }
      platformStage = await _platformStaging?.createAudioStage(
        File(request.outputPath),
      );
      if (job.cancelled || isCurrent?.call() == false) {
        throw const ExportAssemblyCancelled();
      }
      await Isolate.spawn(
        _assemblyWorker,
        _AssemblyInput(
          job.id,
          request,
          port.sendPort,
          platformStage?.directory.path,
        ),
        onError: port.sendPort,
        onExit: port.sendPort,
        debugName: 'audio-export-${job.id}',
      );
      await job.exited.future;
      await publication;
      if (error != null) throw publicationFailure ?? error!;
      return result ?? (throw StateError('Audio assembly produced no result.'));
    } finally {
      try {
        await publication;
        if (platformStage != null) {
          await _platformStaging!.releaseAudioStage(platformStage);
        }
      } finally {
        deadline.cancel();
        await subscription.cancel();
        port.close();
        if (identical(_active, job)) _active = null;
        job.drained.complete();
      }
    }
  }
}

class _AssemblyJob {
  _AssemblyJob(this.id);
  final int id;
  final exited = Completer<void>();
  final drained = Completer<void>();
  SendPort? commands;
  bool cancelled = false;
  bool committing = false;
}

class _AssemblyInput {
  const _AssemblyInput(
    this.id,
    this.request,
    this.reply,
    this.platformStagePath,
  );
  final int id;
  final ExportedAudioAssemblyRequest request;
  final SendPort reply;
  final String? platformStagePath;
}

Future<void> _assemblyWorker(_AssemblyInput input) async {
  final commands = ReceivePort();
  var cancelled = false;
  var publishedExternally = false;
  String? publicationError;
  final commit = Completer<void>();
  final subscription = commands.listen((message) {
    if (message == 'cancel') {
      cancelled = true;
      if (!commit.isCompleted) commit.complete();
    } else if (message == 'commit' && !commit.isCompleted) {
      commit.complete();
    } else if (message == 'published' && !commit.isCompleted) {
      publishedExternally = true;
      commit.complete();
    } else if (message is List &&
        message.first == 'publicationFailed' &&
        !commit.isCompleted) {
      publicationError = message[1] as String;
      commit.complete();
    }
  });
  void checkCancelled() {
    if (cancelled) throw const ExportAssemblyCancelled();
  }

  void send(String stage, [Map<String, Object?> fields = const {}]) {
    input.reply.send({
      'id': input.id,
      'stage': stage,
      'workerName': Isolate.current.debugName,
      ...fields,
    });
  }

  Directory? staging;
  var preserveStaging = false;
  Object? failure;
  TtsExportResult? result;
  try {
    send('ready', {'commands': commands.sendPort});
    final request = input.request;
    if (request.chunks.isEmpty) {
      throw StateError('Audio export requires at least one prepared chunk.');
    }
    final flac = request.format == AudioExportFormat.flac;
    final output = File(request.outputPath).absolute;
    final sidecar = File(request.format.sidecarPath(output.path));
    if (input.platformStagePath == null) {
      await output.parent.create(recursive: true);
    }
    Future<String> canonicalPath(File file) async {
      if (await FileSystemEntity.type(file.path) !=
          FileSystemEntityType.notFound) {
        return file.resolveSymbolicLinks();
      }
      return '${await file.parent.resolveSymbolicLinks()}/${file.uri.pathSegments.last}';
    }

    final destinations = {
      await canonicalPath(output),
      await canonicalPath(sidecar),
    };
    for (final chunk in request.chunks) {
      checkCancelled();
      if (destinations.contains(
        await canonicalPath(File(chunk.audioPath).absolute),
      )) {
        throw ArgumentError('Audio export cannot replace an input chunk.');
      }
    }
    staging = input.platformStagePath == null
        ? await output.parent.createTemp('.readaloud-export-')
        : Directory(input.platformStagePath!);
    final stagedWav = File('${staging.path}/audio.wav');
    final stagedAudio = flac ? File('${staging.path}/audio.flac') : stagedWav;
    final stagedJson = File('${staging.path}/metadata.json');
    final writer = await stagedWav.open(mode: FileMode.write);
    final frameCounts = <int>[];
    final pauses = <String, ({AudioFrameInterval interval, int nextFrame})>{};
    PcmFormat? outputFormat;
    var frames = 0;
    final sinceProgress = Stopwatch()..start();
    int byteLengthFor(int frameCount, PcmFormat format) {
      if (frameCount > (0xffffffff - 36) ~/ format.blockAlign) {
        throw StateError('Audio export exceeds RIFF size limit.');
      }
      final length = frameCount * format.blockAlign;
      if (36 + length + length % 2 > 0xffffffff) {
        throw StateError('Audio export exceeds RIFF size limit.');
      }
      return length;
    }

    try {
      await writer.writeFrom(Uint8List(44));
      for (final chunk in request.chunks) {
        checkCancelled();
        final firstFrame = frames;
        final projection = isGeneratedFlacPath(chunk.audioPath)
            ? File('${staging.path}/.cached-input.wav')
            : null;
        if (projection != null) {
          await materializeGeneratedAudioWav(
            chunk.audioPath,
            projection,
            checkpoint: () async => checkCancelled(),
          );
        }
        RandomAccessFile? reader;
        try {
          reader = await (projection ?? File(chunk.audioPath)).open();
          final info = await scanPcmWavFile(reader, checkpoint: checkCancelled);
          if (flac) await _requireFlacSource(reader, info);
          final format = outputFormat ??= info.format;
          if (!info.format.matches(format)) {
            throw StateError(
              'Audio export requires matching chunk audio formats across the whole document.',
            );
          }
          final placements = chunk.placements;
          if (placements == null) {
            frames += info.frameCount;
            byteLengthFor(frames, format);
            await _writePcmSpan(
              writer,
              reader,
              info.dataOffset,
              info.dataLength,
              format,
              checkCancelled,
            );
          } else {
            if (placements.isEmpty) {
              throw const FormatException('A placed chunk needs output spans.');
            }
            for (final placement in placements) {
              final target = placement.output;
              if (target.start != frames ||
                  target.sampleRate != format.sampleRate) {
                throw const FormatException(
                  'PCM export placements must be contiguous on one rate grid.',
                );
              }
              byteLengthFor(target.end, format);
              final pause = placement.pause;
              if (pause != null) {
                final previous = pauses[pause.intentId];
                if ((previous != null && previous.interval != pause.output) ||
                    (previous?.nextFrame ?? pause.output.start) !=
                        target.start) {
                  throw const FormatException(
                    'A semantic pause must occupy one contiguous interval.',
                  );
                }
                pauses[pause.intentId] = (
                  interval: pause.output,
                  nextFrame: target.end,
                );
              }
              final asset = placement.asset;
              if (asset != null &&
                  (asset.assetId != chunk.chunkId ||
                      asset.frames.sampleRate != format.sampleRate ||
                      asset.frames.end > info.frameCount)) {
                throw const FormatException(
                  'PCM export requires placed source frames already resolved '
                  'to the output rate and within the named source asset.',
                );
              }
              await _writePcmSpan(
                writer,
                asset == null ? null : reader,
                info.dataOffset +
                    (asset?.frames.start ?? 0) * format.blockAlign,
                target.frameCount * format.blockAlign,
                format,
                checkCancelled,
              );
              frames = target.end;
            }
          }
        } finally {
          try {
            await reader?.close();
          } finally {
            await projection?.delete();
          }
        }
        frameCounts.add(frames - firstFrame);
        if (frameCounts.length == 1 ||
            sinceProgress.elapsedMilliseconds >= 100) {
          send('copying', {'completedChunks': frameCounts.length});
          sinceProgress.reset();
        }
      }
      if (pauses.values.any((pause) => pause.nextFrame != pause.interval.end)) {
        throw const FormatException(
          'A semantic pause is missing output frames.',
        );
      }
      final format = outputFormat!;
      final totalBytes = byteLengthFor(frames, format);
      if (totalBytes.isOdd) await writer.writeByte(0);
      await writer.setPosition(0);
      await writer.writeFrom(encodePcmWavHeader(format, totalBytes));
      await writer.flush();
    } finally {
      await writer.close();
    }
    checkCancelled();
    final format = outputFormat;
    final duration = Duration(
      microseconds:
          (frames * Duration.microsecondsPerSecond / format.sampleRate).round(),
    );
    if (flac) {
      if (frames < minRadocFlacEncodeFrames) {
        throw const UnsupportedFlacExport(
          'FLAC export requires at least 192 output frames. Choose WAV for this audio.',
        );
      }
      await stageVerifiedRadocFlac(
        source: stagedWav,
        destination: stagedAudio,
        frameCount: frames,
        checkpoint: () async => checkCancelled(),
        onProgress: (stage, completed) async {
          checkCancelled();
          send(stage, {'completedFrames': completed, 'totalFrames': frames});
        },
      );
      await stagedWav.delete();
      send('prepare-flac-metadata', {
        'completedFrames': frames,
        'totalFrames': frames,
      });
    }
    final metadata = await stagedJson.open(mode: FileMode.write);
    try {
      final header = jsonEncode(<String, Object?>{
        'exportId': staging.path.split(Platform.pathSeparator).last,
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'engineId': request.engineId,
        'engineVersion': request.engineVersion,
        'documentId': request.documentId,
        'documentTitle': request.documentTitle,
        'voiceId': request.voiceId,
        'rate': request.rate,
        'normalizationVersion': request.normalizationVersion,
        'chunkCount': request.chunks.length,
        'durationMillis': (frames * 1000 / format.sampleRate).round(),
        'frameCount': frames,
        'sampleRate': format.sampleRate,
        'outputPath': output.path,
        'sourceDescription': request.sourceDescription,
        'pronunciationSummary': _buildPronunciationSummary(request.chunks),
      });
      await metadata.writeString(
        '${header.substring(0, header.length - 1)},"chunks":[',
      );
      for (var index = 0; index < request.chunks.length; index++) {
        checkCancelled();
        if (index > 0) await metadata.writeString(',');
        await metadata.writeString(
          jsonEncode(
            _chunkMetadata(
              request.chunks[index],
              frameCounts[index],
              format.sampleRate,
            ),
          ),
        );
      }
      await metadata.writeString(']}');
      await metadata.flush();
    } finally {
      await metadata.close();
    }
    checkCancelled();
    send(
      'staged',
      flac ? {'completedFrames': frames, 'totalFrames': frames} : const {},
    );
    await commit.future;
    checkCancelled();
    if (publicationError != null) throw StateError(publicationError!);
    if (!publishedExternally) {
      // Synchronous, short publication transaction: no cancellation between renames.
      // Each rename is atomic; two independent paths cannot be crash-atomic as a pair.
      final oldAudio = File('${staging.path}/previous.${request.format.name}');
      final oldJson = File('${staging.path}/previous.json');
      var audioBackedUp = false;
      var jsonBackedUp = false;
      var audioPublished = false;
      var jsonPublished = false;
      try {
        if (output.existsSync()) {
          output.renameSync(oldAudio.path);
          audioBackedUp = true;
        }
        if (sidecar.existsSync()) {
          sidecar.renameSync(oldJson.path);
          jsonBackedUp = true;
        }
        stagedAudio.renameSync(output.path);
        audioPublished = true;
        stagedJson.renameSync(sidecar.path);
        jsonPublished = true;
      } catch (_) {
        try {
          if (jsonPublished) sidecar.deleteSync();
          if (audioPublished) output.deleteSync();
          if (audioBackedUp) oldAudio.renameSync(output.path);
          if (jsonBackedUp) oldJson.renameSync(sidecar.path);
        } catch (_) {
          preserveStaging = true;
          throw StateError(
            'Export rollback failed; recovery files retained at ${staging.path}.',
          );
        }
        rethrow;
      }
    }
    result = TtsExportResult(
      outputPath: output.path,
      sidecarPath: sidecar.path,
      duration: duration,
      chunkCount: request.chunks.length,
      voiceId: request.voiceId,
      rate: request.rate,
      engineId: request.engineId,
      engineVersion: request.engineVersion,
    );
  } catch (error) {
    failure = error;
  } finally {
    if (staging != null &&
        !preserveStaging &&
        input.platformStagePath == null) {
      try {
        await staging.delete(recursive: true);
      } catch (error) {
        failure ??= error;
      }
    }
    await subscription.cancel();
    commands.close();
  }
  if (failure != null) {
    send('error', {
      'kind': switch (failure) {
        ExportAssemblyCancelled() => 'cancelled',
        UnsupportedFlacExport() => 'unsupported-flac',
        _ => 'other',
      },
      'message': '$failure',
    });
  } else {
    send('result', {'result': result});
  }
  Isolate.exit();
}

Future<void> _requireFlacSource(
  RandomAccessFile source,
  PcmWavLayout layout,
) async {
  final format = PcmFormat(
    sampleRate: 24000,
    channelCount: 1,
    bitsPerSample: 16,
  );
  if (!layout.format.matches(format)) {
    throw const UnsupportedFlacExport(
      'FLAC export requires mono 24 kHz PCM16 audio. Choose WAV for this audio.',
    );
  }
  // Canonical inputs have only the PCM format and audio chunks. Refuse
  // container metadata the standalone JSON schema cannot represent.
  final header = encodePcmWavHeader(format, layout.dataLength);
  if (await source.length() == header.length + layout.dataLength) {
    await source.setPosition(0);
    final actual = await source.read(header.length);
    if (listEquals(actual, header)) return;
  }
  throw const UnsupportedFlacExport(
    'FLAC export cannot retain metadata from noncanonical WAV inputs.',
  );
}

Future<void> _writePcmSpan(
  RandomAccessFile writer,
  RandomAccessFile? reader,
  int offset,
  int length,
  PcmFormat format,
  void Function() checkCancelled,
) async {
  const blockSize = 65536;
  Uint8List? silence;
  if (reader != null) {
    await reader.setPosition(offset);
  } else {
    silence = Uint8List(length < blockSize ? length : blockSize);
    if (format.bitsPerSample == 8) silence.fillRange(0, silence.length, 128);
  }
  var remaining = length;
  while (remaining > 0) {
    checkCancelled();
    final count = remaining < blockSize ? remaining : blockSize;
    final bytes = silence ?? await reader!.read(count);
    if (bytes.isEmpty) {
      throw StateError('Chunk audio was truncated during export.');
    }
    checkCancelled();
    final written = bytes.length < count ? bytes.length : count;
    await writer.writeFrom(bytes, 0, written);
    remaining -= written;
  }
}

Map<String, Object?> _chunkMetadata(
  ExportedAudioChunk chunk,
  int frameCount,
  int sampleRate,
) => {
  'chunkId': chunk.chunkId,
  'cacheKey': chunk.cacheKey,
  if (chunk.placements == null) 'audioPath': chunk.audioPath,
  'durationMillis': (frameCount * 1000 / sampleRate).round(),
  'frameCount': frameCount,
  if (chunk.placements case final placements?)
    'placements': [
      for (final placement in placements)
        {
          'startFrame': placement.output.start,
          'endFrame': placement.output.end,
          if (placement.asset case final asset?) ...{
            'assetId': asset.assetId,
            'assetStartFrame': asset.frames.start,
            'assetEndFrame': asset.frames.end,
          },
          if (placement.pause case final pause?) ...{
            'pauseIntentId': pause.intentId,
            'pauseStartFrame': pause.output.start,
            'pauseEndFrame': pause.output.end,
          },
        },
    ],
  'segmentIds': chunk.segmentIds,
  'startWordIndex': chunk.startWordIndex,
  'endWordIndex': chunk.endWordIndex,
  'voiceId': chunk.voiceId,
  'routeId': chunk.routeId,
  'sceneTurns': chunk.sceneTurns.map((t) => t.toMap()).toList(),
  'castId': chunk.castId,
  'dialogueSpanId': chunk.dialogueSpanId,
  'capabilityProfileId': chunk.capabilityProfileId,
  'missingFallbackWordCount': chunk.missingFallbackWordCount,
  'boundaryMetadata': _boundaryMetadataToMap(chunk.boundaryMetadata),
  'pronunciationArtifacts': [
    for (final artifact in chunk.pronunciationArtifacts)
      {
        'artifactId': artifact.artifactId,
        'segmentId': artifact.segmentId,
        'startWord': artifact.startWord,
        'endWord': artifact.endWord,
        'resolutionClass': artifact.resolutionClass,
        'translationIntent': artifact.translationIntent,
        'translationOutcome': artifact.translationOutcome,
        'representationType': artifact.representationType,
        'representationValue': artifact.representationValue,
        'diagnosticCodes': artifact.diagnosticCodes,
      },
  ],
};
Map<String, Object?>? _boundaryMetadataToMap(
  ExportedBoundaryMetadata? metadata,
) {
  if (metadata == null) {
    return null;
  }

  return <String, Object?>{
    'boundaryClass': metadata.boundaryClass,
    'correctionApplied': metadata.correctionApplied,
    'leadingSilenceBeforeMs': metadata.leadingSilenceBefore.inMilliseconds,
    'leadingSilenceAfterMs': metadata.leadingSilenceAfter.inMilliseconds,
    'trailingSilenceBeforeMs': metadata.trailingSilenceBefore.inMilliseconds,
    'trailingSilenceAfterMs': metadata.trailingSilenceAfter.inMilliseconds,
    'joinSilenceBeforeMs': metadata.joinSilenceBefore.inMilliseconds,
    'joinSilenceAfterMs': metadata.joinSilenceAfter.inMilliseconds,
    'isInitialChunk': metadata.isInitialChunk,
    'isResumedChunk': metadata.isResumedChunk,
  };
}

Map<String, Object?> _buildPronunciationSummary(
  List<ExportedAudioChunk> chunks,
) {
  final artifacts = chunks.expand((chunk) => chunk.pronunciationArtifacts);

  var resolvedLexicalArtifacts = 0;
  var contextSensitiveArtifacts = 0;
  var unresolvedArtifacts = 0;
  var directEngineTranslations = 0;
  var approximatedEngineTranslations = 0;
  var deferredEngineTranslations = 0;
  var missingArtifactFallbackWords = 0;

  for (final chunk in chunks) {
    missingArtifactFallbackWords += chunk.missingFallbackWordCount;
  }

  for (final artifact in artifacts) {
    if (artifact.diagnosticCodes.contains('pronunciation.resolved.lexicon') ||
        artifact.resolutionClass == 'direct_resolved') {
      resolvedLexicalArtifacts += 1;
    }
    if (artifact.diagnosticCodes.contains(
          'pronunciation.context_sensitive.pending',
        ) ||
        artifact.diagnosticCodes.contains(
          'pronunciation.context_sensitive.resolved',
        ) ||
        artifact.resolutionClass == 'context_resolved' ||
        artifact.resolutionClass == 'deferred_to_engine') {
      contextSensitiveArtifacts += 1;
    }
    if (artifact.diagnosticCodes.contains(
          'pronunciation.unresolved.document_time',
        ) ||
        artifact.diagnosticCodes.contains(
          'pronunciation.unresolved.voice_session',
        ) ||
        artifact.resolutionClass == 'unresolved') {
      unresolvedArtifacts += 1;
    }
    switch (artifact.translationOutcome) {
      case 'direct':
        directEngineTranslations += 1;
      case 'approximated':
        approximatedEngineTranslations += 1;
      case 'deferred':
        deferredEngineTranslations += 1;
    }
  }

  return <String, Object?>{
    'totalPronunciationArtifacts': artifacts.length,
    'resolvedLexicalArtifacts': resolvedLexicalArtifacts,
    'contextSensitiveArtifacts': contextSensitiveArtifacts,
    'unresolvedArtifacts': unresolvedArtifacts,
    'directEngineTranslations': directEngineTranslations,
    'approximatedEngineTranslations': approximatedEngineTranslations,
    'deferredEngineTranslations': deferredEngineTranslations,
    'missingArtifactFallbackWords': missingArtifactFallbackWords,
  };
}
