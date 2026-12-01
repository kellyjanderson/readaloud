import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/native_speech_turn.dart';
import 'package:read_aloud/src/services/audio_placement.dart';
import 'package:read_aloud/src/services/exported_audio_assembler.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';
import 'package:read_aloud/src/services/tts_engine.dart';

import 'pcm_wav_test.dart' show buildPcmWavFixture;

void main() {
  late Directory root;
  late ExportedAudioAssembler assembler;
  final nativeUnavailable = RadocFlacDecoder.isSupported
      ? false
      : 'Native FLAC requires macOS arm64.';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('standalone-flac-');
    assembler = ExportedAudioAssembler();
  });
  tearDown(() async {
    await assembler.shutdown();
    await root.delete(recursive: true);
  });

  test(
    'refuses a destination extension inconsistent with the explicit format',
    () async {
      final request = _request(
        '${root.path}/chosen.wav',
        AudioExportFormat.flac,
      );
      await expectLater(assembler.assemble(request), throwsArgumentError);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test(
    'placed FLAC and WAV retain the same exact frames and sidecar metadata',
    () async {
      const leftFrames = 69 * 1024;
      const rightFrames = 73;
      const pauseFrames = 49;
      final left = _signal(leftFrames, 311);
      final right = _signal(rightFrames + 12, 103);
      final leftFile = await File(
        '${root.path}/left.wav',
      ).writeAsBytes(_wav(left));
      final rightFile = await File(
        '${root.path}/right.wav',
      ).writeAsBytes(_wav(right));
      final end = leftFrames + pauseFrames + rightFrames;
      final pause = _frames(leftFrames, leftFrames + pauseFrames);
      final chunks = [
        _chunk(leftFile, 'left', [
          AudioPlacement.asset(
            output: _frames(0, leftFrames),
            asset: AudioAssetSlice(
              assetId: 'left',
              frames: _frames(0, leftFrames),
            ),
          ),
          AudioPlacement.silence(
            output: pause,
            pause: SemanticAudioPause(intentId: 'authored-turn', output: pause),
          ),
        ]),
        _chunk(rightFile, 'right', [
          AudioPlacement.asset(
            output: _frames(pause.end, end),
            asset: AudioAssetSlice(
              assetId: 'right',
              frames: _frames(12, 12 + rightFrames),
            ),
          ),
        ]),
      ];
      final wav = await assembler.assemble(
        _request('${root.path}/Chapter.wav', AudioExportFormat.wav, chunks),
      );
      final wavData = await File(wav.outputPath).readAsBytes();
      final wavJson = await File(wav.sidecarPath).readAsString();
      final progress = <(String, int, int)>[];
      final flac = await assembler.assemble(
        _request('${root.path}/Chapter.FLAC', AudioExportFormat.flac, chunks),
        onFlacProgress: (stage, completed, total) {
          progress.add((stage, completed, total));
        },
      );
      final expectedPcm = _pcm([
        ...left,
        ...List<int>.filled(pauseFrames, 0),
        ...right.skip(12),
      ]);
      expect(wavData.sublist(decodePcmWav(wavData).dataOffset), expectedPcm);
      expect(flac.duration, wav.duration);
      expect(flac.duration.inMicroseconds, (end * 1000000 / 24000).round());
      expect(await _decodeFlac(File(flac.outputPath), end), expectedPcm);
      expect(await File(wav.outputPath).readAsBytes(), wavData);
      expect(await File(wav.sidecarPath).readAsString(), wavJson);
      expect(flac.sidecarPath, '${root.path}/Chapter.flac-json');
      final metadata =
          jsonDecode(await File(flac.sidecarPath).readAsString())
              as Map<String, dynamic>;
      expect(metadata['outputPath'], flac.outputPath);
      expect(metadata['frameCount'], end);
      expect(metadata['sampleRate'], 24000);
      final sidecarChunk = (metadata['chunks'] as List).first as Map;
      expect(sidecarChunk['sceneTurns'], [
        chunks.first.sceneTurns.single.toMap(),
      ]);
      expect(sidecarChunk['pronunciationArtifacts'], isNotEmpty);
      expect(
        (sidecarChunk['placements'] as List).last['pauseIntentId'],
        'authored-turn',
      );
      expect(
        _withoutExportIdentity(metadata),
        _withoutExportIdentity(jsonDecode(wavJson)),
      );
      expect(progress.first, ('encode-flac', 0, end));
      expect(progress.last, ('staged', end, end));
      for (final stage in ['encode-flac', 'verify-flac']) {
        final counts = progress
            .where((event) => event.$1 == stage)
            .map((event) => event.$2);
        expect(counts.first, 0);
        expect(counts.any((count) => count > 0 && count < end), isTrue);
        expect(counts.last, end);
      }
      await _expectNoStage(root);
    },
    skip: nativeUnavailable,
  );

  for (final stage in ['encode-flac', 'verify-flac', 'staged']) {
    test(
      'stale owner at $stage retains the prior FLAC pair and allows retry',
      () async {
        final input = await File(
          '${root.path}/input.wav',
        ).writeAsBytes(_wav(_signal(4097, 71)));
        final output = await File(
          '${root.path}/result.flac',
        ).writeAsString('old-audio');
        final sidecar = await File(
          '${root.path}/result.flac-json',
        ).writeAsString('old-metadata');
        final request = _request(output.path, AudioExportFormat.flac, [
          _chunk(input, 'one'),
        ]);
        var current = true;
        await expectLater(
          assembler.assemble(
            request,
            isCurrent: () => current,
            onFlacProgress: (observed, _, _) {
              if (observed == stage) current = false;
            },
          ),
          throwsA(isA<ExportAssemblyCancelled>()),
        );
        expect(await output.readAsString(), 'old-audio');
        expect(await sidecar.readAsString(), 'old-metadata');
        await _expectNoStage(root);
        final retry = await assembler.assemble(request);
        expect(retry.sidecarPath, sidecar.path);
        expect(await _decodeFlac(output, 4097), _pcm(_signal(4097, 71)));
        await _expectNoStage(root);
      },
      skip: nativeUnavailable,
    );
  }

  for (final (rate, frames, metadata, errorMessage) in [
    (24000, 191, false, 'at least 192 output frames'),
    (44100, 512, false, 'requires mono 24 kHz PCM16'),
    (24000, 512, true, 'cannot retain metadata'),
  ]) {
    test('FLAC $errorMessage; WAV remains available', () async {
      final payload = _pcm(_signal(frames, 73));
      final input = await File('${root.path}/input.wav').writeAsBytes(
        buildPcmWavFixture(payload: payload, rate: rate, junk: metadata),
      );
      final chunk = _chunk(input, 'one');
      final request = _request(
        '${root.path}/result.flac',
        AudioExportFormat.flac,
        [chunk],
      );
      await expectLater(
        assembler.assemble(request),
        throwsA(
          isA<UnsupportedFlacExport>().having(
            (error) => error.message,
            'message',
            contains(errorMessage),
          ),
        ),
      );
      expect(await File(request.outputPath).exists(), isFalse);
      expect(await File('${root.path}/result.flac-json').exists(), isFalse);
      await _expectNoStage(root);
      final wav = await assembler.assemble(
        _request('${root.path}/result.wav', AudioExportFormat.wav, [chunk]),
      );
      final bytes = await File(wav.outputPath).readAsBytes();
      final layout = decodePcmWav(bytes);
      expect(layout.format.sampleRate, rate);
      expect(bytes.sublist(layout.dataOffset), payload);
      expect(await File(wav.sidecarPath).exists(), isTrue);
    }, skip: nativeUnavailable);
  }
}

ExportedAudioAssemblyRequest _request(
  String outputPath,
  AudioExportFormat format, [
  List<ExportedAudioChunk> chunks = const [],
]) => ExportedAudioAssemblyRequest(
  outputPath: outputPath,
  format: format,
  documentId: 'placed-fixture',
  documentTitle: 'Placed fixture',
  sourceDescription: 'Synthetic PCM',
  engineId: 'fixture',
  engineVersion: 'v1',
  voiceId: 'narrator',
  rate: 1,
  normalizationVersion: 'v1',
  chunks: chunks,
);

ExportedAudioChunk _chunk(
  File file,
  String id, [
  List<AudioPlacement>? placements,
]) => ExportedAudioChunk(
  chunkId: id,
  cacheKey: 'raw-$id',
  audioPath: file.path,
  duration: Duration.zero,
  segmentIds: ['s-$id'],
  startWordIndex: 0,
  endWordIndex: 1,
  voiceId: 'narrator',
  placements: placements,
  sceneTurns: const [
    NativeSpeechTurn(
      voiceId: 'narrator',
      text: 'Fixture',
      segmentIds: ['s'],
      startWord: 0,
      endWord: 1,
      bindingFingerprint: 'fixture-voice',
      bindingRevision: 1,
      directions: [
        {'stress': 'strong'},
      ],
    ),
  ],
  pronunciationArtifacts: const [
    ExportedPronunciationArtifact(
      artifactId: 'p1',
      segmentId: 's',
      startWord: 0,
      endWord: 1,
      resolutionClass: 'direct_resolved',
      translationIntent: 'preserve',
      translationOutcome: 'direct',
    ),
  ],
);

AudioFrameInterval _frames(int start, int end) =>
    AudioFrameInterval(start: start, end: end, sampleRate: 24000);

List<int> _signal(int length, int step) =>
    List.generate(length, (index) => (index * step + 179) % 65536 - 32768);

Uint8List _pcm(List<int> samples) {
  final bytes = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    bytes.setInt16(i * 2, samples[i], Endian.little);
  }
  return bytes.buffer.asUint8List();
}

