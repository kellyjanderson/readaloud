import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'pcm_wav.dart';

part 'radoc_flac_encoder.dart';

/// The C02 FLAC packet profile is native FLAC with one mono PCM16 track.
/// AudioToolbox owns compression and frame decoding. This scanner checks only
/// the stream identity and metadata/index bounds before opening native code.
Future<Uint8List> inspectRadocFlac(
  File file, {
  required int sampleRate,
  required int frameCount,
  required int maxBlockFrames,
  required Future<void> Function() checkpoint,
}) async {
  const metadataLimit = 1024 * 1024;
  const maxMetadataBlocks = 64;
  const maxSeekPoints = 4096;
  final input = await file.open();
  try {
    final size = await input.length();
    Future<Uint8List> read(int count) async {
      await checkpoint();
      final bytes = await input.read(count);
      if (bytes.length != count) {
        throw const FormatException('Truncated FLAC metadata.');
      }
      return bytes;
    }

    final magic = ByteData.sublistView(await read(4));
    if (magic.getUint32(0) != 0x664c6143) {
      throw const FormatException('Expected standalone native FLAC.');
    }

    var position = 4;
    var last = false;
    var seekStart = 0;
    var seekLength = 0;
    late final Uint8List pcmDigest;
    for (var block = 0; !last; block++) {
      if (block == maxMetadataBlocks) {
        throw const FormatException('Too many FLAC metadata blocks.');
      }
      final header = ByteData.sublistView(await read(4)).getUint32(0);
      last = (header & 0x80000000) != 0;
      final type = (header >> 24) & 0x7f;
      final length = header & 0xffffff;
      final start = position + 4;
      position = start + length;
      if (type == 127 || position > metadataLimit || position >= size) {
        throw const FormatException('Invalid FLAC metadata bounds.');
      }
      if (block == 0) {
        if (type != 0 || length != 34) {
          throw const FormatException('Missing FLAC STREAMINFO.');
        }
        final stream = await read(length);
        final info = ByteData.sublistView(stream);
        final format = info.getUint64(10);
        final smallestBlock = info.getUint16(0);
        final largestBlock = info.getUint16(2);
        pcmDigest = Uint8List.sublistView(stream, 18);
        if (smallestBlock < 16 ||
            largestBlock < smallestBlock ||
            largestBlock > maxBlockFrames ||
            (format >>> 44) != sampleRate ||
            ((format >> 41) & 7) != 0 ||
            ((format >> 36) & 31) != 15 ||
            (format & 0xfffffffff) != frameCount ||
            pcmDigest.every((byte) => byte == 0)) {
          throw const FormatException('FLAC STREAMINFO differs from profile.');
        }
      } else if (type == 0) {
        throw const FormatException('Duplicate FLAC STREAMINFO.');
      } else if (type == 3) {
        if (seekStart != 0 ||
            length % 18 != 0 ||
            length ~/ 18 > maxSeekPoints) {
          throw const FormatException('Invalid FLAC seek table size/count.');
        }
        seekStart = start;
        seekLength = length;
      }
      await input.setPosition(position);
    }
    if (size - position < 2) {
      throw const FormatException('Missing FLAC audio frame.');
    }
    if (seekLength != 0) {
      await input.setPosition(seekStart);
      final index = ByteData.sublistView(await read(seekLength));
      var previousSample = -1;
      var previousOffset = -1;
      var placeholder = false;
      for (var point = 0; point < seekLength; point += 18) {
        final sample = index.getUint64(point);
        if (sample == -1) {
          placeholder = true;
          continue;
        }
        final offset = index.getUint64(point + 8);
        final samples = index.getUint16(point + 16);
        if (placeholder ||
            sample <= previousSample ||
            offset <= previousOffset ||
            offset > size - position - 2 ||
            samples < 1 ||
            samples > maxBlockFrames ||
            sample > frameCount - samples) {
          throw const FormatException('Invalid FLAC seek table point.');
        }
        previousSample = sample;
        previousOffset = offset;
      }
    }
    return pcmDigest;
  } finally {
    await input.close();
  }
}

/// One isolate owns this reader and closes it before releasing the member
/// stage. Every synchronous native read has a fixed PCM output capacity.
final class RadocFlacDecoder {
  static const readCapacityFrames = 4096;
  static bool get isSupported =>
      Platform.isMacOS && Abi.current() == Abi.macosArm64;

