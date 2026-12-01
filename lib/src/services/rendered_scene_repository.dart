import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../models/native_speech_turn.dart';
import 'audio_artifact_store.dart';
import 'generated_audio_cache.dart';
import 'tts_engine.dart';

class RenderedSceneCancelled implements Exception {
  const RenderedSceneCancelled();
  @override
  String toString() => 'Rendered scene operation cancelled.';
}

/// A validated FLAC asset originating in the generated scene repository.
/// Portable package sources and caller-supplied file paths use separate APIs.
class GeneratedSceneAudio {
  const GeneratedSceneAudio._(
    this.path,
    this.wavSha256,
    this.frameCount,
    this.sampleRate,
  );

  final String path;
  final String wavSha256;
  final int frameCount;
  final int sampleRate;

  Future<void> materializeWav(
    File destination, {
    required Future<void> Function() checkpoint,
    Future<void> Function(int completedFrames)? onProgress,
  }) => materializeGeneratedAudioWav(
    path,
    destination,
    checkpoint: checkpoint,
    onProgress: onProgress,
  );
}

/// Validated scene evidence. Paths are resolved locally, never identity inputs.
/// Source spans are global; startOffset remains local to prepared text.
sealed class RenderedSceneEvidence {
  RenderedSceneEvidence._(this.metadata);
  final Map<String, dynamic> metadata;
  bool get hasRawAudio => metadata['rawAudioArtifactIdentity'] != null;
  String get sourceId => metadata['sourceId'] as String;
  String get sceneId => metadata['sceneId'] as String;
  String get dependencyDigest => metadata['dependencyDigest'] as String;
  String get rawDependencyDigest => metadata['rawDependencyDigest'] as String;
  Map<String, dynamic> get dependencies =>
      metadata['dependencies'] as Map<String, dynamic>;
  Map<String, dynamic> get provenance =>
      metadata['provenance'] as Map<String, dynamic>;
  Map<String, dynamic> get intent => metadata['intent'] as Map<String, dynamic>;
  int get startWordIndex => metadata['startWordIndex'] as int;
  int get endWordIndex => metadata['endWordIndex'] as int;
  int get startOffset => metadata['startOffset'] as int;
  String get text => metadata['text'] as String;
  String get engineSpeakText => metadata['engineSpeakText'] as String;
  int get sampleRate => metadata['sampleRate'] as int;
  int get channels => 1;
  int get frameCount => metadata['frameCount'] as int;
  Duration get duration =>
      Duration(microseconds: (frameCount * 1000000 / sampleRate).round());
  List<NativeSpeechTurn> get sceneTurns => List.unmodifiable(
    (metadata['turns'] as List).map(
      (v) => NativeSpeechTurn.fromMap(Map<String, dynamic>.from(v as Map)),
    ),
  );
}

class StoredRenderedScene extends RenderedSceneEvidence {
  StoredRenderedScene._(super.metadata, this.audio, this.rawAudio) : super._();
  final GeneratedSceneAudio audio;
  final GeneratedSceneAudio? rawAudio;
  String get audioPath => audio.path;
  String? get rawAudioPath => rawAudio?.path;
}

/// Synthesized playback can still proceed if the valid WAV falls outside the
/// cache's encoder profile. Its staging owner drains and removes these files.
class TransientRenderedScene extends RenderedSceneEvidence {
  TransientRenderedScene._(super.metadata, this.audioPath, this.rawAudioPath)
    : super._();
  final String audioPath;
  final String? rawAudioPath;
}

