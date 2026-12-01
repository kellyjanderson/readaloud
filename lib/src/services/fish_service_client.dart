import 'dart:async';

import 'package:flutter/services.dart';

enum FishServiceBackend { native, python }

enum FishServicePriority { playback, export }

const sharedNativeFishEngineId = 'fish_drama3_4bit';
const sharedNativeFishRuntime = 'fish-drama3-q4-shared-native-v1';
const sharedNativeBf16Runtime = 'fish-drama3-bf16-shared-native-v1';
// Scene-capable bf16 remains available in ordinary builds. Native bf16 is a
// separately qualified single-turn adapter with its own artifact identity.
const nativeFishBf16Selected = bool.fromEnvironment(
  'READALOUD_NATIVE_FISH_BF16',
);
const nativeQwenBaseSelected = bool.fromEnvironment(
  'READALOUD_NATIVE_QWEN_BASE',
);
const nativeQwenBaseEngineId = 'qwen3_tts_base_1_7b';
const nativeQwenBaseRevision = 'a6eb4f68e4b056f1215157bb696209bc82a6db48';
const nativeQwenCustomVoiceSelected = bool.fromEnvironment(
  'READALOUD_NATIVE_QWEN_CUSTOMVOICE',
);
const nativeQwenCustomVoiceEngineId = 'qwen3_tts_1_7b';
const nativeQwenCustomVoiceRevision =
    '52f4770fd9726457eae3d3b6aa92047a25a10776';
const nativeVoxtralFullSelected = bool.fromEnvironment(
  'READALOUD_NATIVE_VOXTRAL_FULL',
);
const nativeVoxtralFastSelected = bool.fromEnvironment(
  'READALOUD_NATIVE_VOXTRAL_FAST',
);
const nativeVoxtralEngineId = 'voxtral_4b';
const nativeVoxtralFastModelId = 'voxtral_4b_fast';
const nativeVoxtralFullRevision = 'dd85c02adbae551f5bb29ded35ee60ccdfb90927';
const nativeVoxtralFullRuntime = 'voxtral-4b-bf16-shared-native-v1';
const nativeVoxtralFastRuntime = 'voxtral-4b-affine4-g64-shared-native-v1';

const nativeMossSelected = bool.fromEnvironment('READALOUD_NATIVE_MOSS');
const nativeMossEngineId = 'moss_tts_8b';
const nativeMossRevision = 'cdd3b911b1585e3f2dbc7775ef10f9926f58850a';
const nativeMossCodecRevision = '3cd226ba2947efa357ef453bcad111b6eafba782';
const nativeMossRuntime =
    'moss-tts-v1.5-bf16-shared-native-v1-$nativeMossCodecRevision';

({String modelId, String runtime, String revision})?
sharedNativeLocalProfileFor(String? id, {int quantizationBits = 0}) =>
    switch (id) {
      nativeQwenBaseEngineId when nativeQwenBaseSelected => (
        modelId: nativeQwenBaseEngineId,
        runtime: 'qwen3-tts-base-bf16-shared-native-v1',
        revision: nativeQwenBaseRevision,
      ),
      nativeQwenCustomVoiceEngineId when nativeQwenCustomVoiceSelected => (
        modelId: nativeQwenCustomVoiceEngineId,
        runtime: 'qwen3-tts-customvoice-bf16-shared-native-v1',
        revision: nativeQwenCustomVoiceRevision,
      ),
      nativeVoxtralEngineId
          when nativeVoxtralFullSelected && quantizationBits == 0 =>
        (
          modelId: nativeVoxtralEngineId,
          runtime: nativeVoxtralFullRuntime,
          revision: nativeVoxtralFullRevision,
        ),
      nativeVoxtralEngineId
          when nativeVoxtralFastSelected && quantizationBits == 4 =>
        (
          modelId: nativeVoxtralFastModelId,
          runtime: nativeVoxtralFastRuntime,
          revision: nativeVoxtralFullRevision,
        ),
      nativeMossEngineId when nativeMossSelected && quantizationBits == 0 => (
        modelId: nativeMossEngineId,
        runtime: nativeMossRuntime,
        revision: nativeMossRevision,
      ),
      _ => null,
    };

String? sharedNativeRuntimeFor(String? id, {int quantizationBits = 0}) =>
    switch (id) {
      'fish_drama3_4bit' => sharedNativeFishRuntime,
      'fish_drama3_8bit' => 'fish-drama3-q8-shared-native-v1',
      'fish_drama3' when nativeFishBf16Selected => sharedNativeBf16Runtime,
      _ => sharedNativeLocalProfileFor(
        id,
        quantizationBits: quantizationBits,
      )?.runtime,
    };

