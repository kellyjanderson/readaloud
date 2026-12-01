import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'pcm_wav.dart';

/// Stable canonical serialization: object order is not an identity input.
String artifactIdentity(Object? value) {
  Object? canonical(Object? v) {
    if (v is Map) {
      final keys = v.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: canonical(v[key])};
    }
    if (v is Iterable) return v.map(canonical).toList();
    return v;
  }

  return sha256.convert(utf8.encode(jsonEncode(canonical(value)))).toString();
}

class AudioArtifact {
  const AudioArtifact(
    this.audioPath,
    this.identity,
    this.metadata,
    this.frames,
    this.sampleRate,
  );
  final String audioPath;
  final String identity;
  final Map<String, dynamic> metadata;
  final int frames;
  final int sampleRate;
  Duration get duration =>
      Duration(milliseconds: (frames * 1000 / sampleRate).round());
}

/// Immutable complete generations. Only the writer's private staging directory
/// is cleaned. Published generations are never overwritten or automatically
/// evicted, including when another writer wins the same identity concurrently.
/// This synchronous API runs in the synthesis/correction worker, never the UI.
class AudioArtifactStore {
  AudioArtifactStore(this.directory);
  final Directory directory;
  static const schema = 1;

  AudioArtifact? lookup(String identity) {
    _validateIdentity(identity);
    final bucket = Directory('${directory.path}/$identity');
    if (!bucket.existsSync()) return null;
    for (final entry in bucket.listSync(followLinks: false)) {
      if (entry is! Directory) continue;
      final artifact = _read(entry, identity);
      if (artifact != null) return artifact;
    }
    return null;
  }

  AudioArtifact publish({
    required String identity,
    required Uint8List wav,
    required Map<String, dynamic> metadata,
  }) {
    _validateIdentity(identity);
    final existing = lookup(identity);
    if (existing != null) return existing;
    final format = validateWav(wav);
    directory.createSync(recursive: true);
    final stage = directory.createTempSync('.stage-');
    try {
      final audio = File('${stage.path}/audio.wav');
      audio.writeAsBytesSync(wav, flush: true);
      final completeMetadata = <String, dynamic>{
        ...metadata,
        'artifactIdentity': identity,
        'durationMillis': format.duration.inMilliseconds,
        'frameCount': format.frames,
        'sampleRate': format.sampleRate,
      };
      final metadataBytes = utf8.encode(jsonEncode(completeMetadata));
      File(
        '${stage.path}/audio.json',
      ).writeAsBytesSync(metadataBytes, flush: true);
      File('${stage.path}/manifest.json').writeAsStringSync(
        jsonEncode({
          'schema': schema,
          'complete': true,
          'identity': identity,
          'wavBytes': wav.length,
          'wavSha256': sha256.convert(wav).toString(),
          'pcmSha256': sha256.convert(wav.sublist(44)).toString(),
          'metadataSha256': sha256.convert(metadataBytes).toString(),
          'frames': format.frames,
          'sampleRate': format.sampleRate,
        }),
        flush: true,
      );
      final bucket = Directory('${directory.path}/$identity')
        ..createSync(recursive: true);
      // Unique generation name: a corrupt/incomplete historical artifact is not
      // overwritten, and concurrent publishers cannot replace queued files.
      final name = stage.path.split(Platform.pathSeparator).last;
      final published = stage.renameSync('${bucket.path}/$name');
      return _read(published, identity) ??
          (throw StateError('Published audio failed validation.'));
    } finally {
      if (stage.existsSync()) stage.deleteSync(recursive: true);
    }
  }

  AudioArtifact? _read(Directory generation, String identity) {
    try {
      final m = jsonDecode(
        File('${generation.path}/manifest.json').readAsStringSync(),
      );
      if (m is! Map ||
          m['schema'] != schema ||
          m['complete'] != true ||
          m['identity'] != identity) {
        return null;
      }
      final wav = File('${generation.path}/audio.wav').readAsBytesSync();
      final metadataBytes = File(
        '${generation.path}/audio.json',
      ).readAsBytesSync();
      if (wav.length != m['wavBytes'] ||
          sha256.convert(wav).toString() != m['wavSha256'] ||
          sha256.convert(wav.sublist(44)).toString() != m['pcmSha256'] ||
          sha256.convert(metadataBytes).toString() != m['metadataSha256']) {
        return null;
      }
      final f = validateWav(wav);
      final metadata =
          jsonDecode(utf8.decode(metadataBytes)) as Map<String, dynamic>;
      if (m['frames'] != f.frames ||
          m['sampleRate'] != f.sampleRate ||
          metadata['artifactIdentity'] != identity ||
          metadata['frameCount'] != f.frames ||
          metadata['sampleRate'] != f.sampleRate ||
          metadata['durationMillis'] != f.duration.inMilliseconds) {
        return null;
      }
      return AudioArtifact(
        '${generation.path}/audio.wav',
        identity,
        Map.unmodifiable(metadata),
        f.frames,
        f.sampleRate,
      );
    } on Object {
      return null;
    }
  }

