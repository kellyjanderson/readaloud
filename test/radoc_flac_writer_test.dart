import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/radoc_audio_manifest.dart';
import 'package:read_aloud/src/services/audio_placement.dart';
import 'package:read_aloud/src/services/exported_audio_assembler.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/radoc_audio_package.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';

const _rate = 24000;
const _scene = 'audio/scene.flac';
const _wavScene = 'audio/scene.wav';
const _prepared = 'prepared/0.json';
const _raw = 'raw/scene.wav';

void main() {
  late Directory root;
  late RadocAudioPackage package;
  late File prepared;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('radoc-flac-writer-test-');
    package = RadocAudioPackage(cacheDirectory: root);
    prepared = await File(
      '${root.path}/prepared.json',
    ).writeAsString('{"display":"Read aloud","directions":["softly"]}');
  });

  tearDown(() async {
    await package.dispose();
    await root.delete(recursive: true);
  });

  test(
    'FLAC writing requires its supported runtime',
    () async {
      final output = File('${root.path}/unsupported.radoc');
      final source = await File(
        '${root.path}/audio.wav',
      ).writeAsBytes(_wav([1]));
      await expectLater(
        package.export(
          destination: output,
          manifest: _manifest(1),
          members: {_prepared: prepared, _scene: source},
        ),
        throwsA(_error('FLAC writing requires macOS arm64')),
      );
      expect(await output.exists(), isFalse);
    },
    skip: RadocFlacDecoder.isSupported,
  );

  group('macOS arm64 FLAC book writer', skip: !RadocFlacDecoder.isSupported, () {
    test(
      'reopens and republishes the exact A04 placed PCM and manifest',
      () async {
        final assembler = ExportedAudioAssembler();
        addTearDown(assembler.shutdown);
        final left = await File(
          '${root.path}/left.wav',
        ).writeAsBytes(_wav([32767, -32768, 1122, -3344, 0, 23]));
        final tail = List.generate(182, (index) => index.isEven ? 2081 : -1014);
        final right = await File(
          '${root.path}/right.wav',
        ).writeAsBytes(_wav([1122, -3344, 4455, -6677, 8899, ...tail]));
        final pause = SemanticAudioPause(
          intentId: 'one-explicit-pause',
          output: _interval(4, 7),
        );
        final assembled = await assembler.assemble(
          ExportedAudioAssemblyRequest(
            outputPath: '${root.path}/placed.wav',
            engineId: 'fixture',
            engineVersion: '1',
            documentId: 'document',
            documentTitle: 'Portable audio',
            sourceDescription: 'synthesis-free fixture',
            voiceId: 'narrator',
            rate: 1,
            normalizationVersion: '1',
            chunks: [
              _chunk('left', left, 0, [
                _placed('left', 0, 4, 0, 4),
                _placed('left', 4, 5, 4, 5, pause: pause),
              ]),
              _chunk('right', right, 1, [
                AudioPlacement.silence(output: _interval(5, 7), pause: pause),
                _placed('right', 7, 192, 2, 187),
              ]),
            ],
          ),
        );
        final placed = File(assembled.outputPath);
        final reference = _wav([
          32767,
          -32768,
          1122,
          -3344,
          0,
          0,
          0,
          4455,
          -6677,
          8899,
          ...tail,
        ]);
        expect(await placed.readAsBytes(), reference);
        final sidecar =
            jsonDecode(await File(assembled.sidecarPath).readAsString())
                as Map<String, dynamic>;
        final placements = [
          for (final chunk in sidecar['chunks'] as List)
            ...(chunk['placements'] as List),
        ];
        final manifest = _manifest(
          sidecar['frameCount'] as int,
          raw: true,
          placements: placements,
        );
        final output = File('${root.path}/book.radoc');
        final receipt = await package.export(
          destination: output,
          manifest: manifest,
          members: {_prepared: prepared, _scene: placed, _raw: right},
        );
        final stored = ZipDecoder().decodeBytes(await output.readAsBytes());
        final flac = stored.findFile(_scene)!.content as List<int>;
        expect(flac.take(4), ascii.encode('fLaC'));
        final member = receipt.members.singleWhere((m) => m.name == _scene);
        expect(member.sizeBytes, flac.length);
        expect(member.sha256, sha256.convert(flac).toString());

        // Remove sources before opening to prove that the archive is self-contained.
        final rawBytes = await right.readAsBytes();
        await placed.delete();
        await right.delete();
        await left.delete();
        await prepared.delete();
        final book = await package.open(output, materializeOpeningRange: true);
        expect(book.manifest.toJson(), receipt.toJson());
        final scene = book.manifest.scenes.single;
        expect(scene.frameCount, minRadocFlacEncodeFrames);
        expect(scene.provenance['resolvedPlacements'], placements);
        expect(scene.dependencies, {
          'directions': ['softly'],
        });
        expect(book.manifest.sourceId, 'source');
        expect(book.manifest.intent, {'title': 'Portable audio'});
        final wav = await package.materializeMember(book, _scene);
        expect(await wav.readAsBytes(), reference);
        expect(
          await package.readFlacFrames(
            book,
            _scene,
            firstFrame: 3,
            frameCount: 5,
          ),
          Uint8List.sublistView(reference, 44 + 6, 44 + 16),
        );
        final raw = await package.materializeMember(book, _raw);
        expect(await raw.readAsBytes(), rawBytes);
        final republished = File('${root.path}/republished.radoc');
        await package.export(
          destination: republished,
          manifest: book.manifest,
          members: {
            _prepared: File(book.openingRangePath!),
            _scene: wav,
            _raw: raw,
          },
        );
        final reopened = await package.open(republished);
        expect(reopened.manifest.scenes.single.toJson(), scene.toJson());
        expect(
          await (await package.materializeMember(
            reopened,
            _scene,
          )).readAsBytes(),
          reference,
        );
      },
    );

    test(
      'canceled encode, verification and publication clean up and can retry',
      () async {
        const frames = 139213;
        final pcm = _wav(
          List.generate(frames, (index) => (index * 641) % 65536 - 32768),
        );
        final source = await File('${root.path}/long.wav').writeAsBytes(pcm);
        final output = File('${root.path}/book.radoc');
        await package.export(
          destination: output,
          manifest: _manifest(frames, lossless: false),
          members: {_prepared: prepared, _wavScene: source},
        );
        final prior = await output.readAsBytes();
        final manifest = _manifest(frames);
        for (final interruptedStage in [
          'encode-flac',
          'verify-flac',
          'publication',
        ]) {
          var current = true;
          await expectLater(
            package.export(
              destination: output,
              manifest: manifest,
              members: {_prepared: prepared, _scene: source},
              isCurrent: () => current,
              onProgress: (progress) {
                if (progress.stage == interruptedStage &&
                    (interruptedStage == 'publication' ||
                        progress.completed > 0)) {
                  current = false;
                }
              },
            ),
            throwsA(isA<RadocPackageCancelled>()),
          );
          expect(current, isFalse);
          expect(await output.readAsBytes(), prior);
          expect(await _stages(root), isEmpty);
        }

        final legacy = await package.open(output);
        expect(legacy.manifest.formatVersion, RadocAudioManifest.version);
        expect(
          await (await package.materializeMember(
            legacy,
            _wavScene,
          )).readAsBytes(),
          pcm,
        );
        final progress = <RadocPackageProgress>[];
        await package.export(
          destination: output,
          manifest: manifest,
          members: {_prepared: prepared, _scene: source},
          onProgress: progress.add,
        );
        for (final stage in ['encode-flac', 'verify-flac']) {
          final events = progress.where((p) => p.stage == stage).toList();
          expect(events.map((p) => p.total).toSet(), {frames});
          expect(events.map((p) => p.unit).toSet(), {'frames'});
          expect(events.map((p) => p.completed), [0, 65536, 131072, frames]);
        }
        final book = await package.open(output);
        expect(
          await (await package.materializeMember(book, _scene)).readAsBytes(),
          pcm,
        );
        expect(await _stages(root), isEmpty);
      },
    );

    test('rejects a valid FLAC that decodes to different PCM', () async {
      final source = await File(
        '${root.path}/source.wav',
      ).writeAsBytes(_wav(List.filled(192, -1234)));
      final different = await File(
        '${root.path}/different.wav',
      ).writeAsBytes(_wav(List.filled(192, 9876)));
      final replacement = File('${root.path}/replacement.flac');
      await stageVerifiedRadocFlac(
        source: different,
        destination: replacement,
        frameCount: 192,
        checkpoint: () async {},
        onProgress: (_, _) async {},
      );
      final destination = await File(
        '${root.path}/book.radoc',
      ).writeAsString('existing');
      late Directory stage;
      await package.dispose();
      package = RadocAudioPackage(
        createExportStage: (_) async {
          stage = await root.createTemp('private-stage-');
          return stage;
        },
      );
      await expectLater(
        package.export(
          destination: destination,
          manifest: _manifest(192),
          members: {_prepared: prepared, _scene: source},
          onProgress: (progress) {
            if (progress.stage == 'encode-flac' &&
                progress.completed == progress.total) {
              final encoded = stage.listSync().singleWhere(
                (file) => file.path.endsWith('.flac'),
              );
              replacement.copySync(encoded.path);
            }
          },
        ),
        throwsA(_error('Encoded FLAC differs from source PCM')),
      );
      expect(await stage.exists(), isFalse);
      expect(await destination.readAsString(), 'existing');
    });

    test(
      'rejects wrong format and frame count before replacing destination',
      () async {
        final output = await File(
          '${root.path}/existing.radoc',
        ).writeAsString('original');
        final source = File('${root.path}/invalid.wav');
        for (final bytes in [
          _wav(List.filled(192, 0), sampleRate: 48000),
          _wav(List.filled(193, 7)),
        ]) {
          await source.writeAsBytes(bytes);
          await expectLater(
            package.export(
              destination: output,
              manifest: _manifest(192),
              members: {_prepared: prepared, _scene: source},
            ),
            throwsA(_error('with the declared frame count')),
          );
          expect(await output.readAsString(), 'original');
          expect(await _stages(root), isEmpty);
        }
        final one = _wav([-32768]);
        await source.writeAsBytes(one);
        await expectLater(
          package.export(
            destination: output,
            manifest: _manifest(1),
            members: {_prepared: prepared, _scene: source},
          ),
          throwsA(_error('Select WAV for this asset')),
        );
        expect(await output.readAsString(), 'original');
        expect(await _stages(root), isEmpty);
        await package.export(
          destination: output,
          manifest: _manifest(
            1,
            lossless: false,
            formatVersion: RadocAudioManifest.losslessVersion,
          ),
          members: {_prepared: prepared, _wavScene: source},
        );
        final book = await package.open(output);
        expect(book.manifest.formatVersion, RadocAudioManifest.losslessVersion);
        expect(book.manifest.scenes.single.isFlac, isFalse);
        expect(
          await (await package.materializeMember(
            book,
            _wavScene,
          )).readAsBytes(),
          one,
        );
      },
    );
  });
}