  RadocFlacDecoder(
    File file, {
    required int sampleRate,
    required int frameCount,
  }) : _scratch = _alloc<_AudioScratch>(sizeOf<_AudioScratch>()),
       _samples = nullptr {
    try {
      _samples = _alloc<Uint8>(readCapacityFrames * 2);
      _openFile(file);
      final scratch = _scratch.ref;
      scratch.propertySize = sizeOf<_AudioFormat>();
      _check(
        _getProperty(_file, _fileFormat, _propertySize, _format.cast()),
        'read source format',
      );
      if (scratch.propertySize != sizeOf<_AudioFormat>() ||
          scratch.format.id != _flac ||
          scratch.format.channels != 1 ||
          scratch.format.rate != sampleRate) {
        throw const FormatException('Native FLAC format differs from profile.');
      }
      scratch.propertySize = sizeOf<Int64>();
      _check(
        _getProperty(_file, _fileFrames, _propertySize, _frameCount.cast()),
        'read source frame count',
      );
      if (scratch.propertySize != sizeOf<Int64>() ||
          scratch.frameCount != frameCount) {
        throw const FormatException(
          'Native FLAC frame count differs from manifest.',
        );
      }
      _setPcm16ClientFormat(_file, _format, sampleRate);
    } catch (_) {
      close();
      rethrow;
    }
  }

  final Pointer<_AudioScratch> _scratch;
  Pointer<Uint8> _samples;
  Pointer<Void> _file = nullptr;

  Pointer<_AudioFormat> get _format =>
      _scratch.offsetOf(_AudioScratchOffsets.format).cast();
  Pointer<Uint32> get _propertySize =>
      _scratch.offsetOf(_AudioScratchOffsets.propertySize).cast();
  Pointer<Int64> get _frameCount =>
      _scratch.offsetOf(_AudioScratchOffsets.frameCount).cast();
  Pointer<Uint32> get _readFrames =>
      _scratch.offsetOf(_AudioScratchOffsets.readFrames).cast();
  Pointer<_AudioBufferList> get _buffers =>
      _scratch.offsetOf(_AudioScratchOffsets.buffers).cast();

  void _openFile(File file) {
    _withFlacFileUrl(file, (url) {
      final result = _scratch
          .offsetOf(_AudioScratchOffsets.file)
          .cast<Pointer<Void>>();
      result.value = nullptr;
      final status = _open(url, result);
      _file = result.value;
      _check(status, 'open stream');
      if (_file == nullptr) {
        throw const FormatException('No native FLAC stream.');
      }
    });
  }

  void seek(int firstFrame) =>
      _check(_seek(_file, firstFrame), 'seek to frame');

  /// This borrowed PCM16 LE view is valid through the next read or close.
  Uint8List read(int frames) {
    RangeError.checkValueInInterval(frames, 1, readCapacityFrames);
    final scratch = _scratch.ref;
    scratch.readFrames = frames;
    scratch.buffers.count = 1;
    final buffer = scratch.buffers.buffer
      ..channels = 1
      ..sizeBytes = frames * 2
      ..data = _samples.cast();
    _check(_read(_file, _readFrames, _buffers), 'read PCM');
    if (scratch.readFrames > frames ||
        buffer.sizeBytes != scratch.readFrames * 2) {
      throw const FormatException('Native FLAC returned inconsistent PCM.');
    }
    return _samples.asTypedList(scratch.readFrames * 2);
  }

  void close() {
    if (_file != nullptr) _dispose(_file);
    _free(_samples.cast());
    _free(_scratch.cast());
  }
}

// Public AudioToolbox/CoreFoundation C ABI. These symbols are resolved only
// when a supported macOS arm64 package requests FLAC. The native handle and
// the fixed-size buffers are allocated and disposed in the invoking isolate.
const _fileFormat = 0x66666d74; // 'ffmt'
const _clientFormat = 0x63666d74; // 'cfmt'
const _fileFrames = 0x2366726d; // '#frm'
const _flac = 0x666c6163; // 'flac'
const _lpcm = 0x6c70636d; // 'lpcm'
const _pcm16Flags = 4 | 8; // Signed integer | packed.

final class _AudioFormat extends Struct {
  @Double()
  external double rate;
  @Uint32()
  external int id;
  @Uint32()
  external int flags;
  @Uint32()
  external int bytesPerPacket;
  @Uint32()
  external int framesPerPacket;
  @Uint32()
  external int bytesPerFrame;
  @Uint32()
  external int channels;
  @Uint32()
  external int bits;
  @Uint32()
  external int reserved;
}

