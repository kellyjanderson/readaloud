import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'audio_artifact_store.dart';
import 'pcm_wav.dart';
import 'radoc_flac_decoder.dart';

typedef GeneratedAudioCheckpoint = Future<void> Function();

/// The replacement for generated WAV generations. A cache identity still
/// describes the render inputs, independently of the audio container. Calls
/// belong to the existing render, correction or scene worker.
class GeneratedAudioCache {
  GeneratedAudioCache(this.directory);

  final Directory directory;
  static const _schema = 2;
  static const _prefix = 'flac-';
  static const _maxMetadataBytes = 2 * 1024 * 1024;

  Future<AudioArtifact?> lookup(
    String identity, {
    GeneratedAudioCheckpoint? checkpoint,
  }) async {
    _validateIdentity(identity);
    await checkpoint?.call();
    if (!RadocFlacDecoder.isSupported) return null;
    final bucket = Directory('${directory.absolute.path}/$identity');
    if (await FileSystemEntity.type(bucket.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    await for (final entry in bucket.list(followLinks: false)) {
      await checkpoint?.call();
      if (entry is! Directory || !_baseName(entry.path).startsWith(_prefix)) {
        continue;
      }
      final record = await _read(entry, checkpoint, identity: identity);
      if (record != null) return record.artifact;
    }
    return null;
  }

  /// A valid WAV outside the available encoder's profile remains playable
  /// through its caller-owned input. It creates no durable WAV fallback.
  Future<AudioArtifact?> publish({
    required String identity,
    required Uint8List wav,
    required Map<String, dynamic> metadata,
    GeneratedAudioCheckpoint? checkpoint,
  }) async {
    _validateIdentity(identity);
    final format = AudioArtifactStore.validateWav(wav);
    if (!RadocFlacDecoder.isSupported ||
        format.frames < minRadocFlacEncodeFrames ||
        format.sampleRate >= 1 << 20) {
      await checkpoint?.call();
      return null;
    }
    final wavDigest = sha256.convert(wav).toString();
    final existing = await lookup(identity, checkpoint: checkpoint);
    // A stochastic render may finish after another owner publishes. The
    // returned artifact must match the PCM actually emitted by this owner.
    if (existing?.metadata['generatedWavSha256'] == wavDigest) return existing;

    final root = directory.absolute;
    await root.create(recursive: true);
    final stage = await root.createTemp('.encode-');
    Directory? inputDirectory;
    try {
      // The native encoder takes a WAV path. Keep its input out of the
      // persistent cache, even if the producer is killed mid-encode.
      inputDirectory = await Directory.systemTemp.createTemp('readaloud-pcm-');
      final source = await File(
        '${inputDirectory.path}/source.wav',
      ).writeAsBytes(wav);
      final flac = File('${stage.path}/audio.flac');
      try {
        await stageVerifiedGeneratedFlac(
          source: source,
          destination: flac,
          sampleRate: format.sampleRate,
          frameCount: format.frames,
          checkpoint: checkpoint ?? _noCheckpoint,
          onProgress: (_, _) async {},
        );
      } on FormatException catch (error) {
        // Some valid native WAV rates are refused by the platform encoder.
        // Integrity and declaration errors still fail publication visibly.
        if (error.message.startsWith('FLAC failed to create stream') ||
            error.message.startsWith('FLAC failed to set PCM16 format') ||
            error.message.startsWith('FLAC failed to write PCM')) {
          await checkpoint?.call();
          return null;
        }
        rethrow;
      }
      final output = await flac.open(mode: FileMode.append);
      try {
        await output.flush();
      } finally {
        await output.close();
      }
      final complete = <String, dynamic>{
        ...metadata,
        'artifactIdentity': identity,
        'durationMillis': format.duration.inMilliseconds,
        'frameCount': format.frames,
        'sampleRate': format.sampleRate,
        'generatedWavSha256': wavDigest,
      };
      final metadataBytes = utf8.encode(jsonEncode(complete));
      if (metadataBytes.length > _maxMetadataBytes) {
        await checkpoint?.call();
        return null;
      }
      await File(
        '${stage.path}/audio.json',
      ).writeAsBytes(metadataBytes, flush: true);
      await File('${stage.path}/manifest.json').writeAsString(
        jsonEncode({
          'schema': _schema,
          'complete': true,
          'codec': 'flac',
          'identity': identity,
          'frames': format.frames,
          'sampleRate': format.sampleRate,
          'flacBytes': await flac.length(),
          'flacSha256': await _hashFile(flac, checkpoint),
          'metadataSha256': sha256.convert(metadataBytes).toString(),
          'pcmSha256': sha256
              .convert(Uint8List.sublistView(wav, 44))
              .toString(),
        }),
        flush: true,
      );
      final bucket = await Directory(
        '${root.path}/$identity',
      ).create(recursive: true);
      var destination = '${bucket.path}/$_prefix$wavDigest';
      if (await FileSystemEntity.type(destination, followLinks: false) !=
          FileSystemEntityType.notFound) {
        final peer = await _read(
          Directory(destination),
          checkpoint,
          identity: identity,
        );
        if (peer != null) return peer.artifact;
        // Keep a corrupt predecessor immutable for any older open handles.
        destination = '$destination-${_baseName(stage.path)}';
      }
      await checkpoint?.call();
      try {
        // No await between the current check and the publication point.
        stage.renameSync(destination);
      } on FileSystemException {
        final winner = await _read(
          Directory(destination),
          checkpoint,
          identity: identity,
        );
        if (winner != null) return winner.artifact;
        rethrow;
      }
      return AudioArtifact(
        '$destination/audio.flac',
        identity,
        Map.unmodifiable(complete),
        format.frames,
        format.sampleRate,
      );
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
      if (inputDirectory != null) await inputDirectory.delete(recursive: true);
    }
  }

  static Future<_GeneratedRecord?> _read(
    Directory generation,
    GeneratedAudioCheckpoint? checkpoint, {
    String? identity,
  }) async {
    Future<void> check() async {
      try {
        await checkpoint?.call();
      } catch (error, stack) {
        throw _CacheCheckpointStopped(error, stack);
      }
    }

    try {
      if (await FileSystemEntity.type(generation.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return null;
      }
      final files = [
        File('${generation.path}/audio.flac'),
        File('${generation.path}/manifest.json'),
        File('${generation.path}/audio.json'),
      ];
      for (final file in files) {
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          return null;
        }
      }
      final [audio, manifest, sidecar] = files;
      if (await manifest.length() > 4096 ||
          await sidecar.length() > _maxMetadataBytes) {
        return null;
      }
      final m = jsonDecode(await manifest.readAsString());
      if (m is! Map ||
          m['schema'] != _schema ||
          m['complete'] != true ||
          m['codec'] != 'flac' ||
          m['identity'] != (identity ?? _baseName(generation.parent.path)) ||
          m['frames'] is! int ||
          m['sampleRate'] is! int ||
          m['pcmSha256'] is! String ||
          m['flacBytes'] != await audio.length()) {
        return null;
      }
      final frames = m['frames'] as int;
      final rate = m['sampleRate'] as int;
      if (frames < minRadocFlacEncodeFrames ||
          frames > (0xffffffff - 36) ~/ 2 ||
          rate <= 0 ||
          rate >= 1 << 20) {
        return null;
      }
      final metadataBytes = await sidecar.readAsBytes();
      if (m['metadataSha256'] != sha256.convert(metadataBytes).toString() ||
          m['flacSha256'] != await _hashFile(audio, check)) {
        return null;
      }
      final metadata = jsonDecode(utf8.decode(metadataBytes));
      if (metadata is! Map<String, dynamic> ||
          metadata['artifactIdentity'] != m['identity'] ||
          metadata['frameCount'] != frames ||
          metadata['sampleRate'] != rate ||
          metadata['durationMillis'] !=
              WavFormat(frames, rate).duration.inMilliseconds ||
          metadata['generatedWavSha256'] is! String ||
          !_baseName(
            generation.path,
          ).startsWith('$_prefix${metadata['generatedWavSha256']}')) {
        return null;
      }
      final pcmMd5 = await inspectRadocFlac(
        audio,
        sampleRate: rate,
        frameCount: frames,
        maxBlockFrames: RadocFlacDecoder.readCapacityFrames,
        checkpoint: check,
      );
      return _GeneratedRecord(
        AudioArtifact(
          audio.path,
          m['identity'] as String,
          Map.unmodifiable(metadata),
          frames,
          rate,
        ),
        m['pcmSha256'] as String,
        Digest(pcmMd5),
      );
    } on _CacheCheckpointStopped catch (cancelled) {
      Error.throwWithStackTrace(cancelled.error, cancelled.stack);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

bool isGeneratedFlacPath(String path) =>
    _baseName(path) == 'audio.flac' &&
    _baseName(File(path).parent.path).startsWith(GeneratedAudioCache._prefix);

/// For existing whole-scene DSP. A cache FLAC always returns exact canonical
/// WAV bytes. The worker continues to accept existing WAV sources unchanged.
Future<Uint8List> readGeneratedAudioWav(
  String path, {
  GeneratedAudioCheckpoint? checkpoint,
  int? maximumWavBytes,
}) async {
  if (!isGeneratedFlacPath(path)) {
    await checkpoint?.call();
    final file = File(path);
    if (maximumWavBytes == null) return file.readAsBytes();
    final input = await file.open();
    try {
      final bytes = await input.length();
      _requireWavLength(bytes, maximumWavBytes);
      return await input.read(bytes);
    } finally {
      await input.close();
    }
  }
  final output = BytesBuilder(copy: true);
  await _decodeWav(
    path,
    (bytes) async => output.add(bytes),
    checkpoint,
    maximumWavBytes: maximumWavBytes,
  );
  return output.takeBytes();
}

/// Project a source into an absent WAV in a caller-owned staging directory.
/// The caller keeps that directory through its native or export drain.
Future<void> materializeGeneratedAudioWav(
  String path,
  File destination, {
  GeneratedAudioCheckpoint? checkpoint,
  Future<void> Function(int completedFrames)? onProgress,
}) async {
  await checkpoint?.call();
  await destination.create(exclusive: true);
  try {
    final output = await destination.open(mode: FileMode.writeOnly);
    try {
      Future<void> write(Uint8List bytes) => output.writeFrom(bytes);
      if (isGeneratedFlacPath(path)) {
        await _decodeWav(path, write, checkpoint, onProgress: onProgress);
      } else {
        final input = await File(path).open();
        try {
          while (true) {
            await checkpoint?.call();
            final bytes = await input.read(64 * 1024);
            if (bytes.isEmpty) break;
            await write(bytes);
          }
        } finally {
          await input.close();
        }
      }
      await checkpoint?.call();
    } finally {
      await output.close();
    }
  } catch (_) {
    await destination.delete();
    rethrow;
  }
}

Future<void> _decodeWav(
  String path,
  Future<void> Function(Uint8List) write,
  GeneratedAudioCheckpoint? checkpoint, {
  Future<void> Function(int completedFrames)? onProgress,
  int? maximumWavBytes,
}) async {
  final file = File(path);
  final record = await GeneratedAudioCache._read(file.parent, checkpoint);
  if (record == null) throw const FormatException('Invalid generated FLAC.');
  final artifact = record.artifact;
  _requireWavLength(44 + artifact.frames * 2, maximumWavBytes);
  final header = encodePcmWavHeader(
    PcmFormat(
      sampleRate: artifact.sampleRate,
      channelCount: 1,
      bitsPerSample: 16,
    ),
    artifact.frames * 2,
  );
  final pcmSha = _DigestSink();
  final pcmMd5 = _DigestSink();
  final wavSha = _DigestSink();
  final shaStream = sha256.startChunkedConversion(pcmSha);
  final md5Stream = md5.startChunkedConversion(pcmMd5);
  final wavStream = sha256.startChunkedConversion(wavSha)..add(header);
  final reader = RadocFlacDecoder(
    file,
    sampleRate: artifact.sampleRate,
    frameCount: artifact.frames,
  );
  try {
    await write(header);
    var remaining = artifact.frames;
    var reported = 0;
    while (remaining > 0) {
      await checkpoint?.call();
      final bytes = reader.read(
        math.min(remaining, RadocFlacDecoder.readCapacityFrames),
      );
      if (bytes.isEmpty) {
        throw const FormatException('Truncated generated FLAC.');
      }
      shaStream.add(bytes);
      md5Stream.add(bytes);
      wavStream.add(bytes);
      await write(bytes);
      remaining -= bytes.length ~/ 2;
      final complete = artifact.frames - remaining;
      if (remaining > 0 && complete - reported >= 65536) {
        await onProgress?.call(complete);
        reported = complete;
      }
    }
    shaStream.close();
    md5Stream.close();
    wavStream.close();
    if (reader.read(1).isNotEmpty ||
        pcmSha.digest.toString() != record.pcmSha256 ||
        pcmMd5.digest != record.pcmMd5 ||
        wavSha.digest.toString() != artifact.metadata['generatedWavSha256']) {
      throw const FormatException('Generated FLAC PCM integrity failed.');
    }
    await checkpoint?.call();
    await onProgress?.call(artifact.frames);
  } finally {
    reader.close();
  }
}

void _requireWavLength(int bytes, int? maximum) {
  if (maximum != null && bytes > maximum) {
    throw const FormatException('Generated audio exceeds bounded WAV size.');
  }
}

class _GeneratedRecord {
  const _GeneratedRecord(this.artifact, this.pcmSha256, this.pcmMd5);
  final AudioArtifact artifact;
  final String pcmSha256;
  final Digest pcmMd5;
}

class _CacheCheckpointStopped implements Exception {
  const _CacheCheckpointStopped(this.error, this.stack);
  final Object error;
  final StackTrace stack;
}

class _DigestSink implements Sink<Digest> {
  late Digest digest;
  @override
  void add(Digest value) => digest = value;
  @override
  void close() {}
}

Future<String> _hashFile(
  File file,
  GeneratedAudioCheckpoint? checkpoint,
) async {
  final input = await file.open();
  try {
    final result = _DigestSink();
    final digest = sha256.startChunkedConversion(result);
    while (true) {
      await checkpoint?.call();
      final bytes = await input.read(64 * 1024);
      if (bytes.isEmpty) break;
      digest.add(bytes);
    }
    digest.close();
    return result.digest.toString();
  } finally {
    await input.close();
  }
}

String _baseName(String path) => path.split(Platform.pathSeparator).last;

void _validateIdentity(String identity) {
  if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(identity)) {
    throw ArgumentError.value(identity, 'identity');
  }
}

Future<void> _noCheckpoint() async {}