RadocAudioManifest _manifest(
  int frames, {
  bool lossless = true,
  bool raw = false,
  String? formatVersion,
  List<Object?> placements = const [],
}) => RadocAudioManifest(
  documentId: 'document',
  sourceId: 'source',
  preparationComplete: true,
  totalWords: 2,
  preparedRanges: [
    RadocPreparedRange(member: _prepared, startWord: 0, endWord: 2),
  ],
  analysisMembers: const [],
  scenes: [
    RadocAudioScene(
      sceneId: 'stage',
      startWord: 0,
      endWord: 2,
      audioMember: lossless ? _scene : _wavScene,
      rawAudioMember: raw ? _raw : null,
      dependencyDigest: 'a' * 64,
      dependencies: {
        'directions': ['softly'],
      },
      provenance: {'resolvedPlacements': placements},
      sampleRate: _rate,
      channels: 1,
      frameCount: frames,
      isFlac: lossless,
    ),
  ],
  intent: {'title': 'Portable audio'},
  formatVersion:
      formatVersion ??
      (lossless
          ? RadocAudioManifest.losslessVersion
          : RadocAudioManifest.version),
);

ExportedAudioChunk _chunk(
  String id,
  File file,
  int word,
  List<AudioPlacement> placements,
) => ExportedAudioChunk(
  chunkId: id,
  cacheKey: id,
  audioPath: file.path,
  duration: Duration.zero,
  segmentIds: [id],
  startWordIndex: word,
  endWordIndex: word + 1,
  voiceId: 'narrator',
  placements: List.unmodifiable(placements),
);

