part of 'radoc_flac_decoder.dart';

/// Smallest FLAC packet accepted by the macOS AudioToolbox encoder.
const minRadocFlacEncodeFrames = 192;

/// Encode one canonical mono 24 kHz PCM16 WAV using the bounded native profile.
/// The destination must be an absent path inside caller-owned private staging.
/// The caller serializes work off the UI isolate and owns staging cleanup and
/// publication. Keep the input pinned until the function drains. A return
/// means the finalized stream decoded back to every source byte in order.
Future<void> stageVerifiedRadocFlac({
  required File source,
  required File destination,
  required int frameCount,
  required Future<void> Function() checkpoint,
  required Future<void> Function(String stage, int completed) onProgress,
}) => stageVerifiedGeneratedFlac(
  source: source,
  destination: destination,
  frameCount: frameCount,
  sampleRate: 24000,
  checkpoint: checkpoint,
  onProgress: onProgress,
);

/// The generated cache carries the engine's native rate. Book and standalone
/// callers keep their separately admitted `stageVerifiedRadocFlac` profile.
Future<void> stageVerifiedGeneratedFlac({
  required File source,
  required File destination,
  required int frameCount,
  required int sampleRate,
  required Future<void> Function() checkpoint,
  required Future<void> Function(String stage, int completed) onProgress,
}) async {
  if (!RadocFlacDecoder.isSupported) {
    throw const FormatException('FLAC writing requires macOS arm64.');
  }
  if (frameCount < minRadocFlacEncodeFrames) {
    throw const FormatException(
      'FLAC writing requires at least 192 frames. Select WAV for this asset.',
    );
  }
  const bytesPerFrame = 2;
  const blockFrames = RadocFlacDecoder.readCapacityFrames;
  // AudioToolbox cannot finalize a stream with no full packet. A shorter
  // asset can use a smaller packet without changing any input samples.
  final packetFrames = frameCount < blockFrames ? frameCount : blockFrames;
  if (frameCount > (0xffffffff - 36) ~/ bytesPerFrame) {
    throw const FormatException('FLAC source exceeds the canonical WAV limit.');
  }
  final pcmBytes = frameCount * bytesPerFrame;
  final header = encodePcmWavHeader(
    PcmFormat(sampleRate: sampleRate, channelCount: 1, bitsPerSample: 16),
    pcmBytes,
  );
  final input = await source.open();
  try {
    await checkpoint();
    if (await input.length() != header.length + pcmBytes ||
        !_sameBytes(await input.read(header.length), header)) {
      throw FormatException(
        'FLAC staging requires a canonical mono $sampleRate Hz PCM16 WAV '
        'with the declared frame count.',
      );
    }
    Future<Uint8List> readPcm(int frames) async {
      final pcm = await input.read(frames * bytesPerFrame);
      if (pcm.length != frames * bytesPerFrame) {
        throw const FormatException('Truncated FLAC source PCM.');
      }
      return pcm;
    }

    final scratch = _alloc<_AudioScratch>(sizeOf<_AudioScratch>());
    Pointer<Uint8> samples = nullptr;
    Pointer<Void> writer = nullptr;
    try {
      await onProgress('encode-flac', 0);
      samples = _alloc<Uint8>(blockFrames * bytesPerFrame);
      final format = scratch
          .offsetOf(_AudioScratchOffsets.format)
          .cast<_AudioFormat>();
      format.ref
        ..rate = sampleRate.toDouble()
        ..id = _flac
        ..flags = 0
        ..bytesPerPacket = 0
        ..framesPerPacket = packetFrames
        ..bytesPerFrame = 0
        ..channels = 1
        ..bits = 0
        ..reserved = 0;
      _withFlacFileUrl(destination, (url) {
        final result = scratch
            .offsetOf(_AudioScratchOffsets.file)
            .cast<Pointer<Void>>();
        result.value = nullptr;
        final status = _create(url, _flac, format, nullptr, 0, result);
        writer = result.value;
        _check(status, 'create stream');
        if (writer == nullptr) {
          throw const FormatException('No native FLAC writer.');
        }
      });
      _setPcm16ClientFormat(writer, format, sampleRate);
      final buffers = scratch
          .offsetOf(_AudioScratchOffsets.buffers)
          .cast<_AudioBufferList>();
      buffers.ref.count = 1;
      final buffer = buffers.ref.buffer
        ..channels = 1
        ..data = samples.cast();
      var completed = 0;
      var reported = 0;
      while (completed < frameCount) {
        await checkpoint();
        final remaining = frameCount - completed;
        final frames = remaining < blockFrames ? remaining : blockFrames;
        final pcm = await readPcm(frames);
        samples.asTypedList(pcm.length).setAll(0, pcm);
        buffer.sizeBytes = pcm.length;
        _check(_write(writer, frames, buffers), 'write PCM');
        completed += frames;
        if (completed < frameCount && completed - reported >= 65536) {
          await onProgress('encode-flac', completed);
          reported = completed;
        }
      }
      await checkpoint();
      final status = _dispose(writer);
      writer = nullptr;
      _check(status, 'finalize stream');
    } finally {
      if (writer != nullptr) _dispose(writer);
      _free(samples.cast());
      _free(scratch.cast());
    }

    await onProgress('encode-flac', frameCount);
    await onProgress('verify-flac', 0);
    final expectedMd5 = await inspectRadocFlac(
      destination,
      sampleRate: sampleRate,
      frameCount: frameCount,
      maxBlockFrames: blockFrames,
      checkpoint: checkpoint,
    );
    final decoder = RadocFlacDecoder(
      destination,
      sampleRate: sampleRate,
      frameCount: frameCount,
    );
    try {
      await input.setPosition(header.length);
      final digests = _FlacPcmDigest();
      final md5Stream = md5.startChunkedConversion(digests);
      var completed = 0;
      var reported = 0;
      while (completed < frameCount) {
        await checkpoint();
        final remaining = frameCount - completed;
        final decoded = decoder.read(
          remaining < blockFrames ? remaining : blockFrames,
        );
        if (decoded.isEmpty) {
          throw const FormatException('Truncated encoded FLAC PCM.');
        }
        final frames = decoded.length ~/ bytesPerFrame;
        final pcm = await readPcm(frames);
        if (!_sameBytes(decoded, pcm)) {
          throw const FormatException('Encoded FLAC differs from source PCM.');
        }
        md5Stream.add(decoded);
        completed += frames;
        if (completed < frameCount && completed - reported >= 65536) {
          await onProgress('verify-flac', completed);
          reported = completed;
        }
      }
      await checkpoint();
      md5Stream.close();
      if (decoder.read(1).isNotEmpty || digests.value != Digest(expectedMd5)) {
        throw const FormatException('Encoded FLAC PCM integrity failed.');
      }
      await onProgress('verify-flac', frameCount);
    } finally {
      decoder.close();
    }
  } finally {
    await input.close();
  }
}

bool _sameBytes(Uint8List first, Uint8List second) {
  if (first.length != second.length) return false;
  for (var index = 0; index < first.length; index++) {
    if (first[index] != second[index]) return false;
  }
  return true;
}

final _create = _audio
    .lookupFunction<
      Int32 Function(
        Pointer<Void>,
        Uint32,
        Pointer<_AudioFormat>,
        Pointer<Void>,
        Uint32,
        Pointer<Pointer<Void>>,
      ),
      int Function(
        Pointer<Void>,
        int,
        Pointer<_AudioFormat>,
        Pointer<Void>,
        int,
        Pointer<Pointer<Void>>,
      )
    >('ExtAudioFileCreateWithURL');

final _write = _audio
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<_AudioBufferList>),
      int Function(Pointer<Void>, int, Pointer<_AudioBufferList>)
    >('ExtAudioFileWrite');

final class _FlacPcmDigest implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