/// One active operation and no waiting queue. The owning isolate snapshots small
/// scene evidence and owns admission; a disposable platform isolate owns JSON,
/// FLAC encoding/checksums and validated reads. Cancellation cooperatively
/// drains its staging and native codec before releasing artifact pins or
/// permitting another operation. The owner isolate's current check and atomic
/// metadata rename form the admission linearization point. Failed/cancelled
/// attempts may leave unreferenced complete artifacts.
class RenderedSceneRepository {
  RenderedSceneRepository(
    this.root, {
    this.timeout = const Duration(seconds: 30),
  });
  final Directory root;
  final Duration timeout;
  static const maxScenes = 10000;
  static const maxMetadataBytes = 2 * 1024 * 1024;
  static const maxAudioBytes = 64 * 1024 * 1024;
  static const _sceneIndex = 'scenes-flac-v2';
  _SceneJob? _active;
  bool _disposed = false;
  int get activeCount => _active == null ? 0 : 1;

  /// A valid source outside the encoder profile remains available to the
  /// current producer; it contributes no reusable scene.
  Future<StoredRenderedScene?> publish(
    TtsFinalizedAudioScene scene, {
    required String sourceId,
    required Map<String, dynamic> intent,
    ({Directory directory, void Function(TransientRenderedScene) accept})?
    fallback,
  }) async {
    if (!scene.isCurrent()) throw const RenderedSceneCancelled();
    final pins = [
      AudioArtifactPins.shared.pin(scene.audioPath),
      if (scene.rawAudioPath != null)
        AudioArtifactPins.shared.pin(scene.rawAudioPath!),
    ];
    try {
      final result = await _execute(
        {
          'operation': 'publish',
          'sourceId': sourceId,
          'intent': intent,
          if (fallback != null) 'fallback': fallback.directory.absolute.path,
          'text': scene.text,
          'engineSpeakText': scene.engineSpeakText,
          'startWordIndex': scene.startWordIndex,
          'endWordIndex': scene.endWordIndex,
          'startOffset': scene.startOffset,
          'turns': scene.sceneTurns.map((t) => t.toMap()).toList(),
          'bindings': scene.preparedBindings.map((b) => b.toMap()).toList(),
          'audioPath': scene.audioPath,
          'rawAudioPath': scene.rawAudioPath,
          'engineId': scene.engineId,
          'engineVersion': scene.engineVersion,
          'normalizationVersion': scene.normalizationVersion,
          'capabilityProfileId': scene.capabilityProfileId,
          'synthesisIdentity': scene.synthesisIdentity,
          'translationSignature': scene.translationSignature,
          'synthesisRate': scene.synthesisRate,
          'rawArtifactIdentity': scene.rawArtifactIdentity,
          'predecessorRawArtifactIdentity':
              scene.predecessorRawArtifactIdentity,
          'boundaryPolicyVersion': scene.boundaryPolicyVersion,
          'boundaryClass': scene.boundaryClass,
          'trailingSilenceMicros': scene.trailingSilenceMicros,
        },
        isCurrent: scene.isCurrent,
        cancelled: scene.cancelled,
      );
      if (result is TransientRenderedScene) {
        fallback!.accept(result);
        return null;
      }
      return result as StoredRenderedScene?;
    } finally {
      for (final pin in pins) {
        pin.release();
      }
    }
  }

  /// Explicit export enumeration, bounded independently of document length.
  /// Returns the newest admitted version of each stable source span, in order.
  /// Corruption fails visibly rather than masquerading as EOF or empty coverage.
  Future<List<StoredRenderedScene>> scenesForSource(
    String sourceId, {
    int limit = maxScenes,
    bool Function()? isCurrent,
  }) async {
    if (limit < 1 || limit > maxScenes) {
      throw ArgumentError.value(limit, 'limit');
    }
    return (await _execute({
          'operation': 'read',
          'sourceId': sourceId,
          'limit': limit,
        }, isCurrent: isCurrent))
        as List<StoredRenderedScene>;
  }

  Future<StoredRenderedScene?> sceneAt(
    String sourceId,
    int word, {
    Map<String, dynamic>? intent,
    bool Function()? isCurrent,
  }) async =>
      (await _execute({
            'operation': 'read',
            'sourceId': sourceId,
            'word': word,
            'intent': intent,
            'limit': maxScenes,
          }, isCurrent: isCurrent))
          as StoredRenderedScene?;

