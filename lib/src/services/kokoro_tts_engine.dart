import '../models/speech_engine_catalog.dart';
import '../models/engine_capability.dart';
import 'kokoro_tokenization_worker.dart';
import 'speech_planning_supervisor.dart';
import 'synthesis_admission_owner.dart';
import 'audio_artifact_store.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute, visibleForTesting;

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';

import '../models/native_speech_turn.dart';
import '../models/chunk_plan.dart';
import '../models/speech_annotation.dart';
import '../models/speech_document.dart';
import '../models/tts_artifact.dart';
import '../models/voice_profile.dart';
import '../models/prepared_voice_binding.dart';
import 'exported_audio_assembler.dart';
import 'kokoro_assets.dart';
import 'kokoro_playback_coordination.dart';
import 'kokoro_pronunciation_translation_service.dart';
import 'kokoro_speech_worker_processor.dart';
import 'speech_worker_pipeline.dart';
import 'mlx_speech_worker_processor.dart';
import 'fish_service_client.dart';
import 'mlx_voice_library.dart';
import 'kokoro_voice_catalog.dart';
import 'kokoro_voice_manager.dart';
import 'kokoro_voice_repository.dart';
import 'playback_instrumentation_service.dart';
import 'speech_runtime.dart';
import 'tts_debug_trace_session.dart';
import 'tts_engine.dart';
import 'speech_audio_packet.dart';
import 'audio_placement.dart';
import 'synthesis_boundary_policy.dart';

