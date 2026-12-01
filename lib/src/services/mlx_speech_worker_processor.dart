import 'native_speech_work_activity.dart';
import '../models/reader_operation.dart';
import 'speech_audio_packet.dart';
import 'runtime_memory_policy.dart';
import 'runtime_memory_registry.dart';
import '../models/speech_engine_catalog.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/prepared_voice_binding.dart';
import '../models/voice_profile.dart';
import 'audio_artifact_store.dart';
import 'generated_audio_cache.dart';
import 'speech_worker_pipeline.dart';
import 'tts_engine.dart';
import 'mlx_voice_library.dart';
import 'packaged_python_runtime.dart';
import 'fish_drama_catalog_store.dart';
import 'fish_download_choice.dart';
import 'fish_service_client.dart';
import 'fish_snapshot_client.dart';
import 'pcm_wav.dart';
import 'qualified_engine_selection_service.dart';

const String mlxTtsModelVersion = 'mlx-audio-0.6.3-mlx-0.32.4-complete-v3';
String mlxTtsVersionFor(
  int bits, {
  String? engineId,
  bool nativeScenes = true,
}) =>
    sharedNativeRuntimeFor(engineId, quantizationBits: bits) ??
    '$mlxTtsModelVersion-q$bits${isDramaEngine(engineId ?? '') ? (engineId == 'fish_drama3' && bits == 0 && nativeScenes ? '-native-scene-v2' : '-native-cast-v1') : ''}';
const MethodChannel _mlxLifecycleChannel = MethodChannel(
  'read_aloud/mlx_tts_lifecycle',
);

/// Raw native input identity. A planner key also contains initial/resumed join
/// policy; including it here regenerates the same stochastic voice on seek.
/// Those policies belong to the existing boundary-derivative cache instead.
String mlxRawAudioIdentity({
  required SpeechWorkerChunkRequest request,
  required PreparedVoiceBinding binding,
  required String engineId,
  required String engineVersion,
  required String? modelIdentity,
  required List<String> referenceDigests,
}) => artifactIdentity(<String, Object?>{
  'schema': 'mlx-python-raw-v2',
  'engineId': engineId,
  'engineVersion': engineVersion,
  'modelIdentity': modelIdentity,
  'voiceId': request.voiceId,
  'voiceDigest': binding.voiceDigest,
  if (referenceDigests.isNotEmpty) 'referenceSet': referenceDigests,
  'rate': request.rate.toString(),
  'language': request.languageTag,
  'normalizationVersion': request.normalizationVersion,
  'capabilityProfileId': request.capabilityProfileId,
  'speakText': request.speakText,
  if (request.sceneTurns.isNotEmpty)
    'sceneTurns': request.sceneTurns
        .map(
          (t) => {
            'voice': t.voiceId,
            'text': t.text,
            'directions': t.directions,
          },
        )
        .toList(),
  'pronunciationArtifacts': request.pronunciationArtifacts,
  'synthesisIdentity': request.synthesisIdentity,
});

// Keep isolate closures outside the processor's method context. Dart closures
// can retain that entire context, including unsendable process completers.
Future<AudioArtifact?> _lookupArtifact(
  String root,
  String identity,
  Future<void> cancelled,
) => _runCacheWork(
  (checkpoint) => GeneratedAudioCache(
    Directory(root),
  ).lookup(identity, checkpoint: checkpoint),
  cancelled,
);

Future<({AudioArtifact artifact, bool temporary})> _publishArtifact(
  String root,
  String identity,
  String attemptPath,
  int expectedSampleRate,
  Map<String, dynamic> metadata,
  List<String> packetPaths,
  Future<void> cancelled,
) => _runCacheWork((checkpoint) async {
  // Keep complete PCM reads and publication inside the worker. The immutable
  // attempt stays owned until this future drains, including on cancellation.
  final wav = await File(attemptPath).readAsBytes();
  final format = AudioArtifactStore.validateWav(wav);
  if (format.sampleRate != expectedSampleRate) {
    throw StateError('Model response and emitted WAV sample rates differ.');
  }
  if (packetPaths.isNotEmpty) {
    var offset = 44;
    for (final path in packetPaths) {
      await checkpoint();
      final packet = await File(path).readAsBytes();
      if (AudioArtifactStore.validateWav(packet).sampleRate !=
          expectedSampleRate) {
        throw const FormatException(
          'Packet sample rate changed before publication.',
        );
      }
      if (offset + packet.length - 44 > wav.length) {
        throw const FormatException('Packet PCM exceeds finalized scene.');
      }
      for (var index = 44; index < packet.length; index++) {
        if (packet[index] != wav[offset++]) {
          throw const FormatException(
            'Packet PCM differs from finalized scene.',
          );
        }
      }
    }
    if (offset != wav.length) {
      throw const FormatException('Finalized scene has undelivered PCM.');
    }
  }
  final artifact = await GeneratedAudioCache(Directory(root)).publish(
    identity: identity,
    wav: wav,
    metadata: metadata,
    checkpoint: checkpoint,
  );
  if (artifact != null) return (artifact: artifact, temporary: false);
  final temporary = await AudioArtifactPins.writeTemporaryWav(
    wav,
    metadata: {...metadata, 'artifactIdentity': identity},
  );
  return (
    artifact: AudioArtifact(
      temporary.path,
      identity,
      metadata,
      format.frames,
      format.sampleRate,
    ),
    temporary: true,
  );
}, cancelled);

Future<T> _runCacheWork<T>(
  Future<T> Function(GeneratedAudioCheckpoint) work,
  Future<void> cancellation,
) async {
  final handshake = ReceivePort();
  final subscription = handshake.listen((port) {
    unawaited(cancellation.then((_) => (port as SendPort).send(null)));
  });
  try {
    return await _spawnCacheWork(work, handshake.sendPort);
  } finally {
    await subscription.cancel();
    handshake.close();
  }
}

Future<T> _spawnCacheWork<T>(
  Future<T> Function(GeneratedAudioCheckpoint) work,
  SendPort handshake,
) => Isolate.run(() async {
  final commands = ReceivePort();
  var cancelled = false;
  commands.listen((_) => cancelled = true);
  handshake.send(commands.sendPort);
  Future<void> checkpoint() async {
    // Native block reads are synchronous. Yield so an already sent Stop can
    // be observed before admitting the next block or publishing the stage.
    await Future<void>.delayed(Duration.zero);
    if (cancelled) throw const MlxTtsRequestCancelled();
  }

  try {
    return await work(checkpoint);
  } finally {
    commands.close();
  }
});

/// Invoked in an isolate: identity and cheap size checks precede PCM reads.
SpeechAudioPacket validateMlxAudioPacket(Map<String, Object?> input) {
  final response = Map<String, Object?>.from(input['response'] as Map);
  for (final key in [
    'sessionId',
    'generationId',
    'chunkId',
    'synthesisIdentity',
    'bindingFingerprint',
    'bindingRevision',
  ]) {
    if (response[key] != input[key]) {
      throw FormatException('Wrong audio packet $key.');
    }
  }
  final packet = SpeechAudioPacket.fromMap(response);
  if (packet.packetIndex != input['packetIndex'] ||
      packet.frameStart != input['frameStart'] ||
      (input['sampleRate'] != null &&
          packet.sampleRate != input['sampleRate'])) {
    throw const FormatException('Non-contiguous audio packet sequence/format.');
  }
  final root = Directory(
    input['attemptPath'] as String,
  ).resolveSymbolicLinksSync();
  final expected =
      '$root/packet-${packet.packetIndex.toString().padLeft(4, '0')}.wav';
  final file = File(packet.audioPath);
  if (packet.audioPath != expected ||
      FileSystemEntity.typeSync(expected, followLinks: false) !=
          FileSystemEntityType.file ||
      file.resolveSymbolicLinksSync() != expected ||
      file.lengthSync() != 44 + packet.frameCount * 2) {
    throw const FormatException('Audio packet is not an owned canonical WAV.');
  }
  final format = AudioArtifactStore.validateWav(file.readAsBytesSync());
  if (format.sampleRate != packet.sampleRate ||
      format.frames != packet.frameCount) {
    throw const FormatException(
      'Audio packet WAV format differs from envelope.',
    );
  }
  return packet;
}

Future<SpeechAudioPacket> _validatePacket(Map<String, Object?> input) =>
    Isolate.run(() => validateMlxAudioPacket(input));

Future<bool> _sameRenderedAudio(String attempt, String published) =>
    Isolate.run(() async {
      try {
        return sha256.convert(File(attempt).readAsBytesSync()) ==
            sha256.convert(await readGeneratedAudioWav(published));
      } on FileSystemException {
        return false; // Unverifiable publication never authorizes removal.
      } on FormatException {
        return false;
      }
    });

/// Durable, incomplete request output, separate from complete cache entries.
/// Failed/cancelled attempts keep rendered WAVs; only empty attempts or copies
/// already published to the immutable artifact store are removed. Streamed
/// packet spools (including onset derivatives) remain retained even on success:
/// native queue pins can outlive producer completion. This owner never evicts
/// retained output or delegates deletion to a playback callback.
class MlxSynthesisAttempt {
  MlxSynthesisAttempt._(this.directory);
  final Directory directory;
  File get audio => File('${directory.path}/speech.wav');

  static Future<MlxSynthesisAttempt> create(
    Directory store,
    Map<String, Object?> metadata, {
    bool temporary = false,
  }) async {
    final retained = temporary
        ? Directory.systemTemp
        : Directory('${store.path}/incomplete');
    await retained.create(recursive: true);
    final directory = await retained.createTemp(
      temporary ? 'readaloud-render-attempt-' : 'attempt-',
    );
    await File(
      '${directory.path}/request.json',
    ).writeAsString(jsonEncode({...metadata, 'complete': false}), flush: true);
    return MlxSynthesisAttempt._(directory);
  }

  Future<void> finish({
    String? publishedAudioPath,
    bool exactFinalizedCopy = false,
  }) async {
    if (!await directory.exists()) return;
    final exactCopyPublished =
        exactFinalizedCopy ||
        (publishedAudioPath != null &&
            await audio.exists() &&
            await _sameRenderedAudio(audio.path, publishedAudioPath));
    if (exactFinalizedCopy) await audio.delete();
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File &&
          entry.path.endsWith('.wav') &&
          (!exactCopyPublished || entry.path != audio.path)) {
        return;
      }
    }
    await directory.delete(recursive: true);
  }
}