  /// Playback already knows scene starts from its bounded source manifest.
  /// Read only that span's versions; never enumerate a whole book to start audio.
  Future<StoredRenderedScene?> sceneStartingAt(
    String sourceId,
    int startWord, {
    bool Function()? isCurrent,
    Future<void>? cancelled,
  }) async =>
      (await _execute(
            {
              'operation': 'read',
              'sourceId': sourceId,
              'word': startWord,
              'exactStart': true,
              'limit': 1,
            },
            isCurrent: isCurrent,
            cancelled: cancelled,
          ))
          as StoredRenderedScene?;

  Future<void> cancelAndDrain() async {
    final job = _active;
    if (job == null) return;
    job.cancel();
    await job.drained.future;
  }

  Future<void> dispose() async {
    _disposed = true;
    await cancelAndDrain();
  }

  Future<Object?> _execute(
    Map<String, dynamic> request, {
    bool Function()? isCurrent,
    Future<void>? cancelled,
  }) async {
    if (_disposed) throw StateError('Rendered scene repository is disposed.');
    if (_active != null) throw StateError('Rendered scene repository is busy.');
    final job = _SceneJob();
    _active = job;
    // Copy mutable caller evidence before the first suspension. PCM never crosses
    // this port; only bounded scene evidence and local file paths do.
    final messages = ReceivePort();
    final response = Completer<Map<String, dynamic>>();
    final exited = Completer<void>();
    final subscription = messages.listen((message) {
      if (message == null) {
        if (!exited.isCompleted) exited.complete();
        if (!response.isCompleted) {
          response.completeError(
            StateError('Scene worker exited without result.'),
          );
        }
      } else if (message is SendPort) {
        job.commands = message;
        if (job.cancelled) message.send('cancel');
      } else if (message is List) {
        if (!response.isCompleted) {
          response.completeError(StateError('$message'));
        }
      } else if (!response.isCompleted) {
        response.complete(Map<String, dynamic>.from(message as Map));
      }
    });
    Isolate? worker;
    Timer? timer;
    File? stage;
    try {
      final snapshot = _copyJson(request) as Map<String, dynamic>;
      cancelled?.then((_) => job.cancel(), onError: (Object _) => job.cancel());
      timer = Timer(timeout, job.cancel);
      worker = await Isolate.spawn(
        _sceneWorker,
        {...snapshot, 'root': root.path, 'reply': messages.sendPort},
        onExit: messages.sendPort,
        onError: messages.sendPort,
      );
      final result = await response.future;
      if (result['stage'] case final String path) stage = File(path);
      if (job.cancelled || !(isCurrent?.call() ?? true)) {
        throw const RenderedSceneCancelled();
      }
      if (result['error'] != null) {
        throw FormatException(result['error'] as String);
      }
      if (request['operation'] == 'publish') {
        if (result['unsupported'] == true) return null;
        if (result['transient'] case final TransientRenderedScene transient) {
          return transient;
        }
        // Tiny atomic commit only. All serialization, flush and parent creation
        // happened in the worker. No await may split current-check and rename.
        stage!.renameSync(result['destination'] as String);
        stage = null;
        return _stored(result['scene'] as Map<String, dynamic>);
      }
      final scenes = (result['scenes'] as List)
          .map((v) => _stored(Map<String, dynamic>.from(v as Map)))
          .toList(growable: false);
      return request.containsKey('word')
          ? (scenes.isEmpty ? null : scenes.single)
          : scenes;
    } finally {
      timer?.cancel();
      try {
        if (worker != null) await exited.future;
        if (stage != null && await stage.exists()) await stage.delete();
      } finally {
        await subscription.cancel();
        messages.close();
        _active = null;
        job.drained.complete();
      }
    }
  }
}

class _SceneJob {
  final drained = Completer<void>();
  SendPort? commands;
  bool cancelled = false;

