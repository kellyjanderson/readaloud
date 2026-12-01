import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:kokoro_tts_flutter/kokoro_tts_flutter.dart';
import '../models/prepared_voice_binding.dart';
import 'kokoro_model_runner.dart';
import 'model_content_snapshot.dart';
import 'pcm_wav.dart';
import 'audio_artifact_store.dart';
import 'generated_audio_cache.dart';
import 'kokoro_audio_identity.dart';
import 'kokoro_voice_repository.dart';
import 'speech_worker_pipeline.dart';

/// One resident isolate; one command at a time. A timeout quarantines this
/// owner until native work drains: it never starts a replacement session.
class KokoroSpeechWorkerChunkProcessor
    implements
        SpeechWorkerResourceOwner,
        CancellableSpeechWorkerChunkProcessor {
  KokoroSpeechWorkerChunkProcessor({
    required RootIsolateToken rootIsolateToken,
    required String modelPath,
    required String voicesDirectory,
    required String generatedAudioDirectory,
    required String engineId,
    required String engineVersion,
    this.timeout = const Duration(minutes: 2),
    this.workerEntryPoint = _residentWorker,
  }) : _configuration = {
         'rootIsolateToken': rootIsolateToken,
         'modelPath': modelPath,
         'voicesDirectory': voicesDirectory,
         'generatedAudioDirectory': generatedAudioDirectory,
         'engineId': engineId,
         'engineVersion': engineVersion,
       };
  final Map<String, dynamic> _configuration;
  final Duration timeout;
  final void Function(Map<String, dynamic>) workerEntryPoint;
  final ReceivePort _port = ReceivePort();
  final Completer<SendPort> _ready = Completer<SendPort>();
  final Completer<void> _exited = Completer<void>();
  Future<void>? _starting;
  Future<void>? _closing;
  StreamSubscription<dynamic>? _subscription;
  Completer<Map<String, dynamic>>? _active;
  void Function(SpeechWorkerEvent)? _emit;
  bool _unhealthy = false;
  bool _exiting = false;
  int _sequence = 0;
  int? _activeId;
  String? _activeChunkGeneration;
  SendPort? _activeChunkControl;
  bool _activeChunkCancelled = false;

  Future<void> _start() => _starting ??= _spawn();
  Future<void> _spawn() async {
    _subscription = _port.listen((raw) {
      if (raw == null || raw is List) {
        _exiting = true;
        _unhealthy = true;
        final error = StateError('Resident synthesis worker exited: $raw');
        if (!_ready.isCompleted) _ready.completeError(error);
        if (_active != null && !_active!.isCompleted) {
          _active!.completeError(error);
        }
        _active = null;
        _emit = null;
        if (raw == null && !_exited.isCompleted) _exited.complete();
        return;
      }
      final message = Map<String, dynamic>.from(raw as Map);
      if (message['kind'] == 'ready') {
        _ready.complete(message['port'] as SendPort);
        return;
      }
      if (message['kind'] == 'event') {
        final event = SpeechWorkerEvent.fromMap(message);
        final consumer = message['id'] == _activeId ? _emit : null;
        if (consumer != null) {
          consumer(event);
        } else if (event.ownsTemporaryWav) {
          AudioArtifactPins.adoptTemporary(event.audioPath!).release();
        }
      } else if (message['id'] == _activeId &&
          message['kind'] == 'chunkControl') {
        _activeChunkControl = message['port'] as SendPort;
        if (_activeChunkCancelled) _activeChunkControl!.send(null);
      } else if (message['id'] == _activeId && message['kind'] == 'done') {
        if (message['quarantined'] == true) _unhealthy = true;
        final active = _active;
        _active = null;
        _emit = null;
        if (message['error'] != null) {
          active?.completeError(StateError(message['error'] as String));
        } else {
          active?.complete(message);
        }
      }
    });
    try {
      await Isolate.spawn(
        workerEntryPoint,
        {..._configuration, 'reply': _port.sendPort},
        onError: _port.sendPort,
        onExit: _port.sendPort,
        debugName: 'kokoro-resident',
      );
      await _ready.future.timeout(timeout);
    } catch (_) {
      _unhealthy = true;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _command(
    Map<String, dynamic> command, {
    void Function(SpeechWorkerEvent)? emit,
    bool closing = false,
  }) async {
    if (!closing && (_closing != null || _unhealthy)) {
      throw StateError('Resident worker is closing or unavailable.');
    }
    if (closing) {
      // Startup may have timed out while the quarantined isolate is still
      // initializing. Its eventual ready signal remains the cleanup channel.
      await _ready.future;
    } else {
      await _start();
    }
    if (_active != null) {
      throw StateError('Resident worker admission limit reached.');
    }
    final completion = Completer<Map<String, dynamic>>();
    _active = completion;
    _emit = emit;
    _activeId = ++_sequence;
    (await _ready.future).send({...command, 'id': _activeId});
    try {
      return await (closing
          ? completion.future
          : completion.future.timeout(timeout));
    } on TimeoutException {
      _unhealthy = true;
      _emit = null;
      if (_activeChunkGeneration case final generation?) {
        cancelGeneration(generation);
      }
      rethrow;
    }
  }

  @override
  Future<List<PreparedVoiceBinding>> prepareResources({
    required String documentId,
    required int revision,
    required Iterable<String> voiceIds,
    String pronunciationProfileId = 'kokoro-default',
  }) async {
    final response = await _command({
      'kind': 'prepare',
      'documentId': documentId,
      'revision': revision,
      'voiceIds': voiceIds.toSet().toList(),
      'pronunciationProfileId': pronunciationProfileId,
    });
    return List.unmodifiable(
      (response['bindings'] as List).map(
        (v) => PreparedVoiceBinding.fromMap(v as Map),
      ),
    );
  }

  @override
  Future<void> releaseResources() async {
    await drain();
    if (_starting != null && !_exited.isCompleted) {
      await _command({'kind': 'release'}, closing: true);
    }
  }

  Future<void> drain() async {
    try {
      await _active?.future;
    } catch (_) {}
  }

  @override
  Future<void> process(
    SpeechWorkerChunkRequest request,
    void Function(SpeechWorkerEvent) emit,
  ) async {
    if (_activeChunkGeneration != null) {
      throw StateError('Resident worker admission limit reached.');
    }
    _activeChunkGeneration = request.generationId;
    try {
      await _command({'kind': 'chunk', 'request': request.toMap()}, emit: emit);
    } finally {
      _activeChunkGeneration = null;
      _activeChunkControl = null;
      _activeChunkCancelled = false;
    }
  }

  @override
  void cancelGeneration(String generationId) {
    if (_activeChunkGeneration != generationId) return;
    _activeChunkCancelled = true;
    _activeChunkControl?.send(null);
  }

  @override
  Future<void> dispose() => _closing ??= _dispose();
  Future<void> _dispose() async {
    if (_starting == null) {
      _port.close();
      return;
    }
    if (_activeChunkGeneration case final generation?) {
      cancelGeneration(generation);
    }
    await drain();
    if (_exiting) await _exited.future;
    if (!_exited.isCompleted) {
      await _command({'kind': 'shutdown'}, closing: true);
      await _exited.future;
    }
    await _subscription?.cancel();
    _port.close();
  }
}

Future<void> _residentWorker(Map<String, dynamic> configuration) async {
  BackgroundIsolateBinaryMessenger.ensureInitialized(
    configuration['rootIsolateToken'] as RootIsolateToken,
  );
  final reply = configuration['reply'] as SendPort;
  final commands = ReceivePort();
  KokoroModelRunner? runner;
  final repository = KokoroVoiceRepository(
    voicesDirectory: configuration['voicesDirectory'] as String,
  );
  final bindings = <String, PreparedVoiceBinding>{};
  String? documentId;
  String? modelDigest;
  // Installation owner captures verified private bytes once. A new document
  // changes bindings, never the model installation/session identity. Explicit
  // engine replacement is the boundary for observing changed model assets.
  ModelContentSnapshot? installationSnapshot;
  Future<void> release({bool disposeInstallation = false}) async {
    if (disposeInstallation) {
      await runner?.dispose();
      runner = null;
      modelDigest = null;
      installationSnapshot = null;
    }
    repository.clear();
    bindings.clear();
    documentId = null;
    // ignore: avoid_print
    print(
      'READALOUD_RESOURCE ${jsonEncode({'event': 'released', 'loadedVoiceCount': repository.loadedVoiceCount, 'loadCount': repository.loadCount})}',
    );
  }

  reply.send({'kind': 'ready', 'port': commands.sendPort});
  await for (final raw in commands) {
    final command = Map<String, dynamic>.from(raw as Map);
    final id = command['id'];
    try {
      switch (command['kind']) {
        case 'prepare':
          final snapshot = installationSnapshot ??=
              await ModelContentSnapshot.capture(
                configuration['modelPath'] as String,
                Directory(
                  '${configuration['generatedAudioDirectory']}/model-snapshots',
                ),
              );
          if (runner == null) {
            modelDigest = snapshot.digest;
            runner = KokoroModelRunner(modelPath: snapshot.path);
            await runner!.initialize();
          }
          documentId = command['documentId'] as String;
          bindings.clear();
          for (final voiceId in (command['voiceIds'] as List).cast<String>()) {
            await repository.loadVoice(voiceId, validateAsset: true);
            final digest = repository.digestFor(voiceId);
            bindings[voiceId] = PreparedVoiceBinding(
              voiceId: voiceId,
              voiceDigest: digest,
              modelDigest: modelDigest!,
              engineVersion: configuration['engineVersion'] as String,
              pronunciationProfileId:
                  command['pronunciationProfileId'] as String,
              bindingRevision: command['revision'] as int,
              documentId: documentId!,
            );
          }
          // ignore: avoid_print
          print(
            'READALOUD_RESOURCE ${jsonEncode({'event': 'prepared', 'documentId': documentId, 'revision': command['revision'], 'loadedVoiceCount': repository.loadedVoiceCount, 'loadCount': repository.loadCount, 'modelDigest': modelDigest})}',
          );
          reply.send({
            'kind': 'done',
            'id': id,
            'bindings': bindings.values.map((v) => v.toMap()).toList(),
          });
        case 'chunk':
          final request = SpeechWorkerChunkRequest.fromMap(
            Map<String, dynamic>.from(command['request'] as Map),
          );
          final binding = bindings[request.voiceId];
          if (runner == null ||
              binding == null ||
              documentId != request.documentId) {
            throw StateError(
              'Chunk resources were not prepared for this document and voice.',
            );
          }
          validateExpectedBinding(request, binding);
          final control = ReceivePort();
          var cancelled = false;
          control.listen((_) => cancelled = true);
          reply.send({
            'kind': 'chunkControl',
            'id': id,
            'port': control.sendPort,
          });
          Future<void> checkpoint() async {
            await Future<void>.delayed(Duration.zero);
            if (cancelled) throw const _KokoroRenderCancelled();
          }
          try {
            await _processResidentChunk(
              request,
              configuration,
              runner!,
              repository,
              binding,
              (message) => reply.send({...message, 'id': id}),
              checkpoint,
            );
          } finally {
            control.close();
          }
        case 'release':
          await release();
          reply.send({'kind': 'done', 'id': id});
        case 'shutdown':
          await release(disposeInstallation: true);
          commands.close();
          // BackgroundIsolateBinaryMessenger owns a live receive port. Returning
          // from this entry point does not exit the isolate. Native disposal has
          // completed before the final message and supervisor onExit signal.
          Isolate.exit(reply, {'kind': 'done', 'id': id});
        default:
          throw StateError('Unknown resident command.');
      }
    } catch (error) {
      var quarantined =
          command['kind'] == 'release' || command['kind'] == 'shutdown';
      if (command['kind'] == 'prepare') {
        try {
          await release(disposeInstallation: true);
        } catch (_) {
          quarantined = true;
        }
      }
      reply.send({
        'kind': 'done',
        'id': id,
        'error': '$error',
        'quarantined': quarantined,
      });
    }
  }
}

class _KokoroRenderCancelled implements Exception {
  const _KokoroRenderCancelled();
}

Future<void> _processResidentChunk(
  SpeechWorkerChunkRequest request,
  Map<String, dynamic> configuration,
  KokoroModelRunner modelRunner,
  KokoroVoiceRepository voiceRepository,
  PreparedVoiceBinding binding,
  void Function(Map<String, dynamic>) send,
  GeneratedAudioCheckpoint checkpoint,
) async {
  var quarantined = false;
  final generatedAudioDirectory =
      configuration['generatedAudioDirectory'] as String;
  final engineId = configuration['engineId'] as String;
  final engineVersion = configuration['engineVersion'] as String;
  final store = GeneratedAudioCache(
    Directory('$generatedAudioDirectory/raw-v1'),
  );
  final identity = kokoroRawAudioIdentity(
    request,
    binding,
    engineId,
    engineVersion,
  );

  Future<void> emitEvent(
    SpeechWorkerEventType type, {
    required String stage,
    String? audioPath,
    Duration? duration,
    String? message,
    int? elapsedMillis,
    bool ownsTemporaryWav = false,
  }) async {
    send(<String, dynamic>{
      'kind': 'event',
      'type': type.name,
      'sessionId': request.sessionId,
      'generationId': request.generationId,
      'chunkId': request.chunkId,
      'emittedAtMillis': DateTime.now().toUtc().millisecondsSinceEpoch,
      'stage': stage,
      'audioPath': audioPath,
      'durationMillis': duration?.inMilliseconds,
      'message': message,
      'elapsedMillis': elapsedMillis,
      if (ownsTemporaryWav) 'ownsTemporaryWav': true,
    });
  }

  try {
    final cached = await store.lookup(identity, checkpoint: checkpoint);
    if (cached != null) {
      await emitEvent(
        SpeechWorkerEventType.cacheHit,
        stage: 'cacheLookup',
        audioPath: cached.audioPath,
        duration: cached.duration,
      );
      await emitEvent(
        SpeechWorkerEventType.completed,
        stage: 'completed',
        audioPath: cached.audioPath,
        duration: cached.duration,
      );
      return;
    }

    final tokens = request.tokens;
    if (tokens.isEmpty) {
      throw StateError('Kokoro could not derive speech tokens for this chunk.');
    }

    final inferenceWatch = Stopwatch()..start();
    await emitEvent(SpeechWorkerEventType.inferencing, stage: 'inferencing');
    final voice = voiceRepository.residentVoice(request.voiceId);
    final styleVector = voice.getStyleVectorForTokens(tokens.length);

    final audio = await modelRunner.runInference(
      tokens: tokens,
      voice: styleVector,
      speed: request.rate,
    );
    await checkpoint();
    inferenceWatch.stop();

    if (audio.isEmpty) {
      throw StateError('Kokoro returned empty audio for this passage.');
    }

    final serializationWatch = Stopwatch()..start();
    await emitEvent(
      SpeechWorkerEventType.serializing,
      stage: 'serializing',
      elapsedMillis: inferenceWatch.elapsedMilliseconds,
    );
    final wav = encodeKokoroWav(audio, sampleRate);
    final metadata = <String, dynamic>{
      'chunkId': request.chunkId,
      'cacheKey': request.cacheKey,
      'engineId': engineId,
      'engineVersion': engineVersion,
      'binding': binding.toMap(),
      'capabilityProfileId': request.capabilityProfileId,
      'voiceId': request.voiceId,
      'rate': request.rate,
      'boundaryClass': request.boundaryClass.name,
      'normalizationVersion': request.normalizationVersion,
      'documentId': request.documentId,
      'segmentIds': request.segmentIds,
      'speakText': request.speakText,
      'tokenCount': request.tokens.length,
      'tokens': request.tokens,
      'pronunciationArtifacts': request.pronunciationArtifacts,
      'missingFallbackWordCount': request.missingFallbackWordCount,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    };
    final published = await store.publish(
      identity: identity,
      wav: wav,
      metadata: metadata,
      checkpoint: checkpoint,
    );
    final temporary = published == null
        ? await AudioArtifactPins.writeTemporaryWav(
            wav,
            metadata: {...metadata, 'artifactIdentity': identity},
          )
        : null;
    final duration =
        published?.duration ?? WavFormat(audio.length, sampleRate).duration;
    serializationWatch.stop();

    try {
      await checkpoint();
      await emitEvent(
        SpeechWorkerEventType.completed,
        stage: 'completed',
        audioPath: published?.audioPath ?? temporary!.path,
        duration: duration,
        elapsedMillis: serializationWatch.elapsedMilliseconds,
        ownsTemporaryWav: temporary != null,
      );
    } catch (_) {
      if (temporary != null) {
        await AudioArtifactPins.adoptTemporary(
          temporary.path,
        ).releaseAndDrain();
      }
      rethrow;
    }
  } on _KokoroRenderCancelled {
    await emitEvent(SpeechWorkerEventType.cancelled, stage: 'cancelled');
  } catch (error) {
    quarantined = error is KokoroResourceCleanupError;
    await emitEvent(
      SpeechWorkerEventType.failed,
      stage: 'failed',
      message: '$error',
    );
  } finally {
    send(<String, dynamic>{'kind': 'done', 'quarantined': quarantined});
  }
}

/// Kokoro's existing clipped/rounded mono PCM16 realization. RIFF mechanics
/// belong to the shared writer; quantization remains this provider's policy.
Uint8List encodeKokoroWav(List<num> audio, int wavSampleRate) {
  final header = encodePcmWavHeader(
    PcmFormat(sampleRate: wavSampleRate, channelCount: 1, bitsPerSample: 16),
    audio.length * Int16List.bytesPerElement,
  );
  final bytes = Uint8List(header.length + audio.length * 2)..setAll(0, header);
  final data = ByteData.sublistView(bytes, header.length);
  for (var index = 0; index < audio.length; index += 1) {
    final sample = audio[index].toDouble().clamp(-1.0, 1.0);
    data.setInt16(
      index * 2,
      (sample * 32767).round().clamp(-32768, 32767),
      Endian.little,
    );
  }
  return bytes;
}
