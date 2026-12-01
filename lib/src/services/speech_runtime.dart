import 'audio_artifact_store.dart';
import 'generated_audio_cache.dart';
import 'speech_audio_packet.dart';
import '../models/native_speech_turn.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';

import '../models/speech_annotation.dart';
import 'speech_worker_pipeline.dart';
import 'synthesis_boundary_policy.dart';

const String speechRuntimeProtocolVersion = 'speech-runtime-v1';

enum SpeechRuntimeLifecycleState {
  uninitialized,
  initializing,
  idle,
  sessionActive,
  shuttingDown,
  disposed,
  failed,
}

enum SpeechRuntimeCommandType {
  initializeRuntime,
  activateSession,
  preparePriorityChunk,
  prepareChunkPlan,
  cancelSession,
  shutdownRuntime,
}

enum SpeechRuntimeEventType {
  runtimeInitialized,
  sessionActivated,
  chunkQueued,
  chunkCacheHit,
  chunkStageChanged,
  chunkReady,
  chunkPacketReady,
  chunkFailed,
  sessionCancelled,
  runtimeFailed,
  runtimeShutdown,
}

enum SpeechRuntimeNativeQueuePolicy { serialBackgroundAdapter, unsupported }

class SpeechRuntimeCapabilities {
  const SpeechRuntimeCapabilities({
    required this.engineId,
    required this.supportsLongLivedWorkerExecution,
    required this.supportsBackgroundPluginRequests,
    required this.isEngineSupported,
    required this.nativeQueuePolicy,
  });

  factory SpeechRuntimeCapabilities.detectForCurrentPlatform({
    required String engineId,
  }) {
    final isNativePlatform = !kIsWeb;
    final isKokoroSupported =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS);
    final isEngineSupported = switch (engineId) {
      'kokoro' => isKokoroSupported,
      'qwen3_tts_base_1_7b' ||
      'qwen3_tts_1_7b' ||
      'voxtral_4b' ||
      'fish_drama3' ||
      'fish_drama3_8bit' ||
      'fish_drama3_4bit' ||
      'moss_tts_8b' => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS,
      _ => false,
    };

    return SpeechRuntimeCapabilities(
      engineId: engineId,
      supportsLongLivedWorkerExecution: isNativePlatform,
      supportsBackgroundPluginRequests: isNativePlatform,
      isEngineSupported: isEngineSupported,
      nativeQueuePolicy: isEngineSupported
          ? SpeechRuntimeNativeQueuePolicy.serialBackgroundAdapter
          : SpeechRuntimeNativeQueuePolicy.unsupported,
    );
  }

  final String engineId;
  final bool supportsLongLivedWorkerExecution;
  final bool supportsBackgroundPluginRequests;
  final bool isEngineSupported;
  final SpeechRuntimeNativeQueuePolicy nativeQueuePolicy;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'engineId': engineId,
      'supportsLongLivedWorkerExecution': supportsLongLivedWorkerExecution,
      'supportsBackgroundPluginRequests': supportsBackgroundPluginRequests,
      'isEngineSupported': isEngineSupported,
      'nativeQueuePolicy': nativeQueuePolicy.name,
    };
  }

  factory SpeechRuntimeCapabilities.fromMap(Map<String, Object?> map) {
    return SpeechRuntimeCapabilities(
      engineId: map['engineId']! as String,
      supportsLongLivedWorkerExecution:
          map['supportsLongLivedWorkerExecution']! as bool,
      supportsBackgroundPluginRequests:
          map['supportsBackgroundPluginRequests']! as bool,
      isEngineSupported: map['isEngineSupported']! as bool,
      nativeQueuePolicy: SpeechRuntimeNativeQueuePolicy.values.byName(
        map['nativeQueuePolicy']! as String,
      ),
    );
  }
}

class SpeechRuntimeSessionDescriptor {
  const SpeechRuntimeSessionDescriptor({
    required this.sessionId,
    required this.documentId,
    required this.engineId,
    required this.voiceId,
    required this.rate,
    required this.startSegmentId,
    required this.normalizationVersion,
    this.enableAudioPackets = false,
    this.predecessorRawArtifactIdentity,
    this.predecessorTrailingSilence,
    this.isReplay = false,
    this.isResumedPlayback = false,
    this.narrationState = const <String, Object?>{},
  });

  final String sessionId;
  final String documentId;
  final String engineId;
  final String voiceId;
  final double rate;
  final String startSegmentId;
  final String normalizationVersion;
  final bool enableAudioPackets;
  final String? predecessorRawArtifactIdentity;
  final Duration? predecessorTrailingSilence;
  final bool isReplay;
  final bool isResumedPlayback;
  final Map<String, Object?> narrationState;

  Map<String, Object?> toPayload() {
    return <String, Object?>{
      'sessionId': sessionId,
      'documentId': documentId,
      'engineId': engineId,
      'voiceId': voiceId,
      'rate': rate,
      'startSegmentId': startSegmentId,
      'normalizationVersion': normalizationVersion,
      'enableAudioPackets': enableAudioPackets,
      'predecessorRawArtifactIdentity': predecessorRawArtifactIdentity,
      'predecessorTrailingSilenceMs':
          predecessorTrailingSilence?.inMilliseconds,
      'isReplay': isReplay,
      'isResumedPlayback': isResumedPlayback,
      'narrationState': narrationState,
    };
  }

  factory SpeechRuntimeSessionDescriptor.fromPayload(Map<String, Object?> map) {
    return SpeechRuntimeSessionDescriptor(
      sessionId: map['sessionId']! as String,
      documentId: map['documentId']! as String,
      engineId: map['engineId']! as String,
      voiceId: map['voiceId']! as String,
      rate: (map['rate']! as num).toDouble(),
      startSegmentId: map['startSegmentId']! as String,
      normalizationVersion: map['normalizationVersion']! as String,
      enableAudioPackets: map['enableAudioPackets'] as bool? ?? false,
      predecessorRawArtifactIdentity:
          map['predecessorRawArtifactIdentity'] as String?,
      predecessorTrailingSilence: map['predecessorTrailingSilenceMs'] == null
          ? null
          : Duration(milliseconds: map['predecessorTrailingSilenceMs'] as int),
      isReplay: map['isReplay'] as bool? ?? false,
      isResumedPlayback: map['isResumedPlayback'] as bool? ?? false,
      narrationState:
          (map['narrationState'] as Map<Object?, Object?>?)
              ?.map((key, value) => MapEntry(key.toString(), value))
              .cast<String, Object?>() ??
          const <String, Object?>{},
    );
  }
}

class SpeechRuntimeChunkPayload {
  const SpeechRuntimeChunkPayload({
    required this.chunkId,
    required this.segmentIds,
    required this.cacheKey,
    required this.boundaryClass,
    required this.documentId,
    required this.normalizationVersion,
    required this.speakText,
    required this.tokens,
    required this.languageTag,
    required this.voiceId,
    required this.rate,
    required this.isInitialChunk,
    required this.isResumedChunk,
    this.routeId,
    this.castId,
    this.dialogueSpanId,
    this.capabilityProfileId,
    this.expectedBindingFingerprint,
    this.expectedBindingRevision,
    this.sceneTurns = const <NativeSpeechTurn>[],
    this.synthesisIdentity = 'legacy-unspecified',
    this.pronunciationArtifacts = const <Map<String, Object?>>[],
    this.missingFallbackWordCount = 0,
  });

  final String chunkId;
  final List<String> segmentIds;
  final String cacheKey;
  final BreakClass boundaryClass;
  final String documentId;
  final String normalizationVersion;
  final String? capabilityProfileId;
  final String? expectedBindingFingerprint;
  final int? expectedBindingRevision;
  final List<NativeSpeechTurn> sceneTurns;
  final String synthesisIdentity;
  final String speakText;
  final List<int> tokens;
  final String languageTag;
  final String voiceId;
  final double rate;
  final bool isInitialChunk;
  final bool isResumedChunk;
  final String? routeId;
  final String? castId;
  final String? dialogueSpanId;
  final List<Map<String, Object?>> pronunciationArtifacts;
  final int missingFallbackWordCount;