  void cancel() {
    if (cancelled || drained.isCompleted) return;
    cancelled = true;
    commands?.send('cancel');
  }
}

Object? _copyJson(Object? value) {
  if (value is Map) {
    return <String, dynamic>{
      for (final entry in value.entries)
        entry.key as String: _copyJson(entry.value),
    };
  }
  if (value is List) return value.map(_copyJson).toList();
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  throw ArgumentError('Scene evidence must be JSON data.');
}

Object? _freezeJson(Object? value) {
  if (value is Map) {
    return Map<String, dynamic>.unmodifiable({
      for (final entry in value.entries)
        entry.key as String: _freezeJson(entry.value),
    });
  }
  if (value is List) return List.unmodifiable(value.map(_freezeJson));
  return value;
}

StoredRenderedScene _stored(Map<String, dynamic> value) =>
    StoredRenderedScene._(
      _freezeJson(value['metadata']) as Map<String, dynamic>,
      value['audio'] as GeneratedSceneAudio,
      value['rawAudio'] as GeneratedSceneAudio?,
    );

Future<void> _sceneWorker(Map<String, dynamic> request) async {
  final reply = request['reply'] as SendPort;
  final commands = ReceivePort();
  var cancelled = false;
  final subscription = commands.listen((_) => cancelled = true);
  reply.send(commands.sendPort);
  Future<void> checkpoint() async {
    await Future<void>.delayed(Duration.zero);
    if (cancelled) throw const RenderedSceneCancelled();
  }

  try {
    final result = request['operation'] == 'publish'
        ? await _stageScene(request, checkpoint)
        : await _readScenes(request, checkpoint);
    reply.send(result);
  } catch (error) {
    reply.send({'error': 'Rendered scene persistence: $error'});
  } finally {
    await subscription.cancel();
    commands.close();
  }
}