class KokoroTtsEngine
    implements
        TtsEngine,
        RenderedAudioPlaybackCapable,
        VoiceLibraryCapable,
        AudioExportCapable,
        ResourcePreparationCapable,
        ModelPreparationCapable,
        SpeechRateNormalizationCapable,
        VoiceAssignmentPlaybackCapable,
        TtsEngineIdentityCapable,
        TtsResourceProgressCapable {
  KokoroTtsEngine({
    AudioPlayer? player,
    this.beforeSynthesis,
    AudioArtifactPins? artifactPins,
    ExportedAudioAssembler? exportAssembler,
    String engineId = 'kokoro',
    String? mlxModelPath,
    String? mlxPythonPath,
    AudioArtifactStore? mlxArtifactStore,
    int mlxQuantizationBits = 0,
  }) : _player =
           player ??
           AudioPlayer(
             useLazyPreparation: false,
             readAloudFiniteLocalWavQueue: Platform.isMacOS,
           ),
       _artifactPins = artifactPins ?? AudioArtifactPins.shared,
       _exportAssembler = exportAssembler ?? ExportedAudioAssembler(),
       _engineId = engineId,
       _engineVersion = engineId == 'kokoro'
           ? '12'
           : mlxTtsVersionFor(mlxQuantizationBits, engineId: engineId),
       _mlxQuantizationBits = mlxQuantizationBits,
       _mlxModelPath = mlxModelPath ?? '',
       _mlxPythonPath = mlxPythonPath ?? '',
       _mlxArtifactStore = mlxArtifactStore,
       _selectedVoiceId = defaultVoiceIdFor(engineId);

  /// Supplies deterministic native/tokenization owners to exercise the real
  /// export lifecycle without installing or initializing a model in tests.
  @visibleForTesting
  factory KokoroTtsEngine.withExportTestOwners({
    required AudioPlayer player,
    required SpeechWorkerResourceOwner processor,
    required KokoroTokenizationWorker tokenizer,
    required List<PreparedVoiceBinding> bindings,
    required AudioArtifactPins artifactPins,
    required ExportedAudioAssembler exportAssembler,
    Future<void>? initialization,
    String engineId = 'kokoro',
  }) {
    final engine = KokoroTtsEngine(
      player: player,
      artifactPins: artifactPins,
      exportAssembler: exportAssembler,
      engineId: engineId,
    );
    engine._resourceProcessor = processor;
    engine._exportTokenizer = tokenizer;
    engine._admission = SynthesisAdmissionOwner(
      processor,
      exportMayRun: engine._mayAdmitNativeExport,
    );
    engine._preparedBindings = List.unmodifiable(bindings);
    engine._resourcesReady = true;
    engine._synthesisIdentity = 'test-synthesis-content';
    engine._initializationFuture = initialization ?? Future<void>.value();
    return engine;
  }

  final Future<void> Function()? beforeSynthesis;

  final AudioArtifactPins _artifactPins;
  late final _playbackPins = KokoroPlaybackArtifactPins(_artifactPins);
  String _synthesisIdentity = 'uninitialized';
  int get debugPlaybackPinCount => _playbackPins.length;
  @visibleForTesting
  bool get debugFiniteLocalWavQueue => _player.readAloudFiniteLocalWavQueue;
  int? get debugPeakMlxRuntimeBytes =>
      (_resourceProcessor is MlxSpeechWorkerChunkProcessor)
      ? (_resourceProcessor! as MlxSpeechWorkerChunkProcessor).peakRuntimeBytes
      : null;
  Duration get debugPlayableBufferedLead => _playableBufferedLeadTime();
  Duration? get debugCurrentChunkDuration =>
      _activeChunks.isEmpty || _currentChunkIndex >= _activeChunks.length
      ? null
      : _activeChunks[_currentChunkIndex].duration;
  @override
  TtsPlaybackResumeAnchor? get currentPlaybackResumeAnchor {
    if (_activePlaybackToken == null ||
        _activeChunks.isEmpty ||
        _currentChunkIndex >= _activeChunks.length) {
      return null;
    }
    final chunk = _activeChunks[_currentChunkIndex];
    return TtsPlaybackResumeAnchor(
      documentId: chunk.documentId,
      chunkId: chunk.sourceSceneId,
      startWordIndex: chunk.startWordIndex,
    );
  }

  final AudioArtifactStore? _mlxArtifactStore;
  final String _engineId;
  final String _engineVersion;
  @override
  String get engineId => _engineId;
  @override
  String get engineVersion =>
      _resourceProcessor is MlxSpeechWorkerChunkProcessor
      ? (_resourceProcessor! as MlxSpeechWorkerChunkProcessor).runtimeVersion
      : _engineVersion;
  EngineCapabilityProfile get _qualifiedCapability {
    final processor = _resourceProcessor;
    if (_engineId == 'fish_drama3' && nativeFishBf16Selected) {
      // This adapter accepts one reference voice per render.
      return const EngineCapabilityRegistry().lookup(
        engineId: _engineId,
        capabilityVersion: sharedNativeBf16Runtime,
      );
    }
    if (_engineId == 'fish_drama3' &&
        processor is MlxSpeechWorkerChunkProcessor &&
        !processor.supportsNativeScenes) {
      return const EngineCapabilityRegistry().lookup(
        engineId: _engineId,
        modelId: 'unverified-local-model',
        modelRevision: processor.modelContentIdentity ?? 'unknown',
      );
    }
    return const EngineCapabilityRegistry().lookup(engineId: _engineId);
  }

  final String _mlxModelPath;
  final String _mlxPythonPath;
  final int _mlxQuantizationBits;
  // MLX voice IDs are not Kokoro language-family codes. Current reading input
  // is English; preset/reference accent metadata must not change text language.
  String _languageTagForVoice(String voiceId) =>
      _usesMlx ? 'en-us' : KokoroVoiceCatalog.languageTagForVoice(voiceId);

  bool get _usesMlx => isMlxEngine(_engineId);
  bool get _usesSharedNative =>
      sharedNativeRuntimeFor(
        _engineId,
        quantizationBits: _mlxQuantizationBits,
      ) !=
      null;
  static const String _fallbackNormalizationVersion =
      'read-aloud-normalization-v1';
  static const int _targetChunkWordCount = 18;
  static const Duration _startupWarmupPollInterval = Duration(milliseconds: 40);
  static const Duration _startupWarmupMaxWait = Duration(seconds: 5);

  final AudioPlayer _player;
  final PlaybackInstrumentationService _instrumentation =
      PlaybackInstrumentationService.instance;
  final ExportedAudioAssembler _exportAssembler;

  void Function()? _onStart;
  void Function(String? message)? _onStatus;
  void Function(TtsResourceProgress?)? _onResourceProgress;
  void Function(TtsProgressUpdate update)? _onProgress;
  void Function()? _onComplete;
  void Function(String message)? _onError;
  void Function(TtsPlaybackActivity activity)? _onActivity;
  void Function(TtsDebugTraceSnapshot trace)? _onDebugTrace;
  void Function()? _onVoiceLibraryChanged;
  TtsDebugTraceSession? _debugTraceSession;

  Future<void>? _initializationFuture;
  Future<void>? _playerInitializationFuture;
  bool _initializationClosed = false;
  bool _initializationMayRetry = true;
  KokoroAssetBundle? _assets;
  KokoroVoiceRepository? _voiceRepository;
  KokoroVoiceManager? _voiceManager;
  KokoroTokenizationWorker? _playbackTokenizer;
  KokoroTokenizationWorker? _exportTokenizer;
  SpeechRuntime? _speechRuntime;
  SpeechWorkerResourceOwner? _resourceProcessor;
  SynthesisAdmissionOwner? _admission;
  CancellableSynthesisLease? _playbackLease;
  CancellableSynthesisLease? _exportLease;
  late final _nativePlaybackAdmission = _newPlaybackAdmissionPolicy();

  bool _mayAdmitNativeExport() =>
      _exportCancelled ||
      _activeGenerationId == null ||
      // Saved playback has no competing inference. Its missing next scene may
      // itself depend on this bounded export, so requiring playable lead here
      // would form a cycle once the saved prefix drops below low water.
      _activeGenerationId == _renderedGenerationId ||
      (_activePlaybackToken != null &&
          _playableBufferedLeadTime() >= kokoroLowWaterBufferedLeadTime);

  KokoroBufferAdmission _newPlaybackAdmissionPolicy() => _usesMlx
      ? KokoroBufferAdmission(
          // Fish's complete-WAV inference reached 16.5 seconds in the native
          // long-reading probe. Resuming at 12 seconds deliberately starved
          // playback despite faster-than-realtime synthesis overall.
          high: Duration(seconds: isDramaEngine(_engineId) ? 30 : 20),
          low: Duration(seconds: isDramaEngine(_engineId) ? 20 : 12),
        )
      : KokoroBufferAdmission();
  final Set<Future<void>> _playbackPreparationTasks = {};
  int get pendingPlaybackPreparationTasks => _playbackPreparationTasks.length;

  void _ownPlaybackPreparation(Future<void> task, int requestToken) {
    _playbackPreparationTasks.add(task);
    unawaited(
      task.then<void>(
        (_) {
          _playbackPreparationTasks.remove(task);
        },
        onError: (Object error, StackTrace stack) {
          _playbackPreparationTasks.remove(task);
          if (requestToken == _requestToken) {
            _onError?.call('Playback preparation failed: $error');
          }
        },
      ),
    );
  }

  Future<void> _drainPlaybackPreparation() async {
    while (_playbackPreparationTasks.isNotEmpty) {
      await Future.wait(
        _playbackPreparationTasks.toList().map(
          (task) =>
              task.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        ),
      );
    }
  }

  final SpeechPlanningSupervisor _refillPlanner = SpeechPlanningSupervisor();
  Completer<void> _continuationCancelled = Completer<void>();
  final Map<int, void Function()> _rangeActivations = {};
  TtsSpeakRequest? _scenePublicationRequest;
  List<PreparedVoiceBinding> _scenePublicationBindings = const [];
  Future<void> _sceneReadyTail = Future<void>.value();
  Completer<void> _bufferChanged = Completer<void>();
  int _nextReadyWord = 0;
  _PlaybackChunk? _startupFirstChunk;
  void _signalBuffer() {
    final old = _bufferChanged;
    _bufferChanged = Completer<void>();
    if (!old.isCompleted) old.complete();
    _admission?.signal();
  }

  Future<void> _resourceTransition = Future<void>.value();
  bool _exportingResources = false;
  bool _exportCancelled = false;
  Completer<void>? _exportCancellation;
  final _releaseResourcesAfterExport = KokoroDeferredResourceRelease();
  SpeechRuntime? _exportRuntime;
  String? _exportSession;
  Future<void> _cancelExport() async {
    final drained = _exportDrained;
    _exportCancelled = true;
    if (_exportCancellation?.isCompleted == false) {
      _exportCancellation!.complete();
    }
    _exportAssembler.cancel();
    _exportTokenizer?.cancel();
    final session = _exportSession;
    final cancellation = session == null
        ? null
        : _exportRuntime?.cancelSession(session);
    // Runtime cancellation invalidates publication; lease cancellation removes
    // native admission even when export has no playback-lead credit.
    _exportLease?.cancelPending();
    _signalBuffer();
    await cancellation;
    await drained?.future;
  }

  Completer<void>? _exportDrained;
  int _resourceRequest = 0;
  Future<void>? _resourceShutdown;
  bool _resourcesReady = false;
  List<PreparedVoiceBinding> _preparedBindings = const [];
  @override
  bool get resourcesReady => _resourcesReady;

  @override
  Future<List<PreparedVoiceBinding>> prepareDocumentResources({
    required String documentId,
    required int revision,
    required Set<String> voiceIds,
    required String pronunciationProfileId,
  }) => _prepareDocumentResources(
    documentId: documentId,
    revision: revision,
    voiceIds: voiceIds,
    pronunciationProfileId: pronunciationProfileId,
  );

  Future<List<PreparedVoiceBinding>> _prepareDocumentResources({
    required String documentId,
    required int revision,
    required Set<String> voiceIds,
    required String pronunciationProfileId,
    bool ownedByExport = false,
  }) async {
    if (_exportingResources && !ownedByExport) await _cancelExport();
    await initialize();
    if (ownedByExport && _exportCancelled) {
      throw StateError('Export cancelled.');
    }
    if (_resourceShutdown != null) {
      throw StateError('Speech resources are unavailable.');
    }
    final resourceRequest = ++_resourceRequest;
    final operation = _resourceTransition.then((_) async {
      if (resourceRequest != _resourceRequest) {
        throw StateError('Resource preparation superseded.');
      }
      final processor = _resourceProcessor;
      if (processor == null) {
        throw StateError('Speech resources failed to initialize.');
      }
      _resourcesReady = false;
      final bindings = await _admission!.exclusive(
        () => processor.prepareResources(
          documentId: documentId,
          revision: revision,
          voiceIds: voiceIds,
          pronunciationProfileId: pronunciationProfileId,
        ),
      );
      if (resourceRequest != _resourceRequest) {
        throw StateError('Resource preparation superseded.');
      }
      _resourcesReady = true;
      _preparedBindings = bindings;
      return bindings;
    });
    _resourceTransition = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  @override
  Future<void> releaseDocumentResources() {
    ++_resourceRequest;
    _resourcesReady = false;
    final operation = _resourceTransition.then((_) async {
      _resourcesReady = false;
      await _admission?.exclusive(() => _resourceProcessor!.releaseResources());
    });
    _resourceTransition = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  @override
  Future<void> prepareSelectedModel() async {
    await initialize();
    if (_resourceShutdown != null) {
      throw StateError('Speech engine is closing.');
    }
    final processor = _resourceProcessor;
    if (processor is MlxSpeechWorkerChunkProcessor) {
      await _admission!.exclusive(processor.prepareModel);
    }
  }

  @override
  Future<void> shutdownResources() =>
      _resourceShutdown ??= _shutdownResources();
  Future<void> _shutdownResources() async {
    _initializationClosed = true;
    await _initializationFuture?.catchError((Object _) {});
    ++_resourceRequest;
    _resourcesReady = false;
    if (_resourceProcessor is MlxSpeechWorkerChunkProcessor) {
      await _resourceProcessor!.dispose();
    }
    await Future.wait([_cancelExport(), stop()]);
    await _exportAssembler.shutdown();
    await _resourceTransition;
    await _speechRuntime?.shutdownRuntime();
    await _refillPlanner.shutdown();
    await _playbackTokenizer?.shutdown();
    await _exportTokenizer?.shutdown();
    await _admission?.shutdown();
    _resourcesReady = false;
  }

  StreamSubscription<PlayerState>? _playerStateSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<int?>? _currentIndexSubscription;
  StreamSubscription<SpeechRuntimeEvent>? _runtimeEventSubscription;

  int _requestToken = 0;
  int? _activePlaybackToken;
  double _speechRate = 1.0;
  double _volume = 1.0;
  String _selectedVoiceId;
  List<_PlaybackChunk> _activeChunks = const <_PlaybackChunk>[];
  final _producedAudioCredit = KokoroProducedAudioCredit();
  int _currentChunkIndex = 0;
  int _currentQueueBaseIndex = 0;
  bool _pruningHistory = false;
  bool _pruneScheduled = false;
  String? _lastProgressKey;
  String? _activeGenerationId;
  String? _renderedGenerationId;
  String? _activeDocumentId;
  String? _activeSessionId;
  String? _firstPendingChunkId;
  Completer<_PlaybackChunk>? _firstChunkCompleter;
  Map<String, _QueuedChunk> _pendingChunksById = <String, _QueuedChunk>{};
  final Map<String, DateTime> _queuedAtByChunkId = <String, DateTime>{};
  final Map<String, _PacketScene> _packetScenes = {};
  Duration? _previousPacketTrailingSilence;
  int _expectedChunkCount = 0;
  int _remainingPlannedChunkCount = 0;
  bool _waitingForUnderrunRecovery = false;
  final _audioQueueMutations = KokoroPlaylistMutationQueue();
  TtsBufferPressure _lastRecordedBufferPressure = TtsBufferPressure.none;
  final List<_PlaybackChunk> _stagedReadyChunks = <_PlaybackChunk>[];

  @override
  set onStart(void Function()? callback) => _onStart = callback;

  @override
  set onStatus(void Function(String? message)? callback) =>
      _onStatus = callback;

  @override
  set onResourceProgress(void Function(TtsResourceProgress?)? callback) =>
      _onResourceProgress = callback;

  @override
  set onProgress(void Function(TtsProgressUpdate update)? callback) =>
      _onProgress = callback;

  @override
  set onComplete(void Function()? callback) => _onComplete = callback;

  @override
  set onError(void Function(String message)? callback) => _onError = callback;

  @override
  set onActivity(void Function(TtsPlaybackActivity activity)? callback) =>
      _onActivity = callback;

  @override
  set onDebugTrace(void Function(TtsDebugTraceSnapshot trace)? callback) {
    _onDebugTrace = callback;
    final session = _debugTraceSession;
    if (session != null) {
      session.onUpdated = callback;
      final trace = callback;
      if (trace != null) {
        trace(session.snapshot());
      }
    }
  }

  @override
  set onVoiceLibraryChanged(void Function()? callback) =>
      _onVoiceLibraryChanged = callback;

  @override
  List<VoiceLibraryEntry> get voiceLibrary => _usesMlx
      ? mlxVoicesFor(_engineId)
            .map(
              (voice) => VoiceLibraryEntry(
                voice: voice,
                isBundled: true,
                isInstalled: true,
              ),
            )
            .toList(growable: false)
      : _voiceManager?.voiceLibrary ?? const <VoiceLibraryEntry>[];

  @override
  Future<void> initialize() {
    if (_initializationClosed) {
      return Future.error(StateError('Speech resource owner has shut down.'));
    }
    _initializationFuture ??= _initializeInternal().catchError((Object error) {
      // Failed startup is retryable. Concurrent callers share this attempt;
      // partial native owners drain before a subsequent attempt is admitted.
      if (_initializationMayRetry) _initializationFuture = null;
      throw error;
    });
    return _initializationFuture!;
  }

  Future<void> _initializePlayer() =>
      _playerInitializationFuture ??= _initializePlayerInternal();

  Future<void> _initializePlayerInternal() async {
    await _playerStateSubscription?.cancel();
    await _positionSubscription?.cancel();
    await _currentIndexSubscription?.cancel();
    _requireInitializationOwner();
    _playerStateSubscription = _player.playerStateStream.listen((state) {
      if (_activePlaybackToken == null) {
        return;
      }
      if (state.processingState == ProcessingState.completed) {
        _signalBuffer();
        _emitFinalProgress();
        final queueSnapshot = _playbackQueueSnapshot();
        if (kokoroShouldEnterUnderrunRecovery(queueSnapshot)) {
          _waitingForUnderrunRecovery = true;
          _recordMetric(
            'playbackUnderrun',
            value: <String, Object?>{
              'currentChunkIndex': _currentChunkIndex,
              'bufferedChunkCount': _activeChunks.length,
              'pendingChunkCount': _pendingChunksById.length,
              'hasBufferedFutureChunks': kokoroHasBufferedFutureChunks(
                queueSnapshot,
              ),
            },
          );
          _emitActivity(
            _playbackActivityForPhase(
              TtsPlaybackPhase.buffering,
              bufferedChunkCount: _activeChunks.length,
              totalChunkCount: _expectedChunkCount,
            ),
          );
          unawaited(_resumeAfterUnderrunIfPossible());
          return;
        }
        final reset = _resetPlaybackState();
        if (_exportingResources) {
          _releaseResourcesAfterExport.defer(
            resourceEpoch: _resourceRequest,
            playbackEpoch: _requestToken,
            resetDrained: reset,
          );
        } else {
          unawaited(releaseDocumentResources());
        }
        unawaited(
          reset.catchError((Object error, StackTrace stack) {
            _onError?.call('Audio playback cleanup failed: $error');
          }),
        );
        _onComplete?.call();
      }
    });

    _positionSubscription = _player.positionStream.listen(
      _handlePosition,
      onError: (Object error, StackTrace stackTrace) {
        if (_activePlaybackToken == null) return;
        _emitActivity(const TtsPlaybackActivity.idle());
        _onError?.call('Audio playback failed: $error');
      },
    );
    _currentIndexSubscription = _player.currentIndexStream.listen(
      _handleCurrentIndex,
    );
  }

  Future<void> _initializeInternal() async {
    await _initializePlayer();
    _requireInitializationOwner();
    try {
      if (_usesMlx && usesReferenceVoiceLibrary(_engineId)) {
        await MlxVoiceLibrary.load();
        _requireInitializationOwner();
      }
      _assets = await prepareKokoroAssets(
        onStatus: _onStatus,
        includeModel: !_usesMlx,
      );
      _requireInitializationOwner();
      if (!(_assets?.isReady ?? false)) {
        throw StateError(_assets?.message ?? 'Kokoro is unavailable.');
      }

      if (!_usesMlx) {
        _voiceRepository = KokoroVoiceRepository(
          voicesDirectory: _assets!.voicesDirectory!,
        );
        _voiceManager = KokoroVoiceManager(
          voiceRepository: _voiceRepository!,
          cacheDirectory: _assets!.cacheDirectory!,
        )..onChanged = () => _onVoiceLibraryChanged?.call();
        await _voiceManager!.initialize();
        _requireInitializationOwner();
      }

      // The platform bridge obtains asset text only. Lexicon JSON decoding,
      // dictionary growth, CMU conversion and lazy G2P initialization all belong
      // to each pure-Dart tokenization owner, never this UI isolate.
      final tokenizerSources = await Future.wait([
        rootBundle.loadString('assets/tokenizer_vocab.json'),
        rootBundle.loadString('assets/lexicon.json').catchError((_) => '{}'),
        rootBundle.loadString('assets/us_gold.json'),
        rootBundle.loadString('assets/us_silver.json'),
        rootBundle.loadString('assets/cmudict.dict'),
      ]);
      _requireInitializationOwner();
      final tokenizerAssets = KokoroTokenizerAssets(
        vocabularyJson: tokenizerSources[0],
        lexiconJson: tokenizerSources[1],
        goldJson: tokenizerSources[2],
        silverJson: tokenizerSources[3],
      );
      _playbackTokenizer = KokoroTokenizationWorker(
        capabilityProfile: const EngineCapabilityRegistry().lookup(
          engineId: _engineId,
        ),
        assets: tokenizerAssets,
        rawDictionary: tokenizerSources[4],
        ownerId: 'playback-tokenizer',
      );
      _synthesisIdentity = await compute(
        _tokenizerContentDigest,
        tokenizerSources,
      );
      _requireInitializationOwner();
      _exportTokenizer = KokoroTokenizationWorker(
        capabilityProfile: const EngineCapabilityRegistry().lookup(
          engineId: _engineId,
        ),
        assets: tokenizerAssets,
        rawDictionary: tokenizerSources[4],
        ownerId: 'export-tokenizer',
      );
      final rootIsolateToken = ServicesBinding.rootIsolateToken;
      if (rootIsolateToken == null) {
        throw StateError('Kokoro requires a root isolate token.');
      }
      _resourceProcessor = await _createWorkerProcessor(rootIsolateToken);
      _requireInitializationOwner();
      _admission = SynthesisAdmissionOwner(
        _resourceProcessor!,
        beforeProcess: beforeSynthesis,
        onPlaybackCompleted: (event) {
          if (event.generationId != _activeGenerationId) return;
          if (_packetScenes.containsKey(event.chunkId)) return;
          final duration = event.duration;
          if (duration == null) {
            throw StateError('Completed playback WAV omitted duration');
          }
          _producedAudioCredit.reserve(event.chunkId, duration);
          _recordMetric(
            'producedAudioCredit',
            chunkId: event.chunkId,
            value: <String, Object?>{
              'rawDurationMs': duration.inMilliseconds,
              'admissionPcmLeadMs': _admissionLead().inMilliseconds,
              'playerSpeed': _player.speed,
            },
          );
          _signalBuffer();
        },
        playbackMayRun: _mayAdmitNativePlayback,
        exportMayRun: _mayAdmitNativeExport,
      );
      _playbackLease = _admission!.lease(export: false);
      _speechRuntime = SpeechRuntime(
        engineId: _engineId,
        processor: _playbackLease!,
        onPacketReady: _usesSharedNative ? _acknowledgeRuntimePacket : null,
        onChunkReady: _queueRuntimeChunkReady,
      );
      _runtimeEventSubscription = _speechRuntime!.events.listen(
        _handleRuntimeEvent,
      );
      await _speechRuntime!.initializeRuntime(
        preferredVoiceId: _selectedVoiceId,
      );
      _requireInitializationOwner();
      if (!_speechRuntime!.capabilities.isEngineSupported) {
        throw StateError(
          'Kokoro is not supported on this Flutter platform path.',
        );
      }

      _emitActivity(const TtsPlaybackActivity.idle());
      _onStatus?.call(null);
    } catch (error) {
      _initializationMayRetry = false;
      _emitActivity(const TtsPlaybackActivity.idle());
      // The rejected initialization future reports this to its caller.
      // Playback callbacks may already belong to an independent saved book.
      await _runtimeEventSubscription?.cancel();
      _runtimeEventSubscription = null;
      await _speechRuntime?.shutdownRuntime();
      _speechRuntime = null;
      await _playbackTokenizer?.shutdown();
      await _exportTokenizer?.shutdown();
      _playbackTokenizer = null;
      _exportTokenizer = null;
      await _admission?.shutdown();
      if (_admission == null) await _resourceProcessor?.dispose();
      _admission = null;
      _resourceProcessor = null;
      _playbackLease = null;
      _initializationMayRetry = true;
      rethrow;
    }
  }

  void _requireInitializationOwner() {
    if (_initializationClosed) {
      throw StateError('Speech startup was cancelled.');
    }
  }

  @override
  Future<List<VoiceProfile>> loadVoices() async {
    await initialize();
    if (_usesMlx) return mlxVoicesFor(_engineId);
    final voiceManager = _voiceManager;
    if (voiceManager == null) {
      return const <VoiceProfile>[];
    }
    return voiceManager.loadInstalledVoices();
  }

  @override
  Future<void> installVoice(String voiceId) async {
    await initialize();
    final voiceManager = _voiceManager;
    if (voiceManager == null) {
      throw StateError('Kokoro voice management is unavailable.');
    }
    await voiceManager.installVoice(voiceId);
  }

  @override
  Future<void> selectVoice(VoiceProfile voice) async {
    _selectedVoiceId = voice.id;
  }

  @override
  double normalizeSpeechRate(double requested) =>
      kokoroNormalizeSpeechRate(requested);

  @override
  Future<void> setSpeechRate(double multiplier) async {
    final effectiveRate = normalizeSpeechRate(multiplier);
    if ((_activeGenerationId != null || _playbackPreparationTasks.isNotEmpty) &&
        effectiveRate != _speechRate) {
      await stop();
    }
    _speechRate = effectiveRate;
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0).toDouble();
    await _player.setVolume(_volume);
  }

  @override
  Future<void> speak(TtsSpeakRequest request) async {
    await initialize();
    if (request.isCurrent?.call() == false) return;
    if (_speechRuntime == null || (!_usesMlx && _voiceManager == null)) {
      _onError?.call(_assets?.message ?? 'Kokoro is unavailable.');
      return;
    }

    await stop();
    if (request.isCurrent?.call() == false) return;

    final requestToken = ++_requestToken;
    _lastProgressKey = null;
    _activeDocumentId = request.documentId ?? 'unknown-document';
    _activeSessionId =
        request.sessionId ?? 'session_${DateTime.now().microsecondsSinceEpoch}';
    _queuedAtByChunkId.clear();
    _waitingForUnderrunRecovery = false;
    _currentQueueBaseIndex = 0;
    await _startDebugTraceSession(sessionId: _activeSessionId!);
    if (requestToken != _requestToken || request.isCurrent?.call() == false) {
      return;
    }

    _ownPlaybackPreparation(
      _synthesizeAndPlay(requestToken, request),
      requestToken,
    );
  }

  @override
  Future<void> playRendered(TtsRenderedAudioRequest request) async {
    _requireInitializationOwner();
    if (request.isCurrent?.call() == false) return;
    await _initializePlayer();
    if (request.isCurrent?.call() == false || _initializationClosed) return;
    await stop();
    if (request.isCurrent?.call() == false || _initializationClosed) return;
    final token = ++_requestToken;
    _ownPlaybackPreparation(_playRenderedScene(token, request), token);
  }

  _PlaybackChunk _renderedPlaybackChunk(
    TtsRenderedAudioRequest request,
    String generation,
  ) {
    final words = _buildWordBoundaries(request.text);
    if (request.manifestIdentity.isEmpty ||
        request.documentId.isEmpty ||
        request.sceneId.isEmpty ||
        request.startWordIndex < 0 ||
        request.startOffset < 0 ||
        request.endWordIndex <= request.startWordIndex ||
        request.endWordIndex > request.sourceEndWordIndex ||
        request.endWordIndex - request.startWordIndex != words.length ||
        (request.audioPacket == null && request.duration <= Duration.zero) ||
        request.audioPath.isEmpty ||
        request.format.sampleRate <= 0 ||
        request.format.channels <= 0 ||
        !const {16, 24, 32}.contains(request.format.bitsPerSample)) {
      throw StateError('Invalid rendered scene metadata: ${request.sceneId}.');
    }
    var nextTurn = request.startWordIndex;
    for (final turn in request.sceneTurns) {
      if (turn.startWord != nextTurn ||
          turn.endWord <= turn.startWord ||
          turn.endWord > request.endWordIndex) {
        throw StateError('Invalid rendered scene source turns.');
      }
      nextTurn = turn.endWord;
    }
    if (request.sceneTurns.isNotEmpty && nextTurn != request.endWordIndex) {
      throw StateError('Missing rendered scene source turns.');
    }
    final first = request.sceneTurns.firstOrNull;
    return _PlaybackChunk(
      chunkId: request.audioPacket == null
          ? '${request.rangeSequence}:${request.sceneId}'
          : request.sceneId,
      sourceSceneIdOverride: request.sceneId,
      generationId: generation,
      boundaryClass: request.audioPacket == null
          ? BreakClass.none
          : request.boundaryClass,
      documentId: request.documentId,
      sceneTurns: request.sceneTurns,
      segmentIds: request.sceneTurns.expand((t) => t.segmentIds).toList(),
      segmentRanges: [
        for (final turn in request.sceneTurns)
          _ChunkSegmentRange(
            segmentId: turn.segmentIds.firstOrNull ?? request.sceneId,
            startWordIndex: turn.startWord,
            endWordIndex: turn.endWord,
          ),
      ],
      startWordIndex: request.startWordIndex,
      endWordIndex: request.endWordIndex,
      startOffset: request.startOffset,
      wordBoundaries: words,
      duration: request.duration,
      filePath: request.audioPath,
      leadingSilence: Duration.zero,
      trailingSilence: Duration.zero,
      voiceId: first?.voiceId ?? 'rendered',
      rate: 1,
      routeId: first?.routeId,
      castId: first?.castId,
      dialogueSpanId: first?.dialogueSpanId,
    );
  }

  /// Both synthesis and saved-book repair enter the same ordered packet owner.
  /// File scanning and immutable onset derivatives run on a worker isolate.
  Future<List<_PlaybackChunk>> _preparePacketPlayback({
    required SpeechAudioPacket packet,
    required _PlaybackChunk parent,
    required bool isInitial,
    Duration? previousTrailing,
    required bool Function() current,
  }) async {
    final state = _packetScenes.putIfAbsent(
      parent.chunkId,
      () => _PacketScene(
        sceneId: parent.chunkId,
        sessionId: packet.sessionId,
        generationId: packet.generationId,
        sampleRate: packet.sampleRate,
      ),
    );
    state.parent = parent;
    state.admit(packet);
    _playbackPins.pin(
      parent.generationId,
      '${parent.chunkId}:raw:${packet.packetIndex}',
      packet.audioPath,
    );
    final leading = await compute(_packetLeadingFrames, packet.toMap());
    if (!current()) return const [];
    if (state.onsetTrimFrames == null) {
      state.leadingFrames += leading;
      state.leadingPackets.add(packet);
      if (leading == packet.frameCount) return const [];
      state.onsetTrimFrames = const SynthesisBoundaryPolicy().onsetTrimFrames(
        leadingSilentFrames: state.leadingFrames,
        sampleRate: packet.sampleRate,
        boundaryClass: parent.boundaryClass,
        isInitialChunk: isInitial,
        isResumedChunk: false,
        previousTrailingSilence: previousTrailing,
      );
    } else {
      state.leadingPackets.add(packet);
    }
    return _flushPacketLeading(state, current);
  }

  Future<List<_PlaybackChunk>> _flushPacketLeading(
    _PacketScene state,
    bool Function() current,
  ) async {
    final parent = state.parent!;
    final ready = <_PlaybackChunk>[];
    for (final raw in state.leadingPackets) {
      final trim = (state.onsetTrimFrames! - raw.frameStart).clamp(
        0,
        raw.frameCount,
      );
      if (trim == raw.frameCount) {
        _playbackPins.release(
          parent.generationId,
          '${parent.chunkId}:raw:${raw.packetIndex}',
        );
        continue;
      }
      final path = trim == 0
          ? raw.audioPath
          : await compute(_trimPacketWav, <String, Object?>{
              'path': raw.audioPath,
              'trim': trim,
            });
      if (!current()) return const [];
      final playable = parent.packetCopy(raw, state, path, trim);
      _playbackPins.pin(parent.generationId, playable.chunkId, path);
      _playbackPins.release(
        parent.generationId,
        '${parent.chunkId}:raw:${raw.packetIndex}',
      );
      ready.add(playable);
    }
    state.leadingPackets.clear();
    return ready;
  }

  Future<List<_PlaybackChunk>> _finishPacketScene(
    String sceneId,
    TtsRenderedSceneCompletion completion,
  ) async {
    final state = _packetScenes[sceneId];
    if (state == null) throw StateError('Missing streamed scene $sceneId.');
    final pendingSilence = state.onsetTrimFrames == null;
    if (pendingSilence) state.onsetTrimFrames = completion.onsetTrimFrames;
    if (completion.sceneId != sceneId ||
        completion.packetCount != state.packetCount ||
        completion.frameCount != state.frameCount ||
        completion.duration <= Duration.zero ||
        completion.onsetTrimFrames < 0 ||
        completion.onsetTrimFrames >= completion.frameCount ||
        (completion.duration.inMicroseconds -
                    (completion.frameCount - completion.onsetTrimFrames) *
                        Duration.microsecondsPerSecond ~/
                        state.sampleRate)
                .abs() >
            1000 ||
        completion.onsetTrimFrames != state.onsetTrimFrames) {
      throw StateError('Incomplete or inconsistent streamed scene $sceneId.');
    }
    state.completion = completion;
    _signalBuffer();
    return pendingSilence
        ? _flushPacketLeading(
            state,
            () => state.parent?.generationId == _activeGenerationId,
          )
        : const [];
  }

  Future<List<_PlaybackChunk>> _awaitRenderedCompletion(
    TtsRenderedAudioRequest request,
    bool Function() current,
  ) async {
    if (request.audioPacket == null) return const [];
    final future = request.sceneCompletion;
    if (future == null) {
      throw StateError('Packet scene omitted final publication.');
    }
    final result = await Future.any<TtsRenderedSceneCompletion?>([
      future,
      _continuationCancelled.future.then((_) => null),
    ]);
    if (!current() || result == null) return const [];
    return _finishPacketScene(request.sceneId, result);
  }

  Future<List<_PlaybackChunk>> _renderedChunks(
    TtsRenderedAudioRequest request,
    String generation,
    bool Function() current,
  ) async {
    final parent = _renderedPlaybackChunk(request, generation);
    final packet = request.audioPacket;
    if (packet == null) return [parent];
    if (packet.chunkId != request.sceneId ||
        packet.audioPath != request.audioPath ||
        packet.sampleRate != request.format.sampleRate ||
        packet.channels != request.format.channels ||
        packet.bitsPerSample != request.format.bitsPerSample ||
        request.sceneCompletion == null) {
      throw StateError('Packet does not match its parent rendered scene.');
    }
    // Observe late publication failures immediately, including while a pull is held.
    if (!_packetScenes.containsKey(request.sceneId)) {
      unawaited(
        request.sceneCompletion!.then<void>(
          (_) {},
          onError: (Object error) {
            if (current()) {
              unawaited(
                _terminatePreparationFailure(
                  'Streamed scene publication failed: $error',
                ),
              );
            }
          },
        ),
      );
    }
    return _preparePacketPlayback(
      packet: packet,
      parent: parent,
      isInitial: request.isInitialScene,
      previousTrailing: request.previousTrailingSilence,
      current: current,
    );
  }

  Future<void> _playRenderedScene(
    int token,
    TtsRenderedAudioRequest request,
  ) async {
    final generation = 'rendered_$token';
    bool current() =>
        token == _requestToken &&
        generation == _activeGenerationId &&
        !_initializationClosed &&
        request.isCurrent?.call() != false;
    final opening = <_PlaybackChunk>[];
    final policy = _newPlaybackAdmissionPolicy();
    var nativeInstallAttempted = false;
    Duration openingLead() => kokoroPlayableLead(
      _initialBufferedQueueLeadTime(opening),
      playerSpeed: _player.speed,
    );

    Future<void> startPlayback() async {
      if (!current() || _activePlaybackToken == token) return;
      if (opening.isEmpty) throw StateError('No playable rendered audio.');
      request.onOpeningBufferProgress?.call(openingLead(), null);
      final installed = await _mutateAudioQueue(() async {
        if (!current()) return;
        _activeChunks = List.of(opening);
        _currentChunkIndex = 0;
        _currentQueueBaseIndex = 0;
        _nextReadyWord = opening.last.endWordIndex;
        final ready = await kokoroInstallPreparedPlayback(
          isCurrent: current,
          install: () async {
            await _player.setVolume(_volume);
            if (!current()) return;
            nativeInstallAttempted = true;
            await _player.setAudioSources(_queueAudioSources(opening));
          },
          clearStale: () async {
            final pins = _playbackPins.snapshot(generation: generation);
            await _player.stop();
            await _player.clearAudioSources();
            _playbackPins.releaseSnapshot(pins);
          },
        );
        if (ready) _activePlaybackToken = token;
      });
      if (!installed || !current() || _activePlaybackToken != token) return;
      opening.clear();
      request.onPlaybackReady?.call(
        RenderedAudioPlaybackAcknowledgment(
          documentId: request.documentId,
          manifestIdentity: request.manifestIdentity,
          intentRevision: request.intentRevision,
          generationId: generation,
        ),
      );
      if (!current()) return;
      _emitProgressForChunkWord(0, 0, elapsedInChunk: Duration.zero);
      if (!current()) return;
      _emitActivity(
        _playbackActivityForPhase(
          TtsPlaybackPhase.playing,
          bufferedChunkCount: _activeChunks.length,
          totalChunkCount: _expectedChunkCount,
        ),
      );
      _onStatus?.call(null);
      _onStart?.call();
      if (!current()) return;
      unawaited(
        _player.play().catchError((Object error, StackTrace stack) async {
          if (current()) {
            await _terminatePreparationFailure(
              'Rendered audio playback failed: $error',
            );
          }
        }),
      );
    }

    Future<void> acceptChunks(List<_PlaybackChunk> chunks) async {
      for (final chunk in chunks) {
        if (!current()) return;
        _playbackPins.pin(generation, chunk.chunkId, chunk.filePath);
        ++_expectedChunkCount;
        if (_activePlaybackToken == token) {
          await _appendReadyChunkToActiveQueue(chunk, generationId: generation);
        } else {
          opening.add(chunk);
          // A batch can follow leading-silence correction. Keep the initial
          // native playlist bounded even when one pull produces several chunks.
          if (opening.length == policy.maxChunks) await startPlayback();
        }
      }
      if (!current()) return;
      if (_activePlaybackToken == token) {
        await _resumeAfterUnderrunIfPossible();
      } else if (opening.isNotEmpty) {
        final lead = _initialBufferedQueueLeadTime(opening);
        _emitActivity(
          _playbackActivityForPhase(
            TtsPlaybackPhase.buffering,
            bufferedChunkCount: opening.length,
            bufferedLead: lead,
          ),
        );
        final playable = openingLead();
        if (!request.bufferSynthesizedOpening ||
            playable >= kokoroStartupMinimumBufferedLeadTime) {
          await startPlayback();
        } else {
          request.onOpeningBufferProgress?.call(
            playable,
            kokoroStartupMinimumBufferedLeadTime,
          );
        }
      }
    }

    Future<void> finishScene(TtsRenderedAudioRequest scene) async {
      await acceptChunks(await _awaitRenderedCompletion(scene, current));
    }

    void addActivation(TtsRenderedAudioRequest scene) {
      if (scene.onRangeActive case final activate?) {
        _rangeActivations.putIfAbsent(scene.startWordIndex, () => activate);
      }
    }

    try {
      _activeGenerationId = generation;
      _renderedGenerationId = generation;
      _activeDocumentId = request.documentId;
      _activeSessionId = generation;
      final cancelled = (_continuationCancelled = Completer<void>()).future;
      _rangeActivations.clear();
      _remainingPlannedChunkCount = 1;
      var previous = request;
      addActivation(previous);
      await acceptChunks(await _renderedChunks(previous, generation, current));
      while (current()) {
        final continuation = previous.continuation;
        TtsRenderedAudioRequest? following;
        if (continuation != null) {
          if (_activePlaybackToken == token) {
            await _awaitPlaybackCredit(policy, current);
            if (!current()) return;
          }
          final preceding = previous;
          following = await Future.any<TtsRenderedAudioRequest?>([
            continuation.demandNext(
              preceding.rangeSequence,
              cancelled,
              awaitConsumed: () async {
                // A destructive handoff can wait for real native consumption.
                // Install this prefix first if the opening is still buffering.
                await finishScene(preceding);
                await startPlayback();
                await _awaitRenderedConsumption(preceding, current);
              },
            ),
            cancelled.then((_) => null),
          ]);
          if (!current()) return;
        }
        if (following == null) {
          await finishScene(previous);
          if (!current()) return;
          if (previous.endWordIndex != request.sourceEndWordIndex) {
            throw StateError(
              'Rendered audio coverage gap at word ${previous.endWordIndex}.',
            );
          }
          _remainingPlannedChunkCount = 0;
          _signalBuffer();
          await startPlayback();
          // Native audio may have ended while the consumer awaited EOF.
          if (current() &&
              _activePlaybackToken == token &&
              _player.processingState == ProcessingState.completed) {
            _emitFinalProgress();
            unawaited(_resetPlaybackState());
            _onComplete?.call();
          }
          return;
        }
        final sameScene =
            previous.audioPacket != null &&
            following.audioPacket != null &&
            following.sceneId == previous.sceneId;
        if (!sameScene) {
          await finishScene(previous);
          if (!current()) return;
        }
        if (following.isCurrent?.call() == false ||
            following.rangeSequence != previous.rangeSequence + 1 ||
            (sameScene
                ? following.startWordIndex != previous.startWordIndex ||
                      following.endWordIndex != previous.endWordIndex ||
                      following.text != previous.text ||
                      following.startOffset != previous.startOffset ||
                      jsonEncode(
                            following.sceneTurns.map((t) => t.toMap()).toList(),
                          ) !=
                          jsonEncode(
                            previous.sceneTurns.map((t) => t.toMap()).toList(),
                          ) ||
                      following.boundaryClass != previous.boundaryClass ||
                      following.isInitialScene != previous.isInitialScene ||
                      following.previousTrailingSilence !=
                          previous.previousTrailingSilence ||
                      !identical(
                        following.sceneCompletion,
                        previous.sceneCompletion,
                      )
                : following.startWordIndex != previous.endWordIndex) ||
            following.documentId != request.documentId ||
            following.manifestIdentity != request.manifestIdentity ||
            following.intentRevision != request.intentRevision ||
            following.sourceEndWordIndex != request.sourceEndWordIndex) {
          throw StateError('Non-contiguous or stale rendered audio scene.');
        }
        addActivation(following);
        await acceptChunks(
          await _renderedChunks(following, generation, current),
        );
        previous = following;
      }
    } catch (error) {
      if (current()) {
        await _terminatePreparationFailure(
          'Rendered audio playback failed: $error',
        );
      }
    } finally {
      if (!nativeInstallAttempted) {
        // Pause keeps native playlist pins. A cancelled opening never reached it.
        _playbackPins.releaseSnapshot(
          _playbackPins.snapshot(generation: generation),
        );
      }
    }
  }

  Future<void> _awaitRenderedConsumption(
    TtsRenderedAudioRequest request,
    bool Function() current,
  ) async {
    if (!current()) throw const PlanningCancelled();
    if (_activePlaybackToken == null || _activeChunks.isEmpty) {
      throw StateError(
        'No native consumption evidence for this saved passage.',
      );
    }
    final queuedMicros = _activeChunks.fold<int>(
      0,
      (sum, chunk) => sum + chunk.duration.inMicroseconds,
    );
    final speed = _player.speed > 0 ? _player.speed : 1.0;
    final allowance =
        Duration(microseconds: (queuedMicros / speed).ceil()) +
        const Duration(seconds: 30);
    Future<void> drain() async {
      while (current()) {
        final changed = _bufferChanged.future;
        if (_player.processingState == ProcessingState.completed &&
            _activeChunks.isNotEmpty &&
            _currentChunkIndex == _activeChunks.length - 1 &&
            _activeChunks.last.sourceSceneId == request.sceneId) {
          return;
        }
        await Future.any([changed, _continuationCancelled.future]);
      }
      throw const PlanningCancelled();
    }

    await drain().timeout(
      allowance,
      onTimeout: () {
        throw StateError(
          'Timed out waiting for saved audio playback to drain.',
        );
      },
    );
    if (!current()) throw const PlanningCancelled();
  }

  @override
  Future<TtsExportResult> exportAudio(TtsExportRequest request) async {
    if (_exportingResources || _resourceShutdown != null) {
      throw StateError('Speech resources are unavailable for export.');
    }
    _exportingResources = true;
    _exportCancelled = false;
    final drained = _exportDrained = Completer<void>();
    _exportCancellation = Completer<void>();
    // This callback belongs only to this export. A late signal must not cancel
    // the next export or the independent rendered playback generation.
    unawaited(
      request.cancelled?.then((_) async {
        if (identical(_exportDrained, drained) && !drained.isCompleted) {
          await _cancelExport();
        }
      }),
    );
    try {
      return await _exportAudioWithResources(request);
    } finally {
      try {
        // A natural document end waits for the export's resource lease. Pause
        // does not set this flag and keeps its prepared context resident.
        if (await _releaseResourcesAfterExport.takeIfCurrent(
          resourceEpoch: () => _resourceRequest,
          playbackEpoch: () => _requestToken,
          generationActive: () => _activeGenerationId != null,
        )) {
          await releaseDocumentResources();
        }
      } finally {
        _exportingResources = false;
        drained.complete();
        _exportRuntime = null;
        _exportSession = null;
        _exportLease = null;
      }
    }
  }

  Future<TtsExportResult> _exportAudioWithResources(
    TtsExportRequest request,
  ) async {
    final exportOwner = _exportDrained!;
    var publicationFailed = false;
    final supplied = request.preparedResources == null
        ? null
        : List<PreparedVoiceBinding>.unmodifiable(request.preparedResources!);
    bool current() =>
        identical(_exportDrained, exportOwner) &&
        !exportOwner.isCompleted &&
        !_exportCancelled &&
        !publicationFailed &&
        request.isCurrent?.call() != false;
    void requireCurrent() {
      if (!current()) throw StateError('Export cancelled or superseded.');
    }

    requireCurrent();
    await initialize();
    requireCurrent();
    final cancellation = _exportCancellation!.future;
    final planner = SpeechPlanningSupervisor();
    final exportPins = <AudioArtifactPin>[];
    final context = request.planningContext;
    final rate = context?.realization.rate ?? _speechRate;
    if (normalizeSpeechRate(rate) != rate) {
      throw StateError(
        'Export planning must use the effective supported speech rate.',
      );
    }
    final voiceId = context?.realization.voiceId ?? _selectedVoiceId;
    Iterable<String> chunkVoices(ChunkSpec chunk) sync* {
      yield chunk.voiceId;
      for (final turn in chunk.sceneTurns) {
        yield* chunkVoices(turn);
      }
    }

    final requiredVoices = {
      ...?context?.routes?.castVoiceAssignments.assignments.map(
        (a) => a.effectiveVoiceId,
      ),
      voiceId,
      ...?request.chunkPlan?.chunks.expand(chunkVoices),
    };
    if (supplied != null) {
      if (!_resourcesReady ||
          requiredVoices.any(
            (voice) => !supplied.any(
              (binding) =>
                  binding.voiceId == voice &&
                  binding.documentId == request.documentId &&
                  _preparedBindings.any(
                    (resident) =>
                        resident.voiceId == binding.voiceId &&
                        resident.documentId == binding.documentId &&
                        resident.bindingRevision == binding.bindingRevision &&
                        resident.fingerprint == binding.fingerprint,
                  ),
            ),
          )) {
        throw StateError('Export resource reference is stale.');
      }
    } else {
      if (_activeGenerationId != null &&
          _activeGenerationId != _renderedGenerationId) {
        throw StateError(
          'Export requires prepared resource references during playback.',
        );
      }
      await _prepareDocumentResources(
        documentId: request.documentId ?? 'export-document',
        revision: 0,
        voiceIds: requiredVoices,
        pronunciationProfileId:
            request.ttsArtifactSet?.selectedProfileId ?? 'kokoro-default',
        ownedByExport: true,
      );
    }
    requireCurrent();
    final bindings = List<PreparedVoiceBinding>.unmodifiable(
      supplied ?? _preparedBindings,
    );
    _exportLease = _admission!.lease(export: true);
    final sessionId =
        request.sessionId ?? 'export_${DateTime.now().microsecondsSinceEpoch}';
    final generationId = '${sessionId}_generation';
    _exportSession = sessionId;
    final outputs = <ExportedAudioChunk>[];
    var completion = Completer<List<ExportedAudioChunk>>();
    unawaited(completion.future.then<void>((_) {}, onError: (Object _) {}));
    final completedChunks = <String, ExportedAudioChunk>{};
    final pendingChunksById = <String, _QueuedChunk>{};
    final packetCompletions = <String, Completer<TtsRenderedSceneCompletion>>{};
    final packetCoverage = <String, _PacketScene>{};
    var previousTrailing = request.predecessorTrailingSilence;
    var chunks = <_QueuedChunk>[];
    var initial = true;
    var publicationTail = Future<void>.value();
    Future<void> consumeExportPacket(SpeechRuntimeEvent event) async {
      if (event.sessionId != sessionId) return;
      final packet = event.audioPacket;
      final chunk = pendingChunksById[event.chunkId];
      if (packet == null ||
          chunk == null ||
          request.onPlayablePacket == null ||
          !current()) {
        return;
      }
      final done = packetCompletions.putIfAbsent(chunk.chunkId, () {
        final value = Completer<TtsRenderedSceneCompletion>();
        unawaited(value.future.then<void>((_) {}, onError: (Object _) {}));
        return value;
      });
      exportPins.add(_artifactPins.pin(packet.audioPath));
      final windowCompletion = completion;
      publicationTail = publicationTail
          .then((_) async {
            requireCurrent();
            final coverage = packetCoverage.putIfAbsent(
              chunk.chunkId,
              () => _PacketScene(
                sceneId: chunk.chunkId,
                sessionId: packet.sessionId,
                generationId: packet.generationId,
                sampleRate: packet.sampleRate,
              ),
            );
            coverage.admit(packet);
            await request.onPlayablePacket!(
              TtsPlayableAudioPacket(
                packet: packet,
                sceneId: chunk.chunkId,
                text: chunk.text,
                startWordIndex: chunk.startWordIndex,
                endWordIndex: chunk.endWordIndex,
                startOffset: chunk.startOffset,
                sceneTurns: chunk.sceneTurns,
                sceneCompletion: done.future,
                boundaryClass: chunk.boundaryClass,
                isInitialScene:
                    (event.isInitialChunk ?? false) ||
                    (event.isResumedChunk ?? false),
                previousTrailingSilence: _packetPreviousTrailing(
                  event,
                  previousTrailing,
                ),
              ),
            );
          })
          .catchError((Object error, StackTrace stack) {
            publicationFailed = true;
            if (!done.isCompleted) done.completeError(error, stack);
            if (!windowCompletion.isCompleted) {
              windowCompletion.completeError(error, stack);
            }
          });
      await publicationTail;
      if (_usesSharedNative && publicationFailed) {
        throw StateError('Shared speech export packet publication failed.');
      }
    }

    void exportRuntimeEvent(SpeechRuntimeEvent event) {
      if (event.sessionId != null && event.sessionId != sessionId) return;
      if (event.type == SpeechRuntimeEventType.chunkPacketReady) {
        unawaited(consumeExportPacket(event));
      } else if (event.type == SpeechRuntimeEventType.chunkStageChanged &&
          _usesSharedNative &&
          current() &&
          _activePlaybackToken == null &&
          event.message != null) {
        _onStatus?.call(event.message);
      } else if (event.type == SpeechRuntimeEventType.chunkReady) {
        if (_usesSharedNative && current() && _activePlaybackToken == null) {
          _onStatus?.call(null);
        }
        if (!current()) {
          if (!completion.isCompleted) {
            completion.completeError(
              StateError('Export cancelled or superseded.'),
            );
          }
          return;
        }
        if (event.audioPath != null) {
          exportPins.add(_artifactPins.pin(event.audioPath!));
        }
        if (event.payload['rawAudioPath'] case final String rawPath) {
          exportPins.add(_artifactPins.pin(rawPath));
        }

        final chunkId = event.chunkId;
        final plannedChunk = pendingChunksById[chunkId];
        if (chunkId == null ||
            plannedChunk == null ||
            event.audioPath == null ||
            event.duration == null) {
          return;
        }
        PlaybackInstrumentationService.instance.recordMetric(
          metric: 'exportChunkReady',
          documentId: request.documentId ?? 'export-document',
          sessionId: sessionId,
          voiceId: plannedChunk.voiceId,
          engineId: _engineId,
          chunkId: chunkId,
          value: <String, Object?>{
            'cacheHit': event.cacheHit ?? false,
            'startWord': plannedChunk.startWordIndex,
            'endWord': plannedChunk.endWordIndex,
            'rawArtifactIdentity': event.payload['rawArtifactIdentity'],
          },
        );
        final windowCompletion = completion;
        publicationTail = publicationTail
            .then((_) async {
              requireCurrent();
              final publish = request.onRenderedScene;
              if (publish != null) {
                await publish(
                  _finalizedScene(
                    chunk: plannedChunk,
                    event: event,
                    generationId: generationId,
                    bindings: bindings,
                    assignmentRevision: request.assignmentRevision,
                    cancelled: cancellation,
                    isCurrent: current,
                  ),
                );
              }
              requireCurrent();
              final done = packetCompletions[chunkId];
              if (done != null) {
                final result = _completionFromEvent(chunkId, event);
                final coverage = packetCoverage[chunkId]!;
                if (result.packetCount != coverage.packetCount ||
                    result.frameCount != coverage.frameCount) {
                  throw StateError(
                    'Export packet coverage does not match completed scene.',
                  );
                }
                if (!done.isCompleted) done.complete(result);
              }
              previousTrailing = event.trailingSilence;
              completedChunks[chunkId] = ExportedAudioChunk(
                sceneTurns: plannedChunk.sceneTurns,
                chunkId: chunkId,
                cacheKey: plannedChunk.runtimeCacheKey(
                  isInitialChunk:
                      initial && plannedChunk.chunkId == chunks.first.chunkId,
                  isResumedChunk: false,
                ),
                audioPath: event.audioPath!,
                duration: event.duration!,
                segmentIds: plannedChunk.segmentIds,
                startWordIndex: plannedChunk.startWordIndex,
                endWordIndex: plannedChunk.endWordIndex,
                voiceId: plannedChunk.voiceId,
                routeId: plannedChunk.routeId,
                castId: plannedChunk.castId,
                dialogueSpanId: plannedChunk.dialogueSpanId,
                capabilityProfileId: plannedChunk.capabilityProfileId,
                missingFallbackWordCount: plannedChunk.missingFallbackWordCount,
                boundaryMetadata: event.boundaryClass == null
                    ? null
                    : ExportedBoundaryMetadata(
                        boundaryClass: event.boundaryClass!.name,
                        correctionApplied:
                            event.boundaryCorrectionApplied ?? false,
                        leadingSilenceBefore:
                            event.leadingSilenceBefore ?? Duration.zero,
                        leadingSilenceAfter:
                            event.leadingSilence ?? Duration.zero,
                        trailingSilenceBefore:
                            event.trailingSilenceBefore ?? Duration.zero,
                        trailingSilenceAfter:
                            event.trailingSilence ?? Duration.zero,
                        joinSilenceBefore:
                            event.joinSilenceBefore ?? Duration.zero,
                        joinSilenceAfter:
                            event.joinSilenceAfter ?? Duration.zero,
                        isInitialChunk: event.isInitialChunk ?? false,
                        isResumedChunk: event.isResumedChunk ?? false,
                      ),
                pronunciationArtifacts: _exportPronunciationArtifacts(
                  plannedChunk.translatedPronunciationArtifacts,
                ),
              );
              if (!windowCompletion.isCompleted &&
                  completedChunks.length == chunks.length) {
                windowCompletion.complete(
                  chunks.map((c) => completedChunks[c.chunkId]!).toList(),
                );
              }
            })
            .catchError((Object error, StackTrace stack) {
              publicationFailed = true;
              final done = packetCompletions[chunkId];
              if (done != null && !done.isCompleted) {
                done.completeError(error, stack);
              }
              if (!windowCompletion.isCompleted) {
                windowCompletion.completeError(error, stack);
              }
            });
      } else if (event.type == SpeechRuntimeEventType.chunkFailed ||
          event.type == SpeechRuntimeEventType.runtimeFailed ||
          event.type == SpeechRuntimeEventType.sessionCancelled) {
        if (!completion.isCompleted) {
          completion.completeError(
            StateError(event.message ?? 'Export cancelled or failed.'),
          );
        }
      }
    }

    final runtime = SpeechRuntime(
      engineId: _engineId,
      processor: _exportLease!,
      forExport: true,
      onPacketReady: _usesSharedNative ? consumeExportPacket : null,
      onChunkReady: exportRuntimeEvent,
    );
    _exportRuntime = runtime;
    final subscription = runtime.events
        .where((event) => event.type != SpeechRuntimeEventType.chunkReady)
        .listen(exportRuntimeEvent);

    try {
      await runtime.initializeRuntime(preferredVoiceId: voiceId);
      requireCurrent();
      await runtime.activateSession(
        SpeechRuntimeSessionDescriptor(
          sessionId: sessionId,
          documentId: request.documentId ?? 'export-document',
          engineId: _engineId,
          voiceId: voiceId,
          rate: rate,
          startSegmentId:
              request.chunkPlan?.chunks.first.segmentIds.first ?? 'export',
          normalizationVersion:
              request.normalizationVersion ?? _fallbackNormalizationVersion,
          isReplay: false,
          isResumedPlayback: false,
          narrationState: const {},
          enableAudioPackets: request.onPlayablePacket != null,
          predecessorRawArtifactIdentity:
              request.predecessorRawArtifactIdentity,
          predecessorTrailingSilence: request.predecessorTrailingSilence,
        ),
      );
      var plan = request.chunkPlan;
      var searchOffset = 0;
      while (true) {
        requireCurrent();
        final speakRequest = TtsSpeakRequest(
          text: request.text,
          documentId: request.documentId,
          normalizationVersion: request.normalizationVersion,
          chunkPlan: plan,
          speechDocument: request.speechDocument,
          planningContext: request.planningContext,
          sourceWordOffset: request.sourceWordOffset,
          assignmentRevision: request.assignmentRevision,
          isCurrent: current,
          preparedResources: bindings,
        );
        if (plan == null) {
          chunks = await _prepareChunks(
            speakRequest,
            tokenWorker: _exportTokenizer,
            languageTag: _languageTagForVoice(voiceId),
          );
        } else {
          final prepared = await _preparePlannedChunkWindow(
            request: speakRequest,
            tokenWorker: _exportTokenizer,
            specs: plan.chunks,
            initialSearchOffset: searchOffset,
            languageTag: _languageTagForVoice(voiceId),
          );
          chunks = prepared.chunks;
          searchOffset = prepared.nextSearchOffset;
        }
        requireCurrent();
        if (chunks.isEmpty) break;
        completion = Completer<List<ExportedAudioChunk>>();
        completedChunks.clear();
        pendingChunksById
          ..clear()
          ..addEntries(chunks.map((c) => MapEntry(c.chunkId, c)));
        final waiting = completion.future;
        // Observe failure immediately even while bounded admission is pending.
        unawaited(waiting.then<void>((_) {}, onError: (Object _) {}));
        await runtime.prepareChunkPlan(
          sessionId: sessionId,
          generationId: generationId,
          chunks: chunks
              .map(
                (c) => c.toRuntimeChunk(
                  rate: rate,
                  languageTag: _languageTagForVoice(c.voiceId),
                  isInitialChunk: initial && c.chunkId == chunks.first.chunkId,
                  isResumedChunk: false,
                ),
              )
              .toList(),
        );
        outputs.addAll(await waiting);
        initial = false;
        final next = plan?.nextSegmentId;
        if (next == null || context == null) break;
        plan = (await planner.plan(context, startSegmentId: next)).plan;
      }
      requireCurrent();
      return await _exportAssembler.assemble(
        ExportedAudioAssemblyRequest(
          outputPath: request.outputPath,
          format: request.format,
          engineId: _engineId,
          engineVersion: engineVersion,
          documentId: request.documentId ?? 'export-document',
          documentTitle: request.documentTitle ?? 'Read Aloud Export',
          sourceDescription: request.sourceDescription ?? 'Audio export',
          voiceId: voiceId,
          rate: rate,
          normalizationVersion:
              request.normalizationVersion ?? _fallbackNormalizationVersion,
          chunks: outputs,
        ),
        isCurrent: request.format == AudioExportFormat.flac ? current : null,
        onFlacProgress: request.onFlacProgress,
      );
    } finally {
      for (final done in packetCompletions.values) {
        if (!done.isCompleted) {
          done.completeError(
            StateError('Export ended before scene publication.'),
          );
        }
      }
      await kokoroDrainExportOwners(
        runtime: runtime.shutdownRuntime,
        subscription: () async {
          await subscription.cancel();
          await publicationTail;
        },
        planner: planner.shutdown,
        releasePins: () {
          for (final pin in exportPins) {
            pin.release();
          }
        },
      );
    }
  }

  Future<void> _synthesizeAndPlay(
    int requestToken,
    TtsSpeakRequest request,
  ) async {
    bool current() =>
        requestToken == _requestToken && request.isCurrent?.call() != false;
    final speechRuntime = _speechRuntime;
    if (speechRuntime == null) {
      _onError?.call('Kokoro speech runtime is unavailable.');
      return;
    }

    try {
      if (request.planningContext != null &&
          request.planningContext!.realization.rate != _speechRate) {
        throw StateError(
          'Playback plan and effective synthesis rate do not match.',
        );
      }
      final requiredVoices = {
        ...?request.planningContext?.routes?.castVoiceAssignments.assignments
            .map((a) => a.effectiveVoiceId),
        _selectedVoiceId,
        ...?request.chunkPlan?.chunks.expand(
          (c) => [c.voiceId, ...c.sceneTurns.map((t) => t.voiceId)],
        ),
      };
      final suppliedResources = request.preparedResources;
      if (suppliedResources != null) {
        if (!_resourcesReady ||
            requiredVoices.any(
              (voice) => !suppliedResources.any(
                (supplied) =>
                    supplied.voiceId == voice &&
                    supplied.documentId == request.documentId &&
                    _preparedBindings.any(
                      (current) =>
                          current.voiceId == supplied.voiceId &&
                          current.documentId == supplied.documentId &&
                          current.bindingRevision == supplied.bindingRevision &&
                          current.fingerprint == supplied.fingerprint,
                    ),
              ),
            )) {
          throw StateError(
            'Playback resource reference is stale. Prepare this document again.',
          );
        }
      } else {
        await prepareDocumentResources(
          documentId: request.documentId ?? 'unknown-document',
          revision: 0,
          voiceIds: requiredVoices,
          pronunciationProfileId:
              request.ttsArtifactSet?.selectedProfileId ?? 'kokoro-default',
        );
      }
      if (!current()) return;
      final languageTag = _languageTagForVoice(_selectedVoiceId);
      final hasPlannedChunks =
          request.chunkPlan != null && request.chunkPlan!.chunks.isNotEmpty;
      final preparedStartupWindow = hasPlannedChunks
          ? await _preparePlannedChunkWindow(
              request: request,
              specs: request.chunkPlan!.chunks
                  .take(kokoroStartupPreparedChunkWindow)
                  .toList(growable: false),
              initialSearchOffset: 0,
              languageTag: languageTag,
            )
          : null;
      final preparedChunks = hasPlannedChunks
          ? preparedStartupWindow!.chunks
          : await _prepareChunks(request, languageTag: languageTag);
      if (requestToken != _requestToken) return;
      if (preparedChunks.isEmpty) {
        _onError?.call('Kokoro could not prepare readable text for synthesis.');
        return;
      }
      for (final chunk in preparedChunks) {
        _recordPronunciationTrace(chunk);
      }
      final startupWindow = KokoroStartupChunkWindow(preparedChunks);
      final chunks = startupWindow.startup;
      final spans = KokoroSourceSpanCursor(chunks.first.startWordIndex);
      if (hasPlannedChunks) {
        for (final chunk in chunks) {
          spans.admit(
            startWord: chunk.startWordIndex,
            endWord: chunk.endWordIndex,
          );
        }
      }

      final generationId = 'generation_$requestToken';
      _scenePublicationRequest = request;
      _scenePublicationBindings = List.unmodifiable(
        request.preparedResources ?? _preparedBindings,
      );
      _continuationCancelled = Completer<void>();
      _rangeActivations.clear();
      if (request.onRangeActive case final activate?) {
        _rangeActivations[request.sourceWordOffset] = activate;
      }
      _activeGenerationId = generationId;
      _firstPendingChunkId = chunks.first.chunkId;
      _nextReadyWord = chunks.first.startWordIndex;
      _startupFirstChunk = null;
      _firstChunkCompleter = Completer<_PlaybackChunk>();
      // Cancellation may arrive while initial admission is still awaiting the
      // runtime. Own its error immediately, before the later startup await.
      unawaited(
        _firstChunkCompleter!.future.then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {},
        ),
      );
      _pendingChunksById = <String, _QueuedChunk>{
        for (final chunk in chunks) chunk.chunkId: chunk,
      };
      _expectedChunkCount = hasPlannedChunks
          ? request.chunkPlan!.chunks.length
          : preparedChunks.length;
      _remainingPlannedChunkCount = hasPlannedChunks
          ? request.chunkPlan!.chunks.length -
                chunks.length +
                (request.chunkPlan!.nextSegmentId == null &&
                        request.continuation == null
                    ? 0
                    : 1)
          : startupWindow.tail.length;

      _emitActivity(
        _playbackActivityForPhase(
          TtsPlaybackPhase.buffering,
          totalChunkCount: _expectedChunkCount,
        ),
      );

      await speechRuntime.activateSession(
        SpeechRuntimeSessionDescriptor(
          sessionId: _activeSessionId!,
          documentId: _activeDocumentId!,
          engineId: _engineId,
          voiceId: _selectedVoiceId,
          rate: _speechRate,
          startSegmentId: chunks.first.segmentIds.first,
          normalizationVersion:
              request.normalizationVersion ?? _fallbackNormalizationVersion,
          isReplay: !request.isResumedPlayback,
          isResumedPlayback: request.isResumedPlayback,
          narrationState: const <String, Object?>{},
          enableAudioPackets: _usesMlx,
        ),
      );

      await speechRuntime.preparePriorityChunk(
        sessionId: _activeSessionId!,
        generationId: generationId,
        chunk: chunks.first.toRuntimeChunk(
          rate: _speechRate,
          languageTag: _languageTagForVoice(chunks.first.voiceId),
          isInitialChunk: true,
          isResumedChunk: request.isResumedPlayback,
        ),
      );

      if (chunks.length > 1) {
        await speechRuntime.prepareChunkPlan(
          sessionId: _activeSessionId!,
          generationId: generationId,
          chunks: chunks
              .skip(1)
              .map(
                (chunk) => chunk.toRuntimeChunk(
                  rate: _speechRate,
                  languageTag: _languageTagForVoice(chunk.voiceId),
                  isInitialChunk: false,
                  isResumedChunk: false,
                ),
              )
              .toList(growable: false),
        );
      }

      if (hasPlannedChunks &&
          (request.chunkPlan!.chunks.length > 1 ||
              request.chunkPlan!.nextSegmentId != null ||
              request.continuation != null)) {
        final remainingSpecs = request.chunkPlan!.chunks
            .skip(chunks.length)
            .toList(growable: false);
        _ownPlaybackPreparation(
          _queueRemainingPlannedChunks(
            requestToken: requestToken,
            request: request,
            generationId: generationId,
            languageTag: languageTag,
            specs: remainingSpecs,
            initialSearchOffset: preparedStartupWindow!.nextSearchOffset,
            spans: spans,
          ),
          requestToken,
        );
      } else if (startupWindow.tail.isNotEmpty) {
        _ownPlaybackPreparation(
          _queueRemainingPreparedChunks(
            requestToken: requestToken,
            generationId: generationId,
            chunks: startupWindow.tail,
          ),
          requestToken,
        );
      }

      final firstChunk = await _firstChunkCompleter!.future;
      if (requestToken != _requestToken || _activeGenerationId == null) {
        return;
      }

      final startupWarmupStartedAt = DateTime.now();
      await _awaitStartupWarmup(firstChunk: firstChunk);
      if (requestToken != _requestToken || _activeGenerationId == null) {
        return;
      }
      final activeGenerationId = _activeGenerationId!;

      final initialBufferedChunks = _startupBufferedChunks(firstChunk);
      _stagedReadyChunks.removeWhere(
        (chunk) => initialBufferedChunks.any(
          (ready) => ready.chunkId == chunk.chunkId,
        ),
      );
      _nextReadyWord = initialBufferedChunks.last.endWordIndex;
      _recordMetric(
        'startupWarmup',
        chunkId: firstChunk.chunkId,
        voiceId: firstChunk.voiceId,
        value: <String, Object?>{
          'waitMillis': DateTime.now()
              .difference(startupWarmupStartedAt)
              .inMilliseconds,
          'bufferedChunkCount': initialBufferedChunks.length,
          'bufferedLeadTimeMs': _initialBufferedQueueLeadTime(
            initialBufferedChunks,
          ).inMilliseconds,
          'pendingChunkCount': _pendingChunksById.length,
          'remainingPlannedChunkCount': _remainingPlannedChunkCount,
        },
      );
      final installed = await _mutateAudioQueue(() async {
        if (!current()) return;
        _activeChunks = initialBufferedChunks;
        _producedAudioCredit.published(
          initialBufferedChunks.map((c) => c.chunkId),
        );
        _currentChunkIndex = 0;
        _currentQueueBaseIndex = 0;
        _waitingForUnderrunRecovery = false;
        final ready = await kokoroInstallPreparedPlayback(
          isCurrent: current,
          install: () async {
            await _player.setVolume(_volume);
            if (!current()) return;
            await _player.setAudioSources(
              _queueAudioSources(initialBufferedChunks),
            );
          },
          clearStale: () async {
            final pins = _playbackPins.snapshot(generation: activeGenerationId);
            await _player.stop();
            await _player.clearAudioSources();
            _playbackPins.releaseSnapshot(pins);
          },
        );
        if (!ready) return;
        _activePlaybackToken = requestToken;
      });
      if (!installed || !current() || _activePlaybackToken != requestToken) {
        return;
      }
      await _flushStagedReadyChunksToActiveQueue(
        generationId: activeGenerationId,
      );
      if (!current()) return;
      request.onPlaybackReady?.call(
        TtsPlaybackAcknowledgment(
          documentId: request.documentId ?? 'unknown-document',
          assignmentRevision: request.assignmentRevision,
          generationId: activeGenerationId,
          bindingFingerprints: Set.unmodifiable(
            (request.preparedResources ?? _preparedBindings).map(
              (b) => b.fingerprint,
            ),
          ),
        ),
      );
      if (!current()) return;
      _emitProgressForChunkWord(0, 0, elapsedInChunk: Duration.zero);
      _emitActivity(
        _playbackActivityForPhase(
          TtsPlaybackPhase.playing,
          bufferedChunkCount: _activeChunks.length,
          totalChunkCount: _expectedChunkCount,
        ),
      );
      _onStatus?.call(null);
      _onStart?.call();
      unawaited(_player.play());
    } catch (error) {
      if (current()) {
        await _cancelActiveGeneration();
        await _resetPlaybackState();
        _onError?.call('$_engineId synthesis failed: $error');
      }
    }
  }

  Future<void> _queueRemainingPlannedChunks({
    required int requestToken,
    required TtsSpeakRequest request,
    required String generationId,
    required String languageTag,
    required List<ChunkSpec> specs,
    required int initialSearchOffset,
    required KokoroSourceSpanCursor spans,
  }) async {
    final runtime = _speechRuntime;
    final sessionId = _activeSessionId;
    if (runtime == null || sessionId == null) return;
    bool current() =>
        requestToken == _requestToken &&
        generationId == _activeGenerationId &&
        sessionId == _activeSessionId;
    var remaining = specs;
    var rangeRequest = request;
    var next = request.chunkPlan?.nextSegmentId;
    var offset = initialSearchOffset;
    final policy = _newPlaybackAdmissionPolicy();
    try {
      while (current()) {
        for (final spec in remaining) {
          // A hard count cap complements the audio-duration watermark, including
          // tiny/zero-duration chunks. Only one translation runs ahead of credit.
          await _awaitPlaybackCredit(policy, current);
          if (!current()) return;
          if (request.isCurrent?.call() == false) {
            throw StateError('Chunk preparation superseded.');
          }
          final prepared = await _preparePlannedChunk(
            request: rangeRequest,
            spec: spec,
            searchOffset: offset,
            languageTag: languageTag,
          );
          if (!current()) return;
          offset = prepared.nextSearchOffset;
          final chunk = prepared.chunk;
          spans.admit(
            startWord: chunk.startWordIndex,
            endWord: chunk.endWordIndex,
          );
          _pendingChunksById[chunk.chunkId] = chunk;
          _recordPronunciationTrace(chunk);
          await runtime.prepareChunkPlan(
            sessionId: sessionId,
            generationId: generationId,
            chunks: [
              chunk.toRuntimeChunk(
                rate: _speechRate,
                languageTag: _languageTagForVoice(chunk.voiceId),
                isInitialChunk: false,
                isResumedChunk: false,
              ),
            ],
          );
        }
        if (next == null || rangeRequest.planningContext == null) {
          final continuation = rangeRequest.continuation;
          if (rangeRequest.speechDocument case final document?) {
            spans.requireEnd(
              rangeRequest.sourceWordOffset + document.totalWordCount,
            );
          }
          if (continuation == null) break;
          await _awaitPlaybackCredit(policy, current);
          if (!current()) return;
          final following = await Future.any([
            continuation.next(
              rangeRequest.rangeSequence,
              _continuationCancelled.future,
            ),
            _continuationCancelled.future.then<TtsSpeakRequest?>(
              (_) => throw const PlanningCancelled(),
            ),
          ]);
          if (!current()) return;
          if (following == null) break;
          final expectedWord =
              rangeRequest.sourceWordOffset +
              rangeRequest.speechDocument!.totalWordCount;
          if (following.rangeSequence != rangeRequest.rangeSequence + 1 ||
              following.sourceWordOffset != expectedWord ||
              following.documentId != request.documentId ||
              following.assignmentRevision != request.assignmentRevision ||
              following.planningContext?.realization.rate != _speechRate ||
              following.chunkPlan == null ||
              following.chunkPlan!.chunks.isEmpty) {
            throw StateError('Non-contiguous or stale prepared range.');
          }
          rangeRequest = following;
          _scenePublicationBindings = List.unmodifiable(
            {
              for (final binding in [
                ..._scenePublicationBindings,
                ...?following.preparedResources,
              ])
                binding.fingerprint: binding,
            }.values,
          );
          if (following.onRangeActive case final activate?) {
            _rangeActivations[following.sourceWordOffset] = activate;
          }
          remaining = following.chunkPlan!.chunks;
          next = following.chunkPlan!.nextSegmentId;
          offset = 0;
          _expectedChunkCount += remaining.length;
          continue;
        }
        while (current() &&
            kokoroPlayableLead(_admissionLead(), playerSpeed: _player.speed) >=
                (isDramaEngine(_engineId)
                    ? policy.low
                    : kokoroTargetBufferedLeadTime)) {
          await _bufferChanged.future;
        }
        if (!current()) return;
        final window = await _refillPlanner.plan(
          rangeRequest.planningContext!,
          startSegmentId: next,
        );
        if (!current()) return;
        remaining = window.plan.chunks;
        next = window.plan.nextSegmentId;
        _expectedChunkCount += remaining.length;
      }
      if (current()) {
        _remainingPlannedChunkCount = 0;
        _signalBuffer();
      }
    } on PlanningCancelled {
      return;
    } catch (error) {
      if (current()) {
        await _terminatePreparationFailure(
          'Kokoro could not prepare a later chunk: $error',
        );
      }
    }
  }

  Duration _preparedLead() {
    if (_activePlaybackToken != null) return _bufferedLeadTime();
    final first = _startupFirstChunk;
    return first == null
        ? Duration.zero
        : _initialBufferedQueueLeadTime(_startupBufferedChunks(first));
  }

  Duration _admissionLead() {
    final first = _startupFirstChunk;
    final represented = _activeChunks.isNotEmpty
        ? _activeChunks
        : first == null
        ? const <_PlaybackChunk>[]
        : _startupBufferedChunks(first);
    final base = _activePlaybackToken != null
        ? _bufferedLeadTime()
        : _initialBufferedQueueLeadTime(represented);
    return base +
        _producedAudioCredit.unpublishedLead(represented.map((c) => c.chunkId));
  }

  bool _mayAdmitNativePlayback() {
    if (_activeGenerationId == null) return true;
    final lead = _admissionLead();
    final admitted = _nativePlaybackAdmission.admits(
      audioLead: lead,
      outstandingChunks: 0,
      playerSpeed: _player.speed,
    );
    if (admitted) {
      _recordMetric(
        'nativePlaybackAdmission',
        value: <String, Object?>{
          'pcmLeadMs': lead.inMilliseconds,
          'effectiveLeadMs': kokoroPlayableLead(
            lead,
            playerSpeed: _player.speed,
          ).inMilliseconds,
          'playerSpeed': _player.speed,
          'nativePlaylistInstalled': _activeChunks.isNotEmpty,
        },
      );
    }
    return admitted;
  }

  Future<void> _awaitPlaybackCredit(
    KokoroBufferAdmission policy,
    bool Function() current,
  ) async {
    while (current() &&
        !policy.admits(
          audioLead: _admissionLead(),
          outstandingChunks:
              _pendingChunksById.length +
              _stagedReadyChunks.length +
              (_activePlaybackToken == null && _startupFirstChunk != null
                  ? 1
                  : 0) +
              (_activeChunks.length - _currentChunkIndex - 1).clamp(0, 1000000),
          playerSpeed: _player.speed,
        )) {
      await _bufferChanged.future;
    }
  }

  Future<void> _queueRemainingPreparedChunks({
    required int requestToken,
    required String generationId,
    required List<_QueuedChunk> chunks,
  }) async {
    final runtime = _speechRuntime;
    final session = _activeSessionId;
    if (runtime == null || session == null) return;
    bool current() =>
        requestToken == _requestToken &&
        generationId == _activeGenerationId &&
        session == _activeSessionId;
    final policy = _newPlaybackAdmissionPolicy();
    try {
      for (final chunk in chunks) {
        await _awaitPlaybackCredit(policy, current);
        if (!current()) return;
        _pendingChunksById[chunk.chunkId] = chunk;
        await runtime.prepareChunkPlan(
          sessionId: session,
          generationId: generationId,
          chunks: [
            chunk.toRuntimeChunk(
              rate: _speechRate,
              languageTag: _languageTagForVoice(chunk.voiceId),
              isInitialChunk: false,
              isResumedChunk: false,
            ),
          ],
        );
      }
      if (current()) {
        _remainingPlannedChunkCount = 0;
        _signalBuffer();
      }
    } catch (error) {
      if (!current()) return;
      await _terminatePreparationFailure(
        'Kokoro could not prepare the remaining text: $error',
      );
    }
  }

  Future<void> _terminatePreparationFailure(String message) {
    late int terminalToken;
    return kokoroTerminatePreparationFailure(
      invalidate: () => terminalToken = ++_requestToken,
      isCurrent: () => terminalToken == _requestToken,
      cancel: _cancelActiveGeneration,
      reset: _resetPlaybackState,
      report: (cleanupErrors) {
        if (terminalToken != _requestToken) return;
        _onError?.call(
          cleanupErrors.isEmpty
              ? message
              : '$message; cleanup failed: ${cleanupErrors.join('; ')}',
        );
      },
    );
  }

  @override
  Future<void> pause() async {
    _requestToken += 1;
    _signalBuffer();
    _refillPlanner.cancel();
    _playbackTokenizer?.cancel();
    await _cancelActiveGeneration();
    await _drainPlaybackPreparation();
    _activePlaybackToken = null;
    await _player.pause();
    _emitActivity(const TtsPlaybackActivity.idle());
  }

  @override
  Future<void> stop() async {
    _requestToken += 1;
    _signalBuffer();
    _refillPlanner.cancel();
    _playbackTokenizer?.cancel();
    await _cancelActiveGeneration();
    await _drainPlaybackPreparation();
    await _resetPlaybackState();
  }

  void _handlePosition(Duration position) {
    if (_pruningHistory) return;
    _signalBuffer();
    if (_activePlaybackToken == null ||
        _activeChunks.isEmpty ||
        _waitingForUnderrunRecovery) {
      return;
    }

    final chunkIndex = _currentChunkIndex.clamp(0, _activeChunks.length - 1);
    final chunk = _activeChunks[chunkIndex];
    if (chunk.packetScene != null) {
      _emitProgressForChunkWord(chunkIndex, 0, elapsedInChunk: position);
      return;
    }
    if (chunk.wordBoundaries.isEmpty || chunk.duration.inMilliseconds <= 0) {
      return;
    }

    final ratio = position.inMilliseconds / chunk.duration.inMilliseconds;
    final clampedRatio = ratio.clamp(0.0, 1.0);
    final wordIndex = (clampedRatio * chunk.wordBoundaries.length)
        .floor()
        .clamp(0, chunk.wordBoundaries.length - 1)
        .toInt();

    _emitProgressForChunkWord(chunkIndex, wordIndex, elapsedInChunk: position);
  }

  void _handleCurrentIndex(int? index) {
    if (_pruningHistory) return;
    if (_activePlaybackToken == null ||
        _activePlaybackToken != _requestToken ||
        index == null ||
        _waitingForUnderrunRecovery) {
      return;
    }
    final absoluteIndex = _currentQueueBaseIndex + index;
    if (index < 0 ||
        absoluteIndex >= _activeChunks.length ||
        absoluteIndex == _currentChunkIndex) {
      return;
    }
    final previous = _activeChunks[_currentChunkIndex];
    final following = _activeChunks[absoluteIndex];
    final completion = previous.packetScene?.completion;
    final verifiedSceneEnd =
        previous.packetScene == null ||
        (completion != null &&
            previous.packetIndex == completion.packetCount - 1);
    // Native source transitions need not deliver a final position tick. Finish
    // only the adjacent, completely published parent scene. Packet switches and
    // index jumps carry no such evidence. Engine-owned recovery seeks already
    // update _currentChunkIndex before seeking, so their notification is ignored.
    if (absoluteIndex == _currentChunkIndex + 1 &&
        previous.sourceSceneId != following.sourceSceneId &&
        previous.generationId == following.generationId &&
        previous.endWordIndex == following.startWordIndex &&
        previous.wordBoundaries.isNotEmpty &&
        verifiedSceneEnd) {
      final token = _activePlaybackToken;
      final request = _requestToken;
      _emitProgressForChunkWord(
        _currentChunkIndex,
        previous.wordBoundaries.length - 1,
        elapsedInChunk: previous.duration,
      );
      if (token != _activePlaybackToken || request != _requestToken) return;
    }
    _currentChunkIndex = absoluteIndex;
    _signalBuffer();
    _emitProgressForChunkWord(absoluteIndex, 0, elapsedInChunk: Duration.zero);
    _prunePlayedHistory();
  }

  void _prunePlayedHistory() {
    // Bounded QA differential: retain the live history without changing the
    // synthesis/native-ahead window. At the ceiling, use ordinary pruning.
    // The external runner always labels this experiment non-qualifying.
    if (Platform.environment['READALOUD_S7_KEEP_HISTORY_DIAGNOSTIC'] == '1' &&
        _activeChunks.length < 512) {
      return;
    }
    if (_pruneScheduled || _currentChunkIndex <= 1) return;
    _pruneScheduled = true;
    final token = _activePlaybackToken;
    unawaited(
      _mutateAudioQueue(() async {
        try {
          if (token == null || token != _activePlaybackToken) return;
          final currentIndex = _player.currentIndex ?? 0;
          if (currentIndex <= 1 || currentIndex >= _activeChunks.length) return;
          // just_audio broadcasts the next logical index from onComplete before
          // AVQueuePlayer's physical current item necessarily advances. Retain
          // that one predecessor until another distinct item completes. The next
          // item cannot complete without native playback having advanced to it,
          // so older predecessors are safe to remove without replacing the live
          // native head. Existing lead/credit accounting starts at currentIndex,
          // excluding this retained history. Pins release only after native ACK.
          final count = currentIndex - 1;
          _pruningHistory = true;
          final pruned = _activeChunks.take(count).toList(growable: false);
          await _player.removeAudioSourceRange(0, count);
          for (final chunk in pruned) {
            _releasePlaybackPin(chunk);
          }
          _activeChunks = _activeChunks.sublist(count);
          final representedScenes = _activeChunks
              .map((c) => c.sourceSceneId)
              .toSet();
          _packetScenes.removeWhere(
            (id, state) =>
                state.completion != null &&
                !representedScenes.contains(id) &&
                !_pendingChunksById.containsKey(id) &&
                !_stagedReadyChunks.any((c) => c.sourceSceneId == id),
          );
          _currentQueueBaseIndex = 0;
          _currentChunkIndex = _player.currentIndex ?? 0;
          _lastProgressKey = null;
          _recordMetric(
            'playedHistoryPruned',
            value: <String, Object?>{
              'removed': count,
              'retained': _activeChunks.length,
              'positionMs': _player.position.inMilliseconds,
            },
          );
        } finally {
          _pruningHistory = false;
          _pruneScheduled = false;
          _signalBuffer();
        }
      }),
    );
  }

  Future<bool> _mutateAudioQueue(Future<void> Function() action) {
    final request = _requestToken;
    return _audioQueueMutations.run(
      action,
      onFailure: (error, stack) => _handleAudioQueueFailure(request, error),
    );
  }

  Future<void> _handleAudioQueueFailure(int request, Object error) async {
    if (request != _requestToken) return;
    ++_requestToken;
    _refillPlanner.cancel();
    _playbackTokenizer?.cancel();
    final failures = <Object>[error];
    try {
      await _cancelActiveGeneration();
    } catch (cleanupError) {
      failures.add(cleanupError);
    }
    final pins = _playbackPins.snapshot();
    _clearPlaybackStateFields();
    // This handler already owns the playlist-mutation slot. It must not call
    // reset(), which joins that same slot and would wait for itself.
    try {
      await _player.stop();
    } catch (cleanupError) {
      failures.add(cleanupError);
    }
    try {
      await _player.clearAudioSources();
      _playbackPins.releaseSnapshot(pins);
    } catch (cleanupError) {
      failures.add(cleanupError);
    }
    _emitActivity(const TtsPlaybackActivity.idle());
    _onError?.call('Audio queue update failed: ${failures.join('; ')}');
  }

  void _emitProgressForChunkWord(
    int chunkIndex,
    int wordIndex, {
    required Duration elapsedInChunk,
  }) {
    if (chunkIndex < 0 || chunkIndex >= _activeChunks.length) {
      return;
    }
    final chunk = _activeChunks[chunkIndex];
    final packetScene = chunk.packetScene;
    Duration? sceneElapsed = elapsedInChunk;
    Duration? sceneDuration = chunk.duration;
    if (packetScene != null) {
      final completion = packetScene.completion;
      sceneDuration = completion?.duration;
      if (completion == null) {
        wordIndex = packetScene.lastWordIndex;
        sceneElapsed = null;
      } else {
        final framePosition =
            chunk.packetFrameStart -
            completion.onsetTrimFrames +
            elapsedInChunk.inMicroseconds *
                packetScene.sampleRate ~/
                Duration.microsecondsPerSecond;
        sceneElapsed = Duration(
          microseconds:
              framePosition.clamp(0, completion.frameCount) *
              Duration.microsecondsPerSecond ~/
              packetScene.sampleRate,
        );
        wordIndex =
            ((sceneElapsed.inMicroseconds /
                        completion.duration.inMicroseconds) *
                    chunk.wordBoundaries.length)
                .floor()
                .clamp(
                  packetScene.lastWordIndex,
                  chunk.wordBoundaries.length - 1,
                );
      }
      packetScene.lastWordIndex = wordIndex;
    }
    if (wordIndex < 0 || wordIndex >= chunk.wordBoundaries.length) {
      return;
    }

    final progressKey =
        '${chunk.sourceSceneId}:${chunk.startWordIndex + wordIndex}:${sceneDuration == null}';
    if (_lastProgressKey == progressKey) {
      return;
    }

    _lastProgressKey = progressKey;
    final boundary = chunk.wordBoundaries[wordIndex];
    final absoluteWordIndex = chunk.startWordIndex + wordIndex;
    final eligible =
        _rangeActivations.keys
            .where((start) => start <= absoluteWordIndex)
            .toList()
          ..sort();
    if (eligible.isNotEmpty) {
      final start = eligible.last;
      _rangeActivations[start]?.call();
      _rangeActivations.removeWhere((offset, _) => offset < start);
    }
    final segmentRange = chunk.segmentRangeForWordIndex(absoluteWordIndex);
    final turn = chunk.sceneTurns
        .where(
          (t) =>
              absoluteWordIndex >= t.startWord && absoluteWordIndex < t.endWord,
        )
        .firstOrNull;
    _onProgress?.call(
      TtsProgressUpdate(
        sceneTurns: chunk.sceneTurns,
        startOffset: chunk.startOffset + boundary.start,
        endOffset: chunk.startOffset + boundary.end,
        word: boundary.word,
        documentId: chunk.documentId,
        chunkId: chunk.sourceSceneId,
        segmentId: segmentRange?.segmentId ?? chunk.segmentIds.firstOrNull,
        wordStartIndex: absoluteWordIndex,
        wordEndIndex: absoluteWordIndex + 1,
        elapsedInChunk: sceneElapsed,
        chunkAudioDuration: sceneDuration,
        voiceId: turn?.voiceId ?? chunk.voiceId,
        rate: chunk.rate,
        routeId: turn?.routeId ?? chunk.routeId,
        castId: turn?.castId ?? chunk.castId,
        dialogueSpanId: turn?.dialogueSpanId ?? chunk.dialogueSpanId,
      ),
    );
  }

  void _emitFinalProgress() {
    if (_activeChunks.isEmpty) {
      return;
    }
    final lastChunkIndex = _activeChunks.length - 1;
    final lastChunk = _activeChunks[lastChunkIndex];
    if (lastChunk.packetScene != null &&
        lastChunk.packetScene!.completion == null) {
      return;
    }
    if (lastChunk.wordBoundaries.isEmpty) {
      return;
    }
    _emitProgressForChunkWord(
      lastChunkIndex,
      lastChunk.wordBoundaries.length - 1,
      elapsedInChunk: lastChunk.duration,
    );
  }

  void _handleRuntimeEvent(SpeechRuntimeEvent event) {
    if (event.sessionId != null &&
        _activeSessionId != null &&
        event.sessionId != _activeSessionId) {
      return;
    }

    switch (event.type) {
      case SpeechRuntimeEventType.runtimeInitialized:
      case SpeechRuntimeEventType.sessionActivated:
        return;
      case SpeechRuntimeEventType.chunkQueued:
        if (event.chunkId != null) {
          _queuedAtByChunkId.putIfAbsent(event.chunkId!, () => event.emittedAt);
        }
        _emitBufferingActivity();
      case SpeechRuntimeEventType.chunkCacheHit:
        if (event.chunkId != null) {
          _recordMetric(
            'chunkCacheHit',
            chunkId: event.chunkId,
            voiceId: event.voiceId,
            value: <String, Object?>{
              'cacheHit': true,
              'routeId': event.routeId,
              'castId': event.castId,
              'dialogueSpanId': event.dialogueSpanId,
            },
          );
        }
        _emitBufferingActivity();
      case SpeechRuntimeEventType.chunkStageChanged:
        if (_usesSharedNative &&
            event.message != null &&
            _activePlaybackToken == null) {
          _onStatus?.call(event.message);
        }
        _recordMetric(
          'chunkStageChanged',
          chunkId: event.chunkId,
          voiceId: event.voiceId,
          value: <String, Object?>{
            'stage': event.stage,
            'elapsedMillis': event.elapsedMillis,
          },
        );
        _emitBufferingActivity();
      case SpeechRuntimeEventType.chunkReady:
        return; // File ownership transfers via the runtime's ready callback.
      case SpeechRuntimeEventType.chunkPacketReady:
        unawaited(_queueRuntimePacket(event));
      case SpeechRuntimeEventType.chunkFailed:
        _handleRuntimeChunkFailure(event);
      case SpeechRuntimeEventType.sessionCancelled:
        _handleRuntimeSessionCancelled(event);
      case SpeechRuntimeEventType.runtimeFailed:
        _emitActivity(const TtsPlaybackActivity.idle());
        _onError?.call(
          '$_engineId runtime failed: ${event.message ?? event.errorCode ?? 'Unknown runtime failure.'}',
        );
      case SpeechRuntimeEventType.runtimeShutdown:
        _emitActivity(const TtsPlaybackActivity.idle());
    }
  }

  void _queueRuntimeChunkReady(SpeechRuntimeEvent event) {
    if (event.generationId != _activeGenerationId ||
        event.sessionId != _activeSessionId) {
      return;
    }
    // One publication/copy is active at a time. Admission already bounds
    // ready tasks. Pin any temporary inputs before moving onto the async tail.
    final handoffPins = [event.audioPath, event.payload['rawAudioPath']]
        .whereType<String>()
        .map(_artifactPins.pinTemporaryIfOwned)
        .whereType<AudioArtifactPin>()
        .toList();
    final ready = _sceneReadyTail.then((_) async {
      try {
        await _handleRuntimeChunkReady(event);
      } finally {
        for (final pin in handoffPins) {
          await pin.releaseAndDrain();
        }
      }
    });
    _sceneReadyTail = ready.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _ownPlaybackPreparation(
      ready.catchError((Object error) async {
        if (event.generationId == _activeGenerationId) {
          await _terminatePreparationFailure(
            'Scene finalization failed: $error',
          );
        }
      }),
      _requestToken,
    );
  }

  void _emitBufferingActivity() {
    final totalChunkCount = _expectedChunkCount;
    if (_activePlaybackToken == null) {
      _emitActivity(
        _playbackActivityForPhase(
          TtsPlaybackPhase.buffering,
          totalChunkCount: totalChunkCount,
        ),
      );
      return;
    }

    _emitActivity(
      _playbackActivityForPhase(
        TtsPlaybackPhase.playing,
        bufferedChunkCount: _activeChunks.length,
        totalChunkCount: totalChunkCount,
      ),
    );
  }

  TtsFinalizedAudioScene _finalizedScene({
    required _QueuedChunk chunk,
    required SpeechRuntimeEvent event,
    required String generationId,
    required List<PreparedVoiceBinding> bindings,
    required int assignmentRevision,
    required Future<void> cancelled,
    required bool Function() isCurrent,
  }) {
    // Quantized Fish synthesizes separate turns, so its worker request must
    // remain a single-voice request. Final publication still needs the actual
    // canonical owner and binding: an empty native-scene envelope is not
    // evidence that the resulting audio belongs to the narrator.
    final publishedTurns = chunk.sceneTurns.isEmpty && isDramaEngine(_engineId)
        ? <NativeSpeechTurn>[
            NativeSpeechTurn(
              voiceId: chunk.voiceId,
              text: chunk.engineSpeakText,
              segmentIds: chunk.segmentIds,
              startWord: chunk.startWordIndex,
              endWord: chunk.endWordIndex,
              bindingFingerprint: chunk.expectedBinding.fingerprint,
              bindingRevision: chunk.expectedBinding.bindingRevision,
              castId: chunk.castId,
              routeId: chunk.routeId,
              dialogueSpanId: chunk.dialogueSpanId,
              directions: [
                for (final segment in chunk.ttsSegments)
                  for (final intent in segment.performanceIntents)
                    {
                      'annotationId': intent.annotation.annotationId,
                      'segmentId': intent.annotation.segmentId,
                      'startWord': intent.annotation.startWord,
                      'endWord': intent.annotation.endWord,
                      'source': intent.annotation.source.name,
                      'confidence': intent.annotation.confidence,
                      'delivery': intent.annotation.deliveryIntent?.name,
                      'control': intent.engineControl,
                    },
              ],
            ),
          ]
        : chunk.sceneTurns;
    return TtsFinalizedAudioScene(
      documentId: chunk.documentId,
      generationId: generationId,
      sceneId: chunk.chunkId,
      text: chunk.text,
      engineSpeakText: chunk.engineSpeakText,
      startWordIndex: chunk.startWordIndex,
      endWordIndex: chunk.endWordIndex,
      startOffset: chunk.startOffset,
      sceneTurns: publishedTurns,
      preparedBindings: bindings
          .where(
            (binding) =>
                (binding.voiceId == chunk.expectedBinding.voiceId &&
                    binding.bindingRevision ==
                        chunk.expectedBinding.bindingRevision &&
                    binding.fingerprint == chunk.expectedBinding.fingerprint) ||
                chunk.sceneTurns.any(
                  (turn) =>
                      turn.voiceId == binding.voiceId &&
                      turn.bindingRevision == binding.bindingRevision &&
                      turn.bindingFingerprint == binding.fingerprint,
                ),
          )
          .toList(),
      audioPath: event.audioPath!,
      duration: event.duration!,
      engineId: engineId,
      engineVersion: engineVersion,
      normalizationVersion: chunk.normalizationVersion,
      capabilityProfileId: chunk.capabilityProfileId,
      synthesisIdentity: chunk.synthesisIdentity,
      translationSignature: _runtimeTranslationSignature(
        capabilityProfileId: chunk.capabilityProfileId,
        speakText: chunk.engineSpeakText,
        pronunciationArtifacts: chunk.translatedPronunciationArtifacts,
        payloadUnits: chunk.translatedPayloadUnits,
        missingFallbackWordCount: chunk.missingFallbackWordCount,
        finalPhonemeString: chunk.finalPhonemeString,
      ),
      synthesisRate: chunk.synthesisRate,
      assignmentRevision: assignmentRevision,
      cancelled: cancelled,
      isCurrent: isCurrent,
      rawAudioPath: event.payload['rawAudioPath'] as String?,
      rawArtifactIdentity: event.payload['rawArtifactIdentity'] as String?,
      predecessorRawArtifactIdentity:
          event.payload['predecessorRawArtifactIdentity'] as String?,
      boundaryPolicyVersion: event.payload['boundaryPolicyVersion'] as String?,
      boundaryClass: event.boundaryClass?.name,
      trailingSilenceMicros: event.trailingSilence?.inMicroseconds,
    );
  }

  Future<void> _handleRuntimeChunkReady(SpeechRuntimeEvent event) async {
    final generation = event.generationId;
    if (generation == null || generation != _activeGenerationId) return;
    final chunkId = event.chunkId;
    if (chunkId == null) {
      return;
    }

    final chunk = _pendingChunksById.remove(chunkId);
    if (chunk == null || event.audioPath == null || event.duration == null) {
      return;
    }
    _playbackPins.pin(generation, chunkId, event.audioPath!);
    final publicationRequest =
        chunk.publicationRequest ?? _scenePublicationRequest;
    final publish = publicationRequest?.onRenderedScene;
    if (publish != null) {
      // Publication owns separate pins. Pause/reset may release playlist pins
      // while a bounded copy/hash is settling, including the original raw WAV.
      final publicationPins = [
        _artifactPins.pin(event.audioPath!),
        if (event.payload['rawAudioPath'] case final String path)
          _artifactPins.pin(path),
      ];
      final token = _requestToken;
      try {
        await publish(
          _finalizedScene(
            chunk: chunk,
            event: event,
            generationId: generation,
            bindings:
                publicationRequest?.preparedResources ??
                _scenePublicationBindings,
            assignmentRevision: publicationRequest!.assignmentRevision,
            cancelled: _continuationCancelled.future,
            isCurrent: () =>
                token == _requestToken &&
                generation == _activeGenerationId &&
                publicationRequest.isCurrent?.call() != false,
          ),
        );
      } catch (error) {
        if (token == _requestToken && generation == _activeGenerationId) {
          await _terminatePreparationFailure(
            'Rendered audio publication failed: $error',
          );
        }
        return;
      } finally {
        for (final pin in publicationPins) {
          pin.release();
        }
      }
      if (token != _requestToken ||
          generation != _activeGenerationId ||
          publicationRequest.isCurrent?.call() == false) {
        _playbackPins.release(generation, chunkId);
        return;
      }
    }
    _recordMetric(
      'audioArtifactPinned',
      chunkId: chunkId,
      value: <String, Object?>{
        'path': event.audioPath!,
        'pinCount': _artifactPins.pinCount(event.audioPath!),
      },
    );

    final packetScene = _packetScenes[chunkId];
    _previousPacketTrailingSilence = event.trailingSilence;
    if (packetScene != null) {
      final silence = await _finishPacketScene(
        chunkId,
        _completionFromEvent(chunkId, event),
      );
      for (final ready in silence) {
        if (_startupFirstChunk == null && chunkId == _firstPendingChunkId) {
          _firstPendingChunkId = null;
          _startupFirstChunk = ready;
          _firstChunkCompleter?.complete(ready);
        } else {
          _stageReadyChunk(ready);
        }
      }
      if (_activePlaybackToken != null) {
        await _flushStagedReadyChunksToActiveQueue(generationId: generation);
      }
      _previousPacketTrailingSilence = event.trailingSilence;
      _playbackPins.release(generation, chunkId);
      _signalBuffer();
      if (_player.processingState == ProcessingState.completed) {
        await _resumeAfterUnderrunIfPossible();
        if (!kokoroShouldEnterUnderrunRecovery(_playbackQueueSnapshot())) {
          _emitFinalProgress();
          unawaited(_resetPlaybackState());
          _onComplete?.call();
        }
      }
      return;
    }

    final playbackChunk = _PlaybackChunk(
      chunkId: chunk.chunkId,
      generationId: generation,
      sceneTurns: chunk.sceneTurns,
      boundaryClass: chunk.boundaryClass,
      documentId: chunk.documentId,
      segmentIds: chunk.segmentIds,
      segmentRanges: chunk.segmentRanges,
      startWordIndex: chunk.startWordIndex,
      endWordIndex: chunk.endWordIndex,
      startOffset: chunk.startOffset,
      wordBoundaries: chunk.wordBoundaries,
      duration: event.duration!,
      filePath: event.audioPath!,
      leadingSilence: event.leadingSilence ?? Duration.zero,
      trailingSilence: event.trailingSilence ?? Duration.zero,
      voiceId: chunk.voiceId,
      rate: _speechRate,
      routeId: chunk.routeId,
      castId: chunk.castId,
      dialogueSpanId: chunk.dialogueSpanId,
    );

    final wasCacheHit = event.cacheHit ?? false;
    if (!wasCacheHit) {
      final queuedAt = _queuedAtByChunkId[chunkId];
      if (queuedAt != null && event.duration!.inMilliseconds > 0) {
        final elapsedMillis = event.emittedAt
            .difference(queuedAt)
            .inMilliseconds;
        _recordMetric(
          'generationRealTimeFactor',
          chunkId: chunkId,
          voiceId: chunk.voiceId,
          value: <String, Object?>{
            'factor': elapsedMillis / event.duration!.inMilliseconds,
            'generationMillis': elapsedMillis,
            'audioMillis': event.duration!.inMilliseconds,
            'routeId': chunk.routeId,
            'castId': chunk.castId,
            'dialogueSpanId': chunk.dialogueSpanId,
          },
        );
      }
      _recordMetric(
        'chunkRegenerated',
        chunkId: chunkId,
        voiceId: chunk.voiceId,
        value: true,
      );
    }
    _recordMetric(
      'boundaryCorrectionApplied',
      chunkId: chunkId,
      voiceId: chunk.voiceId,
      value: event.boundaryCorrectionApplied ?? false,
    );
    _recordMetric(
      'joinSilenceBeforeMs',
      chunkId: chunkId,
      voiceId: chunk.voiceId,
      value: event.joinSilenceBefore?.inMilliseconds ?? 0,
    );
    _recordMetric(
      'joinSilenceAfterMs',
      chunkId: chunkId,
      voiceId: chunk.voiceId,
      value: event.joinSilenceAfter?.inMilliseconds ?? 0,
    );

    if (chunkId == _firstPendingChunkId) {
      _firstPendingChunkId = null;
      _startupFirstChunk = playbackChunk;
      _signalBuffer();
      final completer = _firstChunkCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete(playbackChunk);
      }
      return;
    }

    if (_activePlaybackToken == null) {
      _stageReadyChunk(playbackChunk);
      return;
    }

    _stageReadyChunk(playbackChunk);
    await _flushStagedReadyChunksToActiveQueue(
      generationId: event.generationId!,
    );
    final recoveryPlan = kokoroPlanForwardRecovery(_playbackQueueSnapshot());
    if (_activePlaybackToken != null &&
        _player.playerState.processingState == ProcessingState.completed &&
        recoveryPlan.action ==
            KokoroForwardRecoveryAction.resumeFromNextBufferedChunk) {
      _waitingForUnderrunRecovery = true;
    }
    await _resumeAfterUnderrunIfPossible();
  }

  TtsRenderedSceneCompletion _completionFromEvent(
    String sceneId,
    SpeechRuntimeEvent event,
  ) => TtsRenderedSceneCompletion(
    sceneId: sceneId,
    packetCount: event.payload['streamedPacketCount'] as int? ?? 0,
    frameCount: event.payload['streamedFrameCount'] as int? ?? 0,
    onsetTrimFrames: event.payload['onsetTrimFrames'] as int? ?? 0,
    duration: event.duration!,
  );

  Duration? _packetPreviousTrailing(
    SpeechRuntimeEvent event,
    Duration? fallback,
  ) {
    final ms = event.payload['previousTrailingSilenceMs'];
    return ms is int ? Duration(milliseconds: ms) : fallback;
  }

  Future<void> _enqueueRuntimePacket(SpeechRuntimeEvent event) {
    final token = _requestToken;
    return _sceneReadyTail.then((_) => _handleRuntimePacket(event, token));
  }

  Future<void> _acknowledgeRuntimePacket(SpeechRuntimeEvent event) async {
    final token = _requestToken;
    final packetReady = _enqueueRuntimePacket(event);
    _sceneReadyTail = packetReady.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _ownPlaybackPreparation(_sceneReadyTail, token);
    await packetReady;
    // Withhold the next pull while the playback queue has sufficient lead.
    // Startup needs a queue before the player can drain it.
    while (token == _requestToken &&
        event.generationId == _activeGenerationId &&
        _activePlaybackToken != null &&
        !_mayAdmitNativePlayback()) {
      await _bufferChanged.future;
    }
  }

  Future<void> _queueRuntimePacket(SpeechRuntimeEvent event) {
    final packetReady = _enqueueRuntimePacket(event);
    _sceneReadyTail = packetReady.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    final handled = packetReady.catchError((Object error) async {
      if (event.generationId == _activeGenerationId) {
        await _terminatePreparationFailure('Streamed audio failed: $error');
      }
    });
    _ownPlaybackPreparation(handled, _requestToken);
    return handled;
  }

  Future<void> _handleRuntimePacket(SpeechRuntimeEvent event, int token) async {
    final generation = event.generationId;
    final packet = event.audioPacket;
    if (token != _requestToken ||
        generation == null ||
        generation != _activeGenerationId ||
        packet == null) {
      return;
    }
    final chunk = _pendingChunksById[event.chunkId];
    if (chunk == null ||
        packet.chunkId != chunk.chunkId ||
        packet.sessionId != _activeSessionId ||
        packet.generationId != generation) {
      throw StateError('Stale or unplanned audio packet.');
    }
    final parent = _PlaybackChunk(
      chunkId: chunk.chunkId,
      generationId: generation,
      boundaryClass: chunk.boundaryClass,
      documentId: chunk.documentId,
      sceneTurns: chunk.sceneTurns,
      segmentIds: chunk.segmentIds,
      segmentRanges: chunk.segmentRanges,
      startWordIndex: chunk.startWordIndex,
      endWordIndex: chunk.endWordIndex,
      startOffset: chunk.startOffset,
      wordBoundaries: chunk.wordBoundaries,
      duration: packet.duration,
      filePath: packet.audioPath,
      leadingSilence: Duration.zero,
      trailingSilence: Duration.zero,
      voiceId: chunk.voiceId,
      rate: _speechRate,
      routeId: chunk.routeId,
      castId: chunk.castId,
      dialogueSpanId: chunk.dialogueSpanId,
    );
    final ready = await _preparePacketPlayback(
      packet: packet,
      parent: parent,
      isInitial:
          (event.isInitialChunk ?? false) || (event.isResumedChunk ?? false),
      previousTrailing: _packetPreviousTrailing(
        event,
        _previousPacketTrailingSilence,
      ),
      current: () =>
          token == _requestToken && generation == _activeGenerationId,
    );
    if (token != _requestToken || generation != _activeGenerationId) return;
    if (_usesSharedNative && _activePlaybackToken == null) {
      _onStatus?.call(null);
    }
    for (final playback in ready) {
      if (_startupFirstChunk == null && chunk.chunkId == _firstPendingChunkId) {
        _firstPendingChunkId = null;
        _startupFirstChunk = playback;
        _firstChunkCompleter?.complete(playback);
        _signalBuffer();
      } else {
        _stageReadyChunk(playback);
      }
    }
    if (_activePlaybackToken != null) {
      await _flushStagedReadyChunksToActiveQueue(generationId: generation);
      await _resumeAfterUnderrunIfPossible();
    }
  }

  void _handleRuntimeChunkFailure(SpeechRuntimeEvent event) {
    if (event.generationId != null &&
        _activeGenerationId != null &&
        event.generationId != _activeGenerationId) {
      return;
    }
    final chunkId = event.chunkId;
    if (chunkId == null) {
      return;
    }
    final failedChunk = _pendingChunksById.remove(chunkId);
    if (_packetScenes.containsKey(chunkId)) {
      unawaited(
        _terminatePreparationFailure(
          'Synthesis failed after early audio: ${event.message ?? 'Unknown worker failure.'}',
        ),
      );
      return;
    }
    final failedWasPriorityChunk = chunkId == _firstPendingChunkId;
    final generationId = event.generationId;
    if (failedChunk != null && generationId != null) {
      _recordMetric(
        'recoverableChunkFailureDetected',
        chunkId: failedChunk.chunkId,
        voiceId: failedChunk.voiceId,
        value: <String, Object?>{
          'failedWasPriorityChunk': failedWasPriorityChunk,
          'duringStartupWarmup': _activePlaybackToken == null,
          'message': event.message,
          'routeId': failedChunk.routeId,
          'castId': failedChunk.castId,
          'dialogueSpanId': failedChunk.dialogueSpanId,
        },
      );
      unawaited(
        _attemptRecoverableChunkFailure(
          failedChunk: failedChunk,
          generationId: generationId,
          failedWasPriorityChunk: failedWasPriorityChunk,
          failureMessage: event.message,
        ),
      );
      return;
    }

    if (failedWasPriorityChunk) {
      final completer = _firstChunkCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.completeError(
          StateError(event.message ?? 'Kokoro failed to prepare audio.'),
        );
      }
      return;
    }

    if (_activePlaybackToken == null || _activeChunks.isEmpty) {
      _onError?.call(
        '$_engineId synthesis failed: ${event.message ?? 'Unknown worker failure.'}',
      );
      return;
    }

    _onError?.call(
      'Kokoro could not prepare a later chunk: '
      '${event.message ?? 'Unknown worker failure.'}',
    );
  }

  Future<void> _attemptRecoverableChunkFailure({
    required _QueuedChunk failedChunk,
    required String generationId,
    required bool failedWasPriorityChunk,
    required String? failureMessage,
  }) async {
    final speechRuntime = _speechRuntime;
    final sessionId = _activeSessionId;
    if (speechRuntime == null ||
        sessionId == null ||
        generationId != _activeGenerationId) {
      return;
    }

    // A bounded planner has an unmaterialized suffix. Rebuilding only admitted
    // chunks would silently truncate that suffix, so fail this session honestly.
    if (_remainingPlannedChunkCount > 0) {
      final error = StateError(
        'Synthesis failed before the remaining passage was prepared. '
        '${failureMessage == null ? '' : '$failureMessage '}Restart playback to retry.',
      );
      final first = _firstChunkCompleter;
      if (first != null && !first.isCompleted) first.completeError(error);
      _requestToken += 1;
      _refillPlanner.cancel();
      _playbackTokenizer?.cancel();
      // End the session's continuation and admission waits as well as its
      // synthesis. Otherwise the next speak() can hang draining old work.
      await _cancelActiveGeneration();
      await _resetPlaybackState();
      _onError?.call(error.message);
      return;
    }

    final recoveryChunks = await _buildRecoverableFailureChunks(failedChunk);
    if (recoveryChunks.isEmpty) {
      if (failedWasPriorityChunk) {
        final completer = _firstChunkCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.completeError(
            StateError(
              failureMessage ??
                  'Kokoro failed to prepare startup audio for this passage.',
            ),
          );
        }
      } else {
        _onError?.call(
          'Kokoro could not prepare a later chunk: recoverable fallback was unavailable for "${failedChunk.text}".',
        );
      }
      return;
    }

    final discardedStaged = _stagedReadyChunks
        .where((chunk) => chunk.startWordIndex >= failedChunk.startWordIndex)
        .toList(growable: false);
    _stagedReadyChunks.removeWhere(
      (chunk) => chunk.startWordIndex >= failedChunk.startWordIndex,
    );
    for (final chunk in discardedStaged) {
      _releasePlaybackPin(chunk);
    }
    await _discardFutureBufferedChunksFromStartWordIndex(
      failedChunk.startWordIndex,
    );
    if (generationId != _activeGenerationId) return;

    final remainingPending =
        _pendingChunksById.values
            .where(
              (chunk) => chunk.generationOrder > failedChunk.generationOrder,
            )
            .toList(growable: false)
          ..sort(
            (left, right) =>
                left.generationOrder.compareTo(right.generationOrder),
          );

    final rebuiltPending = <_QueuedChunk>[
      ...recoveryChunks,
      for (final chunk in remainingPending) chunk,
    ];

    final rebuiltWithFreshIds = <_QueuedChunk>[];
    for (var index = 0; index < rebuiltPending.length; index += 1) {
      final chunk = rebuiltPending[index];
      rebuiltWithFreshIds.add(
        chunk.copyWith(
          chunkId:
              '${failedChunk.chunkId}_recovery_${DateTime.now().microsecondsSinceEpoch}_$index',
          generationOrder: index,
        ),
      );
    }

    await speechRuntime.cancelGeneration(generationId);

    final newGenerationId =
        '${generationId}_recovery_${DateTime.now().microsecondsSinceEpoch}';
    _activeGenerationId = newGenerationId;
    _producedAudioCredit.clear();
    if (failedWasPriorityChunk) {
      _firstPendingChunkId = rebuiltWithFreshIds.first.chunkId;
    }
    _pendingChunksById = <String, _QueuedChunk>{
      for (final chunk in rebuiltWithFreshIds) chunk.chunkId: chunk,
    };
    _queuedAtByChunkId.removeWhere(
      (chunkId, _) => !_pendingChunksById.containsKey(chunkId),
    );
    _expectedChunkCount = _activeChunks.length + rebuiltWithFreshIds.length;
    _remainingPlannedChunkCount = 0;

    await speechRuntime.prepareChunkPlan(
      sessionId: sessionId,
      generationId: newGenerationId,
      chunks: rebuiltWithFreshIds
          .map(
            (chunk) => chunk.toRuntimeChunk(
              rate: _speechRate,
              languageTag: _languageTagForVoice(chunk.voiceId),
              isInitialChunk: false,
              isResumedChunk: false,
            ),
          )
          .toList(growable: false),
    );
    _emitBufferingActivity();
  }

  Future<List<_QueuedChunk>> _buildRecoverableFailureChunks(
    _QueuedChunk failedChunk,
  ) async {
    if (failedChunk.fallbackRecoveryDepth >= 2) {
      return const <_QueuedChunk>[];
    }

    final slices = kokoroPlanRecoverableChunkSlices(
      wordBoundaries: failedChunk.wordBoundaries
          .map(
            (boundary) => KokoroRecoveryWordBoundary(
              start: boundary.start,
              end: boundary.end,
              word: boundary.word,
            ),
          )
          .toList(growable: false),
    );
    if (slices.isEmpty) {
      return const <_QueuedChunk>[];
    }

    final recoveredChunks = <_QueuedChunk>[];
    for (var index = 0; index < slices.length; index += 1) {
      recoveredChunks.add(
        await _buildRecoverableFailureChunkPiece(
          failedChunk: failedChunk,
          slice: slices[index],
          sliceIndex: index,
        ),
      );
    }
    return recoveredChunks;
  }

  Future<_QueuedChunk> _buildRecoverableFailureChunkPiece({
    required _QueuedChunk failedChunk,
    required KokoroRecoveryWordSlice slice,
    required int sliceIndex,
  }) async {
    final localStartBoundary =
        failedChunk.wordBoundaries[slice.startWordOffset];
    final localEndBoundary =
        failedChunk.wordBoundaries[slice.endWordOffset - 1];
    final pieceText = failedChunk.text.substring(
      localStartBoundary.start,
      localEndBoundary.end,
    );
    final pieceWordBoundaries = _buildWordBoundaries(pieceText);
    final pieceStartWordIndex =
        failedChunk.startWordIndex + slice.startWordOffset;
    final pieceEndWordIndex = failedChunk.startWordIndex + slice.endWordOffset;
    final pieceSegmentRanges = _sliceSegmentRanges(
      segmentRanges: failedChunk.segmentRanges,
      startWordIndex: pieceStartWordIndex,
      endWordIndex: pieceEndWordIndex,
    );
    final tokenization = await _tokenizeSpeakText(
      pieceText,
      _languageTagForVoice(failedChunk.voiceId),
    );

    return _QueuedChunk(
      chunkId: '${failedChunk.chunkId}_recover_$sliceIndex',
      publicationRequest: failedChunk.publicationRequest,
      expectedBinding: failedChunk.expectedBinding,
      synthesisIdentity: failedChunk.synthesisIdentity,
      synthesisRate: failedChunk.synthesisRate,
      generationOrder: sliceIndex,
      segmentIds: pieceSegmentRanges
          .map((range) => range.segmentId)
          .toList(growable: false),
      cacheKey: _fallbackCacheKey(
        pieceText,
        engineId: _engineId,
        engineVersion: engineVersion,
        voiceId: failedChunk.voiceId,
        rate: failedChunk.synthesisRate,
        normalizationVersion: failedChunk.normalizationVersion,
      ),
      voiceId: failedChunk.voiceId,
      boundaryClass: sliceIndex == 0
          ? failedChunk.boundaryClass
          : BreakClass.none,
      documentId: failedChunk.documentId,
      normalizationVersion: failedChunk.normalizationVersion,
      text: pieceText,
      capabilityProfileId: '${failedChunk.capabilityProfileId}:fallback',
      engineSpeakText: pieceText,
      startOffset: failedChunk.startOffset + localStartBoundary.start,
      startWordIndex: pieceStartWordIndex,
      endWordIndex: pieceEndWordIndex,
      tokens: tokenization,
      segmentRanges: pieceSegmentRanges,
      ttsSegments: <TtsArtifactSegment>[
        TtsArtifactSegment(
          segmentId: pieceSegmentRanges.first.segmentId,
          speakText: pieceText,
          pronunciationArtifacts: const <RealizedPronunciationArtifact>[],
        ),
      ],
      translatedPronunciationArtifacts:
          const <KokoroTranslatedPronunciationArtifact>[],
      translatedPayloadUnits: const <KokoroEnginePayloadUnit>[],
      missingFallbackWordCount: pieceWordBoundaries.length,
      wordBoundaries: pieceWordBoundaries,
      finalPhonemeString: '',
      phonemeTraceLines: <String>[
        'recoveryFallback sourceChunk=${failedChunk.chunkId} depth=${failedChunk.fallbackRecoveryDepth + 1}',
      ],
      routeId: failedChunk.routeId,
      castId: failedChunk.castId,
      dialogueSpanId: failedChunk.dialogueSpanId,
      fallbackRecoveryDepth: failedChunk.fallbackRecoveryDepth + 1,
    );
  }

  void _handleRuntimeSessionCancelled(SpeechRuntimeEvent event) {
    if (event.generationId != null &&
        _activeGenerationId != null &&
        event.generationId != _activeGenerationId) {
      return;
    }
    final pendingChunkId = _firstPendingChunkId;
    if (pendingChunkId == null) {
      return;
    }
    _pendingChunksById.remove(pendingChunkId);
    final completer = _firstChunkCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(StateError('Kokoro generation was cancelled.'));
    }
  }

  Future<void> _cancelActiveGeneration() async {
    if (!_continuationCancelled.isCompleted) _continuationCancelled.complete();
    final sessionId = _activeSessionId;
    if (sessionId == null) {
      _playbackLease?.cancelPending();
      _signalBuffer();
      return;
    }

    final completer = _firstChunkCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(StateError('Kokoro generation was cancelled.'));
    }

    final cancellation = _speechRuntime?.cancelSession(
      sessionId,
      reasonCode: 'cancelled',
    );
    _playbackLease?.cancelPending();
    await cancellation;
    _activeGenerationId = null;
    _renderedGenerationId = null;
    _producedAudioCredit.clear();
    _firstPendingChunkId = null;
    _firstChunkCompleter = null;
    _pendingChunksById = <String, _QueuedChunk>{};
    _queuedAtByChunkId.clear();
    _expectedChunkCount = 0;
    _remainingPlannedChunkCount = 0;
    _waitingForUnderrunRecovery = false;
    _lastRecordedBufferPressure = TtsBufferPressure.none;
    _stagedReadyChunks.clear();
    // The generation changed after the earlier pause/stop signal. Export
    // admission must observe the settled state even if the player emits no
    // further position notification after pausing.
    _signalBuffer();
  }

  Future<List<_QueuedChunk>> _prepareChunks(
    TtsSpeakRequest request, {
    required String languageTag,
    KokoroTokenizationWorker? tokenWorker,
  }) async {
    final chunkPlan = request.chunkPlan;
    if (chunkPlan != null && chunkPlan.chunks.isNotEmpty) {
      return _prepareChunksFromPlan(
        request,
        languageTag: languageTag,
        tokenWorker: tokenWorker,
      );
    }

    final text = request.text;
    final units = RegExp(r'\S+\s*')
        .allMatches(text)
        .map(
          (match) => _ChunkUnit(
            text: text.substring(match.start, match.end),
            startOffset: match.start,
          ),
        )
        .toList(growable: false);

    return _buildChunksFromUnits(
      units.isEmpty
          ? <_ChunkUnit>[_ChunkUnit(text: text, startOffset: 0)]
          : units,
      documentId: request.documentId ?? 'legacy-runtime',
      normalizationVersion:
          request.normalizationVersion ?? _fallbackNormalizationVersion,
      baseStartWordIndex: 0,
      tokenWorker: tokenWorker,
      languageTag: languageTag,
      binding: _bindingForVoice(
        request.preparedResources ?? _preparedBindings,
        _selectedVoiceId,
      ),
      synthesisIdentity: _synthesisIdentity,
      synthesisRate: request.planningContext?.realization.rate ?? _speechRate,
    );
  }

  Future<List<_QueuedChunk>> _prepareChunksFromPlan(
    TtsSpeakRequest request, {
    required String languageTag,
    KokoroTokenizationWorker? tokenWorker,
  }) async {
    final chunkPlan = request.chunkPlan!;
    final bindings = List<PreparedVoiceBinding>.of(
      request.preparedResources ?? _preparedBindings,
    );
    final synthesisRate =
        request.planningContext?.realization.rate ?? _speechRate;
    final synthesisIdentity = _synthesisIdentity;
    final prepared = <_QueuedChunk>[];
    var searchOffset = 0;

    for (final spec in chunkPlan.chunks) {
      final startOffset = _findChunkStartOffset(
        fullText: request.text,
        searchOffset: searchOffset,
        chunkText: spec.speakText,
      );
      final tokenization = await (tokenWorker ?? _playbackTokenizer!).prepare(
        spec,
        languageTag,
      );
      final translatedChunk = tokenization.translatedChunk!;
      final chunk = _QueuedChunk(
        publicationRequest: request,
        chunkId: request.rangeSequence == 0
            ? spec.chunkId
            : 'range_${request.rangeSequence}_${spec.chunkId}',
        expectedBinding: _bindingForVoice(bindings, spec.voiceId),
        synthesisIdentity: synthesisIdentity,
        synthesisRate: synthesisRate,
        generationOrder: prepared.length,
        segmentIds: spec.segmentIds,
        cacheKey: spec.cacheKey,
        voiceId: spec.voiceId,
        boundaryClass: spec.boundaryClass,
        documentId: request.documentId ?? 'unknown-document',
        normalizationVersion:
            request.normalizationVersion ?? _fallbackNormalizationVersion,
        text: spec.speakText,
        capabilityProfileId: translatedChunk.capabilityProfileId,
        engineSpeakText: translatedChunk.speakText,
        startOffset: startOffset,
        startWordIndex: spec.startWordIndex,
        endWordIndex: spec.endWordIndex,
        segmentRanges: _segmentRangesForChunk(spec, request.speechDocument),
        ttsSegments: spec.ttsSegments,
        translatedPronunciationArtifacts:
            translatedChunk.pronunciationArtifacts,
        translatedPayloadUnits: translatedChunk.payloadUnits,
        missingFallbackWordCount: translatedChunk.missingFallbackWordCount,
        tokens: tokenization.tokens,
        wordBoundaries: _buildWordBoundaries(spec.speakText),
        finalPhonemeString: tokenization.finalPhonemeString,
        phonemeTraceLines: tokenization.phonemeTraceLines,
        routeId: spec.routeId,
        castId: spec.castId,
        dialogueSpanId: spec.dialogueSpanId,
        fallbackRecoveryDepth: 0,
      );
      prepared.add(chunk);
      searchOffset = _nextChunkSearchOffset(
        fullTextLength: request.text.length,
        startOffset: startOffset,
        chunkTextLength: spec.speakText.length,
      );
    }

    return prepared;
  }

  Future<_PreparedPlannedChunk> _preparePlannedChunk({
    required TtsSpeakRequest request,
    required ChunkSpec spec,
    required int searchOffset,
    required String languageTag,
    KokoroTokenizationWorker? tokenWorker,
  }) async {
    if (spec.sceneTurns.isNotEmpty) {
      final prepared = await _preparePlannedChunkWindow(
        request: request,
        specs: spec.sceneTurns,
        initialSearchOffset: searchOffset,
        languageTag: languageTag,
        tokenWorker: tokenWorker,
      );
      final turns = prepared.chunks;
      final first = turns.first;
      final envelope = List<NativeSpeechTurn>.unmodifiable(
        turns.map(
          (turn) => NativeSpeechTurn(
            voiceId: turn.voiceId,
            text: turn.engineSpeakText,
            segmentIds: turn.segmentIds,
            startWord: turn.startWordIndex,
            endWord: turn.endWordIndex,
            bindingFingerprint: turn.expectedBinding.fingerprint,
            bindingRevision: turn.expectedBinding.bindingRevision,
            castId: turn.castId,
            routeId: turn.routeId,
            dialogueSpanId: turn.dialogueSpanId,
            directions: List.unmodifiable(
              turn.ttsSegments
                  .expand((s) => s.performanceIntents)
                  .map(
                    (i) => {
                      'annotationId': i.annotation.annotationId,
                      'segmentId': i.annotation.segmentId,
                      'startWord': i.annotation.startWord,
                      'endWord': i.annotation.endWord,
                      'source': i.annotation.source.name,
                      'confidence': i.annotation.confidence,
                      'delivery': i.annotation.deliveryIntent?.name,
                      'control': i.engineControl,
                    },
                  ),
            ),
          ),
        ),
      );
      return _PreparedPlannedChunk(
        nextSearchOffset: prepared.nextSearchOffset,
        chunk: _QueuedChunk(
          publicationRequest: request,
          chunkId: 'scene_${first.chunkId}',
          expectedBinding: first.expectedBinding,
          sceneTurns: envelope,
          synthesisIdentity: first.synthesisIdentity,
          synthesisRate: first.synthesisRate,
          generationOrder: first.generationOrder,
          segmentIds: spec.segmentIds,
          cacheKey: spec.cacheKey,
          voiceId: first.voiceId,
          boundaryClass: first.boundaryClass,
          documentId: first.documentId,
          normalizationVersion: first.normalizationVersion,
          text: spec.speakText,
          capabilityProfileId: first.capabilityProfileId,
          engineSpeakText: turns.map((t) => t.engineSpeakText).join('\n'),
          startOffset: first.startOffset,
          startWordIndex: first.startWordIndex,
          endWordIndex: turns.last.endWordIndex,
          tokens: List.unmodifiable(turns.expand((t) => t.tokens)),
          segmentRanges: List.unmodifiable(
            turns.expand((t) => t.segmentRanges),
          ),
          ttsSegments: spec.ttsSegments,
          translatedPronunciationArtifacts: List.unmodifiable(
            turns.expand((t) => t.translatedPronunciationArtifacts),
          ),
          translatedPayloadUnits: List.unmodifiable(
            turns.expand((t) => t.translatedPayloadUnits),
          ),
          missingFallbackWordCount: turns.fold(
            0,
            (n, t) => n + t.missingFallbackWordCount,
          ),
          wordBoundaries: _buildWordBoundaries(spec.speakText),
          finalPhonemeString: '',
          phonemeTraceLines: const [],
          routeId: null,
          castId: null,
          dialogueSpanId: null,
          fallbackRecoveryDepth: 0,
        ),
      );
    }
    final binding = _bindingForVoice(
      request.preparedResources ?? _preparedBindings,
      spec.voiceId,
    );
    final synthesisRate =
        request.planningContext?.realization.rate ?? _speechRate;
    final synthesisIdentity = _synthesisIdentity;
    final startOffset = _findChunkStartOffset(
      fullText: request.text,
      searchOffset: searchOffset,
      chunkText: spec.speakText,
    );
    final tokenization = await (tokenWorker ?? _playbackTokenizer!).prepare(
      spec,
      languageTag,
      capabilityOverride: _qualifiedCapability,
    );
    final translatedChunk = tokenization.translatedChunk!;
    return _PreparedPlannedChunk(
      chunk: _QueuedChunk(
        publicationRequest: request,
        chunkId: request.rangeSequence == 0
            ? spec.chunkId
            : 'range_${request.rangeSequence}_${spec.chunkId}',
        expectedBinding: binding,
        synthesisIdentity: synthesisIdentity,
        synthesisRate: synthesisRate,
        generationOrder: spec.startWordIndex + request.sourceWordOffset,
        segmentIds: spec.segmentIds,
        cacheKey: spec.cacheKey,
        voiceId: spec.voiceId,
        boundaryClass: spec.boundaryClass,
        documentId: request.documentId ?? 'unknown-document',
        normalizationVersion:
            request.normalizationVersion ?? _fallbackNormalizationVersion,
        text: spec.speakText,
        capabilityProfileId: translatedChunk.capabilityProfileId,
        engineSpeakText: translatedChunk.speakText,
        startOffset: startOffset,
        startWordIndex: spec.startWordIndex + request.sourceWordOffset,
        endWordIndex: spec.endWordIndex + request.sourceWordOffset,
        segmentRanges: _segmentRangesForChunk(spec, request.speechDocument)
            .map(
              (range) => _ChunkSegmentRange(
                segmentId: range.segmentId,
                startWordIndex: range.startWordIndex + request.sourceWordOffset,
                endWordIndex: range.endWordIndex + request.sourceWordOffset,
              ),
            )
            .toList(growable: false),
        ttsSegments: spec.ttsSegments,
        translatedPronunciationArtifacts:
            translatedChunk.pronunciationArtifacts,
        translatedPayloadUnits: translatedChunk.payloadUnits,
        missingFallbackWordCount: translatedChunk.missingFallbackWordCount,
        tokens: tokenization.tokens,
        wordBoundaries: _buildWordBoundaries(spec.speakText),
        finalPhonemeString: tokenization.finalPhonemeString,
        phonemeTraceLines: tokenization.phonemeTraceLines,
        routeId: spec.routeId,
        castId: spec.castId,
        dialogueSpanId: spec.dialogueSpanId,
        fallbackRecoveryDepth: 0,
      ),
      nextSearchOffset: _nextChunkSearchOffset(
        fullTextLength: request.text.length,
        startOffset: startOffset,
        chunkTextLength: spec.speakText.length,
      ),
    );
  }

  Future<_PreparedPlannedChunkWindow> _preparePlannedChunkWindow({
    required TtsSpeakRequest request,
    required List<ChunkSpec> specs,
    required int initialSearchOffset,
    required String languageTag,
    KokoroTokenizationWorker? tokenWorker,
  }) async {
    final chunks = <_QueuedChunk>[];
    var searchOffset = initialSearchOffset;
    for (final spec in specs) {
      final prepared = await _preparePlannedChunk(
        tokenWorker: tokenWorker,
        request: request,
        spec: spec,
        searchOffset: searchOffset,
        languageTag: languageTag,
      );
      chunks.add(prepared.chunk);
      searchOffset = prepared.nextSearchOffset;
    }
    return _PreparedPlannedChunkWindow(
      chunks: chunks,
      nextSearchOffset: searchOffset,
    );
  }

  Future<List<_QueuedChunk>> _buildChunksFromUnits(
    List<_ChunkUnit> units, {
    required String documentId,
    required String normalizationVersion,
    required int baseStartWordIndex,
    required String languageTag,
    required PreparedVoiceBinding binding,
    required String synthesisIdentity,
    required double synthesisRate,
    KokoroTokenizationWorker? tokenWorker,
  }) async {
    final chunks = <_QueuedChunk>[];
    final currentUnits = <_ChunkUnit>[];
    var runningWordIndex = baseStartWordIndex;

    Future<void> flushCurrent() async {
      if (currentUnits.isEmpty) {
        return;
      }
      final text = currentUnits.map((item) => item.text).join();
      final wordCount = _buildWordBoundaries(text).length;
      final tokenization = await _tokenizeSpeakText(
        text,
        languageTag,
        tokenWorker: tokenWorker,
      );
      chunks.add(
        _QueuedChunk(
          chunkId: 'chunk_${chunks.length}',
          expectedBinding: binding,
          synthesisIdentity: synthesisIdentity,
          synthesisRate: synthesisRate,
          generationOrder: chunks.length,
          segmentIds: <String>['chunk_${chunks.length}'],
          cacheKey: _fallbackCacheKey(
            text,
            engineId: _engineId,
            engineVersion: engineVersion,
            voiceId: binding.voiceId,
            rate: synthesisRate,
            normalizationVersion: normalizationVersion,
          ),
          voiceId: binding.voiceId,
          boundaryClass: chunks.isEmpty ? BreakClass.none : BreakClass.sentence,
          documentId: documentId,
          normalizationVersion: normalizationVersion,
          text: text,
          capabilityProfileId: 'kokoro:${Platform.operatingSystem}:legacy',
          engineSpeakText: text,
          startOffset: currentUnits.first.startOffset,
          startWordIndex: runningWordIndex,
          endWordIndex: runningWordIndex + wordCount,
          tokens: tokenization,
          segmentRanges: <_ChunkSegmentRange>[
            _ChunkSegmentRange(
              segmentId: 'chunk_${chunks.length}',
              startWordIndex: runningWordIndex,
              endWordIndex: runningWordIndex + wordCount,
            ),
          ],
          ttsSegments: <TtsArtifactSegment>[
            TtsArtifactSegment(
              segmentId: 'chunk_${chunks.length}',
              speakText: text,
              pronunciationArtifacts: const <RealizedPronunciationArtifact>[],
            ),
          ],
          translatedPronunciationArtifacts:
              const <KokoroTranslatedPronunciationArtifact>[],
          translatedPayloadUnits: const <KokoroEnginePayloadUnit>[],
          missingFallbackWordCount: wordCount,
          wordBoundaries: _buildWordBoundaries(text),
          finalPhonemeString: '',
          phonemeTraceLines: const <String>[],
          routeId: null,
          castId: null,
          dialogueSpanId: null,
          fallbackRecoveryDepth: 0,
        ),
      );
      runningWordIndex += wordCount;
      currentUnits.clear();
    }

    for (final unit in units) {
      currentUnits.add(unit);
      if (currentUnits.length >= _targetChunkWordCount) {
        await flushCurrent();
      }
    }
    await flushCurrent();

    return chunks;
  }

  Future<void> _resetPlaybackState() async {
    await _playbackReset.reset();
  }

  late final _playbackReset = KokoroPlaybackResetBarrier(
    _resetPlaybackStateInternal,
  );

  Future<void> _resetPlaybackStateInternal() async {
    _activePlaybackToken = null;
    await _audioQueueMutations.drained;
    final pins = _playbackPins.snapshot();
    _clearPlaybackStateFields();
    await _player.stop();
    await _player.clearAudioSources();
    _playbackPins.releaseSnapshot(pins);
    _emitActivity(const TtsPlaybackActivity.idle());
  }

  void _clearPlaybackStateFields() {
    _packetScenes.clear();
    _previousPacketTrailingSilence = null;
    _producedAudioCredit.clear();
    _activePlaybackToken = null;
    _currentChunkIndex = 0;
    _currentQueueBaseIndex = 0;
    _activeChunks = const <_PlaybackChunk>[];
    _lastProgressKey = null;
    _activeGenerationId = null;
    _renderedGenerationId = null;
    _signalBuffer();
    _activeDocumentId = null;
    _activeSessionId = null;
    _scenePublicationRequest = null;
    _scenePublicationBindings = const [];
    _firstPendingChunkId = null;
    _firstChunkCompleter = null;
    _pendingChunksById = <String, _QueuedChunk>{};
    _queuedAtByChunkId.clear();
    _expectedChunkCount = 0;
    _remainingPlannedChunkCount = 0;
    _waitingForUnderrunRecovery = false;
    _lastRecordedBufferPressure = TtsBufferPressure.none;
    _stagedReadyChunks.clear();
  }

  void _releasePlaybackPin(_PlaybackChunk chunk) =>
      _playbackPins.release(chunk.generationId, chunk.chunkId);

  Future<List<int>> _tokenizeSpeakText(
    String text,
    String languageTag, {
    KokoroTokenizationWorker? tokenWorker,
  }) async {
    return (await (tokenWorker ?? _playbackTokenizer!).tokenizeText(
      text,
      languageTag,
    )).tokens;
  }

  Future<void> _resumeAfterUnderrunIfPossible() async {
    if (!_waitingForUnderrunRecovery) {
      return;
    }

    final recoveryPlan = kokoroPlanForwardRecovery(_playbackQueueSnapshot());
    if (recoveryPlan.action !=
        KokoroForwardRecoveryAction.resumeFromNextBufferedChunk) {
      return;
    }

    final nextChunkIndex = recoveryPlan.nextChunkIndex!;
    final nextRelativeIndex = nextChunkIndex - _currentQueueBaseIndex;
    _waitingForUnderrunRecovery = false;
    _currentChunkIndex = nextChunkIndex;

    final recoveryToken = _activePlaybackToken;
    bool current() =>
        recoveryToken != null &&
        recoveryToken == _activePlaybackToken &&
        recoveryToken == _requestToken;
    await _player.setVolume(_volume);
    if (!current()) return;
    await _player.seek(Duration.zero, index: nextRelativeIndex);
    if (!current()) return;
    _prunePlayedHistory();
    _emitProgressForChunkWord(nextChunkIndex, 0, elapsedInChunk: Duration.zero);
    _emitActivity(
      _playbackActivityForPhase(
        TtsPlaybackPhase.playing,
        bufferedChunkCount: _activeChunks.length - nextChunkIndex,
        totalChunkCount: _expectedChunkCount,
      ),
    );
    // Play may settle only at natural EOF. Keep the producer free to admit
    // the following packet while this recovered interval is rendering.
    unawaited(
      _player.play().catchError((Object error, StackTrace stack) async {
        if (current()) {
          await _terminatePreparationFailure(
            'Audio playback recovery failed: $error',
          );
        }
      }),
    );
  }

  Future<void> _awaitStartupWarmup({required _PlaybackChunk firstChunk}) async {
    final deadline = DateTime.now().add(_startupWarmupMaxWait);
    while (_activeGenerationId != null && _activePlaybackToken == null) {
      if (_isStartupWarmEnough(firstChunk)) {
        return;
      }
      if (KokoroBufferAdmission().startupCapacityExhausted(
        audioLead: _preparedLead(),
        bufferedChunkCount: _startupBufferedChunks(firstChunk).length,
        pendingChunkCount: _pendingChunksById.length,
        remainingPlannedChunkCount: _remainingPlannedChunkCount,
        playerSpeed: _player.speed,
      )) {
        throw StateError(
          'The startup target requires more than 64 audio chunks.',
        );
      }
      if (DateTime.now().isAfter(deadline)) {
        _recordMetric(
          'startupWarmupTimedOut',
          chunkId: firstChunk.chunkId,
          voiceId: firstChunk.voiceId,
          value: <String, Object?>{
            'bufferedChunkCount': _startupBufferedChunks(firstChunk).length,
            'pendingChunkCount': _pendingChunksById.length,
            'remainingPlannedChunkCount': _remainingPlannedChunkCount,
          },
        );
        if (_usesMlx) {
          return; // Valid audio remains playable if inference is slow.
        }
        throw TimeoutException('Startup buffer target not reached.');
      }
      await Future<void>.delayed(_startupWarmupPollInterval);
    }
  }

  bool _isStartupWarmEnough(_PlaybackChunk firstChunk) {
    if (firstChunk.packetScene != null) {
      return _initialBufferedQueueLeadTime(
                _startupBufferedChunks(firstChunk),
              ) >=
              const Duration(milliseconds: 300) ||
          (_pendingChunksById.isEmpty && _remainingPlannedChunkCount == 0);
    }
    // A tiny opening turn can finish before the next complete WAV is ready.
    // Fish needs the same bounded startup lead as Voxtral. This wait is part
    // of measured launch-to-audio time, never a reset of the startup clock.
    if (_usesMlx && _engineId != 'voxtral_4b' && !isDramaEngine(_engineId)) {
      return true;
    }
    final startupBufferedChunks = _startupBufferedChunks(firstChunk);
    return kokoroIsStartupWarmEnough(
      bufferedChunkCount: startupBufferedChunks.length,
      bufferedLeadTime: _initialBufferedQueueLeadTime(startupBufferedChunks),
      pendingChunkCount: _pendingChunksById.length,
      remainingPlannedChunkCount: _remainingPlannedChunkCount,
      playerSpeed: _player.speed,
      singleChunkLeadTarget: isDramaEngine(_engineId)
          ? _nativePlaybackAdmission.low
          : kokoroTargetBufferedLeadTime,
    );
  }

  List<_PlaybackChunk> _startupBufferedChunks(_PlaybackChunk firstChunk) {
    final ordered = kokoroBuildInitialPlaybackQueue(
      firstChunk: firstChunk,
      stagedChunks: _stagedReadyChunks,
      chunkIdOf: (c) => c.chunkId,
      startWordIndexOf: (c) => c.startWordIndex,
      startOffsetOf: (c) => c.startOffset,
    );
    final contiguous = <_PlaybackChunk>[firstChunk];
    var end = firstChunk.endWordIndex;
    for (final chunk in ordered.skip(1)) {
      if (chunk.startWordIndex != end &&
          !(chunk.packetScene != null &&
              chunk.sourceSceneId == contiguous.last.sourceSceneId)) {
        break;
      }
      contiguous.add(chunk);
      end = chunk.endWordIndex;
    }
    return contiguous;
  }

  void _stageReadyChunk(_PlaybackChunk playbackChunk) {
    final existingIndex = _stagedReadyChunks.indexWhere(
      (chunk) => chunk.chunkId == playbackChunk.chunkId,
    );
    if (existingIndex >= 0) {
      _stagedReadyChunks[existingIndex] = playbackChunk;
    } else {
      _stagedReadyChunks.add(playbackChunk);
    }
    _stagedReadyChunks.sort(_comparePlaybackChunkOrder);
    _signalBuffer();
  }

  List<_PlaybackChunk> _drainStagedReadyChunks() {
    if (_stagedReadyChunks.isEmpty) {
      return const <_PlaybackChunk>[];
    }
    final drained = List<_PlaybackChunk>.from(_stagedReadyChunks);
    _stagedReadyChunks.clear();
    return drained;
  }

  Future<void> _flushStagedReadyChunksToActiveQueue({
    required String generationId,
  }) async {
    final stagedChunks = _drainStagedReadyChunks();
    for (final chunk in stagedChunks) {
      await _appendReadyChunkToActiveQueue(chunk, generationId: generationId);
    }
  }

  List<AudioSource> _queueAudioSources(List<_PlaybackChunk> chunks) => [
    for (var index = 0; index < chunks.length; index++)
      _queueAudioSource(chunks[index], index == 0 ? null : chunks[index - 1]),
  ];

  AudioSource _queueAudioSource(
    _PlaybackChunk chunk,
    _PlaybackChunk? previous,
  ) {
    final placement = chunk.packetPlacement;
    if (placement == null) return AudioSource.file(chunk.filePath);
    final span = placement.output;
    if (identical(previous?.packetScene, chunk.packetScene)) {
      if (previous?.packetPlacement?.output.isImmediatelyBefore(span) != true) {
        throw StateError(
          'Non-contiguous playback placement for ${chunk.chunkId}.',
        );
      }
    } else if (span.start != 0) {
      throw StateError(
        'Missing initial playback placement for ${chunk.chunkId}.',
      );
    }
    if (!_player.readAloudFiniteLocalWavQueue) {
      return AudioSource.file(chunk.filePath);
    }
    final source = placement.asset!.frames;
    return ReadAloudPcmPacketAudioSource(
      chunk.filePath,
      sampleRate: source.sampleRate,
      frameCount: source.frameCount,
    );
  }

  Future<void> _appendReadyChunkToActiveQueue(
    _PlaybackChunk playbackChunk, {
    required String? generationId,
  }) async {
    await _mutateAudioQueue(() async {
      if (generationId != _activeGenerationId) {
        _releasePlaybackPin(playbackChunk);
        return;
      }
      if (_activePlaybackToken == null) {
        _stageReadyChunk(playbackChunk);
        return;
      }
      if (_activeChunks.any(
        (chunk) => chunk.chunkId == playbackChunk.chunkId,
      )) {
        return;
      }

      final sameScene =
          _activeChunks.isNotEmpty &&
          playbackChunk.packetScene != null &&
          _activeChunks.last.sourceSceneId == playbackChunk.sourceSceneId;
      if (!sameScene && playbackChunk.startWordIndex != _nextReadyWord) {
        _stageReadyChunk(playbackChunk);
        return;
      }
      final insertIndex = sameScene
          ? _activeChunks.length
          : kokoroPlaybackInsertIndex<_PlaybackChunk>(
              activeChunks: _activeChunks,
              incomingChunk: playbackChunk,
              chunkIdOf: (chunk) => chunk.chunkId,
              startWordIndexOf: (chunk) => chunk.startWordIndex,
              startOffsetOf: (chunk) => chunk.startOffset,
            );
      if (insertIndex <= _currentChunkIndex) {
        _recordMetric(
          'lateChunkDiscarded',
          chunkId: playbackChunk.chunkId,
          voiceId: playbackChunk.voiceId,
          value: <String, Object?>{
            'insertIndex': insertIndex,
            'currentChunkIndex': _currentChunkIndex,
            'startWordIndex': playbackChunk.startWordIndex,
          },
        );
        _releasePlaybackPin(playbackChunk);
        return;
      }

      final previousActiveChunkCount = _activeChunks.length;
      final source = _queueAudioSource(
        playbackChunk,
        insertIndex == 0 ? null : _activeChunks[insertIndex - 1],
      );
      _activeChunks = List<_PlaybackChunk>.from(_activeChunks)
        ..insert(insertIndex, playbackChunk);
      _producedAudioCredit.published([playbackChunk.chunkId]);
      final relativeInsertIndex = insertIndex - _currentQueueBaseIndex;
      if (relativeInsertIndex >= previousActiveChunkCount) {
        await _player.addAudioSource(source);
      } else {
        await _player.insertAudioSource(relativeInsertIndex, source);
      }
      _nextReadyWord = playbackChunk.endWordIndex;
      _signalBuffer();
      _recordMetric(
        'prefetchLeadTimeMs',
        chunkId: playbackChunk.chunkId,
        voiceId: playbackChunk.voiceId,
        value: <String, Object?>{
          'leadTimeMs': _playableBufferedLeadTime().inMilliseconds,
          'pcmLeadTimeMs': _bufferedLeadTime().inMilliseconds,
          'playerSpeed': _player.speed,
          'insertIndex': insertIndex,
          'activeChunkCount': _activeChunks.length,
        },
      );
      _emitActivity(
        _playbackActivityForPhase(
          TtsPlaybackPhase.playing,
          bufferedChunkCount: _activeChunks.length,
          totalChunkCount: _expectedChunkCount,
        ),
      );
    });
  }

  Future<void> _discardFutureBufferedChunksFromStartWordIndex(
    int replacementStartWordIndex,
  ) async {
    await _mutateAudioQueue(() async {
      final pruneIndex = kokoroFirstFutureReplacementIndex<_PlaybackChunk>(
        activeChunks: _activeChunks,
        currentChunkIndex: _currentChunkIndex,
        replacementStartWordIndex: replacementStartWordIndex,
        startWordIndexOf: (chunk) => chunk.startWordIndex,
      );
      if (pruneIndex == null) {
        return;
      }

      final prunedChunks = _activeChunks.sublist(pruneIndex);
      _nextReadyWord = prunedChunks.first.startWordIndex;
      _activeChunks = List<_PlaybackChunk>.from(_activeChunks.take(pruneIndex));
      if (_activePlaybackToken != null) {
        final startRelativeIndex = pruneIndex - _currentQueueBaseIndex;
        final endRelativeIndex = startRelativeIndex + prunedChunks.length;
        await _player.removeAudioSourceRange(
          startRelativeIndex,
          endRelativeIndex,
        );
      }
      for (final chunk in prunedChunks) {
        _releasePlaybackPin(chunk);
      }

      _recordMetric(
        'futureBufferedChunksPruned',
        value: <String, Object?>{
          'replacementStartWordIndex': replacementStartWordIndex,
          'pruneIndex': pruneIndex,
          'prunedChunkIds': prunedChunks
              .map((chunk) => chunk.chunkId)
              .toList(growable: false),
        },
      );
    });
  }

  KokoroPlaybackQueueSnapshot _playbackQueueSnapshot() {
    return KokoroPlaybackQueueSnapshot(
      activeChunkCount: _activeChunks.length,
      currentChunkIndex: _currentChunkIndex,
      currentQueueBaseIndex: _currentQueueBaseIndex,
      pendingChunkCount:
          _pendingChunksById.length +
          _packetScenes.values.where((s) => s.completion == null).length,
      remainingPlannedChunkCount: _remainingPlannedChunkCount,
      playerRelativeIndex: _player.currentIndex,
    );
  }

  Duration _bufferedLeadTime() {
    if (_activeChunks.isEmpty) {
      return Duration.zero;
    }

    final clampedIndex = _currentChunkIndex.clamp(0, _activeChunks.length - 1);
    final currentChunk = _activeChunks[clampedIndex];
    final currentPosition = _player.position;
    var leadTime = currentChunk.duration - currentPosition;
    if (leadTime.isNegative) {
      leadTime = Duration.zero;
    }

    for (
      var index = clampedIndex + 1;
      index < _activeChunks.length;
      index += 1
    ) {
      leadTime += _activeChunks[index].duration;
    }
    return leadTime;
  }

  Duration _playableBufferedLeadTime() =>
      kokoroPlayableLead(_bufferedLeadTime(), playerSpeed: _player.speed);

  void _recordMetric(
    String metric, {
    String? chunkId,
    String? voiceId,
    Object? value,
  }) {
    final documentId = _activeDocumentId;
    final sessionId = _activeSessionId;
    if (documentId == null || sessionId == null) {
      return;
    }

    _instrumentation.recordMetric(
      metric: metric,
      documentId: documentId,
      sessionId: sessionId,
      voiceId: voiceId ?? _selectedVoiceId,
      engineId: _engineId,
      chunkId: chunkId,
      value: value,
    );
  }

  @override
  void dispose() {
    _initializationClosed = true;
    _onVoiceLibraryChanged = null;
    unawaited(stop());
    unawaited(_playerStateSubscription?.cancel());
    unawaited(_positionSubscription?.cancel());
    unawaited(_currentIndexSubscription?.cancel());
    unawaited(_runtimeEventSubscription?.cancel());
    unawaited(shutdownResources().whenComplete(_player.dispose));
  }

  void _emitActivity(TtsPlaybackActivity activity) {
    _onActivity?.call(activity);
  }

  TtsPlaybackActivity _playbackActivityForPhase(
    TtsPlaybackPhase phase, {
    int bufferedChunkCount = 0,
    int totalChunkCount = 0,
    Duration? bufferedLead,
  }) {
    final leadTime = phase == TtsPlaybackPhase.idle
        ? Duration.zero
        : kokoroPlayableLead(
            bufferedLead ?? _preparedLead(),
            playerSpeed: _player.speed,
          );
    final pressure = phase == TtsPlaybackPhase.idle
        ? TtsBufferPressure.none
        : leadTime <= kokoroCriticalBufferedLeadTime
        ? TtsBufferPressure.critical
        : leadTime <= _nativePlaybackAdmission.low
        ? TtsBufferPressure.lowWater
        : TtsBufferPressure.healthy;

    if (phase != TtsPlaybackPhase.idle &&
        pressure != _lastRecordedBufferPressure) {
      _recordMetric(
        'bufferPressureState',
        value: <String, Object?>{
          'state': pressure.name,
          'leadTimeMs': leadTime.inMilliseconds,
          'targetLeadTimeMs': _nativePlaybackAdmission.high.inMilliseconds,
          'lowWaterLeadTimeMs': _nativePlaybackAdmission.low.inMilliseconds,
          'criticalLeadTimeMs': kokoroCriticalBufferedLeadTime.inMilliseconds,
        },
      );
      _lastRecordedBufferPressure = pressure;
    } else if (phase == TtsPlaybackPhase.idle) {
      _lastRecordedBufferPressure = TtsBufferPressure.none;
    }

    return TtsPlaybackActivity(
      phase: phase,
      bufferedChunkCount: bufferedChunkCount,
      totalChunkCount: totalChunkCount,
      bufferPressure: pressure,
      bufferedLeadTime: leadTime,
    );
  }

  Future<SpeechWorkerResourceOwner> _createWorkerProcessor(
    RootIsolateToken rootIsolateToken,
  ) async {
    if (_usesMlx) {
      return MlxSpeechWorkerChunkProcessor(
        engineId: _engineId,
        modelPath: _mlxModelPath,
        pythonPath: _mlxPythonPath,
        quantizationBits: _mlxQuantizationBits,
        artifactStore: _mlxArtifactStore,
        onStatus: (message) => _onStatus?.call(message),
        onResourceProgress: (progress) => _onResourceProgress?.call(progress),
      );
    }
    final assets = _assets;
    if (assets == null ||
        assets.modelPath == null ||
        assets.voicesDirectory == null) {
      throw StateError('Kokoro assets are not ready.');
    }

    final supportDirectory = await getApplicationSupportDirectory();
    return KokoroSpeechWorkerChunkProcessor(
      rootIsolateToken: rootIsolateToken,
      modelPath: assets.modelPath!,
      voicesDirectory: assets.voicesDirectory!,
      generatedAudioDirectory:
          '${supportDirectory.path}${Platform.pathSeparator}generated-audio',
      engineId: _engineId,
      engineVersion: engineVersion,
    );
  }

  void _recordPronunciationTrace(_QueuedChunk chunk) {
    var directCount = 0;
    var approximatedCount = 0;
    var deferredCount = 0;
    for (final artifact in chunk.translatedPronunciationArtifacts) {
      switch (artifact.translationOutcome) {
        case KokoroPronunciationTranslationOutcome.direct:
          directCount += 1;
        case KokoroPronunciationTranslationOutcome.approximated:
          approximatedCount += 1;
        case KokoroPronunciationTranslationOutcome.deferred:
          deferredCount += 1;
      }
    }
    _recordMetric(
      'pronunciationTranslationTrace',
      chunkId: chunk.chunkId,
      voiceId: chunk.voiceId,
      value: <String, Object?>{
        'routeId': chunk.routeId,
        'castId': chunk.castId,
        'dialogueSpanId': chunk.dialogueSpanId,
        'routedVoiceId': chunk.voiceId,
        'capabilityProfileId': chunk.capabilityProfileId,
        'segmentIds': chunk.segmentIds,
        'engineSpeakText': chunk.engineSpeakText,
        'sceneTurns': chunk.sceneTurns.map((t) => t.toMap()).toList(),
        'missingFallbackWordCount': chunk.missingFallbackWordCount,
        'artifactCount': chunk.translatedPronunciationArtifacts.length,
        'directCount': directCount,
        'approximatedCount': approximatedCount,
        'deferredCount': deferredCount,
        'artifacts': chunk.translatedPronunciationArtifacts
            .map((artifact) => artifact.toMap())
            .toList(growable: false),
      },
    );
    _debugTraceSession?.appendLines(<String>[
      '',
      '=== chunk ${chunk.chunkId} ===',
      'routeId: ${chunk.routeId ?? 'none'}',
      'castId: ${chunk.castId ?? 'none'}',
      'dialogueSpanId: ${chunk.dialogueSpanId ?? 'none'}',
      'routedVoiceId: ${chunk.voiceId}',
      'text: ${jsonEncode(chunk.text)}',
      'engineSpeakText: ${jsonEncode(chunk.engineSpeakText)}',
      'finalPhonemes: ${jsonEncode(chunk.finalPhonemeString)}',
      'payloadUnits: ${jsonEncode(chunk.translatedPayloadUnits.map((unit) => unit.toMap()).toList(growable: false))}',
      'artifacts: ${jsonEncode(chunk.translatedPronunciationArtifacts.map((artifact) => artifact.toMap()).toList(growable: false))}',
      'tokenCount: ${chunk.tokens.length}',
      ...chunk.phonemeTraceLines.map((line) => 'trace: $line'),
    ]);
  }

  Future<void> _startDebugTraceSession({required String sessionId}) async {
    try {
      final session = await TtsDebugTraceSession.create(
        voiceId: _selectedVoiceId,
        sessionId: sessionId,
      );
      session.onUpdated = _onDebugTrace;
      _debugTraceSession = session;
      _onDebugTrace?.call(session.snapshot());
    } catch (_) {
      // Debug trace capture is best-effort and should not block synthesis.
    }
  }
}