/// Owns one synthesis backend lease. The Flutter isolate retains request
/// admission, voice bindings, artifact publication and playback routing.
class MlxSpeechWorkerChunkProcessor
    implements
        SpeechWorkerResourceOwner,
        CancellableSpeechWorkerChunkProcessor,
        StreamingSpeechWorkerChunkProcessor {
  MlxSpeechWorkerChunkProcessor({
    required this.engineId,
    required this.modelPath,
    required this.pythonPath,
    this.quantizationBits = 0,
    this.onStatus,
    this.onResourceProgress,
    this.runtimeMemorySampler,
    FishDramaCatalogStore? catalogStore,
    FishServiceClient? fishServiceClient,
    AudioArtifactStore? artifactStore,
  }) : _storeRoot = artifactStore?.directory,
       _catalogStore = catalogStore,
       _fishService = fishServiceClient ?? const FishServiceClient() {
    _activeInstance = this;
    if (!_lifecycleInstalled) {
      _lifecycleInstalled = true;
      _mlxLifecycleChannel.setMethodCallHandler((call) async {
        if (call.method == 'shutdown') {
          await _activeInstance?._shutdownForApplicationTermination();
        } else if (call.method == 'fishStoreProgress') {
          _activeInstance?._fishSnapshot?.acceptProgress(call.arguments);
        }
      });
    }
  }

  static bool _lifecycleInstalled = false;
  static MlxSpeechWorkerChunkProcessor? _activeInstance;
  static bool _catalogRefreshStarted = false;

  final String engineId;
  final String modelPath;
  final String pythonPath;
  final int quantizationBits;
  final void Function(String? message)? onStatus;
  final void Function(TtsResourceProgress? progress)? onResourceProgress;
  final Future<RuntimeMemorySnapshot> Function()? runtimeMemorySampler;
  bool get _usesSharedNative =>
      sharedNativeRuntimeFor(engineId, quantizationBits: quantizationBits) !=
      null;

  ({String modelId, String runtime, String revision})?
  get _sharedNativeLocalProfile =>
      sharedNativeLocalProfileFor(engineId, quantizationBits: quantizationBits);
  final FishServiceClient _fishService;
  FishSnapshotRequest? _fishSnapshot;
  FishServiceLease? _fishLease;
  Future<FishServiceLease>? _fishOpening;
  FishServiceRender? _fishRender;
  String? _fishRecoveryGeneration;
  Directory? _storeRoot;
  MlxTtsPythonProcess? _process;
  FishDramaCatalogStore? _catalogStore;
  int _retainedPeakRuntimeBytes = 0;
  int get peakRuntimeBytes {
    final current = _process?.peakRuntimeBytes ?? 0;
    return current > _retainedPeakRuntimeBytes
        ? current
        : _retainedPeakRuntimeBytes;
  }

  static RuntimeMemorySnapshot? get debugNativeMemorySnapshot =>
      MlxTtsPythonProcess.observedLastMemorySnapshot;
  String? _modelRoot;
  String? _helperPath;
  FishDownloadChoice? _downloadChoice;
  String? _resolvedPythonPath;
  String? _resolvedPythonHome;
  PackagedRuntimeLease? _runtimeLease;
  String? _modelIdentity;
  bool supportsNativeScenes = false;
  String get runtimeVersion => mlxTtsVersionFor(
    quantizationBits,
    engineId: engineId,
    nativeScenes: supportsNativeScenes,
  );
  String? get modelContentIdentity => _modelIdentity;
  String? _activeGeneration;
  Future<void>? _closing;
  final _closedSignal = Completer<void>();
  bool _closed = false;
  static int _resourceEpoch = 0;
  String? _lastFailedResource;
  final _failedVoiceResources = <String, String>{};
  final Set<String> _cancelledGenerations = <String>{};
  Completer<void>? _activeCacheCancellation;
  final Map<String, PreparedVoiceBinding> _bindings =
      <String, PreparedVoiceBinding>{};
  final Map<String, String> _referencePaths = <String, String>{};

  @override
  Future<List<PreparedVoiceBinding>> prepareResources({
    required String documentId,
    required int revision,
    required Iterable<String> voiceIds,
    String pronunciationProfileId = 'mlx-default',
  }) async {
    await prepareModel();
    final mlxRoot = Directory(_modelRoot!);
    final engineName = _engineDisplayName(engineId);
    final result = <PreparedVoiceBinding>[];
    final requestedVoices = voiceIds.toSet();
    for (final voiceId in requestedVoices) {
      final voices = mlxVoicesFor(engineId);
      if (!voices.any((v) => v.id == voiceId)) {
        throw StateError('Unknown voice for $engineName: $voiceId');
      }
      if (usesReferenceVoiceLibrary(engineId)) {
        final epoch = ++_resourceEpoch;
        final operationId = '$engineId:voice:$epoch';
        final retryOf = _failedVoiceResources[voiceId];
        onResourceProgress?.call(
          TtsResourceProgress(
            operationId: operationId,
            ownerEpoch: epoch,
            retryOf: retryOf,
            stage: 'voiceDownload',
            message:
                'Preparing selected voice ${result.length + 1} of ${requestedVoices.length}…',
            completed: result.length,
            total: requestedVoices.length,
            unit: 'voices',
          ),
        );
        try {
          final reference = await MlxVoiceLibrary.prepare(
            voiceId,
            mlxRoot,
            cancelled: _closedSignal.future,
          );
          if (_closed) throw StateError('MLX inference owner is closed.');
          _referencePaths[voiceId] = reference.path;
          onResourceProgress?.call(
            TtsResourceProgress(
              operationId: operationId,
              ownerEpoch: epoch,
              retryOf: retryOf,
              stage: 'voiceDownload',
              message: 'Selected voice ready',
              completed: result.length + 1,
              total: requestedVoices.length,
              unit: 'voices',
              state: OperationState.succeeded,
            ),
          );
          _failedVoiceResources.remove(voiceId);
        } catch (error) {
          if (!_closed && error is! MlxTtsRequestCancelled) {
            _failedVoiceResources[voiceId] = operationId;
          }
          onResourceProgress?.call(
            TtsResourceProgress(
              operationId: operationId,
              ownerEpoch: epoch,
              retryOf: retryOf,
              stage: 'voiceDownload',
              message: 'Voice preparation stopped',
              error: '$error',
              state: _closed || error is MlxTtsRequestCancelled
                  ? OperationState.cancelled
                  : OperationState.failed,
            ),
          );
          rethrow;
        }
      }
      final binding = PreparedVoiceBinding(
        voiceId: voiceId,
        voiceDigest: artifactIdentity(<String, Object?>{
          'engineId': engineId,
          'voiceId': voiceId,
          if (usesReferenceVoiceLibrary(engineId))
            'reference': MlxVoiceLibrary.voice(voiceId).rawValue,
        }),
        modelDigest: artifactIdentity(<String, Object?>{
          'engineId': engineId,
          'engineVersion': runtimeVersion,
          'modelIdentity': _modelIdentity,
        }),
        engineVersion: runtimeVersion,
        pronunciationProfileId: pronunciationProfileId,
        bindingRevision: revision,
        documentId: documentId,
      );
      _bindings[voiceId] = binding;
      result.add(binding);
    }
    return List<PreparedVoiceBinding>.unmodifiable(result);
  }

  Future<void> prepareModel() async {
    if (_closed) throw StateError('MLX inference owner is closed.');
    if (_modelIdentity != null && !_usesSharedNative) return;
    if (_fishLease != null) return;
    // Runtime acquisition and verification precede the Python request. Keep
    // their native scheduling activity owned until all preparation drains too.
    final activity = await NativeSpeechWorkActivity.begin();
    final epoch = ++_resourceEpoch;
    final operationId = '$engineId:model:$epoch';
    final retryOf = _lastFailedResource;
    onResourceProgress?.call(
      TtsResourceProgress(
        operationId: operationId,
        ownerEpoch: epoch,
        retryOf: retryOf,
        stage: 'modelCache',
        message: 'Checking speech model resources…',
        state: OperationState.queued,
      ),
    );
    try {
      await _prepareModel(operationId, epoch);
      onResourceProgress?.call(
        TtsResourceProgress(
          operationId: operationId,
          ownerEpoch: epoch,
          retryOf: retryOf,
          stage: 'modelReady',
          message: 'Speech model ready',
          state: OperationState.succeeded,
        ),
      );
      _lastFailedResource = null;
    } catch (error) {
      final cancelled =
          _closed ||
          error is MlxTtsRequestCancelled ||
          error is FishServiceCancelled;
      if (!cancelled) _lastFailedResource = operationId;
      onResourceProgress?.call(
        TtsResourceProgress(
          operationId: operationId,
          ownerEpoch: epoch,
          retryOf: retryOf,
          stage: 'modelLoad',
          message: cancelled
              ? 'Model preparation cancelled'
              : 'Model preparation failed',
          state: cancelled ? OperationState.cancelled : OperationState.failed,
          error: cancelled ? null : '$error',
        ),
      );
      rethrow;
    } finally {
      await activity.release();
    }
  }

  Future<void> _prepareModel(String operationId, int epoch) async {
    if (_closed) throw StateError('MLX inference owner is closed.');
    if (usesReferenceVoiceLibrary(engineId)) await MlxVoiceLibrary.load();
    if (!isMlxEngine(engineId)) {
      throw StateError('Unknown MLX TTS engine: $engineId');
    }
    final supportDirectory = await getApplicationSupportDirectory();
    final mlxRoot = Directory(
      '${supportDirectory.path}${Platform.pathSeparator}read_aloud${Platform.pathSeparator}mlx-tts',
    );
    await mlxRoot.create(recursive: true);
    if (_closed) throw const MlxTtsRequestCancelled();
    final catalogStore = _catalogStore ??= FishDramaCatalogStore(
      root: mlxRoot,
      bundledModelsJson: await rootBundle.loadString(
        'assets/fish_drama_models.json',
      ),
      bundledChecksumsJson: await rootBundle.loadString(
        'assets/fish_drama_model_checksums.json',
      ),
      bundledManifestJson: await rootBundle.loadString(
        'assets/fish_drama_catalog_update.json',
      ),
    );
    final snapshot = await catalogStore.load();
    if (_closed) throw const MlxTtsRequestCancelled();
    final variant = isDramaEngine(engineId)
        ? snapshot.catalog.variants[engineId]!
        : null;
    if (!_catalogRefreshStarted &&
        _sharedNativeLocalProfile == null &&
        Platform.environment['HF_HUB_OFFLINE'] != '1' &&
        Platform.environment['FLUTTER_TEST'] != 'true') {
      _catalogRefreshStarted = true;
      // Refresh is owned by this session and can only affect a later one.
      // Neither network completion nor refreshed data gates the current load.
      unawaited(
        catalogStore.refresh().then((result) {
          if (result.error != null && !_closed) {
            stderr.writeln(
              'Fish catalog retained previous valid data: ${result.error}',
            );
          }
        }),
      );
    }
    if (_usesSharedNative) {
      _modelRoot = mlxRoot.path;
      _storeRoot ??= Directory(
        '${supportDirectory.path}/generated-audio/fish-native-raw-v1',
      );
      await _prepareSharedModel(variant, operationId, epoch);
      return;
    }
    // Explicit developer folders retain their unqualified provenance. Normal
    // installed/cache discovery must establish the exact pinned bytes before
    // the child can become the prepared model owner.
    final requireVerifiedAssets = variant != null && modelPath.isEmpty;
    if (requireVerifiedAssets && variant.integrityManifest == null) {
      throw StateError(
        'No pinned integrity manifest is available for $engineId.',
      );
    }
    // Model startup needs no voice recordings. prepareResources materializes
    // only voices bound to the demanded scene, including cancellation.
    if (_closed) throw StateError('MLX inference owner is closed.');
    final modelDirectory = requireVerifiedAssets
        ? null
        : await _findInstalledModelDirectory(mlxRoot);
    final helperBytes = await rootBundle.load('assets/mlx_tts_worker.py');
    final bytes = helperBytes.buffer.asUint8List(
      helperBytes.offsetInBytes,
      helperBytes.lengthInBytes,
    );
    // A worker imports its captured JSON siblings. Refresh must never rewrite
    // those files under a running child or change its expected RPC identity.
    final helperRoot = Directory(
      '${mlxRoot.path}/catalog-helpers/${snapshot.identity}-${sha256.convert(bytes)}',
    );
    await helperRoot.create(recursive: true);
    final installedHelper = File('${helperRoot.path}/mlx_tts_worker.py');
    await installedHelper.writeAsBytes(
      helperBytes.buffer.asUint8List(
        helperBytes.offsetInBytes,
        helperBytes.lengthInBytes,
      ),
      flush: true,
    );
    await File(
      '${helperRoot.path}/fish_drama_models.json',
    ).writeAsString(snapshot.modelsJson, flush: true);
    await File(
      '${helperRoot.path}/fish_drama_model_checksums.json',
    ).writeAsString(snapshot.checksumsJson, flush: true);
    _helperPath = installedHelper.path;
    _modelRoot = mlxRoot.path;
    _resolvedPythonPath = await _findPythonRuntime(mlxRoot, operationId, epoch);

    final support = await getApplicationSupportDirectory();
    _storeRoot ??= Directory(
      '${support.path}${Platform.pathSeparator}generated-audio${Platform.pathSeparator}mlx-raw-v1',
    );
    if (_closed) throw StateError('MLX inference owner is closed.');
    final worker = _process ??= MlxTtsPythonProcess(
      runtimeMemorySampler: runtimeMemorySampler,
      pythonPath: _resolvedPythonPath!,
      pythonHome: _resolvedPythonHome,
      helperPath: _helperPath!,
      privateCacheDirectory: Directory(
        '${mlxRoot.path}${Platform.pathSeparator}runtime-cache',
      ),
    );
    final engineName = _engineDisplayName(engineId);
    onStatus?.call('Preparing $engineName model…');
    onResourceProgress?.call(
      TtsResourceProgress(
        operationId: operationId,
        ownerEpoch: epoch,
        stage: 'modelCache',
        message:
            'Checking local files and the shared Hugging Face cache for $engineName…',
      ),
    );
    try {
      final locations = requireVerifiedAssets && Platform.isMacOS
          ? await _mlxLifecycleChannel.invokeMapMethod<String, String>(
              'fishModelLocations',
            )
          : null;
      if (_closed) throw const MlxTtsRequestCancelled();
      final legacy = '${mlxRoot.parent.parent.parent.path}/read_aloud/mlx-tts';
      final env = Platform.environment;
      final loaded = await worker.loadModel(
        modelId: engineId,
        modelPath: modelDirectory?.path ?? '',
        snapshotSources: requireVerifiedAssets
            ? [
                if (locations?['snapshot'] case final String path) path,
                for (final directory in _installedModelCandidates(mlxRoot))
                  directory.path,
              ]
            : const [],
        fishStorePath: requireVerifiedAssets
            ? (locations?['store'] ?? '${mlxRoot.path}/fish-store/hub')
            : null,
        onDownloadChoice: (choice) async {
          if (_closed) return false;
          _downloadChoice = choice;
          onResourceProgress?.call(
            TtsResourceProgress(
              operationId: operationId,
              ownerEpoch: epoch,
              stage: 'modelCache',
              state: OperationState.waiting,
              message: choice.toString(),
            ),
          );
          try {
            return await choice.ask();
          } finally {
            _downloadChoice = null;
          }
        },
        quantizationBits: quantizationBits,
        privateCachePath:
            '${mlxRoot.path}${Platform.pathSeparator}runtime-cache${Platform.pathSeparator}hub',
        onProgress: (event) =>
            _handleModelLoadProgress(event, operationId, epoch),
        requireVerifiedModelAssets: requireVerifiedAssets,
        expectedVerifiedModelIdentity: requireVerifiedAssets
            ? variant.pinnedIdentity
            : null,
        sizingEstimateBytes: variant?.estimatedPeakBytes,
        modelCacheDirectories: variant == null
            ? const []
            : [
                '${mlxRoot.path}/models',
                '$legacy/models',
                '$legacy/runtime-cache/hub',
                '$legacy/hub',
                '${mlxRoot.path}/hub',
                if (env['HF_HUB_CACHE'] case final String hub) hub,
                if (env['HUGGINGFACE_HUB_CACHE'] case final String hub) hub,
                if (env['HF_HOME'] case final String home) '$home/hub',
                if (env['HOME'] case final String home)
                  '$home/.cache/huggingface/hub',
              ],
      );
      _modelIdentity = loaded['modelIdentity'] as String;
      supportsNativeScenes = loaded['nativeScenesQualified'] == true;
      if (_closed) throw StateError('MLX inference owner is closed.');
    } finally {
      onStatus?.call(null);
    }
  }

  Future<void> _prepareSharedModel(
    FishDramaVariantDescriptor? variant,
    String operationId,
    int epoch,
  ) async {
    final localProfile = _sharedNativeLocalProfile;
    if (variant == null
        ? localProfile == null
        : variant.integrityManifest == null) {
      throw StateError(
        'No pinned integrity manifest is available for $engineId.',
      );
    }
    if (modelPath.isNotEmpty) {
      throw StateError(
        localProfile != null
            ? '${_engineDisplayName(engineId)} requires the documented pinned local model in this native build. Clear the custom model folder to use it.'
            : 'Choose a verified snapshot for $engineId in Settings to import it.',
      );
    }
    bool current() =>
        !_closed && !_cancelledGenerations.contains(_fishRecoveryGeneration);

    void requireCurrent() {
      if (!current()) throw const FishServiceCancelled();
    }

    FishServiceProgress? previous;
    void progress(FishServiceProgress update) {
      if (!current() ||
          (previous?.stage == update.stage &&
              previous?.message == update.message &&
              previous?.completed == update.completed &&
              previous?.total == update.total)) {
        return;
      }
      previous = update;
      final stage = update.stage == 'waiting' ? 'modelLoad' : update.stage;
      final message =
          update.message ??
          switch (stage) {
            'modelCache' => 'Checking the selected model cache…',
            'modelVerification' => 'Verifying the selected model files…',
            'modelImport' => 'Importing the verified Fish model files…',
            'modelDownload' => 'Downloading missing Fish model files…',
            'modelContention' =>
              'Waiting for the other readers to finish with their selected model…',
            'memoryAdmissionWait' =>
              'Waiting for memory for the shared speech model…',
            _ => 'Preparing the shared speech model…',
          };
      onResourceProgress?.call(
        TtsResourceProgress(
          operationId: operationId,
          ownerEpoch: epoch,
          stage: stage,
          message: message,
          completed: update.completed,
          total: update.total,
          unit: update.unit ?? 'files',
          state: stage == 'memoryAdmissionWait' || update.completed == null
              ? OperationState.waiting
              : update.completed == update.total
              ? OperationState.finalizing
              : OperationState.running,
        ),
      );
    }

    final modelId = localProfile?.modelId ?? engineId;
    await _fishService.requireNativeCapability(modelId: modelId);
    requireCurrent();
    final snapshot = _fishSnapshot = variant == null
        ? null
        : FishSnapshotRequest(
            channel: _mlxLifecycleChannel,
            variant: variant,
            offline: Platform.environment['HF_HUB_OFFLINE'] == '1',
            requestId: operationId,
            revision: epoch.toString(),
            onProgress: progress,
            onDownloadChoice: (choice) async {
              if (!current()) return false;
              _downloadChoice = choice;
              progress(
                FishServiceProgress(stage: 'modelCache', message: '$choice'),
              );
              try {
                return await choice.ask();
              } finally {
                _downloadChoice = null;
              }
            },
          );
    FishServiceLease? lease;
    try {
      await snapshot?.resolve();
      if (identical(_fishSnapshot, snapshot)) _fishSnapshot = null;
      requireCurrent();
      progress(const FishServiceProgress(stage: 'modelLoad'));
      final opening = _fishOpening = _fishService.open(
        backend: FishServiceBackend.native,
        modelId: modelId,
        checkpoint: variant?.revision ?? localProfile!.revision,
      );
      try {
        lease = await opening;
      } finally {
        _fishOpening = null;
      }
      requireCurrent();
      _fishLease = lease;
      await lease.waitUntilReady(progress);
      requireCurrent();
      if (_modelIdentity case final previous?
          when previous != lease.modelIdentity) {
        throw StateError(
          'The selected model identity changed. Reselect it to rebind voices.',
        );
      }
      _modelIdentity = lease.modelIdentity;
    } catch (_) {
      if (lease != null) await _retireFishLease(lease);
      rethrow;
    } finally {
      if (identical(_fishSnapshot, snapshot)) _fishSnapshot = null;
    }
  }

  Future<void> _cancelFishSnapshot(FishSnapshotRequest snapshot) async {
    try {
      await snapshot.cancel();
    } on Object catch (error) {
      stderr.writeln('Fish cache cancellation acknowledgement failed: $error');
    }
  }

  Future<void> _retireFishLease(FishServiceLease lease) async {
    if (identical(_fishLease, lease)) _fishLease = null;
    try {
      await lease.close();
    } on FishServiceFailure {
      // A native disconnection retires the lease at the service boundary.
    }
  }

  Future<Directory?> _findInstalledModelDirectory(Directory mlxRoot) async {
    if (modelPath.isNotEmpty) {
      final explicit = Directory(modelPath);
      if (!await File(
        '${explicit.path}${Platform.pathSeparator}config.json',
      ).exists()) {
        throw StateError(
          'The configured MLX model folder is invalid: ${explicit.path}',
        );
      }
      return explicit;
    }

    for (final directory in _installedModelCandidates(mlxRoot)) {
      if (await File('${directory.path}/config.json').exists()) {
        return directory;
      }
    }
    return null;
  }

  List<Directory> _installedModelCandidates(Directory mlxRoot) {
    final candidates = <Directory>[
      Directory('${mlxRoot.path}${Platform.pathSeparator}$engineId'),
      // path_provider appends the bundle ID; the runtime installer predates
      // that suffix and uses the containing Application Support directory.
      Directory(
        '${mlxRoot.parent.parent.parent.path}/read_aloud/mlx-tts/$engineId',
      ),
    ];
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      candidates.add(
        Directory(
          '$home${Platform.pathSeparator}Library${Platform.pathSeparator}Containers${Platform.pathSeparator}com.kellyjanderson.readAloud${Platform.pathSeparator}Data${Platform.pathSeparator}Library${Platform.pathSeparator}Application Support${Platform.pathSeparator}read_aloud${Platform.pathSeparator}mlx-tts${Platform.pathSeparator}$engineId',
        ),
      );
    }
    return candidates;
  }

  Future<String> _findPythonRuntime(
    Directory mlxRoot,
    String operationId,
    int epoch,
  ) async {
    if (pythonPath.isNotEmpty) return pythonPath;
    final support = await getApplicationSupportDirectory();
    if (_closed) throw StateError('MLX inference owner is closed.');
    final lease = _runtimeLease = PackagedPythonRuntimeOwner.shared.acquire(
      runtimeId: 'mlx',
      resources: Directory(
        '${File(Platform.resolvedExecutable).parent.parent.path}/Resources',
      ),
      support: support,
      consumerRevision: '$engineId/${_activeGeneration ?? 'prepare'}',
      onProgress: (progress) {
        if (!_closed) _handleModelLoadProgress(progress, operationId, epoch);
      },
    );
    try {
      final runtime = await lease.runtime;
      if (_closed) throw StateError('MLX inference owner is closed.');
      _resolvedPythonHome = runtime.pythonHome;
      return runtime.executable;
    } finally {
      await lease.cancelAndDrain();
      if (identical(_runtimeLease, lease)) _runtimeLease = null;
    }
  }

  void _handleModelLoadProgress(
    Map<String, Object?> event,
    String operationId,
    int epoch,
  ) {
    final stage = event['stage'] as String? ?? 'modelLoad';
    final message = event['message'] as String? ?? 'Preparing speech model…';
    final completed = (event['completed'] as num?)?.toInt();
    final total = (event['total'] as num?)?.toInt();
    final unit = event['unit'] as String? ?? 'bytes';
    onStatus?.call(message);
    onResourceProgress?.call(
      TtsResourceProgress(
        operationId: operationId,
        ownerEpoch: epoch,
        stage: stage,
        message: message,
        completed: completed,
        total: total,
        unit: unit,
        state: stage == 'memoryAdmissionWait'
            ? OperationState.waiting
            : completed != null &&
                  total != null &&
                  total > 0 &&
                  completed == total
            ? OperationState.finalizing
            : OperationState.running,
      ),
    );
  }

  @override
  Future<void> releaseResources() async {
    _bindings.clear();
    _referencePaths.clear();
  }

  @override
  void cancelGeneration(String generationId) {
    if (_activeGeneration != generationId) return;
    _cancelledGenerations.add(generationId);
    final cacheCancellation = _activeCacheCancellation;
    if (cacheCancellation != null && !cacheCancellation.isCompleted) {
      cacheCancellation.complete();
    }
    if (_fishRecoveryGeneration == generationId) {
      if (_fishSnapshot case final snapshot?) {
        _downloadChoice?.resolve(false);
        unawaited(_cancelFishSnapshot(snapshot));
      }
      if (_fishLease case final lease?) unawaited(_retireFishLease(lease));
    }
    final fishRender = _fishRender;
    if (fishRender != null) {
      unawaited(fishRender.cancel().then<void>((_) {}, onError: (Object _) {}));
    }
    _process?.cancelActiveRequest();
  }

  @override
  Future<void> process(
    SpeechWorkerChunkRequest request,
    void Function(SpeechWorkerEvent event) emit,
  ) => _processRequest(request, emit, null);

  @override
  Future<void> processWithAudioPackets(
    SpeechWorkerChunkRequest request,
    void Function(SpeechWorkerEvent event) emit,
    Future<void> Function(SpeechAudioPacket packet) onAudioPacket,
  ) => _processRequest(request, emit, onAudioPacket);

  Future<void> _processRequest(
    SpeechWorkerChunkRequest request,
    void Function(SpeechWorkerEvent event) emit,
    Future<void> Function(SpeechAudioPacket packet)? onAudioPacket,
  ) async {
    bool isCancelled() =>
        _closed || _cancelledGenerations.contains(request.generationId);
    void event(
      SpeechWorkerEventType type, {
      required String stage,
      String? audioPath,
      Duration? duration,
      String? message,
      int? elapsedMillis,
      int streamedPacketCount = 0,
      int streamedFrameCount = 0,
      bool ownsTemporaryWav = false,
    }) {
      emit(
        SpeechWorkerEvent(
          type: type,
          sessionId: request.sessionId,
          generationId: request.generationId,
          chunkId: request.chunkId,
          emittedAt: DateTime.now().toUtc(),
          stage: stage,
          audioPath: audioPath,
          duration: duration,
          message: message,
          elapsedMillis: elapsedMillis,
          streamedPacketCount: streamedPacketCount,
          streamedFrameCount: streamedFrameCount,
          ownsTemporaryWav: ownsTemporaryWav,
        ),
      );
    }

    _activeGeneration = request.generationId;
    final cacheCancellation = _activeCacheCancellation = Completer<void>();
    try {
      if (isCancelled()) {
        event(SpeechWorkerEventType.cancelled, stage: 'cancelled');
        return;
      }
      final binding = _bindings[request.voiceId];
      if (binding == null ||
          binding.fingerprint != request.expectedBindingFingerprint ||
          binding.bindingRevision != request.expectedBindingRevision ||
          binding.documentId != request.documentId) {
        event(
          SpeechWorkerEventType.failed,
          stage: 'bindingValidation',
          message: 'The MLX voice binding changed before inference.',
        );
        return;
      }
      if (request.sceneTurns.isNotEmpty) {
        if (!supportsNativeScenes ||
            engineId != 'fish_drama3' ||
            quantizationBits != 0 ||
            request.sceneTurns.length > 16) {
          throw StateError('Native scenes are unsupported for this target.');
        }
        int? nextWord;
        for (final turn in request.sceneTurns) {
          final bound = _bindings[turn.voiceId];
          if (bound == null ||
              bound.fingerprint != turn.bindingFingerprint ||
              bound.bindingRevision != turn.bindingRevision ||
              bound.bindingRevision != binding.bindingRevision ||
              bound.documentId != request.documentId ||
              turn.endWord <= turn.startWord ||
              (nextWord != null && nextWord != turn.startWord)) {
            throw StateError(
              'Native scene has stale bindings or non-contiguous source turns.',
            );
          }
          nextWord = turn.endWord;
        }
      }
      final referenceIds =
          _usesSharedNative && usesReferenceVoiceLibrary(engineId)
          ? [request.voiceId]
          : request.sceneTurns.isNotEmpty
          ? (request.sceneTurns.map((t) => t.voiceId).toSet().toList()..sort())
          : isDramaEngine(engineId)
          ? (_bindings.values
                .where(
                  (b) =>
                      b.documentId == request.documentId &&
                      b.bindingRevision == binding.bindingRevision,
                )
                .map((b) => b.voiceId)
                .toList()
              ..sort())
          : <String>[];
      // Fish slots are scene-local. Partition large casts rather than imposing
      // the backend's 16-slot limit on the work or falling back to another voice.
      final firstReference = referenceIds.isEmpty
          ? 0
          : (referenceIds.indexOf(request.voiceId) ~/ 16) * 16;
      if (request.sceneTurns.isNotEmpty && referenceIds.length > 16) {
        throw StateError('Native scene exceeds reference capacity.');
      }
      final references = referenceIds
          .skip(firstReference)
          .take(16)
          .map(
            (id) => <String, Object?>{
              'voice': id,
              'referenceAudioPath': _referencePaths[id],
              'referenceText': MlxVoiceLibrary.voice(
                id,
              ).rawValue['referenceText'],
            },
          )
          .toList();
      final identity = mlxRawAudioIdentity(
        request: request,
        binding: binding,
        engineId: engineId,
        engineVersion: runtimeVersion,
        modelIdentity: _modelIdentity,
        referenceDigests: [
          for (final ref in references) _bindings[ref['voice']]!.voiceDigest,
        ],
      );
      final storeRoot = _storeRoot;
      if (storeRoot == null) {
        event(
          SpeechWorkerEventType.failed,
          stage: 'cacheInitialization',
          message: 'MLX audio cache is unavailable.',
        );
        return;
      }
      final storePath = storeRoot.path;
      final AudioArtifact? cached;
      try {
        cached = await _lookupArtifact(
          storePath,
          identity,
          cacheCancellation.future,
        );
      } on MlxTtsRequestCancelled {
        event(SpeechWorkerEventType.cancelled, stage: 'cancelled');
        return;
      }
      if (isCancelled()) return;
      if (cached != null) {
        event(
          SpeechWorkerEventType.cacheHit,
          stage: 'cacheLookup',
          audioPath: cached.audioPath,
          duration: cached.duration,
        );
        event(
          SpeechWorkerEventType.completed,
          stage: 'completed',
          audioPath: cached.audioPath,
          duration: cached.duration,
        );
        return;
      }

      final attempt = await MlxSynthesisAttempt.create(Directory(storePath), {
        'artifactIdentity': identity,
        'engineId': engineId,
        'modelIdentity': _modelIdentity,
        'voiceId': request.voiceId,
        'sessionId': request.sessionId,
        'generationId': request.generationId,
        'chunkId': request.chunkId,
        'synthesisIdentity': request.synthesisIdentity,
        'speakText': request.speakText,
      }, temporary: true);
      final temporaryAudio = attempt.audio;
      var exactFinalizedCopy = false;
      String? unclaimedWav;
      final worker = _usesSharedNative
          ? null
          : _process ??= MlxTtsPythonProcess(
              runtimeMemorySampler: runtimeMemorySampler,
              pythonPath: _resolvedPythonPath ?? pythonPath,
              pythonHome: _resolvedPythonHome,
              helperPath: _helperPath ?? '',
              privateCacheDirectory: Directory(
                '${_modelRoot ?? ''}${Platform.pathSeparator}runtime-cache',
              ),
            );
      final stopwatch = Stopwatch()..start();
      final packetPaths = <String>[];
      var streamedFrames = 0;
      int? packetRate;
      final streaming = request.enableAudioPackets && onAudioPacket != null;
      try {
        event(SpeechWorkerEventType.inferencing, stage: 'inferencing');
        final int sampleRate;
        if (worker == null) {
          sampleRate = await _synthesizeSharedFish(
            request,
            attempt,
            current: () => !isCancelled(),
            onWaiting: (progress) {
              if (isCancelled()) return;
              event(
                SpeechWorkerEventType.inferencing,
                stage: progress.stage,
                message:
                    progress.message ??
                    switch (progress.stage) {
                      'synthesis' => 'Generating speech…',
                      _ => 'Waiting for the shared speech renderer…',
                    },
                elapsedMillis: stopwatch.elapsedMilliseconds,
              );
            },
            onPcm: streaming
                ? (packet) async {
                    if (isCancelled()) return;
                    packetPaths.add(packet.audioPath);
                    streamedFrames = packet.frameEnd;
                    await onAudioPacket(packet);
                  }
                : null,
          );
        } else {
          final response = await worker.synthesize(
            requestId: request.synthesisIdentity,
            modelId: engineId,
            sessionId: request.sessionId,
            generationId: request.generationId,
            chunkId: request.chunkId,
            bindingFingerprint: request.expectedBindingFingerprint ?? '',
            bindingRevision: request.expectedBindingRevision ?? -1,
            text: request.speakText,
            voice: _nativeVoice(engineId, request.voiceId),
            referenceAudioPath: _referencePaths[request.voiceId],
            references: references.isEmpty ? null : references,
            sceneTurns: request.sceneTurns.isEmpty
                ? null
                : request.sceneTurns.map((t) => t.toMap()).toList(),
            referenceText: usesReferenceVoiceLibrary(engineId)
                ? MlxVoiceLibrary.voice(
                        request.voiceId,
                      ).rawValue['referenceText']
                      as String
                : null,
            language: _nativeLanguage(request.languageTag),
            outputPath: temporaryAudio.path,
            enableAudioPackets: streaming,
            onAudioPacket: streaming
                ? (response) async {
                    if (isCancelled()) return;
                    final packet = await _validatePacket({
                      'response': response,
                      'attemptPath': attempt.directory.path,
                      'sessionId': request.sessionId,
                      'generationId': request.generationId,
                      'chunkId': request.chunkId,
                      'synthesisIdentity': request.synthesisIdentity,
                      'bindingFingerprint': binding.fingerprint,
                      'bindingRevision': binding.bindingRevision,
                      'packetIndex': packetPaths.length,
                      'frameStart': streamedFrames,
                      'sampleRate': packetRate,
                    });
                    if (isCancelled()) return;
                    packetPaths.add(packet.audioPath);
                    streamedFrames = packet.frameEnd;
                    packetRate = packet.sampleRate;
                    await onAudioPacket(packet);
                  }
                : null,
            onProgress: (progress) {
              if (isCancelled()) return;
              event(
                SpeechWorkerEventType.inferencing,
                stage: progress['stage'] as String? ?? 'inferencing',
                elapsedMillis: stopwatch.elapsedMilliseconds,
              );
            },
          );
          if (isCancelled()) {
            event(SpeechWorkerEventType.cancelled, stage: 'cancelled');
            return;
          }
          if (response['audioPath'] != temporaryAudio.path ||
              response['sampleRate'] is! int ||
              (response['sampleRate'] as int) <= 0 ||
              response['synthesisIdentity'] != request.synthesisIdentity ||
              response['sessionId'] != request.sessionId ||
              response['generationId'] != request.generationId ||
              response['chunkId'] != request.chunkId ||
              response['bindingFingerprint'] != binding.fingerprint ||
              response['bindingRevision'] != binding.bindingRevision ||
              (streaming &&
                  (response['streamedPacketCount'] != packetPaths.length ||
                      response['streamedFrameCount'] != streamedFrames ||
                      packetPaths.isEmpty ||
                      response['sampleRate'] != packetRate)) ||
              !await temporaryAudio.exists()) {
            throw StateError('MLX response identity or WAV validation failed.');
          }
          sampleRate = response['sampleRate'] as int;
        }
        if (isCancelled()) {
          event(SpeechWorkerEventType.cancelled, stage: 'cancelled');
          return;
        }
        event(SpeechWorkerEventType.serializing, stage: 'serializing');
        final metadata = <String, dynamic>{
          'engineId': engineId,
          'modelIdentity': _modelIdentity,
          'voiceId': request.voiceId,
          'speakText': request.speakText,
        };
        final result = await _publishArtifact(
          storePath,
          identity,
          temporaryAudio.path,
          sampleRate,
          metadata,
          packetPaths,
          cacheCancellation.future,
        );
        final artifact = result.artifact;
        exactFinalizedCopy = true;
        if (result.temporary) unclaimedWav = artifact.audioPath;
        if (isCancelled()) return;
        stopwatch.stop();
        event(
          SpeechWorkerEventType.completed,
          stage: 'completed',
          audioPath: artifact.audioPath,
          duration: artifact.duration,
          elapsedMillis: stopwatch.elapsedMilliseconds,
          streamedPacketCount: packetPaths.length,
          streamedFrameCount: streamedFrames,
          ownsTemporaryWav: result.temporary,
        );
        unclaimedWav = null;
      } on MlxTtsRequestCancelled {
        await worker?.reapCancelledProcess();
        event(SpeechWorkerEventType.cancelled, stage: 'cancelled');
      } catch (error) {
        if (isCancelled()) {
          event(SpeechWorkerEventType.cancelled, stage: 'cancelled');
        } else {
          event(
            SpeechWorkerEventType.failed,
            stage: 'failed',
            message: '$error',
          );
        }
      } finally {
        try {
          await attempt.finish(exactFinalizedCopy: exactFinalizedCopy);
        } finally {
          if (unclaimedWav != null) {
            await AudioArtifactPins.adoptTemporary(
              unclaimedWav,
            ).releaseAndDrain();
          }
        }
      }
    } finally {
      if (!cacheCancellation.isCompleted) cacheCancellation.complete();
      if (identical(_activeCacheCancellation, cacheCancellation)) {
        _activeCacheCancellation = null;
      }
      if (_activeGeneration == request.generationId) _activeGeneration = null;
      _cancelledGenerations.remove(request.generationId);
    }
  }

  Future<int> _synthesizeSharedFish(
    SpeechWorkerChunkRequest request,
    MlxSynthesisAttempt attempt, {
    required bool Function() current,
    required void Function(FishServiceProgress) onWaiting,
    required Future<void> Function(SpeechAudioPacket)? onPcm,
  }) async {
    void requireCurrent() {
      if (!current()) throw const FishServiceCancelled();
    }

    if (_fishLease == null) {
      _fishRecoveryGeneration = request.generationId;
      try {
        await prepareModel();
      } finally {
        _fishRecoveryGeneration = null;
      }
    }
    requireCurrent();
    final lease = _fishLease!;
    Uint8List? audio;
    String? transcript;
    if (usesReferenceVoiceLibrary(engineId)) {
      final reference = File(_referencePaths[request.voiceId]!);
      if (await reference.length() > fishServiceMaxReferenceBytes) {
        throw StateError('The reference recording exceeds 2 MiB.');
      }
      audio = await reference.readAsBytes();
      transcript =
          MlxVoiceLibrary.voice(request.voiceId).rawValue['referenceText']
              as String;
    }
    requireCurrent();
    final render = _fishRender = lease.render(
      priority: request.forExport
          ? FishServicePriority.export
          : FishServicePriority.playback,
      text: request.speakText,
      voiceId: request.voiceId,
      referenceAudio: audio,
      language: request.languageTag,
      referenceText: transcript,
    );
    try {
      return await _writeFishAudio(
        render,
        request,
        attempt,
        requireCurrent: requireCurrent,
        onWaiting: onWaiting,
        onPcm: onPcm,
      );
    } on FishServiceFailure catch (error) {
      if (error.invalidatesSession) await _retireFishLease(lease);
      rethrow;
    } finally {
      if (!render.started) await render.cancel();
      _fishRender = null;
      if (lease.closed && identical(_fishLease, lease)) _fishLease = null;
    }
  }

  Future<int> _writeFishAudio(
    FishServiceRender render,
    SpeechWorkerChunkRequest request,
    MlxSynthesisAttempt attempt, {
    required void Function() requireCurrent,
    required void Function(FishServiceProgress) onWaiting,
    required Future<void> Function(SpeechAudioPacket)? onPcm,
  }) async {
    final output = await attempt.audio.open(mode: FileMode.write);
    final packetPcm = BytesBuilder(copy: false);
    int? sampleRate;
    PcmFormat? format;
    var writtenFrames = 0;
    var packetIndex = 0;
    var packetStart = 0;
    String? waitingStage;

    Future<void> deliverPacket() async {
      final pcm = packetPcm.takeBytes();
      final path =
          '${attempt.directory.path}/packet-${packetIndex.toString().padLeft(4, '0')}.wav';
      final packet = SpeechAudioPacket(
        sessionId: request.sessionId,
        generationId: request.generationId,
        chunkId: request.chunkId,
        audioPath: path,
        packetIndex: packetIndex++,
        frameStart: packetStart,
        frameCount: pcm.lengthInBytes ~/ 2,
        sampleRate: sampleRate!,
      );
      final segment = await File(path).open(mode: FileMode.write);
      try {
        await segment.writeFrom(encodePcmWavHeader(format!, pcm.lengthInBytes));
        await segment.writeFrom(pcm);
      } finally {
        await segment.close();
      }
      requireCurrent();
      packetStart = packet.frameEnd;
      await onPcm!(packet);
    }

    try {
      await render.receive(
        onWaiting: (progress) {
          if (waitingStage == progress.stage) return;
          waitingStage = progress.stage;
          onWaiting(progress);
        },
        onPcm: (block) async {
          requireCurrent();
          if (format == null) {
            sampleRate = block.sampleRate;
            format = PcmFormat(
              sampleRate: block.sampleRate,
              channelCount: 1,
              bitsPerSample: 16,
            );
            await output.writeFrom(encodePcmWavHeader(format!, 0));
          }
          waitingStage = null;
          if (writtenFrames + block.frames >
              block.sampleRate * SpeechAudioPacket.maxSceneSeconds) {
            throw StateError(
              'The native speech render exceeded its audio bound.',
            );
          }
          await output.writeFrom(block.pcm);
          writtenFrames += block.frames;
          if (onPcm != null) {
            packetPcm.add(block.pcm);
            // Each wire pull grants only 4096 frames. Coalesce up to four
            // blocks before the ordered player/assembler handoff.
            if (packetPcm.length >= fishServicePacketFrames * 8) {
              await deliverPacket();
            }
          }
        },
      );
      requireCurrent();
      if (packetPcm.isNotEmpty) await deliverPacket();
      return sampleRate!;
    } finally {
      try {
        if (format != null) {
          await output.setPosition(0);
          await output.writeFrom(
            encodePcmWavHeader(format!, writtenFrames * 2),
          );
          await output.truncate(44 + writtenFrames * 2);
        }
      } finally {
        await output.close();
      }
      if (writtenFrames == 0) await attempt.audio.delete();
    }
  }

  @override
  Future<void> dispose() => _shutdownForApplicationTermination();

  Future<void> _shutdownForApplicationTermination() => _closing ??= _close();
  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    final cacheCancellation = _activeCacheCancellation;
    if (cacheCancellation != null && !cacheCancellation.isCompleted) {
      cacheCancellation.complete();
    }
    _downloadChoice?.resolve(false);
    if (!_closedSignal.isCompleted) _closedSignal.complete();
    _bindings.clear();
    final snapshot = _fishSnapshot;
    if (snapshot != null) await _cancelFishSnapshot(snapshot);
    try {
      final lease = _fishLease ?? await _fishOpening;
      if (lease != null) await _retireFishLease(lease);
    } on FishServiceFailure {
      // An unsuccessful open leaves no current lease.
    }
    await _catalogStore?.close();
    await _runtimeLease?.cancelAndDrain();
    await _process?.shutdown();
    _retainedPeakRuntimeBytes = peakRuntimeBytes;
    _process = null;
    if (identical(_activeInstance, this)) _activeInstance = null;
  }
}