final class _AudioBufferList extends Struct {
  @Uint32()
  external int count;
  external _AudioBuffer buffer;
}

final class _AudioBuffer extends Struct {
  @Uint32()
  external int channels;
  @Uint32()
  external int sizeBytes;
  external Pointer<Void> data;
}

// Embed AudioBufferList's single AudioBuffer with its native alignment.
final class _AudioScratch extends Struct {
  external Pointer<Void> file;
  @Uint32()
  external int propertySize;
  @Uint32()
  external int readFrames;
  @Int64()
  external int frameCount;
  external _AudioFormat format;
  external _AudioBufferList buffers;
}

extension<T extends NativeType> on Pointer<T> {
  Pointer<Uint8> offsetOf(int byteOffset) => cast<Uint8>() + byteOffset;
}

abstract final class _AudioScratchOffsets {
  static const file = 0;
  static const propertySize = 8;
  static const readFrames = 12;
  static const frameCount = 16;
  static const format = 24;
  static const buffers = 64;
}

final _libc = DynamicLibrary.process();
final _malloc = _libc
    .lookupFunction<
      Pointer<Void> Function(IntPtr),
      Pointer<Void> Function(int)
    >('malloc');
final _free = _libc
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'free',
    );

Pointer<T> _alloc<T extends NativeType>(int bytes) {
  final result = _malloc(bytes);
  if (result == nullptr) {
    throw StateError('Could not allocate FLAC buffer.');
  }
  return result.cast();
}

final _audio = DynamicLibrary.open(
  '/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox',
);
final _foundation = DynamicLibrary.open(
  '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
);
final _makeUrl = _foundation
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>, IntPtr, Uint8),
      Pointer<Void> Function(Pointer<Void>, Pointer<Uint8>, int, int)
    >('CFURLCreateFromFileSystemRepresentation');
final _release = _foundation
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'CFRelease',
    );
final _open = _audio
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
      int Function(Pointer<Void>, Pointer<Pointer<Void>>)
    >('ExtAudioFileOpenURL');
final _getProperty = _audio
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Uint32>, Pointer<Void>),
      int Function(Pointer<Void>, int, Pointer<Uint32>, Pointer<Void>)
    >('ExtAudioFileGetProperty');
final _setProperty = _audio
    .lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Uint32, Pointer<Void>),
      int Function(Pointer<Void>, int, int, Pointer<Void>)
    >('ExtAudioFileSetProperty');
final _seek = _audio
    .lookupFunction<
      Int32 Function(Pointer<Void>, Int64),
      int Function(Pointer<Void>, int)
    >('ExtAudioFileSeek');
final _read = _audio
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint32>, Pointer<_AudioBufferList>),
      int Function(Pointer<Void>, Pointer<Uint32>, Pointer<_AudioBufferList>)
    >('ExtAudioFileRead');
final _dispose = _audio
    .lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'ExtAudioFileDispose',
    );

void _withFlacFileUrl(File file, void Function(Pointer<Void>) use) {
  final path = utf8.encode(file.path);
  final native = _alloc<Uint8>(path.length);
  try {
    native.asTypedList(path.length).setAll(0, path);
    final url = _makeUrl(nullptr, native, path.length, 0);
    if (url == nullptr) {
      throw const FormatException('Invalid FLAC staging URL.');
    }
    try {
      use(url);
    } finally {
      _release(url);
    }
  } finally {
    _free(native.cast());
  }
}

void _setPcm16ClientFormat(
  Pointer<Void> file,
  Pointer<_AudioFormat> format,
  int sampleRate,
) {
  format.ref
    ..rate = sampleRate.toDouble()
    ..id = _lpcm
    ..flags = _pcm16Flags
    ..bytesPerPacket = 2
    ..framesPerPacket = 1
    ..bytesPerFrame = 2
    ..channels = 1
    ..bits = 16
    ..reserved = 0;
  _check(
    _setProperty(file, _clientFormat, sizeOf<_AudioFormat>(), format.cast()),
    'set PCM16 format',
  );
}

void _check(int status, String operation) {
  if (status != 0) {
    throw FormatException('FLAC failed to $operation (OSStatus $status).');
  }
}