class _QueuedChunk {
  const _QueuedChunk({
    this.publicationRequest,
    this.sceneTurns = const <NativeSpeechTurn>[],
    required this.chunkId,
    required this.expectedBinding,
    required this.synthesisIdentity,
    required this.synthesisRate,
    required this.generationOrder,
    required this.segmentIds,
    required this.cacheKey,
    required this.voiceId,
    required this.boundaryClass,
    required this.documentId,
    required this.normalizationVersion,
    required this.text,
    required this.capabilityProfileId,
    required this.engineSpeakText,
    required this.startOffset,
    required this.startWordIndex,
    required this.endWordIndex,
    required this.tokens,
    required this.segmentRanges,
    required this.ttsSegments,
    required this.translatedPronunciationArtifacts,
    required this.translatedPayloadUnits,
    required this.missingFallbackWordCount,
    required this.wordBoundaries,
    required this.finalPhonemeString,
    required this.phonemeTraceLines,
    required this.routeId,
    required this.castId,
    required this.dialogueSpanId,
    required this.fallbackRecoveryDepth,
  });

  final List<NativeSpeechTurn> sceneTurns;
  final TtsSpeakRequest? publicationRequest;
  final String chunkId;
  final PreparedVoiceBinding expectedBinding;
  final String synthesisIdentity;
  final double synthesisRate;
  final int generationOrder;
  final List<String> segmentIds;
  final String cacheKey;
  final String voiceId;
  final BreakClass boundaryClass;
  final String documentId;
  final String normalizationVersion;
  final String text;
  final String capabilityProfileId;
  final String engineSpeakText;
  final int startOffset;
  final int startWordIndex;
  final int endWordIndex;
  final List<int> tokens;
  final List<_ChunkSegmentRange> segmentRanges;
  final List<TtsArtifactSegment> ttsSegments;
  final List<KokoroTranslatedPronunciationArtifact>
  translatedPronunciationArtifacts;
  final List<KokoroEnginePayloadUnit> translatedPayloadUnits;
  final int missingFallbackWordCount;
  final List<_WordBoundary> wordBoundaries;
  final String finalPhonemeString;
  final List<String> phonemeTraceLines;
  final String? routeId;
  final String? castId;
  final String? dialogueSpanId;
  final int fallbackRecoveryDepth;

