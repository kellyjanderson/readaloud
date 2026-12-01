import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/services/audio_placement.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';

const _rate = 24000;

AudioFrameInterval _frames(int start, int end, [int rate = _rate]) =>
    AudioFrameInterval(start: start, end: end, sampleRate: rate);

AudioAssetSlice _slice(
  String assetId,
  int start,
  int end, [
  int rate = _rate,
]) => AudioAssetSlice(assetId: assetId, frames: _frames(start, end, rate));

void main() {
  test('intervals are half-open and frame identity includes the rate', () {
    final interval = _frames(7, 11);

    expect(interval.frameCount, 4);
    expect(interval.containsFrame(7), isTrue);
    expect(interval.containsFrame(10), isTrue);
    expect(interval.containsFrame(11), isFalse);
    expect(interval.contains(_frames(11, 11)), isTrue);
    expect(interval.contains(_frames(7, 11, 48000)), isFalse);
    expect(interval, _frames(7, 11));
    expect(interval.hashCode, _frames(7, 11).hashCode);
    expect(interval, isNot(_frames(7, 11, 48000)));
    expect(interval.isImmediatelyBefore(_frames(11, 15)), isTrue);
    expect(interval.isImmediatelyBefore(_frames(11, 15, 48000)), isFalse);
    expect(interval.isImmediatelyBefore(_frames(10, 15)), isFalse);
    expect(interval.isImmediatelyBefore(_frames(12, 15)), isFalse);
    expect(() => _frames(-1, 1), throwsArgumentError);
    expect(() => _frames(2, 1), throwsArgumentError);
    expect(() => _frames(1, 2, 0), throwsArgumentError);
  });

  test(
    'split inside voiced speech, explicit pause and EOF is sample exact',
    () {
      // The vendored synthetic English reference has voiced speech around this
      // cut in its opening words. Both samples touching the cut must be voiced.
      final speech = _avaSamples();
      const voicedCut = 5000;
      const pauseAt = 58000;
      const pauseLength = 7200;
      const origin = 103;
      expect(speech[voicedCut - 1].abs(), greaterThan(1000));
      expect(speech[voicedCut].abs(), greaterThan(1000));

      final prefix = AudioPlacement.asset(
        output: _frames(origin, origin + pauseAt),
        asset: _slice('asset:a', 0, pauseAt),
      );
      final splitPrefix = prefix.splitAt(origin + voicedCut);
      expect(splitPrefix.before!.asset!.frames, _frames(0, voicedCut));
      expect(splitPrefix.after!.asset!.frames, _frames(voicedCut, pauseAt));

      // Repackage the right side at a different decoded offset. The ID is
      // looked up as a token and has no role in timeline position.
      const rightOffset = 3;
      final rightAsset = Int16List.fromList([
        -13001,
        -13002,
        -13003,
        ...speech.skip(voicedCut),
      ]);
      final remainder = AudioPlacement.asset(
        output: splitPrefix.after!.output,
        asset: _slice(
          'asset:b',
          rightOffset,
          rightOffset + pauseAt - voicedCut,
        ),
      );

      final semanticPause = SemanticAudioPause(
        intentId: 'authored-pause:1',
        output: _frames(origin + pauseAt, origin + pauseAt + pauseLength),
      );
      final pause = AudioPlacement.silence(
        output: semanticPause.output,
        pause: semanticPause,
      );
      final splitPause = pause.splitAt(pause.output.start + 3100);

      final tail = AudioPlacement.asset(
        output: _frames(pause.output.end, origin + speech.length + pauseLength),
        asset: _slice(
          'asset:b',
          rightOffset + pauseAt - voicedCut,
          rightAsset.length,
        ),
      );
      final atEof = tail.splitAt(tail.output.end);
      expect(atEof.before, same(tail));
      expect(atEof.after, isNull);

      final placements = [
        splitPrefix.before!,
        remainder,
        splitPause.before!,
        splitPause.after!,
        atEof.before!,
      ];
      for (var i = 1; i < placements.length; i++) {
        expect(
          placements[i - 1].output.isImmediatelyBefore(placements[i].output),
          isTrue,
        );
      }

      final assets = {'asset:a': speech, 'asset:b': rightAsset};
      final assembled = <int>[
        for (final placement in placements)
          if (placement.asset case final asset?)
            ...assets[asset.assetId]!.getRange(
              asset.frames.start,
              asset.frames.end,
            )
          else
            ...Int16List(placement.output.frameCount),
      ];
      final reference = [
        ...speech.take(pauseAt),
        ...Int16List(pauseLength),
        ...speech.skip(pauseAt),
      ];

      expect(assembled, orderedEquals(reference));
      expect(assembled.length, tail.output.end - origin);
      expect(splitPause.before!.pause, same(semanticPause));
      expect(splitPause.after!.pause, same(semanticPause));
      expect(
        placements
            .where((part) => identical(part.pause, semanticPause))
            .fold(0, (count, part) => count + part.output.frameCount),
        pauseLength,
      );
    },
  );

  test('a pause already in an asset keeps the same owner and sample span', () {
    final owner = SemanticAudioPause(
      intentId: 'pause:in-render',
      output: _frames(20, 26),
    );
    final placement = AudioPlacement.asset(
      output: owner.output,
      asset: _slice('opaque:render', 100, 106),
      pause: owner,
    );

    final (before: left, after: right) = placement.splitAt(23);
    expect(left!.pause, same(owner));
    expect(right!.pause, same(owner));
    expect(left.asset!.frames, _frames(100, 103));
    expect(right.asset!.frames, _frames(103, 106));
    expect(left.output.isImmediatelyBefore(right.output), isTrue);
    expect(placement.splitAt(20), (before: null, after: placement));
    expect(() => placement.splitAt(19), throwsRangeError);
    expect(() => placement.splitAt(27), throwsRangeError);
    expect(() => placement.splitAt(23, sourceFrame: 104), throwsArgumentError);
  });

  test('mixed-rate cuts require explicit source-grid accounting', () {
    final placement = AudioPlacement.asset(
      output: _frames(200, 360, 48000),
      asset: _slice('asset:conversion', 13, 93),
    );

    expect(placement.output.sampleRate, 48000);
    expect(placement.asset!.frames.sampleRate, _rate);
    expect(() => placement.splitAt(280), throwsArgumentError);
    expect(() => placement.splitAt(280, sourceFrame: 93), throwsArgumentError);
    final split = placement.splitAt(280, sourceFrame: 53);
    expect(split.before!.output, _frames(200, 280, 48000));
    expect(split.after!.output, _frames(280, 360, 48000));
    expect(split.before!.asset!.frames, _frames(13, 53));
    expect(split.after!.asset!.frames, _frames(53, 93));
    expect(placement.splitAt(360), (before: placement, after: null));
    expect(() => placement.splitAt(360, sourceFrame: 92), throwsArgumentError);
  });

  test(
    'invalid asset lengths, output lengths and pause ownership are refused',
    () {
      final pause = SemanticAudioPause(
        intentId: 'pause',
        output: _frames(9, 12),
      );
      final asset = _slice('asset', 16, 20);

      expect(() => _slice('', 16, 20), throwsArgumentError);
      expect(() => _slice('asset', 20, 20), throwsArgumentError);
      expect(
        () => SemanticAudioPause(intentId: 'pause', output: _frames(9, 9)),
        throwsArgumentError,
      );
      expect(
        () => AudioPlacement.asset(output: _frames(0, 3), asset: asset),
        throwsArgumentError,
      );
      expect(
        () => AudioPlacement.silence(output: _frames(9, 9), pause: pause),
        throwsArgumentError,
      );
      expect(
        () => AudioPlacement.silence(output: _frames(8, 12), pause: pause),
        throwsArgumentError,
      );
      expect(
        () =>
            AudioPlacement.silence(output: _frames(9, 12, 48000), pause: pause),
        throwsArgumentError,
      );
    },
  );
}

Int16List _avaSamples() {
  final bytes = File('assets/voice_library/ava.wav').readAsBytesSync();
  final layout = decodePcmWav(bytes);
  expect(
    layout.format.matches(
      PcmFormat(sampleRate: _rate, channelCount: 1, bitsPerSample: 16),
    ),
    isTrue,
  );
  final pcm = ByteData.sublistView(
    bytes,
    layout.dataOffset,
    layout.dataOffset + layout.dataLength,
  );
  return Int16List.fromList([
    for (var i = 0; i < layout.frameCount; i++)
      pcm.getInt16(i * layout.format.blockAlign, Endian.little),
  ]);
}