const fishServicePacketFrames = 4096;
const fishServiceMaxReferenceBytes = 2 * 1024 * 1024;

class FishServiceFailure implements Exception {
  const FishServiceFailure(this.code, this.message);

  final String code;
  final String message;

  static const _sessionFailures = {
    'stale_session',
    'service_unavailable',
    'service_timeout',
    'backend_restarted',
    'protocol_violation',
  };

  bool get invalidatesSession => _sessionFailures.contains(code);

  @override
  String toString() => message;
}

class FishServiceCancelled implements Exception {
  const FishServiceCancelled();

  @override
  String toString() => 'Fish service request cancelled.';
}

class FishServiceProgress {
  const FishServiceProgress({
    required this.stage,
    this.message,
    this.completed,
    this.total,
    this.unit,
  });

  factory FishServiceProgress.fromMap(Map<Object?, Object?> map) {
    final completed = map['completedUnits'] ?? map['completed'];
    final total = map['totalUnits'] ?? map['total'];
    if ((completed != null && (completed is! int || completed < 0)) ||
        (total != null && (total is! int || total < 0)) ||
        (completed is int && total is int && completed > total)) {
      throw _invalidReply('Invalid progress counters.');
    }
    return FishServiceProgress(
      stage: _readOptionalString(map, 'stage') ?? 'waiting',
      message: _readOptionalString(map, 'message'),
      completed: completed as int?,
      total: total as int?,
      unit: _readOptionalString(map, 'unit'),
    );
  }

  final String stage;
  final String? message;
  final int? completed;
  final int? total;
  final String? unit;
}

class FishPcmBlock {
  const FishPcmBlock._(this.index, this.sampleRate, this.pcm);

  final int index;
  final int sampleRate;
  final Uint8List pcm;

  int get frames => pcm.lengthInBytes ~/ 2;
}

/// Main-isolate adapter for one native bridge connection. Each successful call
/// is checked against the session and, for renders, the precise request before
/// allowing any audio or progress to cross back into the pipeline.
class FishServiceClient {
  const FishServiceClient({
    MethodChannel channel = const MethodChannel('readaloud/fish_service'),
    Duration requestTimeout = const Duration(seconds: 10),
    Duration pollInterval = const Duration(milliseconds: 80),
  }) : _channel = channel,
       _requestTimeout = requestTimeout,
       _pollInterval = pollInterval;

  final MethodChannel _channel;
  final Duration _requestTimeout;
  final Duration _pollInterval;

  Future<void> requireNativeCapability({
    String modelId = sharedNativeFishEngineId,
  }) async {
    final reply = await _call('capabilities', {'modelId': modelId});
    final supported = reply['nativeModels'];
    final available = supported is List
        ? supported.contains(modelId)
        : modelId == sharedNativeFishEngineId && reply['native4Bit'] == true;
    if (reply['protocolVersion'] != 1 || !available) {
      throw FishServiceFailure(
        'unsupported_backend',
        reply['message'] is String && (reply['message'] as String).isNotEmpty
            ? reply['message'] as String
            : 'This reader cannot load the requested native profile ($modelId).',
      );
    }
  }

  Future<FishServiceLease> open({
    required FishServiceBackend backend,
    required String modelId,
    required String checkpoint,
  }) async {
    final reply = await _call('open', {
      'protocolVersion': 1,
      'backend': backend.name,
      'modelId': modelId,
      'checkpoint': checkpoint,
    });
    final lease = FishServiceLease._(
      this,
      sessionId: _string(reply, 'sessionId'),
      generation: _string(reply, 'generation'),
      modelIdentity: _string(reply, 'modelIdentity'),
      opening: reply,
    );
    final revision = checkpoint.split('@').last;
    if (lease.modelIdentity !=
        'fish-service-v1/${backend.name}/$modelId@$revision') {
      try {
        await lease.close();
      } on FishServiceFailure {
        // An untrusted or interrupted reply may also reject lease retirement.
      }
      throw _invalidReply(
        'The opened lease does not match the selected checkpoint and backend.',
      );
    }
    return lease;
  }