  Map<String, Object?> toPayload() {
    return <String, Object?>{
      'chunkId': chunkId,
      'segmentIds': segmentIds,
      'cacheKey': cacheKey,
      'boundaryClass': boundaryClass.name,
      'documentId': documentId,
      'normalizationVersion': normalizationVersion,
      'capabilityProfileId': capabilityProfileId,
      'expectedBindingFingerprint': expectedBindingFingerprint,
      'expectedBindingRevision': expectedBindingRevision,
      'sceneTurns': sceneTurns.map((t) => t.toMap()).toList(),
      'synthesisIdentity': synthesisIdentity,
      'speakText': speakText,
      'tokens': tokens,
      'languageTag': languageTag,
      'voiceId': voiceId,
      'rate': rate,
      'isInitialChunk': isInitialChunk,
      'isResumedChunk': isResumedChunk,
      'routeId': routeId,
      'castId': castId,
      'dialogueSpanId': dialogueSpanId,
      'pronunciationArtifacts': pronunciationArtifacts,
      'missingFallbackWordCount': missingFallbackWordCount,
    };
  }

  factory SpeechRuntimeChunkPayload.fromPayload(Map<String, Object?> map) {
    return SpeechRuntimeChunkPayload(
      chunkId: map['chunkId']! as String,
      segmentIds: List<String>.from(map['segmentIds']! as List<Object?>),
      cacheKey: map['cacheKey']! as String,
      boundaryClass: BreakClass.values.byName(map['boundaryClass']! as String),
      documentId: map['documentId']! as String,
      normalizationVersion: map['normalizationVersion']! as String,
      capabilityProfileId: map['capabilityProfileId'] as String?,
      expectedBindingFingerprint: map['expectedBindingFingerprint'] as String?,
      expectedBindingRevision: map['expectedBindingRevision'] as int?,
      sceneTurns: List.unmodifiable(
        (map['sceneTurns'] as List? ?? []).map(
          (t) => NativeSpeechTurn.fromMap(Map<String, dynamic>.from(t as Map)),
        ),
      ),
      synthesisIdentity:
          map['synthesisIdentity'] as String? ?? 'legacy-unspecified',
      speakText: map['speakText']! as String,
      tokens: List<int>.from(map['tokens']! as List<Object?>),
      languageTag: map['languageTag']! as String,
      voiceId: map['voiceId']! as String,
      rate: (map['rate']! as num).toDouble(),
      isInitialChunk: map['isInitialChunk']! as bool,
      isResumedChunk: map['isResumedChunk']! as bool,
      routeId: map['routeId'] as String?,
      castId: map['castId'] as String?,
      dialogueSpanId: map['dialogueSpanId'] as String?,
      pronunciationArtifacts: List<Map<String, Object?>>.from(
        (map['pronunciationArtifacts'] as List<Object?>? ?? const <Object?>[])
            .map(
              (entry) =>
                  Map<String, Object?>.from(entry as Map<Object?, Object?>),
            ),
      ),
      missingFallbackWordCount:
          (map['missingFallbackWordCount'] as num?)?.toInt() ?? 0,
    );
  }
}

class SpeechRuntimeCommand {
  const SpeechRuntimeCommand._({
    required this.protocolVersion,
    required this.runtimeId,
    required this.messageId,
    required this.type,
    required this.issuedAt,
    required this.payload,
    this.engineId,
    this.preferredVoiceId,
    this.session,
    this.sessionId,
    this.generationId,
    this.chunk,
    this.chunks = const <SpeechRuntimeChunkPayload>[],
    this.reasonCode,
  });

  factory SpeechRuntimeCommand.initializeRuntime({
    required String runtimeId,
    required String messageId,
    required String engineId,
    String? preferredVoiceId,
  }) {
    final payload = <String, Object?>{'engineId': engineId};
    if (preferredVoiceId != null) {
      payload['preferredVoiceId'] = preferredVoiceId;
    }
    return SpeechRuntimeCommand._(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: messageId,
      type: SpeechRuntimeCommandType.initializeRuntime,
      issuedAt: DateTime.now().toUtc(),
      payload: payload,
      engineId: engineId,
      preferredVoiceId: preferredVoiceId,
    );
  }

  factory SpeechRuntimeCommand.activateSession({
    required String runtimeId,
    required String messageId,
    required SpeechRuntimeSessionDescriptor session,
  }) {
    return SpeechRuntimeCommand._(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: messageId,
      type: SpeechRuntimeCommandType.activateSession,
      issuedAt: DateTime.now().toUtc(),
      payload: session.toPayload(),
      session: session,
      sessionId: session.sessionId,
    );
  }

  factory SpeechRuntimeCommand.preparePriorityChunk({
    required String runtimeId,
    required String messageId,
    required String sessionId,
    required String generationId,
    required SpeechRuntimeChunkPayload chunk,
  }) {
    return SpeechRuntimeCommand._(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: messageId,
      type: SpeechRuntimeCommandType.preparePriorityChunk,
      issuedAt: DateTime.now().toUtc(),
      payload: <String, Object?>{
        'sessionId': sessionId,
        'generationId': generationId,
        'chunk': chunk.toPayload(),
      },
      sessionId: sessionId,
      generationId: generationId,
      chunk: chunk,
    );
  }

  factory SpeechRuntimeCommand.prepareChunkPlan({
    required String runtimeId,
    required String messageId,
    required String sessionId,
    required String generationId,
    required List<SpeechRuntimeChunkPayload> chunks,
  }) {
    return SpeechRuntimeCommand._(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: messageId,
      type: SpeechRuntimeCommandType.prepareChunkPlan,
      issuedAt: DateTime.now().toUtc(),
      payload: <String, Object?>{
        'sessionId': sessionId,
        'generationId': generationId,
        'chunks': chunks.map((chunk) => chunk.toPayload()).toList(),
      },
      sessionId: sessionId,
      generationId: generationId,
      chunks: chunks,
    );
  }

  factory SpeechRuntimeCommand.cancelSession({
    required String runtimeId,
    required String messageId,
    required String sessionId,
    String? reasonCode,
  }) {
    final payload = <String, Object?>{'sessionId': sessionId};
    if (reasonCode != null) {
      payload['reasonCode'] = reasonCode;
    }
    return SpeechRuntimeCommand._(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: messageId,
      type: SpeechRuntimeCommandType.cancelSession,
      issuedAt: DateTime.now().toUtc(),
      payload: payload,
      sessionId: sessionId,
      reasonCode: reasonCode,
    );
  }

  factory SpeechRuntimeCommand.shutdownRuntime({
    required String runtimeId,
    required String messageId,
  }) {
    return SpeechRuntimeCommand._(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: messageId,
      type: SpeechRuntimeCommandType.shutdownRuntime,
      issuedAt: DateTime.now().toUtc(),
      payload: const <String, Object?>{},
    );
  }