  _QueuedChunk copyWith({
    String? chunkId,
    int? generationOrder,
    BreakClass? boundaryClass,
  }) {
    return _QueuedChunk(
      publicationRequest: publicationRequest,
      sceneTurns: sceneTurns,
      chunkId: chunkId ?? this.chunkId,
      expectedBinding: expectedBinding,
      synthesisIdentity: synthesisIdentity,
      synthesisRate: synthesisRate,
      generationOrder: generationOrder ?? this.generationOrder,
      segmentIds: segmentIds,
      cacheKey: cacheKey,
      voiceId: voiceId,
      boundaryClass: boundaryClass ?? this.boundaryClass,
      documentId: documentId,
      normalizationVersion: normalizationVersion,
      text: text,
      capabilityProfileId: capabilityProfileId,
      engineSpeakText: engineSpeakText,
      startOffset: startOffset,
      startWordIndex: startWordIndex,
      endWordIndex: endWordIndex,
      tokens: tokens,
      segmentRanges: segmentRanges,
      ttsSegments: ttsSegments,
      translatedPronunciationArtifacts: translatedPronunciationArtifacts,
      translatedPayloadUnits: translatedPayloadUnits,
      missingFallbackWordCount: missingFallbackWordCount,
      wordBoundaries: wordBoundaries,
      finalPhonemeString: finalPhonemeString,
      phonemeTraceLines: phonemeTraceLines,
      routeId: routeId,
      castId: castId,
      dialogueSpanId: dialogueSpanId,
      fallbackRecoveryDepth: fallbackRecoveryDepth,
    );
  }