  Future<Map<Object?, Object?>> _call(
    String method,
    Map<String, Object?> arguments,
  ) async {
    try {
      final reply = await _channel
          .invokeMapMethod<Object?, Object?>(method, arguments)
          .timeout(_requestTimeout);
      if (reply == null) throw _invalidReply('Missing $method response.');
      return reply;
    } on MissingPluginException {
      throw const FishServiceFailure(
        'service_unavailable',
        'The shared Fish service is unavailable. Install a compatible reader.',
      );
    } on TimeoutException {
      throw const FishServiceFailure(
        'service_timeout',
        'The shared Fish service stopped responding. Retry to reconnect.',
      );
    } on PlatformException catch (error) {
      throw FishServiceFailure(
        error.code,
        error.message ?? 'The shared Fish service reported ${error.code}.',
      );
    }
  }
}

class FishServiceLease {
  FishServiceLease._(
    this._client, {
    required this.sessionId,
    required this.generation,
    required this.modelIdentity,
    required Map<Object?, Object?> opening,
  }) : _opening = opening;

  final FishServiceClient _client;
  final String sessionId;
  final String generation;
  final String modelIdentity;
  final Map<Object?, Object?> _opening;
  final _closed = _FishCancellation();
  Future<void>? _closing;
  FishServiceRender? _active;
  int _nextRevision = 0;

  bool get closed => _closed.cancelled;

  Map<String, Object?> get _identity => {
    'sessionId': sessionId,
    'generation': generation,
    'modelIdentity': modelIdentity,
  };

  Future<void> waitUntilReady(
    void Function(FishServiceProgress progress) onProgress,
  ) async {
    var reply = _opening;
    while (!_closed.cancelled) {
      switch (reply['status']) {
        case 'ready':
          return;
        case 'waiting':
          onProgress(FishServiceProgress.fromMap(reply));
        default:
          throw _invalidReply('Unknown model readiness.');
      }
      await _whileOpen(Future<void>.delayed(_client._pollInterval));
      reply = await _whileOpen(_call('status'));
    }
    throw const FishServiceCancelled();
  }

  FishServiceRender render({
    required FishServicePriority priority,
    required String text,
    required String voiceId,
    Uint8List? referenceAudio,
    String? referenceText,
    String? language,
  }) {
    if (_closed.cancelled) throw const FishServiceCancelled();
    if (_active != null) {
      throw StateError('This Fish session already owns a render.');
    }
    final revision = ++_nextRevision;
    return _active = FishServiceRender._(
      this,
      revision: revision,
      requestId: revision.toString(),
      payload: {
        'priority': priority.name,
        'text': text,
        'voiceId': voiceId,
        'referenceAudio': ?referenceAudio,
        'referenceText': ?referenceText,
        if (language != null && language.isNotEmpty) 'language': language,
      },
    );
  }

  Future<T> _whileOpen<T>(Future<T> work) => _closed.race(work);

  Future<Map<Object?, Object?>> _call(
    String method, [
    Map<String, Object?> request = const {},
  ]) async {
    final identity = {..._identity, ...request};
    final reply = await _client._call(method, identity);
    for (final entry in identity.entries) {
      if (reply[entry.key] != entry.value) {
        throw _invalidReply('Wrong ${entry.key} in $method response.');
      }
    }
    return reply;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed.cancel();
    final reply = await _call('close');
    if (reply['status'] != 'closed') throw _invalidReply('Unconfirmed close.');
  }
}

/// One request in a lease. The next pull grants the next PCM credit, so a
/// consumer is free to withhold demand while staging a previous PCM block.
class FishServiceRender {
  FishServiceRender._(
    this._lease, {
    required this.revision,
    required this.requestId,
    required Map<String, Object?> payload,
  }) : _payload = payload;

  final FishServiceLease _lease;
  final int revision;
  final String requestId;
  final Map<String, Object?> _payload;
  final _cancelled = _FishCancellation();
  Future<void>? _cancelAck;
  var _hasStarted = false;
  bool get started => _hasStarted;
  var _eof = false;

  Map<String, Object?> get _identity => {
    'revision': revision,
    'requestId': requestId,
  };