  factory SpeechRuntimeCommand.fromMap(Map<String, Object?> map) {
    final payload = Map<String, Object?>.from(
      map['payload']! as Map<Object?, Object?>,
    );
    final type = SpeechRuntimeCommandType.values.byName(map['type']! as String);
    return switch (type) {
      SpeechRuntimeCommandType.initializeRuntime =>
        SpeechRuntimeCommand.initializeRuntime(
          runtimeId: map['runtimeId']! as String,
          messageId: map['messageId']! as String,
          engineId: payload['engineId']! as String,
          preferredVoiceId: payload['preferredVoiceId'] as String?,
        ),
      SpeechRuntimeCommandType.activateSession =>
        SpeechRuntimeCommand.activateSession(
          runtimeId: map['runtimeId']! as String,
          messageId: map['messageId']! as String,
          session: SpeechRuntimeSessionDescriptor.fromPayload(payload),
        ),
      SpeechRuntimeCommandType.preparePriorityChunk =>
        SpeechRuntimeCommand.preparePriorityChunk(
          runtimeId: map['runtimeId']! as String,
          messageId: map['messageId']! as String,
          sessionId: payload['sessionId']! as String,
          generationId: payload['generationId']! as String,
          chunk: SpeechRuntimeChunkPayload.fromPayload(
            Map<String, Object?>.from(
              payload['chunk']! as Map<Object?, Object?>,
            ),
          ),
        ),
      SpeechRuntimeCommandType.prepareChunkPlan =>
        SpeechRuntimeCommand.prepareChunkPlan(
          runtimeId: map['runtimeId']! as String,
          messageId: map['messageId']! as String,
          sessionId: payload['sessionId']! as String,
          generationId: payload['generationId']! as String,
          chunks: (payload['chunks']! as List<Object?>)
              .map(
                (chunk) => SpeechRuntimeChunkPayload.fromPayload(
                  Map<String, Object?>.from(chunk! as Map<Object?, Object?>),
                ),
              )
              .toList(growable: false),
        ),
      SpeechRuntimeCommandType.cancelSession =>
        SpeechRuntimeCommand.cancelSession(
          runtimeId: map['runtimeId']! as String,
          messageId: map['messageId']! as String,
          sessionId: payload['sessionId']! as String,
          reasonCode: payload['reasonCode'] as String?,
        ),
      SpeechRuntimeCommandType.shutdownRuntime =>
        SpeechRuntimeCommand.shutdownRuntime(
          runtimeId: map['runtimeId']! as String,
          messageId: map['messageId']! as String,
        ),
    };
  }

  final String protocolVersion;
  final String runtimeId;
  final String messageId;
  final SpeechRuntimeCommandType type;
  final DateTime issuedAt;
  final Map<String, Object?> payload;
  final String? engineId;
  final String? preferredVoiceId;
  final SpeechRuntimeSessionDescriptor? session;
  final String? sessionId;
  final String? generationId;
  final SpeechRuntimeChunkPayload? chunk;
  final List<SpeechRuntimeChunkPayload> chunks;
  final String? reasonCode;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'protocolVersion': protocolVersion,
      'runtimeId': runtimeId,
      'messageId': messageId,
      'type': type.name,
      'issuedAtMillis': issuedAt.millisecondsSinceEpoch,
      'payload': payload,
    };
  }
}

class SpeechRuntimeEvent {
  const SpeechRuntimeEvent({
    required this.protocolVersion,
    required this.runtimeId,
    required this.messageId,
    required this.type,
    required this.emittedAt,
    required this.payload,
    this.engineId,
    this.capabilities,
    this.sessionId,
    this.documentId,
    this.voiceId,
    this.routeId,
    this.castId,
    this.dialogueSpanId,
    this.rate,
    this.generationId,
    this.chunkId,
    this.audioPath,
    this.audioPacket,
    this.duration,
    this.stage,
    this.elapsedMillis,
    this.boundaryClass,
    this.leadingSilenceBefore,
    this.leadingSilence,
    this.trailingSilenceBefore,
    this.trailingSilence,
    this.joinSilenceBefore,
    this.joinSilenceAfter,
    this.cacheHit,
    this.boundaryCorrectionApplied,
    this.isInitialChunk,
    this.isResumedChunk,
    this.errorCode,
    this.message,
    this.fatalForSession,
    this.reasonCode,
  });

  factory SpeechRuntimeEvent.fromMap(Map<String, Object?> map) {
    final payload = Map<String, Object?>.from(
      map['payload']! as Map<Object?, Object?>,
    );
    final durationMillis = payload['durationMillis'] as int?;
    final boundaryClassName = payload['boundaryClass'] as String?;
    final leadingSilenceBeforeMs = payload['leadingSilenceBeforeMs'] as int?;
    final leadingSilenceMs = payload['leadingSilenceMs'] as int?;
    final trailingSilenceBeforeMs = payload['trailingSilenceBeforeMs'] as int?;
    final trailingSilenceMs = payload['trailingSilenceMs'] as int?;
    final joinSilenceBeforeMs = payload['joinSilenceBeforeMs'] as int?;
    final joinSilenceAfterMs = payload['joinSilenceAfterMs'] as int?;
    final capabilitiesMap = payload['capabilities'] as Map<Object?, Object?>?;

    return SpeechRuntimeEvent(
      protocolVersion: map['protocolVersion']! as String,
      runtimeId: map['runtimeId']! as String,
      messageId: map['messageId']! as String,
      type: SpeechRuntimeEventType.values.byName(map['type']! as String),
      emittedAt: DateTime.fromMillisecondsSinceEpoch(
        map['emittedAtMillis']! as int,
        isUtc: true,
      ),
      payload: payload,
      engineId: payload['engineId'] as String?,
      capabilities: capabilitiesMap == null
          ? null
          : SpeechRuntimeCapabilities.fromMap(
              capabilitiesMap.map(
                (key, value) => MapEntry(key.toString(), value),
              ),
            ),
      sessionId: payload['sessionId'] as String?,
      documentId: payload['documentId'] as String?,
      voiceId: payload['voiceId'] as String?,
      routeId: payload['routeId'] as String?,
      castId: payload['castId'] as String?,
      dialogueSpanId: payload['dialogueSpanId'] as String?,
      rate: (payload['rate'] as num?)?.toDouble(),
      generationId: payload['generationId'] as String?,
      chunkId: payload['chunkId'] as String?,
      audioPath: payload['audioPath'] as String?,
      audioPacket: payload['audioPacket'] == null
          ? null
          : SpeechAudioPacket.fromMap(
              Map<String, Object?>.from(payload['audioPacket'] as Map),
            ),
      duration: durationMillis == null
          ? null
          : Duration(milliseconds: durationMillis),
      stage: payload['stage'] as String?,
      elapsedMillis: payload['elapsedMillis'] as int?,
      boundaryClass: boundaryClassName == null
          ? null
          : BreakClass.values.byName(boundaryClassName),
      leadingSilenceBefore: leadingSilenceBeforeMs == null
          ? null
          : Duration(milliseconds: leadingSilenceBeforeMs),
      leadingSilence: leadingSilenceMs == null
          ? null
          : Duration(milliseconds: leadingSilenceMs),
      trailingSilenceBefore: trailingSilenceBeforeMs == null
          ? null
          : Duration(milliseconds: trailingSilenceBeforeMs),
      trailingSilence: trailingSilenceMs == null
          ? null
          : Duration(milliseconds: trailingSilenceMs),
      joinSilenceBefore: joinSilenceBeforeMs == null
          ? null
          : Duration(milliseconds: joinSilenceBeforeMs),
      joinSilenceAfter: joinSilenceAfterMs == null
          ? null
          : Duration(milliseconds: joinSilenceAfterMs),
      cacheHit: payload['cacheHit'] as bool?,
      boundaryCorrectionApplied: payload['boundaryCorrectionApplied'] as bool?,
      isInitialChunk: payload['isInitialChunk'] as bool?,
      isResumedChunk: payload['isResumedChunk'] as bool?,
      errorCode: payload['errorCode'] as String?,
      message: payload['message'] as String?,
      fatalForSession: payload['fatalForSession'] as bool?,
      reasonCode: payload['reasonCode'] as String?,
    );
  }