  SpeechRuntimeChunkPayload toRuntimeChunk({
    required double rate,
    required String languageTag,
    required bool isInitialChunk,
    required bool isResumedChunk,
  }) {
    return SpeechRuntimeChunkPayload(
      sceneTurns: sceneTurns,
      chunkId: chunkId,
      expectedBindingFingerprint: expectedBinding.fingerprint,
      expectedBindingRevision: expectedBinding.bindingRevision,
      synthesisIdentity: synthesisIdentity,
      segmentIds: segmentIds,
      cacheKey: runtimeCacheKey(
        isInitialChunk: isInitialChunk,
        isResumedChunk: isResumedChunk,
      ),
      boundaryClass: boundaryClass,
      documentId: documentId,
      normalizationVersion: normalizationVersion,
      capabilityProfileId: capabilityProfileId,
      speakText: engineSpeakText,
      tokens: tokens,
      languageTag: languageTag,
      voiceId: voiceId,
      rate: synthesisRate,
      isInitialChunk: isInitialChunk,
      isResumedChunk: isResumedChunk,
      routeId: routeId,
      castId: castId,
      dialogueSpanId: dialogueSpanId,
      pronunciationArtifacts: translatedPronunciationArtifacts
          .map((artifact) => artifact.toMap())
          .toList(growable: false),
      missingFallbackWordCount: missingFallbackWordCount,
    );
  }