Future<Map<String, dynamic>> _stageScene(
  Map<String, dynamic> r,
  Future<void> Function() checkpoint,
) async {
  final source = r['sourceId'] as String;
  final start = r['startWordIndex'] as int;
  final end = r['endWordIndex'] as int;
  if (source.isEmpty ||
      start < 0 ||
      end <= start ||
      (r['synthesisRate'] as num) <= 0) {
    throw const FormatException('Invalid source scene span or rate.');
  }
  final sceneId = artifactIdentity([
    'rendered-source-span-v1',
    source,
    start,
    end,
  ]);
  final usedVoices = (r['turns'] as List)
      .map((t) => (t as Map)['voice'])
      .toSet();
  final bindings =
      (r['bindings'] as List)
          .where((b) => usedVoices.contains((b as Map)['voiceId']))
          .map((v) {
            final b = v as Map;
            return {
              for (final k in [
                'voiceId',
                'voiceDigest',
                'modelDigest',
                'engineVersion',
                'pronunciationProfileId',
              ])
                k: b[k],
            };
          })
          .toList()
        ..sort((a, b) => artifactIdentity(a).compareTo(artifactIdentity(b)));
  final rawDependencies = <String, dynamic>{
    'canonicalDirections': (r['intent'] as Map)['canonicalDirections'],
    for (final key in [
      'text',
      'engineSpeakText',
      'engineId',
      'engineVersion',
      'normalizationVersion',
      'capabilityProfileId',
      'synthesisIdentity',
      'translationSignature',
      'synthesisRate',
    ])
      key: r[key],
    'turns': (r['turns'] as List).map((v) {
      final t = v as Map;
      return {
        for (final k in [
          'voice',
          'text',
          'startWord',
          'endWord',
          'bindingFingerprint',
          'castId',
          'directions',
        ])
          k: t[k],
      };
    }).toList(),
    'bindings': bindings,
  };
  final rawDigest = artifactIdentity(rawDependencies);
  final dependencies = {
    'raw': rawDependencies,
    'predecessorRawArtifactIdentity': r['predecessorRawArtifactIdentity'],
    'boundaryPolicyVersion': r['boundaryPolicyVersion'],
  };
  final digest = artifactIdentity(dependencies);
  final store = GeneratedAudioCache(Directory('${r['root']}/artifacts'));
  Future<({AudioArtifact? asset, String digest, WavFormat format})> storeAudio(
    String path,
    String kind,
  ) async {
    await checkpoint();
    final file = File(path);
    if (await file.length() > RenderedSceneRepository.maxAudioBytes) {
      throw const FormatException('Scene audio exceeds bounded size.');
    }
    final bytes = await readGeneratedAudioWav(
      path,
      maximumWavBytes: RenderedSceneRepository.maxAudioBytes,
      checkpoint: checkpoint,
    );
    // Local immutable storage uses content identity. Captured synthesis/raw keys
    // remain provenance and never let incorrect upstream reuse replace bytes.
    final digest = sha256.convert(bytes).toString();
    final format = AudioArtifactStore.validateWav(bytes);
    final asset = await store.publish(
      identity: digest,
      wav: bytes,
      metadata: {'kind': kind},
      checkpoint: checkpoint,
    );
    return (asset: asset, digest: digest, format: format);
  }

  final finalPath = r['audioPath'] as String;
  final finalAudio = await storeAudio(finalPath, 'final');
  final fallback = r['fallback'] as String?;
  if (finalAudio.asset == null && fallback == null) {
    return {'unsupported': true};
  }
  final rawPath = r['rawAudioPath'] as String?;
  final raw = switch (rawPath) {
    null => null,
    final path when path == finalPath => finalAudio,
    final path => await storeAudio(path, 'raw'),
  };
  final metadata = <String, dynamic>{
    'schema': 2,
    'sourceId': source,
    'sceneId': sceneId,
    'dependencyDigest': digest,
    'rawDependencyDigest': rawDigest,
    'dependencies': dependencies,
    'provenance': {
      'rawArtifactIdentity': r['rawArtifactIdentity'],
      'predecessorRawArtifactIdentity': r['predecessorRawArtifactIdentity'],
      'boundaryPolicyVersion': r['boundaryPolicyVersion'],
      'boundaryClass': r['boundaryClass'],
      'trailingSilenceMicros': r['trailingSilenceMicros'],
      'bindings': r['bindings'],
    },
    for (final key in [
      'intent',
      'text',
      'engineSpeakText',
      'startWordIndex',
      'endWordIndex',
      'startOffset',
      'turns',
    ])
      key: r[key],
    'audioArtifactIdentity': finalAudio.digest,
    'rawAudioArtifactIdentity': raw?.digest,
    'sampleRate': finalAudio.format.sampleRate,
    'channels': 1,
    'frameCount': finalAudio.format.frames,
    'committedMicros': DateTime.now().microsecondsSinceEpoch,
  };
  final envelope = jsonEncode({
    'metadata': metadata,
    'checksum': artifactIdentity(metadata),
  });
  if (utf8.encode(envelope).length > RenderedSceneRepository.maxMetadataBytes) {
    throw const FormatException('Scene metadata exceeds bounded size.');
  }
  if (finalAudio.asset == null || (raw != null && raw.asset == null)) {
    if (fallback == null) return {'unsupported': true};
    Future<String> stageWav(String path, String digest, String name) async {
      final target = File('$fallback/$name.wav');
      await materializeGeneratedAudioWav(path, target, checkpoint: checkpoint);
      if ((await sha256.bind(target.openRead()).first).toString() != digest) {
        throw const FormatException('Transient scene source changed.');
      }
      return target.path;
    }

    final finalWav = await stageWav(finalPath, finalAudio.digest, 'final');
    final rawWav = raw == null
        ? null
        : await stageWav(rawPath!, raw.digest, 'raw');
    return {
      'transient': TransientRenderedScene._(
        _freezeJson(metadata) as Map<String, dynamic>,
        finalWav,
        rawWav,
      ),
    };
  }
  await checkpoint();
  final directory = await Directory(
    '${r['root']}/${RenderedSceneRepository._sceneIndex}/${artifactIdentity(source)}/$start',
  ).create(recursive: true);
  final nonce = List.generate(
    4,
    (_) => Random.secure().nextInt(1 << 32),
  ).join('-');
  final file = File('${directory.path}/.stage-$nonce');
  try {
    await file.writeAsString(envelope, flush: true);
    await checkpoint();
    // Committed versions retain their dependencies. The nonce disambiguates
    // independent writers with the same source and timestamp.
    return {
      'stage': file.path,
      'destination':
          '${directory.path}/$sceneId-$digest-${metadata['committedMicros']}-$nonce.json',
      'scene': {
        'metadata': metadata,
        'audio': _generatedSceneAudio(finalAudio.asset!),
        'rawAudio': raw == null ? null : _generatedSceneAudio(raw.asset!),
      },
    };
  } catch (_) {
    if (await file.exists()) await file.delete();
    rethrow;
  }
}