  final String protocolVersion;
  final String runtimeId;
  final String messageId;
  final SpeechRuntimeEventType type;
  final DateTime emittedAt;
  final Map<String, Object?> payload;
  final String? engineId;
  final SpeechRuntimeCapabilities? capabilities;
  final String? sessionId;
  final String? documentId;
  final String? voiceId;
  final String? routeId;
  final String? castId;
  final String? dialogueSpanId;
  final double? rate;
  final String? generationId;
  final String? chunkId;
  final String? audioPath;
  final SpeechAudioPacket? audioPacket;
  final Duration? duration;
  final String? stage;
  final int? elapsedMillis;
  final BreakClass? boundaryClass;
  final Duration? leadingSilenceBefore;
  final Duration? leadingSilence;
  final Duration? trailingSilenceBefore;
  final Duration? trailingSilence;
  final Duration? joinSilenceBefore;
  final Duration? joinSilenceAfter;
  final bool? cacheHit;
  final bool? boundaryCorrectionApplied;
  final bool? isInitialChunk;
  final bool? isResumedChunk;
  final String? errorCode;
  final String? message;
  final bool? fatalForSession;
  final String? reasonCode;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'protocolVersion': protocolVersion,
      'runtimeId': runtimeId,
      'messageId': messageId,
      'type': type.name,
      'emittedAtMillis': emittedAt.millisecondsSinceEpoch,
      'payload': payload,
    };
  }
}

typedef BoundaryCorrectionExecutor =
    Future<Map<String, Object?>> Function(Map<String, Object?> input);

class SpeechRuntime {
  SpeechRuntime({
    required this.engineId,
    required SpeechWorkerChunkProcessor processor,
    String? runtimeId,
    this.forExport = false,
    this.onPacketReady,
    this.onChunkReady,
    BoundaryCorrectionExecutor? boundaryCorrectionExecutor,
  }) : runtimeId = runtimeId ?? _nextRuntimeId(),
       capabilities = SpeechRuntimeCapabilities.detectForCurrentPlatform(
         engineId: engineId,
       ),
       _boundaryCorrectionExecutor =
           boundaryCorrectionExecutor ?? _defaultBoundaryCorrectionExecutor {
    _pipeline = SpeechWorkerPipeline(
      processor: processor,
      onCompleted: _onWorkerCompleted,
      onAudioPacket: _onWorkerAudioPacket,
    );
    _workerEventSubscription = _pipeline.events.listen(_handleWorkerEvent);
  }

  final String engineId;
  final String runtimeId;
  final SpeechRuntimeCapabilities capabilities;
  late final SpeechWorkerPipeline _pipeline;
  final BoundaryCorrectionExecutor _boundaryCorrectionExecutor;
  final bool forExport;
  final Future<void> Function(SpeechRuntimeEvent event)? onPacketReady;

  /// File consumers pin temporary WAVs synchronously before this handoff
  /// returns. Stream-only consumers retain them through runtime shutdown.
  final void Function(SpeechRuntimeEvent event)? onChunkReady;
  final _unclaimedAudio = <AudioArtifactPin>[];
  final Set<Future<void>> _boundaryTasks = {};
  final StreamController<SpeechRuntimeEvent> _eventsController =
      StreamController<SpeechRuntimeEvent>.broadcast();
  final Map<String, _RuntimeChunkWorkItem> _pendingChunksById =
      <String, _RuntimeChunkWorkItem>{};
  final Map<String, String> _lastArtifactByGenerationId = {};
  final Map<String, String> _lastRawArtifactByGenerationId = {};
  final Set<String> _cacheHitChunkIds = <String>{};
  final Map<String, Duration> _lastTrailingSilenceByGenerationId =
      <String, Duration>{};

  StreamSubscription<SpeechWorkerEvent>? _workerEventSubscription;
  Future<void> _commandQueue = Future<void>.value();
  Future<void>? _shutdownFuture;
  SpeechRuntimeLifecycleState _state =
      SpeechRuntimeLifecycleState.uninitialized;
  String? _activeSessionId;
  String? _activeGenerationId;
  String? _activeDocumentId;
  String? _activeVoiceId;
  double? _activeRate;
  bool _enableAudioPackets = false;
  String? _predecessorRawArtifactIdentity;
  Duration? _predecessorTrailingSilence;
  int _messageCounter = 0;

  Stream<SpeechRuntimeEvent> get events => _eventsController.stream;
  SpeechRuntimeLifecycleState get state => _state;

  Future<void> initializeRuntime({String? preferredVoiceId}) {
    return dispatch(
      SpeechRuntimeCommand.initializeRuntime(
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        engineId: engineId,
        preferredVoiceId: preferredVoiceId,
      ),
    );
  }

  Future<void> activateSession(SpeechRuntimeSessionDescriptor session) {
    return dispatch(
      SpeechRuntimeCommand.activateSession(
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        session: session,
      ),
    );
  }

  Future<void> preparePriorityChunk({
    required String sessionId,
    required String generationId,
    required SpeechRuntimeChunkPayload chunk,
  }) {
    return dispatch(
      SpeechRuntimeCommand.preparePriorityChunk(
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        sessionId: sessionId,
        generationId: generationId,
        chunk: chunk,
      ),
    );
  }

  Future<void> prepareChunkPlan({
    required String sessionId,
    required String generationId,
    required List<SpeechRuntimeChunkPayload> chunks,
  }) {
    return dispatch(
      SpeechRuntimeCommand.prepareChunkPlan(
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        sessionId: sessionId,
        generationId: generationId,
        chunks: chunks,
      ),
    );
  }

  Future<void> cancelGeneration(String generationId) async {
    await _pipeline.cancelGeneration(generationId);
    _lastTrailingSilenceByGenerationId.remove(generationId);
    _lastArtifactByGenerationId.remove(generationId);
    _lastRawArtifactByGenerationId.remove(generationId);
    _pendingChunksById.removeWhere(
      (_, item) => item.generationId == generationId,
    );
    if (_activeGenerationId == generationId) {
      _activeGenerationId = null;
    }
  }

  Future<void> cancelSession(String sessionId, {String? reasonCode}) {
    return dispatch(
      SpeechRuntimeCommand.cancelSession(
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        sessionId: sessionId,
        reasonCode: reasonCode,
      ),
    );
  }

  Future<void> shutdownRuntime() {
    return dispatch(
      SpeechRuntimeCommand.shutdownRuntime(
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
      ),
    );
  }