AudioFrameInterval _interval(int start, int end) =>
    AudioFrameInterval(start: start, end: end, sampleRate: _rate);

AudioPlacement _placed(
  String id,
  int outStart,
  int outEnd,
  int inStart,
  int inEnd, {
  SemanticAudioPause? pause,
}) => AudioPlacement.asset(
  output: _interval(outStart, outEnd),
  asset: AudioAssetSlice(assetId: id, frames: _interval(inStart, inEnd)),
  pause: pause,
);

Uint8List _wav(List<int> samples, {int sampleRate = _rate}) {
  const header = 44;
  final pcm = ByteData(header + samples.length * 2);
  pcm.buffer.asUint8List().setAll(
    0,
    encodePcmWavHeader(
      PcmFormat(sampleRate: sampleRate, channelCount: 1, bitsPerSample: 16),
      samples.length * 2,
    ),
  );
  for (var index = 0; index < samples.length; index++) {
    pcm.setInt16(header + index * 2, samples[index], Endian.little);
  }
  return pcm.buffer.asUint8List();
}

Future<List<FileSystemEntity>> _stages(Directory root) => root
    .list()
    .where((entry) => entry.path.contains('/.radoc-stage-'))
    .toList();

Matcher _error(String message) => isA<RadocPackageException>().having(
  (error) => error.message,
  'message',
  contains(message),
);