class MlxTtsRequestCancelled implements Exception {
  const MlxTtsRequestCancelled();
}

/// One admitted request, one child, and one shared retirement future. Every
/// callback captures its child; an obsolete child can never settle a new job.
class MlxTtsPythonProcess {
  MlxTtsPythonProcess({
    required this.pythonPath,
    required this.helperPath,
    required this.privateCacheDirectory,
    this.pythonHome,
    this.memorySampler,
    this.runtimeMemorySampler,
    this.deviceIdentitySampler,
    this.runtimeInstallationDrain,
    this.qualificationRecords = qualifiedModelMemoryRecords,
  });
  final String pythonPath;
  final String? pythonHome;
  final String helperPath;
  final Directory privateCacheDirectory;
  final Future<int> Function(int childPid)? memorySampler;

  /// Production samples the complete process tree natively. The integer seam
  /// above is retained for legacy process tests only, and denotes a total.
  final Future<RuntimeMemorySnapshot> Function()? runtimeMemorySampler;
  final Future<String> Function()? deviceIdentitySampler;
  final Future<void>? Function()? runtimeInstallationDrain;
  final Iterable<QualifiedModelMemoryRecord> qualificationRecords;
  static int observedPeakRuntimeBytes = 0;
  static RuntimeMemorySnapshot? observedLastMemorySnapshot;
  static const _memoryPolicy = RuntimeMemoryPolicy();
  Process? _child;
  Future<void>? _starting;
  Future<void>? _retiring;
  Future<void>? _shutdown;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  Completer<Map<String, Object?>>? _pendingResponse;
  String? _pendingId;
  void Function(Map<String, Object?>)? _pendingProgress;
  Future<void> Function(Map<String, Object?>)? _pendingAudioPacket;
  Map<String, Object?>? _loadSpec;
  String? _modelIdentity;
  bool _busy = false;
  bool _disposed = false;
  int _sequence = 0;
  int _cancelEpoch = 0;
  Completer<void>? _requestCancellation;
  Timer? _memoryTimer;
  bool _samplingMemory = false;
  Object? _memoryToken;
  int peakRuntimeBytes = 0;