  Future<void> receive({
    required Future<void> Function(FishPcmBlock) onPcm,
    required void Function(FishServiceProgress) onWaiting,
  }) async {
    if (_hasStarted) throw StateError('Fish render already started.');
    _requireCurrent();
    _hasStarted = true;
    var nextIndex = 0;
    int? sampleRate;
    try {
      _requireCurrent();
      final submitted = _call('submit', _payload);
      final start = await _whileCurrent(submitted);
      if (start['status'] != 'queued') {
        throw _invalidReply('Unconfirmed submit.');
      }
      while (true) {
        _requireCurrent();
        final reply = await _whileCurrent(
          _call('pull', {'maxFrames': fishServicePacketFrames}),
        );
        _requireCurrent();
        switch (reply['status']) {
          case 'waiting':
            onWaiting(FishServiceProgress.fromMap(reply));
            await _whileCurrent(
              Future<void>.delayed(_lease._client._pollInterval),
            );
          case 'eof':
            if (reply['packetIndex'] != nextIndex || nextIndex == 0) {
              throw _invalidReply('Missing or reordered PCM at EOF.');
            }
            _eof = true;
            return;
          case 'pcm':
            final data = reply['pcm'];
            final rate = reply['sampleRate'];
            if (reply['packetIndex'] != nextIndex ||
                data is! Uint8List ||
                data.isEmpty ||
                data.length.isOdd ||
                data.length > fishServicePacketFrames * 2 ||
                rate is! int ||
                rate <= 0 ||
                rate > 192000 ||
                (sampleRate != null && rate != sampleRate) ||
                reply['channels'] != 1) {
              throw _invalidReply('Invalid or noncontiguous Fish PCM.');
            }
            sampleRate = rate;
            // Let the consumer release its owned activity if cancelled; its
            // own intent fence prevents a late continuation from publishing.
            await onPcm(FishPcmBlock._(nextIndex++, rate, data));
          default:
            throw _invalidReply('Unknown Fish render status.');
        }
      }
    } finally {
      try {
        if (!_eof && !_lease._closed.cancelled) {
          // A failed cancellation quarantines this connection; a later intent
          // has to negotiate a new lease before it can submit.
          try {
            await cancel();
          } on FishServiceFailure {
            try {
              await _lease.close();
            } on FishServiceFailure {
              // Keep the original render failure or cancellation.
            }
          }
        }
      } finally {
        _lease._active = null;
      }
    }
  }

  Future<Map<Object?, Object?>> _call(
    String method, [
    Map<String, Object?> payload = const {},
  ]) async {
    final reply = await _lease._client._call(method, {
      ..._lease._identity,
      ..._identity,
      ...payload,
    });
    for (final entry in {..._lease._identity, ..._identity}.entries) {
      if (reply[entry.key] != entry.value) {
        throw _invalidReply('Wrong ${entry.key} in $method response.');
      }
    }
    return reply;
  }

  bool get cancelled => _cancelled.cancelled || _lease._closed.cancelled;

  void _requireCurrent() {
    if (cancelled) throw const FishServiceCancelled();
  }

  Future<T> _whileCurrent<T>(Future<T> work) =>
      _lease._whileOpen(_cancelled.race(work));

  Future<void> cancel() => _cancelAck ??= _cancel();

  Future<void> _cancel() async {
    _cancelled.cancel();
    if (!_hasStarted) {
      if (identical(_lease._active, this)) _lease._active = null;
      return;
    }
    if (_eof || _lease._closed.cancelled) return;
    final reply = await _call('cancel');
    if (reply['status'] != 'cancelled') {
      throw _invalidReply('Unconfirmed cancel.');
    }
  }
}

FishServiceFailure _invalidReply(String detail) => FishServiceFailure(
  'protocol_violation',
  'The shared Fish service returned an invalid response. $detail Retry to reconnect.',
);

String _string(Map<Object?, Object?> reply, String key) =>
    _readOptionalString(reply, key) ?? (throw _invalidReply('Missing $key.'));

String? _readOptionalString(Map<Object?, Object?> reply, String key) {
  final value = reply[key];
  if (value == null) return null;
  if (value is String && value.isNotEmpty) return value;
  throw _invalidReply('Invalid $key.');
}

/// Wake the current wait on cancellation without accumulating a Future
/// listener for every poll on a long-lived session.
class _FishCancellation {
  final _waiters = <void Function()>{};
  bool _cancelled = false;
  bool get cancelled => _cancelled;

  Future<T> race<T>(Future<T> work) {
    final result = Completer<T>();
    void stop() => result.completeError(const FishServiceCancelled());
    if (_cancelled) {
      stop();
    } else {
      _waiters.add(stop);
    }
    unawaited(
      work.then<void>(
        (value) {
          _waiters.remove(stop);
          if (!result.isCompleted) result.complete(value);
        },
        onError: (Object error, StackTrace stack) {
          _waiters.remove(stop);
          if (!result.isCompleted) result.completeError(error, stack);
        },
      ),
    );
    return result.future;
  }

  void cancel() {
    _cancelled = true;
    for (final stop in _waiters) {
      stop();
    }
    _waiters.clear();
  }
}