Uint8List _wav(List<int> samples) => Uint8List.fromList([
  ...encodePcmWavHeader(
    PcmFormat(sampleRate: 24000, channelCount: 1, bitsPerSample: 16),
    samples.length * 2,
  ),
  ..._pcm(samples),
]);

Map<String, dynamic> _withoutExportIdentity(Map<String, dynamic> value) =>
    Map.of(value)
      ..remove('createdAt')
      ..remove('exportId')
      ..remove('outputPath');

Future<void> _expectNoStage(Directory root) async {
  expect(
    (await root.list().toList()).whereType<Directory>(),
    isEmpty,
    reason: 'the export owns and removes all private staging',
  );
}

Future<Uint8List> _decodeFlac(File file, int frames) async {
  final flac = Platform.environment['READALOUD_TEST_FLAC'];
  if (flac != null) {
    final result = await Process.run(flac, [
      '-d',
      '-c',
      '--silent',
      '--force-raw-format',
      '--endian=little',
      '--sign=signed',
      file.path,
    ], stdoutEncoding: null);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return Uint8List.fromList(result.stdout as List<int>);
  }
  final bytes = BytesBuilder(copy: false);
  final reader = RadocFlacDecoder(file, sampleRate: 24000, frameCount: frames);
  try {
    while (true) {
      final block = reader.read(RadocFlacDecoder.readCapacityFrames);
      if (block.isEmpty) break;
      bytes.add(block);
    }
  } finally {
    reader.close();
  }
  return bytes.takeBytes();
}