  Future<Map<String, Object?>> loadModel({
    required String modelId,
    required String modelPath,
    required int quantizationBits,
    required String privateCachePath,
    required void Function(Map<String, Object?>) onProgress,
    bool requireVerifiedModelAssets = false,
    String? expectedVerifiedModelIdentity,
    int? sizingEstimateBytes,
    List<String> modelCacheDirectories = const [],
    String? fishStorePath,
    List<String> snapshotSources = const [],
    Future<bool> Function(FishDownloadChoice)? onDownloadChoice,
  }) async {
    if (requireVerifiedModelAssets &&
        (expectedVerifiedModelIdentity == null ||
            expectedVerifiedModelIdentity.isEmpty)) {
      throw ArgumentError('Verified model loading requires a pinned identity.');
    }
    final spec = <String, Object?>{
      'command': 'load',
      'modelId': modelId,
      'modelPath': modelPath,
      'quantizationBits': quantizationBits,
      'privateCachePath': privateCachePath,
      'fishStorePath': ?fishStorePath,
      if (snapshotSources.isNotEmpty)
        'snapshotSources': List<String>.unmodifiable(snapshotSources),
      'sizingEstimateBytes': ?sizingEstimateBytes,
      if (modelCacheDirectories.isNotEmpty)
        'modelCacheDirectories': List<String>.unmodifiable(
          modelCacheDirectories,
        ),
      if (requireVerifiedModelAssets) ...{
        'requireVerifiedModelAssets': true,
        'expectedVerifiedModelIdentity': expectedVerifiedModelIdentity,
      },
    };
    Map<String, Object?> response;
    String? approval;
    while (true) {
      try {
        response = await _request(
          {...spec, 'downloadApproval': ?approval},
          timeout: null,
          progress: onProgress,
        );
        break;
      } on FishDownloadChoice catch (choice) {
        if (onDownloadChoice == null ||
            '${choice.repo}@${choice.revision}' !=
                expectedVerifiedModelIdentity) {
          rethrow;
        }
        if (!await onDownloadChoice(choice) || _disposed) {
          throw const MlxTtsRequestCancelled();
        }
        approval = choice.ticket;
      }
    }
    _loadSpec = spec;
    _modelIdentity = response['modelIdentity'] as String;
    return response;
  }

