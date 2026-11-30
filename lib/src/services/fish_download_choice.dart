import 'dart:async';

import 'package:flutter/foundation.dart';

/// A single pending decision owned by the model preparation that requested it.
/// The worker rechecks the exact pin, missing files and resume offsets on retry.
class FishDownloadChoice implements Exception {
  FishDownloadChoice(
    this.repo,
    this.revision,
    this.remainingBytes,
    this.ticket,
  );

  final String repo;
  final String revision;
  final int remainingBytes;
  final String ticket;
  final _decision = Completer<bool>();
  static final pending = ValueNotifier<FishDownloadChoice?>(null);

  Future<bool> ask() {
    pending.value?.resolve(false);
    pending.value = this;
    return _decision.future;
  }

  void resolve(bool authorized) {
    if (identical(pending.value, this)) pending.value = null;
    if (!_decision.isCompleted) _decision.complete(authorized);
  }

  @override
  String toString() =>
      '$repo needs $remainingBytes more bytes. Open Settings to download.';
}