GeneratedSceneAudio _generatedSceneAudio(AudioArtifact asset) =>
    GeneratedSceneAudio._(
      asset.audioPath,
      asset.identity,
      asset.frames,
      asset.sampleRate,
    );

bool _validSceneAudio(AudioArtifact? artifact) =>
    artifact != null &&
    artifact.metadata['generatedWavSha256'] == artifact.identity &&
    artifact.frames <= (RenderedSceneRepository.maxAudioBytes - 44) ~/ 2;

Future<Map<String, dynamic>> _readSceneMetadata(
  File file,
  String source,
) async {
  if (await file.length() > RenderedSceneRepository.maxMetadataBytes) {
    throw const FormatException('Oversized scene metadata.');
  }
  final envelope = jsonDecode(await file.readAsString());
  if (envelope is! Map<String, dynamic> ||
      envelope['metadata'] is! Map<String, dynamic>) {
    throw const FormatException('Invalid scene metadata envelope.');
  }
  final m = envelope['metadata'] as Map<String, dynamic>;
  final start = m['startWordIndex'];
  final end = m['endWordIndex'];
  final dependencies = m['dependencies'];
  if (envelope['checksum'] != artifactIdentity(m) ||
      m['schema'] != 2 ||
      m['sourceId'] != source ||
      m['channels'] != 1 ||
      start is! int ||
      end is! int ||
      start < 0 ||
      end <= start ||
      m['committedMicros'] is! int ||
      m['sceneId'] !=
          artifactIdentity(['rendered-source-span-v1', source, start, end]) ||
      dependencies is! Map ||
      m['dependencyDigest'] != artifactIdentity(dependencies) ||
      m['rawDependencyDigest'] != artifactIdentity(dependencies['raw'])) {
    throw const FormatException('Invalid scene metadata identity/checksum.');
  }
  return m;
}