  Future<Map<String, Object?>> synthesize({
    required String requestId,
    required String modelId,
    required String sessionId,
    required String generationId,
    required String chunkId,
    required String bindingFingerprint,
    required int bindingRevision,
    required String text,
    required String? voice,
    String? referenceAudioPath,
    String? referenceText,
    List<Map<String, Object?>>? references,
    List<Map<String, Object?>>? sceneTurns,
    required String language,
    required String outputPath,
    bool enableAudioPackets = false,
    Future<void> Function(Map<String, Object?>)? onAudioPacket,
    void Function(Map<String, Object?>)? onProgress,
  }) => _request(
    <String, Object?>{
      'command': 'synthesize',
      'synthesisIdentity': requestId,
      'modelId': modelId,
      'sessionId': sessionId,
      'generationId': generationId,
      'chunkId': chunkId,
      'bindingFingerprint': bindingFingerprint,
      'bindingRevision': bindingRevision,
      'text': text,
      'voice': voice,
      'referenceAudioPath': referenceAudioPath,
      'referenceText': referenceText,
      'references': ?references,
      'sceneTurns': ?sceneTurns,
      'language': language,
      'outputPath': outputPath,
      'enableAudioPackets': enableAudioPackets,
    },
    timeout: const Duration(minutes: 5),
    progress: onProgress,
    audioPacket: onAudioPacket,
  );

