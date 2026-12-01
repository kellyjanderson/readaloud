import 'dart:async';

import 'package:flutter/services.dart';

import '../models/speech_engine_catalog.dart';
import 'fish_download_choice.dart';
import 'fish_service_client.dart';

/// One verified-cache operation associated with a model preparation epoch.
/// The native side retains the verified location and any sandbox grants.
class FishSnapshotRequest {
  FishSnapshotRequest({
    required this.channel,
    required this.variant,
    required this.requestId,
    required this.revision,
    required this.offline,
    required this.onProgress,
    required this.onDownloadChoice,
  });

  final MethodChannel channel;
  final FishDramaVariantDescriptor variant;
  final String requestId;
  final String revision;
  final bool offline;
  final void Function(FishServiceProgress) onProgress;
  final Future<bool> Function(FishDownloadChoice) onDownloadChoice;
  final _cancelled = Completer<void>();
  Future<void>? _cancellation;

  Map<String, Object?> get _arguments => {
    'requestId': requestId,
    'revision': revision,
    'modelId': variant.engineId,
  };

  bool _matches(Map<Object?, Object?>? message) =>
      message?['requestId'] == requestId && message?['revision'] == revision;

  void acceptProgress(Object? data) {
    if (!_cancelled.isCompleted &&
        data is Map<Object?, Object?> &&
        _matches(data)) {
      onProgress(FishServiceProgress.fromMap(data));
    }
  }

  Future<void> resolve() async {
    String? approval;
    while (!_cancelled.isCompleted) {
      final result = await Future.any<Map<Object?, Object?>?>([
        channel.invokeMapMethod<Object?, Object?>('resolveFishSnapshot', {
          ..._arguments,
          'offline': offline,
          'approval': ?approval,
        }),
        _cancelled.future.then((_) => null),
      ]);
      if (_cancelled.isCompleted) break;
      if (result == null ||
          !_matches(result) ||
          result['modelId'] != variant.engineId ||
          result['repo'] != variant.repository ||
          result['modelRevision'] != variant.revision) {
        throw const FormatException('Fish cache response has the wrong pin.');
      }
      if (result['disposition'] == 'verified') return;
      final bytes = result['remainingBytes'];
      final ticket = result['ticket'];
      if (result['disposition'] != 'downloadRequired' ||
          bytes is! int ||
          bytes <= 0 ||
          ticket is! String ||
          ticket.isEmpty) {
        throw const FormatException('Invalid Fish cache disposition.');
      }
      if (offline) {
        throw StateError(
          'The verified Fish cache is incomplete in offline mode '
          '($bytes missing bytes). Select a compatible installed snapshot.',
        );
      }
      if (!await onDownloadChoice(
        FishDownloadChoice(variant.repository, variant.revision, bytes, ticket),
      )) {
        throw const FishServiceCancelled();
      }
      approval = ticket;
    }
    throw const FishServiceCancelled();
  }

  Future<void> cancel() => _cancellation ??= _cancel();

  Future<void> _cancel() async {
    _cancelled.complete();
    await channel
        .invokeMethod<void>('cancelFishSnapshot', _arguments)
        .timeout(const Duration(seconds: 10));
  }
}
