import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/speech_annotation.dart';
import 'package:read_aloud/src/services/audio_artifact_store.dart';
import 'package:read_aloud/src/services/generated_audio_cache.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';
import 'package:read_aloud/src/services/synthesis_boundary_policy.dart';

void main() {
  late Directory root;
  late GeneratedAudioCache store;
  final identity = artifactIdentity('render identity');
  final needsArm64 = RadocFlacDecoder.isSupported ? false : 'macOS arm64 FLAC';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('generated-audio-test-');
    store = GeneratedAudioCache(root);
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'legacy WAV misses, one render commits FLAC, warm read is exact',
    () async {
      final oldWav = _wav(rate: 44100, variant: 1);
      final newWav = _wav(rate: 44100);
      final old = AudioArtifactStore(
        root,
      ).publish(identity: identity, wav: oldWav, metadata: {'voice': 'old'});
      expect(await store.lookup(identity), isNull);

      var renders = 0;
      Future<AudioArtifact> readOrRender() async {
        final reusable = await store.lookup(identity);
        if (reusable != null) return reusable;
        renders++;
        return (await store.publish(
          identity: identity,
          wav: newWav,
          metadata: {'voice': 'current', 'revision': 7},
        ))!;
      }

      final fresh = await readOrRender();
      final warm = await readOrRender();
      expect(renders, 1);
      expect(warm.audioPath, fresh.audioPath);
      expect(warm.metadata, containsPair('voice', 'current'));
      expect(warm.metadata, containsPair('revision', 7));
      expect(warm.sampleRate, 44100);
      expect(await readGeneratedAudioWav(warm.audioPath), newWav);
      expect(_generationFiles(warm), [
        'audio.flac',
        'audio.json',
        'manifest.json',
      ]);
      expect(await File(old.audioPath).readAsBytes(), oldWav);

      final projected = File('${root.path}/owner.wav');
      final progress = <int>[];
      await materializeGeneratedAudioWav(
        warm.audioPath,
        projected,
        onProgress: (frames) async => progress.add(frames),
      );
      expect(await projected.readAsBytes(), newWav);
      expect(progress, [65536, warm.frames]);
      expect(await File(warm.audioPath).length(), lessThan(newWav.length));
    },
    skip: needsArm64,
  );

  test(
    'keeps native sample grids with one, partial and multiple FLAC blocks',
    () async {
      for (final (rate, frames) in [
        (16000, 192),
        (22050, 4095),
        (24000, 4096),
        (44100, 4097),
        (48000, 8301),
        (96000, 12000),
      ]) {
        final wav = _wav(rate: rate, frames: frames);
        final output = await store.publish(
          identity: artifactIdentity(rate),
          wav: wav,
          metadata: {},
        );
        expect(output, isNotNull, reason: '$rate Hz, $frames frames');
        expect(output!.sampleRate, rate);
        expect(output.frames, frames);
        expect(await readGeneratedAudioWav(output.audioPath), wav);
      }
    },
    skip: needsArm64,
  );

  test(
    'strict FLAC minimum leaves valid short PCM uncached and unchanged',
    () async {
      final wav = _wav(rate: 44100, frames: 191);
      expect(
        await store.publish(identity: identity, wav: wav, metadata: {}),
        isNull,
      );
      expect(await store.lookup(identity), isNull);
      expect(await root.list().toList(), isEmpty);
      final fallback = await AudioArtifactPins.writeTemporaryWav(wav);
      final writer = AudioArtifactPins.adoptTemporary(fallback.path);
      try {
        expect(await fallback.readAsBytes(), wav);
      } finally {
        await writer.releaseAndDrain();
      }
      expect(await fallback.parent.exists(), isFalse);
    },
  );

  test(
    'cancellation during encode or before rename releases only own stage',
    () async {
      final wav = _wav();
      final foreign = Directory('${root.path}/.stage-foreign')..createSync();
      for (final precommit in [false, true]) {
        var observedPhase = false;
        await expectLater(
          store.publish(
            identity: identity,
            wav: wav,
            metadata: {},
            checkpoint: () async {
              for (final stage in root.listSync().whereType<Directory>()) {
                if (!stage.path
                    .split(Platform.pathSeparator)
                    .last
                    .startsWith('.encode-')) {
                  continue;
                }
                if (precommit
                    ? File('${stage.path}/manifest.json').existsSync()
                    : File('${stage.path}/audio.flac').existsSync()) {
                  observedPhase = true;
                  throw const _Stopped();
                }
              }
            },
          ),
          throwsA(isA<_Stopped>()),
        );
        expect(observedPhase, isTrue);
        expect(await store.lookup(identity), isNull);
        expect(foreign.existsSync(), isTrue);
        expect(
          root.listSync().where((entry) => entry.path.contains('.encode-')),
          isEmpty,
        );
      }
      final retry = (await store.publish(
        identity: identity,
        wav: wav,
        metadata: {},
      ))!;
      final projection = File('${root.path}/cancelled.wav');
      await expectLater(
        materializeGeneratedAudioWav(
          retry.audioPath,
          projection,
          onProgress: (_) async => throw const _Stopped(),
        ),
        throwsA(isA<_Stopped>()),
      );
      expect(await projection.exists(), isFalse);
      expect(await readGeneratedAudioWav(retry.audioPath), wav);
    },
    skip: needsArm64,
  );

  test(
    'corruption misses and a retry never rewrites the referenced FLAC',
    () async {
      final wav = _wav();
      final corrupt = (await store.publish(
        identity: identity,
        wav: wav,
        metadata: {},
      ))!;
      final file = File(corrupt.audioPath);
      final damaged = await file.readAsBytes();
      damaged[damaged.length - 7] ^= 1;
      await file.writeAsBytes(damaged);
      expect(await store.lookup(identity), isNull);
      final projection = File('${root.path}/corrupt.wav');
      await expectLater(
        materializeGeneratedAudioWav(corrupt.audioPath, projection),
        throwsFormatException,
      );
      expect(await projection.exists(), isFalse);
      final valid = (await store.publish(
        identity: identity,
        wav: wav,
        metadata: {},
      ))!;
      expect(corrupt.audioPath, isNot(valid.audioPath));
      expect(await file.readAsBytes(), damaged);
      expect(await readGeneratedAudioWav(valid.audioPath), wav);
    },
    skip: needsArm64,
  );

  test(
    'concurrent same-PCM publishers converge and varied PCM keeps its own path',
    () async {
      final path = root.path;
      final other = _wav(variant: 1);
      final results = await Future.wait([
        _publishInWorker(path, identity, _wav()),
        _publishInWorker(path, identity, _wav()),
        _publishInWorker(path, identity, other),
      ]);
      expect(results[0].audioPath, results[1].audioPath);
      expect(results[0].audioPath, isNot(results[2].audioPath));
      expect(await readGeneratedAudioWav(results[0].audioPath), _wav());
      expect(await readGeneratedAudioWav(results[2].audioPath), other);
      expect(Directory('${root.path}/$identity').listSync(), hasLength(2));
    },
    skip: needsArm64,
  );

  test(
    'live boundary correction stores and reuses only exact FLAC derivatives',
    () async {
      final wav = _wav(rate: 44100, leadingFrames: 11025);
      final raw = (await store.publish(
        identity: identity,
        wav: wav,
        metadata: {'voice': 'fixture'},
      ))!;
      Future<
        ({
          AudioArtifact artifact,
          BoundaryCorrectionOutcome outcome,
          bool temporary,
        })
      >
      correct() => const SynthesisBoundaryPolicy().correctGeneratedAudio(
        chunkId: 'fixture',
        rawPath: raw.audioPath,
        rawWav: wav,
        boundaryClass: BreakClass.sentence,
        isInitialChunk: true,
        isResumedChunk: false,
      );
      final first = await correct();
      final second = await correct();
      expect(first.outcome.applied, isTrue);
      expect(second.temporary, isFalse);
      expect(second.artifact.audioPath, first.artifact.audioPath);
      final result = await readGeneratedAudioWav(first.artifact.audioPath);
      final trimmedFrames = raw.frames - first.artifact.frames;
      expect(result.sublist(44), wav.sublist(44 + trimmedFrames * 2));
      expect(first.artifact.sampleRate, 44100);
      expect(
        root.listSync(recursive: true).where((f) => f.path.endsWith('.wav')),
        isEmpty,
      );
    },
    skip: needsArm64,
  );

  test(
    'producer, native and export pins retain temporary WAV until last drain',
    () async {
      final file = await AudioArtifactPins.writeTemporaryWav(_wav(frames: 100));
      final producer = AudioArtifactPins.adoptTemporary(file.path);
      final native = AudioArtifactPins.shared.pinTemporaryIfOwned(file.path)!;
      final export = AudioArtifactPins().pin(file.path);
      await producer.releaseAndDrain();
      await native.releaseAndDrain();
      expect(await file.exists(), isTrue);
      await export.releaseAndDrain();
      expect(await file.parent.exists(), isFalse);
      expect(AudioArtifactPins.shared.pinTemporaryIfOwned(file.path), isNull);
    },
  );
}

List<String> _generationFiles(AudioArtifact artifact) => File(
  artifact.audioPath,
).parent.listSync().map((file) => file.uri.pathSegments.last).toList()..sort();

Future<AudioArtifact> _publishInWorker(
  String path,
  String identity,
  Uint8List wav,
) => Isolate.run(
  () async => (await GeneratedAudioCache(Directory(path)).publish(
    identity: identity,
    wav: wav,
    metadata: jsonDecode('{"worker":true}'),
  ))!,
);

Uint8List _wav({
  int rate = 24000,
  int frames = 70001,
  int variant = 0,
  int leadingFrames = 0,
}) {
  final header = encodePcmWavHeader(
    PcmFormat(sampleRate: rate, channelCount: 1, bitsPerSample: 16),
    frames * 2,
  );
  final result = Uint8List(header.length + frames * 2)..setAll(0, header);
  final data = ByteData.sublistView(result);
  for (var frame = leadingFrames; frame < frames; frame++) {
    data.setInt16(
      44 + frame * 2,
      (frame % 127 - 63) * 275 + variant,
      Endian.little,
    );
  }
  data.setInt16(result.length - 2, -32768, Endian.little);
  return result;
}

class _Stopped implements Exception {
  const _Stopped();
}
