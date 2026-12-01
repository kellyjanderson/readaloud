/// Half-open frame coordinates [start, end) on one sample-rate grid.
final class AudioFrameInterval {
  AudioFrameInterval({
    required this.start,
    required this.end,
    required this.sampleRate,
  }) {
    if (sampleRate <= 0 || start < 0 || end < start) {
      throw ArgumentError('Invalid audio frame interval.');
    }
  }

  final int start;
  final int end;
  final int sampleRate;

  int get frameCount => end - start;

  bool containsFrame(int frame) => start <= frame && frame < end;

  bool contains(AudioFrameInterval other) =>
      sampleRate == other.sampleRate &&
      start <= other.start &&
      other.end <= end;

  /// The caller must compare positions on the same timeline.
  bool isImmediatelyBefore(AudioFrameInterval other) =>
      sampleRate == other.sampleRate && end == other.start;

  @override
  bool operator ==(Object other) =>
      other is AudioFrameInterval &&
      start == other.start &&
      end == other.end &&
      sampleRate == other.sampleRate;

  @override
  int get hashCode => Object.hash(start, end, sampleRate);
}

/// A nonempty span in an opaque asset's decoded frame coordinates.
///
/// [assetId] is resolved by the caller. The interval is measured from the
/// asset's first decoded frame and does not use byte offsets.
final class AudioAssetSlice {
  AudioAssetSlice({required this.assetId, required this.frames}) {
    if (assetId.isEmpty || frames.frameCount == 0) {
      throw ArgumentError('An audio asset slice needs an ID and frames.');
    }
  }

  final String assetId;
  final AudioFrameInterval frames;
}

/// The owner and complete output interval of one semantic pause occurrence.
///
/// Every placement fragment of this pause shares this identity and interval.
/// The intent owner supplies an ID unique to the occurrence on its timeline.
final class SemanticAudioPause {
  SemanticAudioPause({required this.intentId, required this.output}) {
    if (intentId.isEmpty || output.frameCount == 0) {
      throw ArgumentError('A semantic pause needs an intent ID and frames.');
    }
  }

  final String intentId;
  final AudioFrameInterval output;
}

/// A nonempty source or explicit silence interval on the output timeline.
///
/// Asset boundaries carry no timing rule. A pause already present in decoded
/// PCM uses [AudioPlacement.asset] with its semantic owner. Use
/// [AudioPlacement.silence] when the sink is explicitly asked to emit silence.
final class AudioPlacement {
  AudioPlacement.asset({
    required this.output,
    required AudioAssetSlice this.asset,
    this.pause,
  }) {
    _validateOutput();
    final source = asset!.frames;
    if (source.sampleRate == output.sampleRate &&
        source.frameCount != output.frameCount) {
      throw ArgumentError('Same-rate placement frame counts must match.');
    }
  }

  AudioPlacement.silence({
    required this.output,
    required SemanticAudioPause this.pause,
  }) : asset = null {
    _validateOutput();
  }

  final AudioFrameInterval output;
  final AudioAssetSlice? asset;
  final SemanticAudioPause? pause;

  void _validateOutput() {
    if (output.frameCount == 0 ||
        (pause != null && !pause!.output.contains(output))) {
      throw ArgumentError('Invalid output span for audio placement.');
    }
  }

  /// Splits at an output boundary without adding any frames.
  ///
  /// An edge cut returns a null empty side. For an interior mixed-rate cut,
  /// the conversion owner must supply an exact [sourceFrame] boundary.
  ({AudioPlacement? before, AudioPlacement? after}) splitAt(
    int outputFrame, {
    int? sourceFrame,
  }) {
    if (outputFrame < output.start || outputFrame > output.end) {
      throw RangeError.range(outputFrame, output.start, output.end);
    }

    final source = asset?.frames;
    int? cut = sourceFrame;
    if (source == null) {
      if (cut != null) {
        throw ArgumentError('Explicit silence has no source frame boundary.');
      }
    } else if (outputFrame == output.start) {
      cut = _exactCut(cut, source.start);
    } else if (outputFrame == output.end) {
      cut = _exactCut(cut, source.end);
    } else if (source.sampleRate == output.sampleRate) {
      cut = _exactCut(cut, source.start + (outputFrame - output.start));
    } else if (cut == null || cut <= source.start || cut >= source.end) {
      throw ArgumentError('A mixed-rate cut needs an interior source frame.');
    }

    if (outputFrame == output.start) return (before: null, after: this);
    if (outputFrame == output.end) return (before: this, after: null);

    return (
      before: _part(output.start, outputFrame, source?.start, cut),
      after: _part(outputFrame, output.end, cut, source?.end),
    );
  }

  int _exactCut(int? supplied, int expected) {
    if (supplied != null && supplied != expected) {
      throw ArgumentError('The supplied source frame does not match the cut.');
    }
    return expected;
  }

  AudioPlacement _part(int start, int end, int? sourceStart, int? sourceEnd) {
    final span = AudioFrameInterval(
      start: start,
      end: end,
      sampleRate: output.sampleRate,
    );
    final source = asset;
    if (source == null) {
      return AudioPlacement.silence(output: span, pause: pause!);
    }
    return AudioPlacement.asset(
      output: span,
      asset: AudioAssetSlice(
        assetId: source.assetId,
        frames: AudioFrameInterval(
          start: sourceStart!,
          end: sourceEnd!,
          sampleRate: source.frames.sampleRate,
        ),
      ),
      pause: pause,
    );
  }
}