  String runtimeCacheKey({
    required bool isInitialChunk,
    required bool isResumedChunk,
  }) {
    return [
      cacheKey,
      _runtimeTranslationSignature(
        capabilityProfileId: capabilityProfileId,
        speakText: engineSpeakText,
        pronunciationArtifacts: translatedPronunciationArtifacts,
        payloadUnits: translatedPayloadUnits,
        missingFallbackWordCount: missingFallbackWordCount,
        finalPhonemeString: finalPhonemeString,
      ),
      boundaryClass.name,
      isInitialChunk ? (isResumedChunk ? 'resumed' : 'initial') : 'continued',
    ].join(':');
  }
}

List<ExportedPronunciationArtifact> _exportPronunciationArtifacts(
  List<KokoroTranslatedPronunciationArtifact> artifacts,
) {
  return artifacts
      .map(
        (artifact) => ExportedPronunciationArtifact(
          artifactId: artifact.artifactId,
          segmentId: artifact.segmentId,
          startWord: artifact.startWord,
          endWord: artifact.endWord,
          resolutionClass: artifact.resolutionClass,
          translationIntent: artifact.translationIntent,
          translationOutcome: artifact.translationOutcome.name,
          representationType: artifact.representationType,
          representationValue: artifact.representationValue,
          diagnosticCodes: artifact.diagnosticCodes,
        ),
      )
      .toList(growable: false);
}