  static void _validateIdentity(String identity) {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(identity)) {
      throw ArgumentError.value(identity, 'identity');
    }
  }

  /// Canonical mono PCM16 WAV at its native sample rate. Rate is carried into
  /// artifact duration, boundary processing, playback and export.
  static WavFormat validateWav(Uint8List bytes) {
    final layout = decodePcmWav(bytes);
    // Canonical artifact policy is narrower than structural WAV support:
    // exactly fmt(16), data, nonempty mono PCM16 and no metadata/trailing chunks.
    // Keep this restriction here, not in the shared scanner used by export.
    if (layout.dataOffset != 44 ||
        layout.dataLength == 0 ||
        layout.dataOffset + layout.dataLength != bytes.length ||
        layout.format.channelCount != 1 ||
        layout.format.bitsPerSample != 16) {
      throw const FormatException('Invalid canonical PCM WAV.');
    }
    return WavFormat(layout.frameCount, layout.format.sampleRate);
  }
}

class WavFormat {
  const WavFormat(this.frames, this.sampleRate);
  final int frames;
  final int sampleRate;
  Duration get duration =>
      Duration(milliseconds: (frames * 1000 / sampleRate).round());
}

/// Queue/export lifetime accounting. Only explicit private WAV owners clean
/// their output on the last release. Durable artifact pins never evict files.
class AudioArtifactPins {
  static final shared = AudioArtifactPins();
  static final _temporary = <String, int>{};
  static const _temporaryPrefix = 'readaloud-uncached-';
  final Map<String, int> _counts = {};

  /// A worker writes WAV fallback into a unique operating-system temp folder.
  /// The caller owns it until an acknowledged handoff or makes the file private
  /// to the next drain by calling [adoptTemporary].
  static Future<File> writeTemporaryWav(
    Uint8List wav, {
    Map<String, dynamic>? metadata,
  }) async {
    final directory = await Directory.systemTemp.createTemp(_temporaryPrefix);
    final audio = File('${directory.path}/audio.wav');
    try {
      await audio.writeAsBytes(wav);
      if (metadata != null) {
        await File(
          '${directory.path}/audio.json',
        ).writeAsString(jsonEncode(metadata));
      }
      return audio;
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  static AudioArtifactPin adoptTemporary(String path) {
    final file = File(path);
    final directory = file.parent;
    if (file.uri.pathSegments.last != 'audio.wav' ||
        directory.parent.absolute.path != Directory.systemTemp.absolute.path ||
        !directory.path
            .split(Platform.pathSeparator)
            .last
            .startsWith(_temporaryPrefix)) {
      throw ArgumentError.value(path, 'path', 'Expected owned temporary WAV');
    }
    if (_temporary.containsKey(path)) {
      throw StateError('Temporary audio ownership was already transferred.');
    }
    _temporary[path] = 1;
    return AudioArtifactPin._(() => _releaseTemporary(path));
  }

  static Future<void> _releaseTemporary(String path) async {
    final remaining = _temporary[path]! - 1;
    if (remaining > 0) {
      _temporary[path] = remaining;
      return;
    }
    _temporary.remove(path);
    try {
      await File(path).parent.delete(recursive: true);
    } on FileSystemException catch (error) {
      if (await File(path).parent.exists()) {
        stderr.writeln('Could not remove drained temporary audio: $error');
      }
    }
  }

  AudioArtifactPin pin(String path) {
    _counts.update(path, (n) => n + 1, ifAbsent: () => 1);
    final temporary = _temporary.containsKey(path);
    if (temporary) _temporary[path] = _temporary[path]! + 1;
    return AudioArtifactPin._(() async {
      final n = _counts[path]!;
      if (n == 1) {
        _counts.remove(path);
      } else {
        _counts[path] = n - 1;
      }
      if (temporary) await _releaseTemporary(path);
    });
  }

  AudioArtifactPin? pinTemporaryIfOwned(String path) =>
      _temporary.containsKey(path) ? pin(path) : null;

  int pinCount(String path) => _counts[path] ?? 0;
  bool isPinned(String path) => pinCount(path) > 0;
}

class AudioArtifactPin {
  AudioArtifactPin._(this._release);
  Future<void> Function()? _release;
  Future<void>? _drain;
  void release() => unawaited(releaseAndDrain());

  Future<void> releaseAndDrain() {
    if (_drain case final drain?) return drain;
    final release = _release;
    _release = null;
    return _drain = release?.call() ?? Future<void>.value();
  }
}