  Future<void> dispatch(SpeechRuntimeCommand command) {
    if (command.type == SpeechRuntimeCommandType.cancelSession ||
        command.type == SpeechRuntimeCommandType.shutdownRuntime) {
      return _dispatchInternal(command);
    }
    final operation = _commandQueue.then((_) => _dispatchInternal(command));
    _commandQueue = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _dispatchInternal(SpeechRuntimeCommand command) async {
    if (_shutdownFuture != null &&
        command.type != SpeechRuntimeCommandType.shutdownRuntime) {
      throw StateError('Speech runtime is shutting down.');
    }
    if (_state == SpeechRuntimeLifecycleState.disposed &&
        command.type != SpeechRuntimeCommandType.shutdownRuntime) {
      throw StateError('Speech runtime has already been disposed.');
    }

    switch (command.type) {
      case SpeechRuntimeCommandType.initializeRuntime:
        await _handleInitializeRuntime(command);
      case SpeechRuntimeCommandType.activateSession:
        await _handleActivateSession(command.session!);
      case SpeechRuntimeCommandType.preparePriorityChunk:
        await _handlePreparePriorityChunk(
          sessionId: command.sessionId!,
          generationId: command.generationId!,
          chunk: command.chunk!,
        );
      case SpeechRuntimeCommandType.prepareChunkPlan:
        await _handlePrepareChunkPlan(
          sessionId: command.sessionId!,
          generationId: command.generationId!,
          chunks: command.chunks,
        );
      case SpeechRuntimeCommandType.cancelSession:
        await _handleCancelSession(
          command.sessionId!,
          reasonCode: command.reasonCode,
        );
      case SpeechRuntimeCommandType.shutdownRuntime:
        await _handleShutdownRuntime();
    }
  }

  Future<void> _handleInitializeRuntime(SpeechRuntimeCommand command) async {
    if (_state == SpeechRuntimeLifecycleState.idle ||
        _state == SpeechRuntimeLifecycleState.sessionActive) {
      return;
    }
    if (_state == SpeechRuntimeLifecycleState.shuttingDown ||
        _state == SpeechRuntimeLifecycleState.disposed) {
      throw StateError('Speech runtime cannot be initialized after shutdown.');
    }

    _state = SpeechRuntimeLifecycleState.initializing;
    if (!capabilities.isEngineSupported) {
      _state = SpeechRuntimeLifecycleState.failed;
      _emit(
        SpeechRuntimeEvent(
          protocolVersion: speechRuntimeProtocolVersion,
          runtimeId: runtimeId,
          messageId: _nextMessageId(),
          type: SpeechRuntimeEventType.runtimeFailed,
          emittedAt: DateTime.now().toUtc(),
          payload: <String, Object?>{
            'errorCode': 'engineUnsupported',
            'message':
                '$engineId is not supported on this Flutter platform path.',
          },
          errorCode: 'engineUnsupported',
          message: '$engineId is not supported on this Flutter platform path.',
        ),
      );
      return;
    }

    _state = SpeechRuntimeLifecycleState.idle;
    _emit(
      SpeechRuntimeEvent(
        protocolVersion: speechRuntimeProtocolVersion,
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        type: SpeechRuntimeEventType.runtimeInitialized,
        emittedAt: DateTime.now().toUtc(),
        payload: <String, Object?>{
          'engineId': command.engineId!,
          'capabilities': capabilities.toMap(),
          if (command.preferredVoiceId != null)
            'preferredVoiceId': command.preferredVoiceId,
        },
        engineId: command.engineId,
        capabilities: capabilities,
      ),
    );
  }

  Future<void> _handleActivateSession(
    SpeechRuntimeSessionDescriptor session,
  ) async {
    _ensureRuntimeReady();
    if (_activeSessionId != null && _activeSessionId != session.sessionId) {
      await _cancelActiveSession(reasonCode: 'replaced');
    }

    _activeSessionId = session.sessionId;
    _activeGenerationId = null;
    _activeDocumentId = session.documentId;
    _activeVoiceId = session.voiceId;
    _activeRate = session.rate;
    _enableAudioPackets = session.enableAudioPackets;
    _predecessorRawArtifactIdentity = session.predecessorRawArtifactIdentity;
    _predecessorTrailingSilence = session.predecessorTrailingSilence;
    _state = SpeechRuntimeLifecycleState.sessionActive;

    _emit(
      SpeechRuntimeEvent(
        protocolVersion: speechRuntimeProtocolVersion,
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        type: SpeechRuntimeEventType.sessionActivated,
        emittedAt: DateTime.now().toUtc(),
        payload: <String, Object?>{
          'sessionId': session.sessionId,
          'documentId': session.documentId,
          'voiceId': session.voiceId,
          'rate': session.rate,
        },
        sessionId: session.sessionId,
        documentId: session.documentId,
        voiceId: session.voiceId,
        rate: session.rate,
      ),
    );
  }

  Future<void> _handlePreparePriorityChunk({
    required String sessionId,
    required String generationId,
    required SpeechRuntimeChunkPayload chunk,
  }) async {
    _ensureActiveSession(sessionId);
    _activeGenerationId = generationId;
    _pendingChunksById[chunk.chunkId] = _RuntimeChunkWorkItem(
      sessionId: sessionId,
      generationId: generationId,
      chunk: chunk,
    );
    _cacheHitChunkIds.remove(chunk.chunkId);
    await _pipeline.prepareChunk(
      SpeechWorkerChunkRequest(
        enableAudioPackets: _enableAudioPackets,
        forExport: forExport,
        sessionId: sessionId,
        generationId: generationId,
        chunkId: chunk.chunkId,
        segmentIds: chunk.segmentIds,
        cacheKey: chunk.cacheKey,
        expectedBindingFingerprint: chunk.expectedBindingFingerprint,
        expectedBindingRevision: chunk.expectedBindingRevision,
        sceneTurns: chunk.sceneTurns,
        synthesisIdentity: chunk.synthesisIdentity,
        boundaryClass: chunk.boundaryClass,
        documentId: chunk.documentId,
        normalizationVersion: chunk.normalizationVersion,
        speakText: chunk.speakText,
        tokens: chunk.tokens,
        languageTag: chunk.languageTag,
        voiceId: chunk.voiceId,
        rate: chunk.rate,
        capabilityProfileId: chunk.capabilityProfileId,
        pronunciationArtifacts: chunk.pronunciationArtifacts,
        missingFallbackWordCount: chunk.missingFallbackWordCount,
      ),
    );
  }

  Future<void> _handlePrepareChunkPlan({
    required String sessionId,
    required String generationId,
    required List<SpeechRuntimeChunkPayload> chunks,
  }) async {
    _ensureActiveSession(sessionId);
    _activeGenerationId = generationId;
    for (final chunk in chunks) {
      if (_activeSessionId != sessionId ||
          _activeGenerationId != generationId ||
          _state != SpeechRuntimeLifecycleState.sessionActive) {
        return;
      }
      _pendingChunksById[chunk.chunkId] = _RuntimeChunkWorkItem(
        sessionId: sessionId,
        generationId: generationId,
        chunk: chunk,
      );
      _cacheHitChunkIds.remove(chunk.chunkId);
      await _pipeline.preparePlan(generationId, [
        SpeechWorkerChunkRequest(
          enableAudioPackets: _enableAudioPackets,
          forExport: forExport,
          sessionId: sessionId,
          generationId: generationId,
          chunkId: chunk.chunkId,
          segmentIds: chunk.segmentIds,
          cacheKey: chunk.cacheKey,
          expectedBindingFingerprint: chunk.expectedBindingFingerprint,
          expectedBindingRevision: chunk.expectedBindingRevision,
          sceneTurns: chunk.sceneTurns,
          synthesisIdentity: chunk.synthesisIdentity,
          boundaryClass: chunk.boundaryClass,
          documentId: chunk.documentId,
          normalizationVersion: chunk.normalizationVersion,
          speakText: chunk.speakText,
          tokens: chunk.tokens,
          languageTag: chunk.languageTag,
          voiceId: chunk.voiceId,
          rate: chunk.rate,
          capabilityProfileId: chunk.capabilityProfileId,
          pronunciationArtifacts: chunk.pronunciationArtifacts,
          missingFallbackWordCount: chunk.missingFallbackWordCount,
        ),
      ]);
    }
  }

  Future<void> _handleCancelSession(
    String sessionId, {
    String? reasonCode,
  }) async {
    if (_activeSessionId != sessionId) {
      return;
    }
    await _cancelActiveSession(reasonCode: reasonCode ?? 'cancelled');
  }

  Future<void> _handleShutdownRuntime() =>
      _shutdownFuture ??= _shutdownRuntimeInternal();
  Future<void> _shutdownRuntimeInternal() async {
    if (_state == SpeechRuntimeLifecycleState.disposed ||
        _state == SpeechRuntimeLifecycleState.shuttingDown) {
      return;
    }

    _state = SpeechRuntimeLifecycleState.shuttingDown;
    await _cancelActiveSession(reasonCode: 'shutdown');
    await _pipeline.shutdown();
    await _workerEventSubscription?.cancel();
    await Future.wait(_boundaryTasks.toList());
    await Future.wait(_unclaimedAudio.map((pin) => pin.releaseAndDrain()));
    _unclaimedAudio.clear();
    _state = SpeechRuntimeLifecycleState.disposed;

    _emit(
      SpeechRuntimeEvent(
        protocolVersion: speechRuntimeProtocolVersion,
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        type: SpeechRuntimeEventType.runtimeShutdown,
        emittedAt: DateTime.now().toUtc(),
        payload: const <String, Object?>{},
      ),
    );
    await _eventsController.close();
  }

  Future<void> _cancelActiveSession({required String reasonCode}) async {
    final sessionId = _activeSessionId;
    final generationId = _activeGenerationId;
    if (sessionId == null) {
      return;
    }

    if (generationId != null) {
      await _pipeline.cancelGeneration(generationId);
      _lastTrailingSilenceByGenerationId.remove(generationId);
      _lastArtifactByGenerationId.remove(generationId);
      _lastRawArtifactByGenerationId.remove(generationId);
    }

    _pendingChunksById.removeWhere((_, item) => item.sessionId == sessionId);
    _cacheHitChunkIds.clear();
    _lastArtifactByGenerationId.clear();
    _lastRawArtifactByGenerationId.clear();
    _activeSessionId = null;
    _activeGenerationId = null;
    _activeDocumentId = null;
    _activeVoiceId = null;
    _activeRate = null;
    _enableAudioPackets = false;
    _predecessorRawArtifactIdentity = null;
    _predecessorTrailingSilence = null;
    _state = SpeechRuntimeLifecycleState.idle;

    _emit(
      SpeechRuntimeEvent(
        protocolVersion: speechRuntimeProtocolVersion,
        runtimeId: runtimeId,
        messageId: _nextMessageId(),
        type: SpeechRuntimeEventType.sessionCancelled,
        emittedAt: DateTime.now().toUtc(),
        payload: <String, Object?>{
          'sessionId': sessionId,
          'reasonCode': reasonCode,
        },
        sessionId: sessionId,
        reasonCode: reasonCode,
      ),
    );
  }

  void _handleWorkerEvent(SpeechWorkerEvent event) {
    final activeSessionId = _activeSessionId;
    final activeGenerationId = _activeGenerationId;
    if (activeSessionId == null ||
        event.sessionId != activeSessionId ||
        event.generationId != activeGenerationId) {
      return;
    }

    final workItem = _pendingChunksById[event.chunkId];

    switch (event.type) {
      case SpeechWorkerEventType.queued:
        _emit(
          _runtimeEvent(
            type: SpeechRuntimeEventType.chunkQueued,
            sessionId: event.sessionId,
            generationId: event.generationId,
            chunkId: event.chunkId,
            voiceId: workItem?.chunk.voiceId,
            routeId: workItem?.chunk.routeId,
            castId: workItem?.chunk.castId,
            dialogueSpanId: workItem?.chunk.dialogueSpanId,
          ),
        );
      case SpeechWorkerEventType.cacheHit:
        _cacheHitChunkIds.add(event.chunkId);
        _emit(
          _runtimeEvent(
            type: SpeechRuntimeEventType.chunkCacheHit,
            sessionId: event.sessionId,
            generationId: event.generationId,
            chunkId: event.chunkId,
            voiceId: workItem?.chunk.voiceId,
            routeId: workItem?.chunk.routeId,
            castId: workItem?.chunk.castId,
            dialogueSpanId: workItem?.chunk.dialogueSpanId,
            audioPath: event.audioPath,
            duration: event.duration,
          ),
        );
      case SpeechWorkerEventType.phonemizing:
      case SpeechWorkerEventType.inferencing:
      case SpeechWorkerEventType.serializing:
        _emit(
          _runtimeEvent(
            type: SpeechRuntimeEventType.chunkStageChanged,
            sessionId: event.sessionId,
            generationId: event.generationId,
            chunkId: event.chunkId,
            voiceId: workItem?.chunk.voiceId,
            routeId: workItem?.chunk.routeId,
            castId: workItem?.chunk.castId,
            dialogueSpanId: workItem?.chunk.dialogueSpanId,
            stage: event.stage,
            message: event.message,
            elapsedMillis: event.elapsedMillis,
          ),
        );
      case SpeechWorkerEventType.completed:
        // Completed work is acknowledged directly through the pipeline hook.
        // Broadcasting it cannot provide bounded predecessor backpressure.
        break;
      case SpeechWorkerEventType.failed:
        _predecessorRawArtifactIdentity = null;
        _predecessorTrailingSilence = null;
        _lastTrailingSilenceByGenerationId.remove(event.generationId);
        _lastArtifactByGenerationId.remove(event.generationId);
        _lastRawArtifactByGenerationId.remove(event.generationId);
        _pendingChunksById.remove(event.chunkId);
        _emit(
          _runtimeEvent(
            type: SpeechRuntimeEventType.chunkFailed,
            sessionId: event.sessionId,
            generationId: event.generationId,
            chunkId: event.chunkId,
            voiceId: workItem?.chunk.voiceId,
            routeId: workItem?.chunk.routeId,
            castId: workItem?.chunk.castId,
            dialogueSpanId: workItem?.chunk.dialogueSpanId,
            errorCode: 'workerFailure',
            message: event.message,
          ),
        );
      case SpeechWorkerEventType.cancelled:
        _pendingChunksById.remove(event.chunkId);
    }
  }

  Future<void> _onWorkerAudioPacket(SpeechAudioPacket packet) async {
    final item = _pendingChunksById[packet.chunkId];
    if (!_enableAudioPackets ||
        item == null ||
        _activeSessionId != packet.sessionId ||
        _activeGenerationId != packet.generationId ||
        item.sessionId != packet.sessionId ||
        item.generationId != packet.generationId) {
      return;
    }
    final event = _runtimeEvent(
      type: SpeechRuntimeEventType.chunkPacketReady,
      sessionId: packet.sessionId,
      generationId: packet.generationId,
      chunkId: packet.chunkId,
      voiceId: item.chunk.voiceId,
      routeId: item.chunk.routeId,
      castId: item.chunk.castId,
      dialogueSpanId: item.chunk.dialogueSpanId,
      audioPacket: packet,
      boundaryClass: item.chunk.boundaryClass,
      isInitialChunk:
          item.chunk.isInitialChunk && _predecessorRawArtifactIdentity == null,
      isResumedChunk:
          item.chunk.isResumedChunk && _predecessorRawArtifactIdentity == null,
      renderProvenance: {
        'previousTrailingSilenceMs':
            (_lastTrailingSilenceByGenerationId[packet.generationId] ??
                    _predecessorTrailingSilence)
                ?.inMilliseconds,
      },
    );
    final consumer = onPacketReady;
    if (consumer == null) {
      _emit(event);
    } else {
      await consumer(event);
    }
  }

  Future<void> _onWorkerCompleted(SpeechWorkerEvent event) async {
    final task = _handleWorkerCompleted(event);
    _boundaryTasks.add(task);
    try {
      await task;
    } finally {
      _boundaryTasks.remove(task);
    }
  }

  Future<void> _handleWorkerCompleted(SpeechWorkerEvent event) async {
    final workItem = _pendingChunksById[event.chunkId];
    if (workItem == null ||
        event.audioPath == null ||
        event.duration == null ||
        _activeSessionId != event.sessionId ||
        _activeGenerationId != event.generationId ||
        workItem.sessionId != event.sessionId ||
        workItem.generationId != event.generationId) {
      return;
    }

    _emit(
      _runtimeEvent(
        type: SpeechRuntimeEventType.chunkStageChanged,
        sessionId: workItem.sessionId,
        generationId: workItem.generationId,
        chunkId: workItem.chunk.chunkId,
        voiceId: workItem.chunk.voiceId,
        routeId: workItem.chunk.routeId,
        castId: workItem.chunk.castId,
        dialogueSpanId: workItem.chunk.dialogueSpanId,
        stage: 'boundaryCorrecting',
      ),
    );

    final isInitialChunk =
        workItem.chunk.isInitialChunk &&
        _predecessorRawArtifactIdentity == null;
    final isResumedChunk =
        workItem.chunk.isResumedChunk &&
        _predecessorRawArtifactIdentity == null;
    AudioArtifactPin? correctedWav;
    try {
      final correction = await _boundaryCorrectionExecutor(<String, Object?>{
        'chunkId': workItem.chunk.chunkId,
        'wavFilePath': event.audioPath!,
        if (event.ownsTemporaryWav) 'ownsTemporaryWav': true,
        'boundaryClass': workItem.chunk.boundaryClass.name,
        'isInitialChunk': isInitialChunk,
        'isResumedChunk': isResumedChunk,
        'previousArtifactIdentity':
            _lastArtifactByGenerationId[workItem.generationId],
        'predecessorRawArtifactIdentity':
            _lastRawArtifactByGenerationId[workItem.generationId] ??
            _predecessorRawArtifactIdentity,
        'previousTrailingSilenceMs': (isInitialChunk || isResumedChunk)
            ? null
            : (_lastTrailingSilenceByGenerationId[workItem.generationId] ??
                      _predecessorTrailingSilence)
                  ?.inMilliseconds,
      });

      if (correction['ownsTemporaryWav'] == true) {
        correctedWav = AudioArtifactPins.adoptTemporary(
          correction['audioPath']! as String,
        );
      }

      if (_activeSessionId != workItem.sessionId ||
          _activeGenerationId != workItem.generationId ||
          !identical(_pendingChunksById[event.chunkId], workItem)) {
        return;
      }

      _pendingChunksById.remove(event.chunkId);
      _lastArtifactByGenerationId[workItem.generationId] =
          correction['artifactIdentity'] as String? ??
          correction['audioPath'] as String? ??
          event.audioPath!;
      final rawIdentity = correction['rawArtifactIdentity'] as String?;
      if (rawIdentity != null) {
        _lastRawArtifactByGenerationId[workItem.generationId] = rawIdentity;
      }
      final trailingSilence = Duration(
        milliseconds: correction['trailingSilenceAfterMs']! as int,
      );
      _lastTrailingSilenceByGenerationId[workItem.generationId] =
          trailingSilence;
      _predecessorRawArtifactIdentity = null;
      _predecessorTrailingSilence = null;

      final ready = _runtimeEvent(
        type: SpeechRuntimeEventType.chunkReady,
        sessionId: workItem.sessionId,
        generationId: workItem.generationId,
        chunkId: workItem.chunk.chunkId,
        voiceId: workItem.chunk.voiceId,
        routeId: workItem.chunk.routeId,
        castId: workItem.chunk.castId,
        dialogueSpanId: workItem.chunk.dialogueSpanId,
        audioPath: correction['audioPath'] as String? ?? event.audioPath,
        renderProvenance: {
          'rawAudioPath': event.audioPath,
          'streamedPacketCount': event.streamedPacketCount,
          'streamedFrameCount': event.streamedFrameCount,
          'rawSampleRate': correction['rawSampleRate'],
          'onsetTrimFrames': correction['onsetTrimFrames'],
          'rawArtifactIdentity': correction['rawArtifactIdentity'],
          'predecessorRawArtifactIdentity':
              correction['predecessorRawArtifactIdentity'],
          'boundaryPolicyVersion': correction['boundaryPolicyVersion'],
        },
        duration: Duration(milliseconds: correction['durationMillis']! as int),
        boundaryClass: workItem.chunk.boundaryClass,
        leadingSilenceBefore: Duration(
          milliseconds: correction['leadingSilenceBeforeMs']! as int,
        ),
        leadingSilence: Duration(
          milliseconds: correction['leadingSilenceAfterMs']! as int,
        ),
        trailingSilenceBefore: Duration(
          milliseconds: correction['trailingSilenceBeforeMs']! as int,
        ),
        trailingSilence: trailingSilence,
        joinSilenceBefore: Duration(
          milliseconds: correction['joinSilenceBeforeMs']! as int,
        ),
        joinSilenceAfter: Duration(
          milliseconds: correction['joinSilenceAfterMs']! as int,
        ),
        cacheHit: _cacheHitChunkIds.contains(event.chunkId),
        boundaryCorrectionApplied: correction['applied']! as bool,
        isInitialChunk: isInitialChunk,
        isResumedChunk: isResumedChunk,
      );
      final consumer = onChunkReady;
      if (consumer != null) {
        consumer(ready);
      } else {
        if (event.ownsTemporaryWav) {
          _unclaimedAudio.add(AudioArtifactPins.shared.pin(event.audioPath!));
        }
        if (correctedWav != null) {
          _unclaimedAudio.add(correctedWav);
          correctedWav = null;
        }
      }
      _emit(ready);
    } catch (error) {
      if (_activeSessionId != workItem.sessionId ||
          _activeGenerationId != workItem.generationId ||
          !identical(_pendingChunksById[event.chunkId], workItem)) {
        return;
      }
      _predecessorRawArtifactIdentity = null;
      _predecessorTrailingSilence = null;
      _lastTrailingSilenceByGenerationId.remove(workItem.generationId);
      _lastArtifactByGenerationId.remove(workItem.generationId);
      _lastRawArtifactByGenerationId.remove(workItem.generationId);
      _pendingChunksById.remove(event.chunkId);
      _emit(
        _runtimeEvent(
          type: SpeechRuntimeEventType.chunkFailed,
          sessionId: workItem.sessionId,
          generationId: workItem.generationId,
          chunkId: workItem.chunk.chunkId,
          voiceId: workItem.chunk.voiceId,
          routeId: workItem.chunk.routeId,
          castId: workItem.chunk.castId,
          dialogueSpanId: workItem.chunk.dialogueSpanId,
          errorCode: 'boundaryCorrectionFailed',
          message: '$error',
          fatalForSession: false,
        ),
      );
    } finally {
      await correctedWav?.releaseAndDrain();
    }
  }

  SpeechRuntimeEvent _runtimeEvent({
    required SpeechRuntimeEventType type,
    required String sessionId,
    String? generationId,
    String? chunkId,
    String? voiceId,
    String? routeId,
    String? castId,
    String? dialogueSpanId,
    String? audioPath,
    Map<String, Object?>? renderProvenance,
    SpeechAudioPacket? audioPacket,
    Duration? duration,
    String? stage,
    int? elapsedMillis,
    BreakClass? boundaryClass,
    Duration? leadingSilenceBefore,
    Duration? leadingSilence,
    Duration? trailingSilenceBefore,
    Duration? trailingSilence,
    Duration? joinSilenceBefore,
    Duration? joinSilenceAfter,
    bool? cacheHit,
    bool? boundaryCorrectionApplied,
    bool? isInitialChunk,
    bool? isResumedChunk,
    String? errorCode,
    String? message,
    bool? fatalForSession,
    String? reasonCode,
  }) {
    final payload = <String, Object?>{
      'sessionId': sessionId,
      ...?renderProvenance,
      if (audioPacket != null) 'audioPacket': audioPacket.toMap(),
    };
    if (_activeDocumentId != null) {
      payload['documentId'] = _activeDocumentId;
    }
    final resolvedVoiceId = voiceId ?? _activeVoiceId;
    if (resolvedVoiceId != null) {
      payload['voiceId'] = resolvedVoiceId;
    }
    if (routeId != null) {
      payload['routeId'] = routeId;
    }
    if (castId != null) {
      payload['castId'] = castId;
    }
    if (dialogueSpanId != null) {
      payload['dialogueSpanId'] = dialogueSpanId;
    }
    if (_activeRate != null) {
      payload['rate'] = _activeRate;
    }
    if (generationId != null) {
      payload['generationId'] = generationId;
    }
    if (chunkId != null) {
      payload['chunkId'] = chunkId;
    }
    if (audioPath != null) {
      payload['audioPath'] = audioPath;
    }
    if (duration != null) {
      payload['durationMillis'] = duration.inMilliseconds;
    }
    if (stage != null) {
      payload['stage'] = stage;
    }
    if (elapsedMillis != null) {
      payload['elapsedMillis'] = elapsedMillis;
    }
    if (boundaryClass != null) {
      payload['boundaryClass'] = boundaryClass.name;
    }
    if (leadingSilenceBefore != null) {
      payload['leadingSilenceBeforeMs'] = leadingSilenceBefore.inMilliseconds;
    }
    if (leadingSilence != null) {
      payload['leadingSilenceMs'] = leadingSilence.inMilliseconds;
    }
    if (trailingSilenceBefore != null) {
      payload['trailingSilenceBeforeMs'] = trailingSilenceBefore.inMilliseconds;
    }
    if (trailingSilence != null) {
      payload['trailingSilenceMs'] = trailingSilence.inMilliseconds;
    }
    if (joinSilenceBefore != null) {
      payload['joinSilenceBeforeMs'] = joinSilenceBefore.inMilliseconds;
    }
    if (joinSilenceAfter != null) {
      payload['joinSilenceAfterMs'] = joinSilenceAfter.inMilliseconds;
    }
    if (cacheHit != null) {
      payload['cacheHit'] = cacheHit;
    }
    if (boundaryCorrectionApplied != null) {
      payload['boundaryCorrectionApplied'] = boundaryCorrectionApplied;
    }
    if (isInitialChunk != null) {
      payload['isInitialChunk'] = isInitialChunk;
    }
    if (isResumedChunk != null) {
      payload['isResumedChunk'] = isResumedChunk;
    }
    if (errorCode != null) {
      payload['errorCode'] = errorCode;
    }
    if (message != null) {
      payload['message'] = message;
    }
    if (fatalForSession != null) {
      payload['fatalForSession'] = fatalForSession;
    }
    if (reasonCode != null) {
      payload['reasonCode'] = reasonCode;
    }

    return SpeechRuntimeEvent(
      protocolVersion: speechRuntimeProtocolVersion,
      runtimeId: runtimeId,
      messageId: _nextMessageId(),
      type: type,
      emittedAt: DateTime.now().toUtc(),
      payload: payload,
      sessionId: sessionId,
      documentId: _activeDocumentId,
      voiceId: resolvedVoiceId,
      routeId: routeId,
      castId: castId,
      dialogueSpanId: dialogueSpanId,
      rate: _activeRate,
      generationId: generationId,
      chunkId: chunkId,
      audioPath: audioPath,
      audioPacket: audioPacket,
      duration: duration,
      stage: stage,
      elapsedMillis: elapsedMillis,
      boundaryClass: boundaryClass,
      leadingSilenceBefore: leadingSilenceBefore,
      leadingSilence: leadingSilence,
      trailingSilenceBefore: trailingSilenceBefore,
      trailingSilence: trailingSilence,
      joinSilenceBefore: joinSilenceBefore,
      joinSilenceAfter: joinSilenceAfter,
      cacheHit: cacheHit,
      boundaryCorrectionApplied: boundaryCorrectionApplied,
      isInitialChunk: isInitialChunk,
      isResumedChunk: isResumedChunk,
      errorCode: errorCode,
      message: message,
      fatalForSession: fatalForSession,
      reasonCode: reasonCode,
    );
  }

  void _emit(SpeechRuntimeEvent event) {
    if (!_eventsController.isClosed) {
      _eventsController.add(event);
    }
  }

  void _ensureRuntimeReady() {
    if (_state == SpeechRuntimeLifecycleState.uninitialized ||
        _state == SpeechRuntimeLifecycleState.initializing) {
      throw StateError('Speech runtime must be initialized before use.');
    }
    if (_state == SpeechRuntimeLifecycleState.failed) {
      throw StateError('Speech runtime is in a failed state.');
    }
  }

  void _ensureActiveSession(String sessionId) {
    _ensureRuntimeReady();
    if (_activeSessionId != sessionId) {
      throw StateError(
        'Speech runtime session mismatch. '
        'Expected $_activeSessionId but received $sessionId.',
      );
    }
  }

  String _nextMessageId() {
    _messageCounter += 1;
    return 'message_${_messageCounter.toString().padLeft(4, '0')}';
  }
}

Future<Map<String, Object?>> _defaultBoundaryCorrectionExecutor(
  Map<String, Object?> input,
) {
  return compute(runSpeechRuntimeBoundaryCorrection, input);
}

Future<Map<String, Object?>> runSpeechRuntimeBoundaryCorrection(
  Map<String, Object?> input,
) async {
  final previousTrailingSilenceMs = input['previousTrailingSilenceMs'] as int?;
  final rawPath = input['wavFilePath']! as String;
  final chunkId = input['chunkId']! as String;
  final boundaryClass = BreakClass.values.byName(
    input['boundaryClass']! as String,
  );
  final isInitial = input['isInitialChunk']! as bool;
  final isResumed = input['isResumedChunk']! as bool;
  final previousIdentity = input['previousArtifactIdentity'] as String?;
  final previousSilence = previousTrailingSilenceMs == null
      ? null
      : Duration(milliseconds: previousTrailingSilenceMs);
  const policy = SynthesisBoundaryPolicy();
  final rawBytes = await readGeneratedAudioWav(rawPath);
  final rawFormat = AudioArtifactStore.validateWav(rawBytes);
  final BoundaryCorrectionOutcome outcome;
  final int finalFrames;
  String? identity;
  var temporary = false;
  if (isGeneratedFlacPath(rawPath) || input['ownsTemporaryWav'] == true) {
    final result = await policy.correctGeneratedAudio(
      chunkId: chunkId,
      rawPath: rawPath,
      rawWav: rawBytes,
      boundaryClass: boundaryClass,
      isInitialChunk: isInitial,
      isResumedChunk: isResumed,
      previousArtifactIdentity: previousIdentity,
      previousTrailingSilence: previousSilence,
    );
    outcome = result.outcome;
    finalFrames = result.artifact.frames;
    identity = result.artifact.identity;
    temporary = result.temporary;
  } else {
    outcome = policy.correctWavFileSync(
      chunkId: chunkId,
      wavFilePath: rawPath,
      boundaryClass: boundaryClass,
      isInitialChunk: isInitial,
      isResumedChunk: isResumed,
      previousArtifactIdentity: previousIdentity,
      previousTrailingSilence: previousSilence,
    );
    finalFrames = AudioArtifactStore.validateWav(
      File(outcome.audioPath!).readAsBytesSync(),
    ).frames;
  }
  return <String, Object?>{
    'rawSampleRate': rawFormat.sampleRate,
    'onsetTrimFrames': rawFormat.frames - finalFrames,
    'audioPath': outcome.audioPath,
    'artifactIdentity': ?identity,
    if (temporary) 'ownsTemporaryWav': true,
    // This computation is already isolated. A content identity survives copying
    // the raw scene and never treats a local cache pathname as provenance.
    'rawArtifactIdentity': 'wav-sha256:${sha256.convert(rawBytes)}',
    'predecessorRawArtifactIdentity': input['predecessorRawArtifactIdentity'],
    'boundaryPolicyVersion': SynthesisBoundaryPolicy.version,
    'applied': outcome.applied,
    'durationMillis': outcome.duration.inMilliseconds,
    'boundaryClass': outcome.candidate.boundaryClass.name,
    'leadingSilenceBeforeMs': outcome.leadingSilenceBefore.inMilliseconds,
    'leadingSilenceAfterMs': outcome.leadingSilenceAfter.inMilliseconds,
    'trailingSilenceBeforeMs': outcome.trailingSilenceBefore.inMilliseconds,
    'trailingSilenceAfterMs': outcome.trailingSilenceAfter.inMilliseconds,
    'joinSilenceBeforeMs': outcome.joinSilenceBefore.inMilliseconds,
    'joinSilenceAfterMs': outcome.joinSilenceAfter.inMilliseconds,
  };
}

String _nextRuntimeId() {
  return 'runtime_${DateTime.now().microsecondsSinceEpoch}';
}

class _RuntimeChunkWorkItem {
  const _RuntimeChunkWorkItem({
    required this.sessionId,
    required this.generationId,
    required this.chunk,
  });

  final String sessionId;
  final String generationId;
  final SpeechRuntimeChunkPayload chunk;
}