  Future<Map<String, Object?>> _request(
    Map<String, Object?> body, {
    required Duration? timeout,
    void Function(Map<String, Object?>)? progress,
    Future<void> Function(Map<String, Object?>)? audioPacket,
  }) async {
    if (_disposed) throw StateError('MLX Python worker is closed.');
    if (_busy) {
      throw StateError('MLX Python worker already has an active request.');
    }
    _busy = true; // Reserve before the first await, including process start.
    final epoch = _cancelEpoch;
    final cancelled = _requestCancellation = Completer<void>();
    NativeSpeechWorkActivity? activity;
    try {
      activity = await NativeSpeechWorkActivity.begin();
      await _retiring;
      final needsLoad = _child == null && body['command'] == 'synthesize';
      final load = body['command'] == 'load'
          ? body
          : (needsLoad ? _loadSpec : null);
      if (load != null) await _admitModelMemory(load, progress, cancelled);
      if (_disposed || epoch != _cancelEpoch) {
        throw const MlxTtsRequestCancelled();
      }
      await (_starting ??= _start().whenComplete(() => _starting = null));
      if (_disposed || epoch != _cancelEpoch) {
        throw const MlxTtsRequestCancelled();
      }
      final child = _child!;
      if (needsLoad) {
        final spec = _loadSpec;
        if (spec == null) {
          throw StateError('Model must be prepared before synthesis.');
        }
        final loaded = await _exchange(child, spec, null, progress);
        if (loaded['modelIdentity'] != _modelIdentity) {
          throw StateError(
            'Model changed after cancellation; prepare resources again.',
          );
        }
      }
      if (_disposed || epoch != _cancelEpoch) {
        throw const MlxTtsRequestCancelled();
      }
      final response = await _exchange(
        child,
        body,
        timeout,
        progress,
        audioPacket,
      );
      if (_disposed || epoch != _cancelEpoch) {
        throw const MlxTtsRequestCancelled();
      }
      return response;
    } catch (_) {
      await _retire(); // Errors, malformed replies and timeouts poison the child.
      rethrow;
    } finally {
      try {
        await activity?.release();
      } finally {
        _requestCancellation = null;
        _busy = false;
      }
    }
  }