class _PlaybackChunk {
  const _PlaybackChunk({
    this.sceneTurns = const <NativeSpeechTurn>[],
    required this.chunkId,
    required this.generationId,
    required this.boundaryClass,
    required this.documentId,
    required this.segmentIds,
    required this.segmentRanges,
    required this.startWordIndex,
    required this.endWordIndex,
    required this.startOffset,
    required this.wordBoundaries,
    required this.duration,
    required this.filePath,
    required this.leadingSilence,
    required this.trailingSilence,
    required this.voiceId,
    required this.rate,
    required this.routeId,
    required this.castId,
    required this.dialogueSpanId,
    this.packetScene,
    this.packetPlacement,
    this.packetFrameStart = 0,
    this.packetIndex = -1,
    this.sourceSceneIdOverride,
  });

  final List<NativeSpeechTurn> sceneTurns;
  final String chunkId;
  final String generationId;
  final BreakClass boundaryClass;
  final String documentId;
  final List<String> segmentIds;
  final List<_ChunkSegmentRange> segmentRanges;
  final int startWordIndex;
  final int endWordIndex;
  final int startOffset;
  final List<_WordBoundary> wordBoundaries;
  final Duration duration;
  final String filePath;
  final Duration leadingSilence;
  final Duration trailingSilence;
  final String voiceId;
  final double rate;
  final String? routeId;
  final String? castId;
  final String? dialogueSpanId;
  final _PacketScene? packetScene;
  final AudioPlacement? packetPlacement;
  final int packetFrameStart;
  final int packetIndex;
  final String? sourceSceneIdOverride;
  String get sourceSceneId =>
      packetScene?.sceneId ?? sourceSceneIdOverride ?? chunkId;