Future<Map<String, dynamic>> _readScenes(
  Map<String, dynamic> r,
  Future<void> Function() checkpoint,
) async {
  final source = r['sourceId'] as String;
  final directory = Directory(
    '${r['root']}/${RenderedSceneRepository._sceneIndex}/${artifactIdentity(source)}${r['exactStart'] == true ? '/${r['word']}' : ''}',
  );
  if (!directory.existsSync()) return {'scenes': <Object>[]};
  final store = GeneratedAudioCache(Directory('${r['root']}/artifacts'));
  final selected = <String, Map<String, dynamic>>{};
  final brokenReceipts = <int, int>{};
  var count = 0;
  await for (final entry in directory.list(
    followLinks: false,
    recursive: r['exactStart'] != true,
  )) {
    await checkpoint();
    if (entry is! File || !entry.path.endsWith('.json')) continue;
    if (++count > RenderedSceneRepository.maxScenes * 4) {
      throw const FormatException(
        'Scene version count exceeds bounded enumeration.',
      );
    }
    final indexedStart = int.tryParse(
      entry.parent.uri.pathSegments.where((segment) => segment.isNotEmpty).last,
    );
    final parts = entry.uri.pathSegments.last.split('-');
    final indexedMicros = parts.length < 4 ? null : int.tryParse(parts[2]);
    Map<String, dynamic> m;
    try {
      m = await _readSceneMetadata(entry, source);
      if (m['startWordIndex'] != indexedStart ||
          m['committedMicros'] != indexedMicros) {
        throw const FormatException('Scene metadata index changed.');
      }
    } on FormatException {
      if (indexedStart == null || indexedMicros == null) rethrow;
      brokenReceipts.update(
        indexedStart,
        (previous) => max(previous, indexedMicros),
        ifAbsent: () => indexedMicros,
      );
      continue;
    }
    if (r.containsKey('word') &&
        ((r['word'] as int) < (m['startWordIndex'] as int) ||
            (r['word'] as int) >= (m['endWordIndex'] as int))) {
      continue;
    }
    if (r['intent'] != null &&
        artifactIdentity(r['intent']) != artifactIdentity(m['intent'])) {
      continue;
    }
    final id = m['sceneId'] as String;
    final previous = selected[id];
    if (previous == null ||
        (m['committedMicros'] as int) > (previous['committedMicros'] as int)) {
      selected[id] = m;
    }
    if (!r.containsKey('word') && selected.length > (r['limit'] as int)) {
      throw const FormatException('Scene count exceeds requested limit.');
    }
  }
  final ordered = selected.values.toList()
    ..sort(
      (a, b) =>
          (a['startWordIndex'] as int).compareTo(b['startWordIndex'] as int),
    );
  // Report corruption until a newer matching receipt supersedes it. A corrupt
  // historical version must not poison the immutable replacement on every read.
  for (final m in ordered) {
    final start = m['startWordIndex'] as int;
    final broken = brokenReceipts[start];
    if (broken != null && (m['committedMicros'] as int) > broken) {
      brokenReceipts.remove(start);
    }
  }
  if (brokenReceipts.isNotEmpty) {
    throw const FormatException('Invalid scene metadata identity/checksum.');
  }
  if (r.containsKey('word') && ordered.length > 1) {
    // A changed scene partition may retain older overlapping history. Select the
    // newest admitted span for point lookup; export rejects ambiguous coverage.
    ordered.sort(
      (a, b) =>
          (b['committedMicros'] as int).compareTo(a['committedMicros'] as int),
    );
    ordered.removeRange(1, ordered.length);
  }
  var previousEnd = -1;
  final result = <Map<String, dynamic>>[];
  for (final m in ordered) {
    if ((m['startWordIndex'] as int) < previousEnd) {
      throw const FormatException('Overlapping stored scene coverage.');
    }
    previousEnd = m['endWordIndex'] as int;
    final audio = await store.lookup(
      m['audioArtifactIdentity'] as String,
      checkpoint: checkpoint,
    );
    final rawId = m['rawAudioArtifactIdentity'] as String?;
    final raw = rawId == null
        ? null
        : await store.lookup(rawId, checkpoint: checkpoint);
    if (!_validSceneAudio(audio) ||
        (rawId != null && !_validSceneAudio(raw)) ||
        audio!.frames != m['frameCount'] ||
        audio.sampleRate != m['sampleRate']) {
      throw const FormatException('Missing or corrupt stored scene audio.');
    }
    // Validate turn evidence before exposing it to the player/controller.
    for (final t in m['turns'] as List) {
      NativeSpeechTurn.fromMap(Map<String, dynamic>.from(t as Map));
    }
    result.add({
      'metadata': m,
      'audio': _generatedSceneAudio(audio),
      'rawAudio': raw == null ? null : _generatedSceneAudio(raw),
    });
  }
  return {'scenes': result};
}