  Future<Map<String, Object?>> _exchange(
    Process child,
    Map<String, Object?> body,
    Duration? timeout,
    void Function(Map<String, Object?>)? progress, [
    Future<void> Function(Map<String, Object?>)? audioPacket,
  ]) async {
    final completion = Completer<Map<String, Object?>>();
    final id = 'mlx-${++_sequence}';
    _pendingId = id;
    _pendingResponse = completion;
    _pendingProgress = progress;
    _pendingAudioPacket = audioPacket;
    // Attach the error handler before touching stdin (exit may race flush).
    final responseFuture = timeout == null
        ? completion.future
        : completion.future.timeout(timeout);
    unawaited(
      responseFuture.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    try {
      child.stdin.writeln(jsonEncode({...body, 'id': id}));
      await child.stdin.flush();
      final response = await responseFuture;
      if (response['ok'] != true) {
        if ((body['command'], response['downloadChoice']) case (
          'load',
          {
            'repo': final String repo,
            'revision': final String revision,
            'remainingBytes': final int bytes,
            'ticket': final String ticket,
          },
        ) when bytes > 0 && ticket.length == 64) {
          throw FishDownloadChoice(repo, revision, bytes, ticket);
        }
        throw StateError('${response['error']}');
      }
      if (body['command'] == 'load' &&
          body['requireVerifiedModelAssets'] == true &&
          (response['modelAssetsVerified'] != true ||
              response['verifiedModelIdentity'] !=
                  body['expectedVerifiedModelIdentity'])) {
        // _request retires and joins the rejected child before another request.
        // This check also applies to an automatic reload after cancellation.
        throw StateError(
          'The worker did not verify the selected pinned model.',
        );
      }
      if (body['command'] == 'load' && memorySampler == null) {
        final snapshot = await _settledLoadMemorySnapshot();
        if (!identical(_child, child)) throw const MlxTtsRequestCancelled();
        _recordMemory(snapshot);
        final decision = _memoryPolicy.monitor(snapshot, DateTime.now());
        if (!decision.allowed) throw StateError(decision.reason);
      }
      return response;
    } finally {
      if (identical(_pendingResponse, completion)) {
        _pendingId = null;
        _pendingResponse = null;
        _pendingProgress = null;
        _pendingAudioPacket = null;
      }
    }
  }

  Future<void> _start() async {
    if (_child != null) return;
    if (_disposed) throw const MlxTtsRequestCancelled();
    await privateCacheDirectory.create(recursive: true);
    // QA-only scheduling differential. taskpolicy execs the same owned child;
    // default inference policy is unchanged until native/audio qualification.
    final diagnosticPolicy =
        Platform.environment['READALOUD_S7_INFERENCE_POLICY'];
    final diagnosticUtility =
        Platform.isMacOS &&
        (diagnosticPolicy == 'background-utility' ||
            diagnosticPolicy == 'utility');
    final child = await Process.start(
      diagnosticUtility ? '/usr/sbin/taskpolicy' : pythonPath,
      [
        if (diagnosticUtility) ...[
          if (diagnosticPolicy == 'background-utility') '-b',
          '-c',
          'utility',
          pythonPath,
        ],
        '-u',
        '-B',
        helperPath,
      ],
      workingDirectory: privateCacheDirectory.path,
      environment: {
        ...Platform.environment,
        'PYTHONHOME': ?pythonHome,
        'PYTHONUNBUFFERED': '1',
        'PYTHONDONTWRITEBYTECODE': '1',
        'HF_HUB_CACHE': '${privateCacheDirectory.path}/hub',
      },
    );
    _child = child;
    final memoryToken = _memoryToken = RuntimeMemoryRegistry.shared.register(
      child.pid,
    );
    bool current() => identical(_child, child);
    _stdoutSubscription = child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (!current()) return;
            try {
              final response = Map<String, Object?>.from(
                jsonDecode(line) as Map,
              );
              if (response['type'] == 'memory') {
                final footprint = response['footprintBytes'];
                if (footprint is! int || footprint <= 0) {
                  throw FormatException('Invalid memory sample: $response');
                }
                final sampled = response['sampledUnixMicros'];
                if (memorySampler == null &&
                    (sampled is! int || response['processId'] != child.pid)) {
                  throw const FormatException(
                    'Unidentified inference memory sample',
                  );
                }
                RuntimeMemoryRegistry.shared.update(
                  child.pid,
                  memoryToken,
                  footprint,
                  sampledAt: sampled is int
                      ? DateTime.fromMicrosecondsSinceEpoch(sampled)
                      : null,
                );
                // Self telemetry is diagnostic/trigger only. The native total
                // already includes this PID, so adding it would double-count.
                unawaited(_sampleMemory(child));
                return;
              }
              final pending = _pendingResponse;
              if (pending == null || pending.isCompleted) return;
              if (response['id'] != _pendingId) {
                throw const FormatException('Wrong request identity');
              }
              if (response['type'] == 'audioPacket') {
                final deliver = _pendingAudioPacket;
                if (deliver == null) {
                  throw const FormatException('Unrequested audio packet');
                }
                final subscription = _stdoutSubscription!;
                subscription.pause();
                Future<void> handoff() async {
                  try {
                    await deliver(response);
                  } catch (error) {
                    if (current() && identical(_pendingResponse, pending)) {
                      _fail(error);
                      unawaited(_retire());
                    }
                  } finally {
                    subscription.resume();
                  }
                }

                unawaited(handoff());
                return;
              }
              if (response['type'] == 'progress') {
                _pendingProgress?.call(response);
                return;
              }
              pending.complete(response);
            } catch (error) {
              _fail(StateError('Invalid MLX helper response: $error'));
              unawaited(_retire());
            }
          },
          onError: (Object error) {
            if (current()) _fail(error);
          },
          onDone: () {
            if (current()) {
              _fail(
                StateError(
                  'Speech worker stopped responding. Retry speech startup.',
                ),
              );
            }
          },
        );
    _stderrSubscription = child.stderr
        .transform(utf8.decoder)
        .listen(
          (chunk) {
            if (!current()) return;
            // Preserve diagnostics in the local application log, rather than
            // concatenating a Python traceback into user-facing startup text.
            stderr.write(chunk);
          },
          onError: (Object error) {
            if (current()) _fail(error);
          },
        );
    unawaited(
      child.exitCode.then((code) {
        if (current()) {
          stderr.writeln('MLX helper exit: $code');
          _fail(
            StateError(
              'Speech worker stopped unexpectedly. Retry speech startup.',
            ),
          );
          unawaited(_retire());
        }
      }),
    );
    _memoryTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _sampleMemory(child),
    );
    if (_disposed) await _retire();
  }

  Future<void> _sampleMemory(Process child) async {
    if (_samplingMemory || !identical(_child, child)) return;
    _samplingMemory = true;
    try {
      final int bytes;
      RuntimeMemoryDecision? decision;
      if (memorySampler != null) {
        bytes = await memorySampler!(child.pid);
      } else {
        final snapshot = await _memorySnapshot();
        if (!identical(_child, child)) return;
        _recordMemory(snapshot);
        bytes = snapshot.totalFootprintBytes;
        decision = _memoryPolicy.monitor(snapshot, DateTime.now());
        if (!snapshot.complete) throw StateError(decision.reason);
      }
      if (!identical(_child, child)) return;
      if (bytes > observedPeakRuntimeBytes) observedPeakRuntimeBytes = bytes;
      if (bytes > peakRuntimeBytes) peakRuntimeBytes = bytes;
      if (decision?.allowed == false || bytes >= 99000000000) {
        _fail(
          StateError(
            decision?.reason ??
                'Speech runtime reached the 100 GB memory ceiling. Select a smaller Drama variant.',
          ),
        );
        unawaited(_retire());
      }
    } catch (error) {
      if (identical(_child, child)) {
        _fail(StateError('Speech memory monitoring failed: $error'));
        unawaited(_retire());
      }
    } finally {
      _samplingMemory = false;
    }
  }

  Future<RuntimeMemorySnapshot> _memorySnapshot() async {
    if (runtimeMemorySampler != null) {
      return runtimeMemorySampler!().timeout(const Duration(seconds: 3));
    }
    final map = await _mlxLifecycleChannel
        .invokeMapMethod<Object?, Object?>('runtimeMemorySnapshot')
        .timeout(const Duration(seconds: 3));
    if (map == null) throw StateError('Missing process-tree memory snapshot');
    return RuntimeMemoryRegistry.shared.reconcile(map);
  }

  /// A newly starting analysis child can appear in the native process tree
  /// before its first self-telemetry sample is available. Hold model admission
  /// for one bounded telemetry period and require a complete fresh snapshot.
  Future<RuntimeMemorySnapshot> _settledLoadMemorySnapshot() async {
    final epoch = _cancelEpoch;
    final elapsed = Stopwatch()..start();
    const budget = Duration(milliseconds: 2500);
    var snapshot = await _memorySnapshot();
    while (!snapshot.complete && elapsed.elapsed < budget) {
      if (_disposed || epoch != _cancelEpoch) {
        throw const MlxTtsRequestCancelled();
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final remaining = budget - elapsed.elapsed;
      if (remaining <= Duration.zero) break;
      try {
        snapshot = await _memorySnapshot().timeout(remaining);
      } on TimeoutException {
        break;
      }
    }
    return snapshot;
  }

  void _recordMemory(RuntimeMemorySnapshot snapshot) {
    observedLastMemorySnapshot = snapshot;
    if (!snapshot.complete) return; // A partial sum is not a measured peak.
    final bytes = snapshot.totalFootprintBytes;
    if (bytes > observedPeakRuntimeBytes) observedPeakRuntimeBytes = bytes;
    if (bytes > peakRuntimeBytes) peakRuntimeBytes = bytes;
  }

  Future<void> _admitModelMemory(
    Map<String, Object?> load,
    void Function(Map<String, Object?>)? progress,
    Completer<void> cancelled,
  ) async {
    // Legacy process stubs intentionally replace all memory accounting.
    if (memorySampler != null) return;
    if (cancelled.isCompleted) throw const MlxTtsRequestCancelled();
    final modelId = load['modelId'] as String;
    if (isDramaEngine(modelId)) {
      // The sandbox can enumerate the installer's ditto/file/codesign children
      // but cannot measure them. Join existing installs before sampling so a
      // cold attribution install cannot race Fish admission.
      final drain =
          (runtimeInstallationDrain ??
          PackagedPythonRuntimeOwner.shared.currentInstallationDrain)();
      if (drain != null) {
        progress?.call({
          'type': 'progress',
          'stage': 'memoryAdmissionWait',
          'message': 'Waiting for bundled runtime setup before checking memory',
        });
        try {
          await Future.any<void>([
            drain,
            cancelled.future,
          ]).timeout(const Duration(seconds: 30));
        } on TimeoutException {
          throw StateError(
            'Bundled runtime setup is still running. Retry speech after setup finishes.',
          );
        }
        if (cancelled.isCompleted) throw const MlxTtsRequestCancelled();
      }
    }
    final snapshot = await _settledLoadMemorySnapshot();
    RuntimeMemoryDecision decision;
    var measuredEnvelope = false;
    if (isDramaEngine(modelId)) {
      final estimate = load['sizingEstimateBytes'];
      final pin = load['expectedVerifiedModelIdentity'];
      final device = deviceIdentitySampler != null
          ? await deviceIdentitySampler!().timeout(const Duration(seconds: 3))
          : runtimeMemorySampler != null
          ? '' // Platform-free injected samples do not invent a hardware ID.
          : await _mlxLifecycleChannel
                    .invokeMethod<String>('runtimeDeviceIdentity')
                    .timeout(const Duration(seconds: 3)) ??
                '';
      final identity = '$fishDramaCatalogRuntime|$pin';
      final envelope = pin is String
          ? qualifiedMemoryEnvelopeFor(
              runtimeIdentity: identity,
              deviceIdentity: device,
              engineId: modelId,
              records: qualificationRecords,
            )
          : null;
      measuredEnvelope = envelope != null;
      // Reapply the exact reviewed envelope at actual load/reload time. An
      // explicit unqualified choice remains monitored qualification; metadata
      // estimates cannot become automatic-selection evidence.
      decision = _memoryPolicy.admit(
        sample: snapshot,
        now: DateTime.now(),
        runtimeIdentity: identity,
        deviceIdentity: device,
        envelope: envelope,
        explicitQualification: true,
        sizingEstimateBytes: estimate is int ? estimate : null,
      );
    } else {
      decision = _memoryPolicy.monitor(snapshot, DateTime.now());
    }
    _recordMemory(snapshot);
    if (!decision.allowed) throw StateError(decision.reason);
    load['runtimeMemoryLimitBytes'] = decision.budgetBytes < 85000000000
        ? decision.budgetBytes
        : 85000000000;
    progress?.call({
      'type': 'progress',
      'stage': 'memoryAdmission',
      'message': decision.reason,
      'processTreeFootprintBytes': snapshot.totalFootprintBytes,
      'additionalBudgetBytes': decision.budgetBytes,
      'measuredEnvelope': measuredEnvelope,
    });
  }

  void _fail(Object error) {
    final pending = _pendingResponse;
    if (pending != null && !pending.isCompleted) pending.completeError(error);
  }

  void cancelActiveRequest() {
    if (!_busy) return;
    ++_cancelEpoch;
    _signalRequestCancellation();
    _fail(const MlxTtsRequestCancelled());
    _child?.kill(ProcessSignal.sigterm);
  }

  void _signalRequestCancellation() {
    final cancellation = _requestCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  Future<void> reapCancelledProcess() => _retire();
  Future<void> _retire() =>
      _retiring ??= _terminate().whenComplete(() => _retiring = null);
  Future<void> _terminate() async {
    final child = _child;
    if (child == null) return;
    _memoryTimer?.cancel();
    _memoryTimer = null;
    child.kill(ProcessSignal.sigterm);
    try {
      await child.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode.timeout(const Duration(seconds: 3));
    }
    await _stdoutSubscription?.cancel();
    await _stderrSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription = null;
    if (identical(_child, child)) {
      final token = _memoryToken;
      if (token != null) RuntimeMemoryRegistry.shared.remove(child.pid, token);
      _memoryToken = null;
      _child = null;
    }
  }

  Future<void> shutdown() => _shutdown ??= _close();
  Future<void> _close() async {
    _disposed = true;
    ++_cancelEpoch;
    _signalRequestCancellation();
    _fail(const MlxTtsRequestCancelled());
    _child?.kill(ProcessSignal.sigterm);
    await _starting;
    await _retire();
  }
}

String? _nativeVoice(String engineId, String voiceId) {
  return voiceId;
}

bool usesReferenceVoiceLibrary(String engineId) =>
    isDramaEngine(engineId) ||
    engineId == 'moss_tts_8b' ||
    engineId == 'qwen3_tts_base_1_7b';

String _engineDisplayName(String engineId) =>
    speechEngineLabels[engineId] ?? engineId;
String defaultVoiceIdFor(String engineId) => switch (engineId) {
  'qwen3_tts_1_7b' => 'Ryan',
  'qwen3_tts_base_1_7b' => 'library_ava',
  'voxtral_4b' => 'casual_male',
  'fish_drama3' ||
  'fish_drama3_8bit' ||
  'fish_drama3_4bit' => 'library_fishadrian',
  'moss_tts_8b' => 'library_ava',
  _ => 'af_bella',
};

List<VoiceProfile> mlxVoicesFor(String engineId) {
  if (isDramaEngine(engineId)) {
    final voices = MlxVoiceLibrary.profiles;
    return [
      ...voices
          .where((v) => v.id == 'library_fishadrian')
          .map((v) => v.withAutomaticSelectionPriority(1)),
      ...voices
          .where(
            (v) =>
                v.rawValue['provider'] == 'Fish Official' &&
                v.id != 'library_fishadrian',
          )
          .map((v) => v.withAutomaticSelectionPriority(1)),
      ...voices.where((v) => v.rawValue['provider'] != 'Fish Official'),
    ];
  }
  if (usesReferenceVoiceLibrary(engineId)) return MlxVoiceLibrary.profiles;
  final definitions = switch (engineId) {
    'qwen3_tts_1_7b' => const <(String, VoiceGender)>[
      ('Ryan', VoiceGender.male),
      ('Aiden', VoiceGender.male),
      ('Vivian', VoiceGender.female),
      ('Serena', VoiceGender.female),
      ('Dylan', VoiceGender.male),
      ('Eric', VoiceGender.male),
      ('Uncle_Fu', VoiceGender.male),
      ('Ono_Anna', VoiceGender.female),
      ('Sohee', VoiceGender.female),
    ],
    'voxtral_4b' => const <(String, VoiceGender)>[
      ('casual_male', VoiceGender.male),
      ('casual_female', VoiceGender.female),
      ('neutral_male', VoiceGender.male),
      ('neutral_female', VoiceGender.female),
      ('cheerful_female', VoiceGender.female),
      ('pt_male', VoiceGender.male),
      ('pt_female', VoiceGender.female),
      ('nl_male', VoiceGender.male),
      ('nl_female', VoiceGender.female),
      ('it_male', VoiceGender.male),
      ('it_female', VoiceGender.female),
      ('fr_male', VoiceGender.male),
      ('fr_female', VoiceGender.female),
      ('es_male', VoiceGender.male),
      ('es_female', VoiceGender.female),
      ('de_male', VoiceGender.male),
      ('de_female', VoiceGender.female),
      ('ar_male', VoiceGender.male),
      ('hi_male', VoiceGender.male),
      ('hi_female', VoiceGender.female),
    ],
    _ => const <(String, VoiceGender)>[],
  };
  return List<VoiceProfile>.unmodifiable(
    definitions.map(
      (definition) => VoiceProfile(
        id: definition.$1,
        label: definition.$1,
        locale: _presetLocale(engineId, definition.$1),
        rawValue: <String, Object?>{'engineId': engineId},
        gender: definition.$2,
        description: 'Provided by the $engineId model.',
        metadataSource: VoiceMetadataSource.engineCatalog,
      ),
    ),
  );
}

String _presetLocale(String engineId, String voiceId) {
  if (engineId == 'qwen3_tts_1_7b') {
    return switch (voiceId) {
      'Ryan' || 'Aiden' => 'en',
      'Ono_Anna' => 'ja',
      'Sohee' => 'ko',
      _ => 'zh',
    };
  }
  final prefix = voiceId.split('_').first;
  return const {'pt', 'nl', 'it', 'fr', 'es', 'de', 'ar', 'hi'}.contains(prefix)
      ? prefix
      : 'en';
}

String _nativeLanguage(String languageTag) {
  final language = languageTag.toLowerCase().split(RegExp('[-_]')).first;
  return switch (language) {
    'en' => 'English',
    'zh' => 'Chinese',
    'ja' => 'Japanese',
    'ko' => 'Korean',
    'fr' => 'French',
    'es' => 'Spanish',
    'de' => 'German',
    'it' => 'Italian',
    'pt' => 'Portuguese',
    'nl' => 'Dutch',
    'ar' => 'Arabic',
    'hi' => 'Hindi',
    _ => languageTag,
  };
}