  _PlaybackChunk packetCopy(
    SpeechAudioPacket packet,
    _PacketScene scene,
    String path,
    int trimmedFrames,
  ) {
    final id =
        '$chunkId:packet:${packet.packetIndex.toString().padLeft(4, '0')}';
    final frames = packet.frameCount - trimmedFrames;
    final start = packet.frameStart + trimmedFrames - scene.onsetTrimFrames!;
    final placement = AudioPlacement.asset(
      output: AudioFrameInterval(
        start: start,
        end: start + frames,
        sampleRate: packet.sampleRate,
      ),
      asset: AudioAssetSlice(
        assetId: id,
        frames: AudioFrameInterval(
          start: 0,
          end: frames,
          sampleRate: packet.sampleRate,
        ),
      ),
    );
    return _PlaybackChunk(
      chunkId: id,
      generationId: generationId,
      boundaryClass: boundaryClass,
      documentId: documentId,
      sceneTurns: sceneTurns,
      segmentIds: segmentIds,
      segmentRanges: segmentRanges,
      startWordIndex: startWordIndex,
      endWordIndex: endWordIndex,
      startOffset: startOffset,
      wordBoundaries: wordBoundaries,
      duration: Duration(
        microseconds:
            frames * Duration.microsecondsPerSecond ~/ packet.sampleRate,
      ),
      filePath: path,
      leadingSilence: Duration.zero,
      trailingSilence: Duration.zero,
      voiceId: voiceId,
      rate: rate,
      routeId: routeId,
      castId: castId,
      dialogueSpanId: dialogueSpanId,
      packetScene: scene,
      packetPlacement: placement,
      packetFrameStart: packet.frameStart + trimmedFrames,
      packetIndex: packet.packetIndex,
    );
  }

  _ChunkSegmentRange? segmentRangeForWordIndex(int absoluteWordIndex) {
    for (final range in segmentRanges) {
      if (absoluteWordIndex >= range.startWordIndex &&
          absoluteWordIndex < range.endWordIndex) {
        return range;
      }
    }
    return segmentRanges.isEmpty ? null : segmentRanges.last;
  }
}

class _PacketScene {
  _PacketScene({
    required this.sceneId,
    required this.sessionId,
    required this.generationId,
    required this.sampleRate,
  });
  final String sceneId;
  final String sessionId;
  final String generationId;
  final int sampleRate;
  var packetCount = 0;
  var frameCount = 0;
  var leadingFrames = 0;
  int? onsetTrimFrames;
  var lastWordIndex = 0;
  final leadingPackets = <SpeechAudioPacket>[];
  TtsRenderedSceneCompletion? completion;
  _PlaybackChunk? parent;
  void admit(SpeechAudioPacket packet) {
    if (completion != null ||
        packet.chunkId != sceneId ||
        packet.sessionId != sessionId ||
        packet.generationId != generationId ||
        packet.sampleRate != sampleRate ||
        packet.packetIndex != packetCount ||
        packet.frameStart != frameCount) {
      throw StateError('Non-contiguous or mismatched packet for $sceneId.');
    }
    packetCount++;
    frameCount = packet.frameEnd;
  }
}

int _packetLeadingFrames(Map<String, Object?> values) {
  final packet = SpeechAudioPacket.fromMap(values);
  final bytes = File(packet.audioPath).readAsBytesSync();
  final wav = AudioArtifactStore.validateWav(bytes);
  if (wav.sampleRate != packet.sampleRate ||
      bytes.length != 44 + packet.frameCount * 2) {
    throw const FormatException(
      'Packet WAV does not match declared frame coverage.',
    );
  }
  final pcm = ByteData.sublistView(bytes, 44);
  var leading = 0;
  while (leading < packet.frameCount &&
      SynthesisBoundaryPolicy.isSilentSample(
        pcm.getInt16(leading * 2, Endian.little),
      )) {
    leading++;
  }
  return leading;
}

String _trimPacketWav(Map<String, Object?> values) {
  final path = values['path']! as String;
  final trim = values['trim']! as int;
  final bytes = File(path).readAsBytesSync();
  AudioArtifactStore.validateWav(bytes);
  final header = Uint8List.fromList(bytes.sublist(0, 44));
  final data = bytes.sublist(44 + trim * 2);
  ByteData.sublistView(header)
    ..setUint32(4, 36 + data.length, Endian.little)
    ..setUint32(40, data.length, Endian.little);
  final target = '$path.onset-$trim.wav';
  File(target).writeAsBytesSync(
    (BytesBuilder(copy: false)
          ..add(header)
          ..add(data))
        .takeBytes(),
    flush: true,
  );
  return target;
}

int _comparePlaybackChunkOrder(_PlaybackChunk left, _PlaybackChunk right) {
  final startWordComparison = left.startWordIndex.compareTo(
    right.startWordIndex,
  );
  if (startWordComparison != 0) {
    return startWordComparison;
  }
  final startOffsetComparison = left.startOffset.compareTo(right.startOffset);
  if (startOffsetComparison != 0) {
    return startOffsetComparison;
  }
  return left.chunkId.compareTo(right.chunkId);
}

Duration _initialBufferedQueueLeadTime(List<_PlaybackChunk> chunks) {
  if (chunks.isEmpty) {
    return Duration.zero;
  }
  return chunks.fold(Duration.zero, (total, chunk) => total + chunk.duration);
}

class _ChunkUnit {
  const _ChunkUnit({required this.text, required this.startOffset});

  final String text;
  final int startOffset;
}

class _PreparedPlannedChunk {
  const _PreparedPlannedChunk({
    required this.chunk,
    required this.nextSearchOffset,
  });

  final _QueuedChunk chunk;
  final int nextSearchOffset;
}

class _PreparedPlannedChunkWindow {
  const _PreparedPlannedChunkWindow({
    required this.chunks,
    required this.nextSearchOffset,
  });

  final List<_QueuedChunk> chunks;
  final int nextSearchOffset;
}

class _WordBoundary {
  const _WordBoundary({
    required this.start,
    required this.end,
    required this.word,
  });

  final int start;
  final int end;
  final String word;
}

class _ChunkSegmentRange {
  const _ChunkSegmentRange({
    required this.segmentId,
    required this.startWordIndex,
    required this.endWordIndex,
  });

  final String segmentId;
  final int startWordIndex;
  final int endWordIndex;
}

List<_ChunkSegmentRange> _segmentRangesForChunk(
  ChunkSpec spec,
  SpeechDocument? speechDocument,
) {
  if (spec.segmentWordRanges.isNotEmpty) {
    return [
      for (final range in spec.segmentWordRanges)
        _ChunkSegmentRange(
          segmentId: range.segmentId,
          startWordIndex: range.startWord,
          endWordIndex: range.endWord,
        ),
    ];
  }
  if (speechDocument == null) {
    return <_ChunkSegmentRange>[
      _ChunkSegmentRange(
        segmentId: _firstOrNull(spec.segmentIds) ?? spec.chunkId,
        startWordIndex: spec.startWordIndex,
        endWordIndex: spec.endWordIndex,
      ),
    ];
  }

  final ranges = <_ChunkSegmentRange>[];
  var running = spec.startWordIndex;
  for (final segmentId in spec.segmentIds) {
    final segmentIndex = speechDocument.segmentIndexById[segmentId];
    if (segmentIndex == null) {
      return <_ChunkSegmentRange>[
        _ChunkSegmentRange(
          segmentId: _firstOrNull(spec.segmentIds) ?? spec.chunkId,
          startWordIndex: spec.startWordIndex,
          endWordIndex: spec.endWordIndex,
        ),
      ];
    }
    final segment = speechDocument.segments[segmentIndex];
    ranges.add(
      _ChunkSegmentRange(
        segmentId: segment.segmentId,
        startWordIndex: running,
        endWordIndex: running + segment.wordCount,
      ),
    );
    running += segment.wordCount;
  }
  return ranges;
}

List<_ChunkSegmentRange> _sliceSegmentRanges({
  required List<_ChunkSegmentRange> segmentRanges,
  required int startWordIndex,
  required int endWordIndex,
}) {
  final slicedRanges = <_ChunkSegmentRange>[];
  for (final range in segmentRanges) {
    final overlapStart = startWordIndex > range.startWordIndex
        ? startWordIndex
        : range.startWordIndex;
    final overlapEnd = endWordIndex < range.endWordIndex
        ? endWordIndex
        : range.endWordIndex;
    if (overlapStart >= overlapEnd) {
      continue;
    }
    slicedRanges.add(
      _ChunkSegmentRange(
        segmentId: range.segmentId,
        startWordIndex: overlapStart,
        endWordIndex: overlapEnd,
      ),
    );
  }

  if (slicedRanges.isNotEmpty) {
    return slicedRanges;
  }

  final fallbackSegmentId = segmentRanges.isEmpty
      ? 'recovered_segment'
      : segmentRanges.first.segmentId;
  return <_ChunkSegmentRange>[
    _ChunkSegmentRange(
      segmentId: fallbackSegmentId,
      startWordIndex: startWordIndex,
      endWordIndex: endWordIndex,
    ),
  ];
}

T? _firstOrNull<T>(List<T> values) {
  if (values.isEmpty) {
    return null;
  }
  return values.first;
}

int _findChunkStartOffset({
  required String fullText,
  required int searchOffset,
  required String chunkText,
}) {
  final safeSearchOffset = searchOffset.clamp(0, fullText.length).toInt();
  final index = fullText.indexOf(chunkText, safeSearchOffset);
  if (index >= 0) {
    return index;
  }
  final fallbackIndex = fullText.indexOf(chunkText);
  return fallbackIndex >= 0 ? fallbackIndex : safeSearchOffset;
}

int _nextChunkSearchOffset({
  required int fullTextLength,
  required int startOffset,
  required int chunkTextLength,
}) {
  final rawNextOffset = startOffset + chunkTextLength;
  return rawNextOffset.clamp(0, fullTextLength).toInt();
}

String _fallbackCacheKey(
  String speakText, {
  required String engineId,
  required String engineVersion,
  required String voiceId,
  required double rate,
  required String normalizationVersion,
}) {
  final speakHash = crypto.sha256.convert(utf8.encode(speakText)).toString();
  return [
    engineId,
    engineVersion,
    voiceId,
    rate.toString(),
    normalizationVersion,
    speakHash,
  ].join(':');
}

String _runtimeTranslationSignature({
  required String capabilityProfileId,
  required String speakText,
  required List<KokoroTranslatedPronunciationArtifact> pronunciationArtifacts,
  required List<KokoroEnginePayloadUnit> payloadUnits,
  required int missingFallbackWordCount,
  required String finalPhonemeString,
}) {
  final signaturePayload = jsonEncode(<String, Object?>{
    'capabilityProfileId': capabilityProfileId,
    'speakText': speakText,
    'missingFallbackWordCount': missingFallbackWordCount,
    'finalPhonemeString': finalPhonemeString,
    'payloadUnits': payloadUnits
        .map((payloadUnit) => payloadUnit.toMap())
        .toList(growable: false),
    'pronunciationArtifacts': pronunciationArtifacts
        .map((artifact) => artifact.toMap())
        .toList(growable: false),
  });
  return crypto.sha256.convert(utf8.encode(signaturePayload)).toString();
}

List<_WordBoundary> _buildWordBoundaries(String text) {
  return RegExp(r'\S+')
      .allMatches(text)
      .map(
        (match) => _WordBoundary(
          start: match.start,
          end: match.end,
          word: text.substring(match.start, match.end),
        ),
      )
      .toList(growable: false);
}

PreparedVoiceBinding _bindingForVoice(
  List<PreparedVoiceBinding> bindings,
  String voiceId,
) => bindings.firstWhere(
  (binding) => binding.voiceId == voiceId,
  orElse: () => throw StateError('No captured prepared binding for $voiceId'),
);

String _tokenizerContentDigest(List<String> sources) =>
    crypto.sha256.convert(utf8.encode(jsonEncode(sources))).toString();
