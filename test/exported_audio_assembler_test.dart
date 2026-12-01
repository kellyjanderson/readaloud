import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/services/audio_artifact_store.dart';
import 'package:read_aloud/src/services/audio_placement.dart';
import 'package:read_aloud/src/services/exported_audio_assembler.dart';
import 'package:read_aloud/src/services/generated_audio_cache.dart';
import 'package:read_aloud/src/services/radoc_export_staging.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';

import 'pcm_wav_test.dart' show buildPcmWavFixture, malformedPcmWavFixtures;

// Exercises Dart ownership and the worker's alternate staging route. The
// permission switch models the native file-only publication capability, not an
// actual sandbox/NSFileCoordinator grant; that requires the signed UI run.
class _TestPlatformStaging extends RadocExportStaging {
  _TestPlatformStaging(this.root, this.outputPath);
  final Directory root;
  final String outputPath;
  final events = <String>[];
  final publicationStarted = Completer<void>();
  Completer<void>? publicationGate;
  Object? allocationFailure;
  Object? publicationFailure;
  AudioExportStage? allocated;
  @override
  Future<AudioExportStage> createAudioStage(File destination) async {
    events.add('allocate');
    expect(destination.path, outputPath);
    if (allocationFailure != null) throw allocationFailure!;
    return allocated = AudioExportStage(
      ownerId: 'test-owner',
      directory: await root.createTemp('platform-stage-'),
    );
  }

  @override
  Future<void> publishAudioPair(AudioExportStage stage) async {
    expect(identical(stage, allocated), isTrue);
    events.add('publish');
    if (!publicationStarted.isCompleted) publicationStarted.complete();
    await publicationGate?.future;
    if (publicationFailure != null) throw publicationFailure!;
    final output = File(outputPath);
    final result = await Process.run('/bin/chmod', ['700', output.parent.path]);
    expect(result.exitCode, 0);
    try {
      await File('${stage.directory.path}/audio.wav').rename(outputPath);
      await File(
        '${stage.directory.path}/metadata.json',
      ).rename('${outputPath.substring(0, outputPath.length - 4)}.json');
    } finally {
      await Process.run('/bin/chmod', ['500', output.parent.path]);
    }
  }

  @override
  Future<void> releaseAudioStage(AudioExportStage stage) async {
    events.add('release');
    await Process.run('/bin/chmod', ['700', File(outputPath).parent.path]);
    await stage.directory.delete(recursive: true);
  }
}

void main() {
  test(
    'projects generated FLAC one chunk at a time into exact standalone WAV',
    () async {
      final root = await Directory.systemTemp.createTemp('export-cached-flac-');
      final assembler = ExportedAudioAssembler();
      addTearDown(() async {
        await assembler.shutdown();
        await root.delete(recursive: true);
      });
      final first = List.generate(6001, (i) => (i % 120 - 60) * 513);
      final second = List.generate(8002, (i) => (70 - i % 140) * 439);
      final inputs = <String>[];
      final store = GeneratedAudioCache(Directory('${root.path}/cache'));
      for (final samples in [first, second]) {
        final artifact = await store.publish(
          identity: artifactIdentity(samples.length),
          wav: _buildWav(samples),
          metadata: {},
        );
        inputs.add(artifact!.audioPath);
      }
      final result = await assembler.assemble(_request(root, inputs));
      expect(
        await File(result.outputPath).readAsBytes(),
        _buildWav([...first, ...second]),
      );
      expect(await _stagingDirectories(root), isEmpty);
      expect(
        store.directory
            .listSync(recursive: true)
            .where((file) => file.path.endsWith('.wav')),
        isEmpty,
      );
    },
    skip: RadocFlacDecoder.isSupported ? false : 'macOS arm64 FLAC',
  );

  test(
    'file-only destination uses supplied stage without parent temp creation',
    () async {
      final root = await Directory.systemTemp.createTemp('export-file-grant-');
      final destination = await Directory('${root.path}/selected').create();
      addTearDown(() async {
        await Process.run('/bin/chmod', ['700', destination.path]);
        await root.delete(recursive: true);
      });
      final input = await File(
        '${root.path}/input.wav',
      ).writeAsBytes(_buildWav([7, 8, 9]));
      final request = _request(destination, [input.path]);
      final capability = _TestPlatformStaging(root, request.outputPath);
      await Process.run('/bin/chmod', ['500', destination.path]);
      // This real denied-parent control models the observed sandbox prohibition;
      // the publication adapter alone simulates a selected-file grant.
      await expectLater(
        destination.createTemp('.readaloud-export-'),
        throwsA(isA<FileSystemException>()),
      );
      final assembler = ExportedAudioAssembler(platformStaging: capability);
      addTearDown(assembler.shutdown);
      final result = await assembler.assemble(request);
      expect(capability.events, ['allocate', 'publish', 'release']);
      expect(await File(result.outputPath).readAsBytes(), _buildWav([7, 8, 9]));
      expect(result.sidecarPath, '${destination.path}/out.json');
      expect(await File(result.sidecarPath).exists(), isTrue);
      expect(await _stagingDirectories(destination), isEmpty);
      expect(await capability.allocated!.directory.exists(), isFalse);
    },
  );

  test(
    'platform allocation failure drains admission without parent fallback',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'export-stage-refusal-',
      );
      addTearDown(() => root.delete(recursive: true));
      final input = await File(
        '${root.path}/in.wav',
      ).writeAsBytes(_buildWav([3]));
      final request = _request(root, [input.path]);
      final capability = _TestPlatformStaging(root, request.outputPath)
        ..allocationFailure = StateError('native capability denied');
      final assembler = ExportedAudioAssembler(platformStaging: capability);
      addTearDown(assembler.shutdown);
      await expectLater(assembler.assemble(request), throwsStateError);
      expect(capability.events, ['allocate']);
      expect(await File(request.outputPath).exists(), isFalse);
      expect(await _stagingDirectories(root), isEmpty);
      capability.allocationFailure = null;
      expect(await assembler.assemble(request), isNotNull);
    },
  );

  test(
    'cancellation before platform commit releases stage without publication',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'export-platform-cancel-',
      );
      addTearDown(() => root.delete(recursive: true));
      final input = await File(
        '${root.path}/in.wav',
      ).writeAsBytes(_buildWav([3]));
      final request = _request(root, [input.path]);
      final capability = _TestPlatformStaging(root, request.outputPath);
      late ExportedAudioAssembler assembler;
      assembler = ExportedAudioAssembler(
        platformStaging: capability,
        onProgress: (progress) {
          if (progress.stage == 'staged') assembler.cancel();
        },
      );
      addTearDown(assembler.shutdown);
      await expectLater(
        assembler.assemble(request),
        throwsA(isA<ExportAssemblyCancelled>()),
      );
      expect(capability.events, ['allocate', 'release']);
      expect(await capability.allocated!.directory.exists(), isFalse);
      expect(await File(request.outputPath).exists(), isFalse);
    },
  );

  test(
    'platform publication refusal preserves originals and releases stage',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'export-platform-refusal-',
      );
      addTearDown(() => root.delete(recursive: true));
      final input = await File(
        '${root.path}/in.wav',
      ).writeAsBytes(_buildWav([3]));
      final request = _request(root, [input.path]);
      await File(request.outputPath).writeAsString('old audio');
      await File('${root.path}/out.json').writeAsString('old json');
      final failure = StateError('native related-file capability refused');
      final capability = _TestPlatformStaging(root, request.outputPath)
        ..publicationFailure = failure;
      final assembler = ExportedAudioAssembler(platformStaging: capability);
      addTearDown(assembler.shutdown);
      await expectLater(assembler.assemble(request), throwsA(same(failure)));
      expect(await File(request.outputPath).readAsString(), 'old audio');
      expect(await File('${root.path}/out.json').readAsString(), 'old json');
      expect(capability.events, ['allocate', 'publish', 'release']);
      expect(await capability.allocated!.directory.exists(), isFalse);
    },
  );

  test('shutdown joins admitted platform publication and cleanup', () async {
    final root = await Directory.systemTemp.createTemp(
      'export-platform-drain-',
    );
    addTearDown(() => root.delete(recursive: true));
    final input = await File(
      '${root.path}/in.wav',
    ).writeAsBytes(_buildWav([3]));
    final request = _request(root, [input.path]);
    final capability = _TestPlatformStaging(root, request.outputPath)
      ..publicationGate = Completer<void>();
    final assembler = ExportedAudioAssembler(platformStaging: capability);
    final exporting = assembler.assemble(request);
    await capability.publicationStarted.future;
    var closed = false;
    final shutdown = assembler.shutdown().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(capability.events, ['allocate', 'publish']);
    capability.publicationGate!.complete();
    expect(await exporting, isNotNull);
    await shutdown;
    expect(capability.events, ['allocate', 'publish', 'release']);
    expect(await capability.allocated!.directory.exists(), isFalse);
  });
  for (final rate in [24000, 44100, 48000]) {
    for (final bits in [8, 16, 24, 32]) {
      for (final channels in [1, 2]) {
        test(
          'export preserves PCM$bits/$channels at $rate including padding',
          () async {
            final dir = await Directory.systemTemp.createTemp('export-pcm-');
            addTearDown(() => dir.delete(recursive: true));
            final payload = List<int>.generate(
              3 * channels * (bits ~/ 8),
              (i) => (i * 73 + 19) % 256,
            );
            final source = await File('${dir.path}/input.wav').writeAsBytes(
              buildPcmWavFixture(
                payload: payload,
                bits: bits,
                channels: channels,
                rate: rate,
                junk: true,
                extended: true,
                dataFirst: true,
              ),
            );
            final assembler = ExportedAudioAssembler();
            addTearDown(assembler.shutdown);
            // Three odd mono PCM8 chunks produce an odd final payload: each
            // source pad must be removed and only one final output pad added.
            final result = await assembler.assemble(
              _request(dir, List.filled(3, source.path)),
            );
            final bytes = await File(result.outputPath).readAsBytes();
            final data = ByteData.sublistView(bytes);
            final expectedPayload = [...payload, ...payload, ...payload];
            expect(data.getUint32(24, Endian.little), rate);
            expect(data.getUint16(22, Endian.little), channels);
            expect(data.getUint16(34, Endian.little), bits);
            expect(data.getUint32(40, Endian.little), expectedPayload.length);
            expect(data.getUint32(4, Endian.little), bytes.length - 8);
            expect(
              bytes.sublist(44, 44 + expectedPayload.length),
              expectedPayload,
            );
            expect(
              bytes.length,
              44 + expectedPayload.length + expectedPayload.length % 2,
            );
            if (expectedPayload.length.isOdd) expect(bytes.last, 0);
            expect(
              result.duration,
              Duration(microseconds: (9000000 / rate).round()),
            );
            final metadata =
                jsonDecode(await File(result.sidecarPath).readAsString())
                    as Map;
            expect(metadata['frameCount'], 9);
            expect(
              (metadata['chunks'] as List).map((chunk) => chunk['frameCount']),
              [3, 3, 3],
            );
          },
        );
      }
    }
  }
  test(
    'malformed structural inputs fail without output or staging leaks',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-refusal-');
      addTearDown(() => dir.delete(recursive: true));
      final source = File('${dir.path}/input.wav');
      final assembler = ExportedAudioAssembler();
      addTearDown(assembler.shutdown);
      for (final entry in malformedPcmWavFixtures().entries) {
        await source.writeAsBytes(entry.value);
        await expectLater(
          assembler.assemble(_request(dir, [source.path])),
          throwsStateError,
          reason: entry.key,
        );
        expect(
          await File('${dir.path}/out.wav').exists(),
          isFalse,
          reason: entry.key,
        );
        expect(
          await File('${dir.path}/out.json').exists(),
          isFalse,
          reason: entry.key,
        );
        expect(await _stagingDirectories(dir), isEmpty, reason: entry.key);
      }
    },
  );
  for (final changed in ['channels', 'bits']) {
    test('whole-export matching includes $changed', () async {
      final dir = await Directory.systemTemp.createTemp('export-matching-');
      addTearDown(() => dir.delete(recursive: true));
      final a = await File(
        '${dir.path}/a.wav',
      ).writeAsBytes(buildPcmWavFixture());
      final b = await File('${dir.path}/b.wav').writeAsBytes(
        buildPcmWavFixture(
          channels: changed == 'channels' ? 2 : 1,
          bits: changed == 'bits' ? 8 : 16,
        ),
      );
      final assembler = ExportedAudioAssembler();
      addTearDown(assembler.shutdown);
      await expectLater(
        assembler.assemble(_request(dir, [a.path, b.path])),
        throwsStateError,
      );
      expect(await File('${dir.path}/out.wav').exists(), isFalse);
      expect(await _stagingDirectories(dir), isEmpty);
    });
  }
  test('44.1 kHz export preserves source PCM without resampling', () async {
    final root = await Directory.systemTemp.createTemp('native-export-');
    addTearDown(() => root.delete(recursive: true));
    final samples = List<int>.generate(44100, (i) => i % 3000 - 1500);
    final source = _buildWav(samples, sampleRate: 44100);
    final input = File('${root.path}/source.wav');
    await input.writeAsBytes(source);
    final assembler = ExportedAudioAssembler();
    addTearDown(assembler.shutdown);
    final result = await assembler.assemble(
      ExportedAudioAssemblyRequest(
        outputPath: '${root.path}/export.wav',
        engineId: 'fish_drama3',
        engineVersion: 'test',
        documentId: 'd',
        documentTitle: 'Native rate',
        sourceDescription: 'test',
        voiceId: 'v',
        rate: 1,
        normalizationVersion: '1',
        chunks: [
          ExportedAudioChunk(
            chunkId: 'c',
            cacheKey: 'c',
            voiceId: 'v',
            audioPath: input.path,
            duration: const Duration(seconds: 1),
            segmentIds: const [],
            startWordIndex: 0,
            endWordIndex: 3,
          ),
        ],
      ),
    );
    final output = await File(result.outputPath).readAsBytes();
    expect(ByteData.sublistView(output).getUint32(24, Endian.little), 44100);
    expect(output.sublist(44), source.sublist(44));
    expect(result.duration, const Duration(seconds: 1));
  });

  test(
    'assembles ordered chunk wav files into one export with sidecar',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'read-aloud-export-test',
      );
      addTearDown(() => tempDir.delete(recursive: true));

      final chunkA = File('${tempDir.path}/chunk_a.wav');
      final chunkB = File('${tempDir.path}/chunk_b.wav');
      await chunkA.writeAsBytes(_buildWav(<int>[100, 200, 300]));
      await chunkB.writeAsBytes(_buildWav(<int>[400, 500]));

      final assembler = ExportedAudioAssembler();
      final result = await assembler.assemble(
        ExportedAudioAssemblyRequest(
          outputPath: '${tempDir.path}/export.wav',
          engineId: 'kokoro',
          engineVersion: '2',
          documentId: 'doc-1',
          documentTitle: 'Document One',
          sourceDescription: 'Test import',
          voiceId: 'af_bella',
          rate: 1.0,
          normalizationVersion: 'norm-v1',
          chunks: <ExportedAudioChunk>[
            ExportedAudioChunk(
              chunkId: 'chunk-a',
              cacheKey: 'cache-a',
              audioPath: chunkA.path,
              duration: const Duration(milliseconds: 300),
              segmentIds: const <String>['segment-a'],
              startWordIndex: 0,
              endWordIndex: 3,
              voiceId: 'af_bella',
              routeId: 'route_narrator_open',
              castId: 'cast_narrator',
              capabilityProfileId: 'kokoro:macos:v1',
              boundaryMetadata: const ExportedBoundaryMetadata(
                boundaryClass: 'sentence',
                correctionApplied: true,
                leadingSilenceBefore: Duration(milliseconds: 120),
                leadingSilenceAfter: Duration(milliseconds: 40),
                trailingSilenceBefore: Duration(milliseconds: 60),
                trailingSilenceAfter: Duration(milliseconds: 60),
                joinSilenceBefore: Duration(milliseconds: 120),
                joinSilenceAfter: Duration(milliseconds: 40),
                isInitialChunk: true,
                isResumedChunk: false,
              ),
              pronunciationArtifacts: const <ExportedPronunciationArtifact>[
                ExportedPronunciationArtifact(
                  artifactId: 'art-a',
                  segmentId: 'segment-a',
                  startWord: 0,
                  endWord: 1,
                  resolutionClass: 'direct_resolved',
                  translationIntent: 'phoneme_string',
                  translationOutcome: 'deferred',
                  representationType: 'phoneme_string',
                  representationValue: 'ˈɛliət',
                  diagnosticCodes: <String>['pronunciation.resolved.lexicon'],
                ),
              ],
            ),
            ExportedAudioChunk(
              chunkId: 'chunk-b',
              cacheKey: 'cache-b',
              audioPath: chunkB.path,
              duration: const Duration(milliseconds: 200),
              segmentIds: const <String>['segment-b'],
              startWordIndex: 3,
              endWordIndex: 5,
              voiceId: 'bf_emma',
              routeId: 'route_dialogue_jennifer',
              castId: 'cast_character_jennifer',
              dialogueSpanId: 'dlg_s_1',
              missingFallbackWordCount: 2,
            ),
          ],
        ),
      );

      final outputFile = File(result.outputPath);
      final sidecarFile = File(result.sidecarPath);
      expect(await outputFile.exists(), isTrue);
      expect(await sidecarFile.exists(), isTrue);
      expect(result.chunkCount, 2);
      expect(
        (await outputFile.readAsBytes()).sublist(44),
        Int16List.fromList([100, 200, 300, 400, 500]).buffer.asUint8List(),
      );
      expect(result.duration, const Duration(microseconds: 208));

      final sidecar = jsonDecode(await sidecarFile.readAsString()) as Map;
      expect(sidecar['voiceId'], 'af_bella');
      expect(sidecar['chunkCount'], 2);
      expect((sidecar['chunks'] as List).length, 2);
      expect(
        (sidecar['pronunciationSummary'] as Map)['totalPronunciationArtifacts'],
        1,
      );
      expect(
        (sidecar['pronunciationSummary'] as Map)['deferredEngineTranslations'],
        1,
      );
      expect(
        (sidecar['pronunciationSummary']
            as Map)['missingArtifactFallbackWords'],
        2,
      );
      final firstChunk = (sidecar['chunks'] as List).first as Map;
      expect(firstChunk['voiceId'], 'af_bella');
      expect(firstChunk['routeId'], 'route_narrator_open');
      expect(firstChunk['castId'], 'cast_narrator');
      expect(firstChunk['capabilityProfileId'], 'kokoro:macos:v1');
      expect(firstChunk['missingFallbackWordCount'], 0);
      final boundaryMetadata = firstChunk['boundaryMetadata'] as Map;
      expect(boundaryMetadata['boundaryClass'], 'sentence');
      expect(boundaryMetadata['correctionApplied'], isTrue);
      expect(boundaryMetadata['leadingSilenceAfterMs'], 40);
      expect(boundaryMetadata['isInitialChunk'], isTrue);
      final firstArtifact =
          (firstChunk['pronunciationArtifacts'] as List).first as Map;
      expect(firstArtifact['translationOutcome'], 'deferred');
      final secondChunk = (sidecar['chunks'] as List).last as Map;
      expect(secondChunk['voiceId'], 'bf_emma');
      expect(secondChunk['dialogueSpanId'], 'dlg_s_1');
      expect(await outputFile.length(), greaterThan(44));
    },
  );
  test(
    'worker scans ancillary chunks and derives exact total frames',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-frames');
      addTearDown(() => dir.delete(recursive: true));
      final source = _buildWav(List<int>.generate(25, (i) => i + 1));
      // An odd-length JUNK chunk (including its pad byte) before fmt/data.
      final withJunk = Uint8List.fromList([
        ...source.sublist(0, 12),
        ...ascii.encode('JUNK'),
        1,
        0,
        0,
        0,
        77,
        0,
        ...source.sublist(12),
      ]);
      ByteData.sublistView(
        withJunk,
      ).setUint32(4, withJunk.length - 8, Endian.little);
      final input = File('${dir.path}/in.wav');
      await input.writeAsBytes(withJunk);
      final workerNames = <String?>[];
      final assembler = ExportedAudioAssembler(
        onProgress: (event) => workerNames.add(event.workerName),
      );
      addTearDown(assembler.shutdown);
      final result = await assembler.assemble(
        _request(dir, [input.path, input.path]),
      );
      expect(result.duration, const Duration(microseconds: 2083));
      final wav = await File(result.outputPath).readAsBytes();
      expect(wav.length, 44 + 100);
      expect(
        ByteData.sublistView(wav).getUint32(4, Endian.little),
        wav.length - 8,
      );
      final metadata =
          jsonDecode(await File(result.sidecarPath).readAsString()) as Map;
      expect(metadata['frameCount'], 50);
      expect(metadata['durationMillis'], 2);
      expect((metadata['chunks'] as List).map((c) => c['frameCount']), [
        25,
        25,
      ]);
      expect(workerNames, isNotEmpty);
      expect(
        workerNames.every(
          (name) =>
              name != Isolate.current.debugName &&
              name!.startsWith('audio-export-'),
        ),
        isTrue,
      );
    },
  );

  test(
    'staged cancellation preserves previous output and drains temp files',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-cancel');
      addTearDown(() => dir.delete(recursive: true));
      final input = File('${dir.path}/in.wav');
      await input.writeAsBytes(_buildWav([1, 2, 3]));
      final output = File('${dir.path}/out.wav');
      final sidecar = File('${dir.path}/out.json');
      await output.writeAsString('old audio');
      await sidecar.writeAsString('old sidecar');
      var staged = false;
      late ExportedAudioAssembler assembler;
      assembler = ExportedAudioAssembler(
        onProgress: (event) {
          if (event.stage == 'staged') {
            expect(output.readAsStringSync(), 'old audio');
            expect(sidecar.readAsStringSync(), 'old sidecar');
            assembler.cancel();
            staged = true;
          }
        },
      );
      addTearDown(assembler.shutdown);
      final assertion = expectLater(
        assembler.assemble(_request(dir, [input.path])),
        throwsA(isA<ExportAssemblyCancelled>()),
      );
      await assertion;
      expect(staged, isTrue);
      await assembler.shutdown();
      expect(await output.readAsString(), 'old audio');
      expect(await sidecar.readAsString(), 'old sidecar');
      expect(await _stagingDirectories(dir), isEmpty);
    },
  );

  test(
    'single admission, immediate shutdown cancellation and closed intake',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-shutdown');
      addTearDown(() => dir.delete(recursive: true));
      final input = File('${dir.path}/in.wav');
      await input.writeAsBytes(_buildWav([1, 2, 3]));
      final assembler = ExportedAudioAssembler();
      final request = _request(dir, [input.path]);
      final first = expectLater(
        assembler.assemble(request),
        throwsA(isA<ExportAssemblyCancelled>()),
      );
      final rejected = expectLater(
        assembler.assemble(request),
        throwsStateError,
      );
      final drained = assembler.shutdown();
      await rejected;
      await drained;
      await first;
      await expectLater(assembler.assemble(request), throwsStateError);
      expect(await File(request.outputPath).exists(), isFalse);
      expect(await _stagingDirectories(dir), isEmpty);
    },
  );

  test(
    'cancelled request cannot interfere with next successful request',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-retry');
      addTearDown(() => dir.delete(recursive: true));
      final input = File('${dir.path}/in.wav');
      await input.writeAsBytes(_buildWav([7, 8, 9]));
      late ExportedAudioAssembler assembler;
      assembler = ExportedAudioAssembler(
        onProgress: (event) {
          if (event.requestId == 1 && event.stage == 'staged') {
            assembler.cancel();
          }
        },
      );
      addTearDown(assembler.shutdown);
      await expectLater(
        assembler.assemble(_request(dir, [input.path])),
        throwsA(isA<ExportAssemblyCancelled>()),
      );
      final result = await assembler.assemble(_request(dir, [input.path]));
      expect(
        (await File(result.outputPath).readAsBytes()).sublist(44),
        Int16List.fromList([7, 8, 9]).buffer.asUint8List(),
      );
      expect(await _stagingDirectories(dir), isEmpty);
    },
  );

  test('invalid input fails without publishing output', () async {
    final dir = await Directory.systemTemp.createTemp('export-invalid');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/in.wav');
    final wav = _buildWav([1, 2]);
    await input.writeAsBytes(wav.sublist(0, wav.length - 1));
    final assembler = ExportedAudioAssembler();
    addTearDown(assembler.shutdown);
    await expectLater(
      assembler.assemble(_request(dir, [input.path])),
      throwsStateError,
    );
    expect(await File('${dir.path}/out.wav').exists(), isFalse);
    expect(await File('${dir.path}/out.json').exists(), isFalse);
    expect(await _stagingDirectories(dir), isEmpty);
  });

  test('sidecar publish failure restores previous WAV', () async {
    final dir = await Directory.systemTemp.createTemp('export-rollback');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/in.wav');
    await input.writeAsBytes(_buildWav([1, 2]));
    final output = File('${dir.path}/out.wav');
    await output.writeAsString('original');
    await Directory('${dir.path}/out.json').create();
    final assembler = ExportedAudioAssembler();
    addTearDown(assembler.shutdown);
    await expectLater(
      assembler.assemble(_request(dir, [input.path])),
      throwsStateError,
    );
    expect(await output.readAsString(), 'original');
    expect(await _stagingDirectories(dir), isEmpty);
  });

  test(
    'streams multiple blocks in source order and never overwrites input',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-blocks');
      addTearDown(() => dir.delete(recursive: true));
      final samples = List<int>.generate(80000, (index) => index % 32000);
      final input = File('${dir.path}/in.wav');
      final original = _buildWav(samples);
      await input.writeAsBytes(original);
      final assembler = ExportedAudioAssembler();
      addTearDown(assembler.shutdown);
      final result = await assembler.assemble(
        _request(dir, [input.path, input.path]),
      );
      final pcm = (await File(result.outputPath).readAsBytes()).sublist(44);
      expect(pcm, [...original.sublist(44), ...original.sublist(44)]);
      expect(await input.readAsBytes(), original);
      await expectLater(
        assembler.assemble(_request(dir, [input.path], output: input.path)),
        throwsStateError,
      );
      final alias = Directory('${dir.path}/alias');
      await alias.create();
      await expectLater(
        assembler.assemble(
          _request(dir, [input.path], output: '${alias.path}/../in.wav'),
        ),
        throwsStateError,
      );
      expect(await input.readAsBytes(), original);
    },
  );
  test('deadline cancels staging and drains before allowing reuse', () async {
    final dir = await Directory.systemTemp.createTemp('export-deadline');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/in.wav');
    await input.writeAsBytes(_buildWav([1, 2]));
    final assembler = ExportedAudioAssembler(timeout: Duration.zero);
    await expectLater(
      assembler.assemble(_request(dir, [input.path])),
      throwsA(isA<TimeoutException>()),
    );
    await assembler.shutdown();
    expect(await File('${dir.path}/out.wav').exists(), isFalse);
    expect(await _stagingDirectories(dir), isEmpty);
  });

  test('mismatched formats reject the entire staged export', () async {
    final dir = await Directory.systemTemp.createTemp('export-formats');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    await first.writeAsBytes(_buildWav([1, 2]));
    final differentRate = _buildWav([3, 4]);
    final header = ByteData.sublistView(differentRate);
    header.setUint32(24, 48000, Endian.little);
    header.setUint32(28, 96000, Endian.little);
    await second.writeAsBytes(differentRate);
    final assembler = ExportedAudioAssembler();
    addTearDown(assembler.shutdown);
    await expectLater(
      assembler.assemble(_request(dir, [first.path, second.path])),
      throwsStateError,
    );
    expect(await File('${dir.path}/out.wav').exists(), isFalse);
    expect(await _stagingDirectories(dir), isEmpty);
  });

  test(
    'copy resolved overlap once and write one fragmented semantic pause',
    () async {
      final dir = await Directory.systemTemp.createTemp('export-placement-');
      addTearDown(() => dir.delete(recursive: true));
      final left = await File(
        '${dir.path}/left.wav',
      ).writeAsBytes(_buildWav([10, -11, 12, -13, 0, 999]));
      final right = await File(
        '${dir.path}/right.wav',
      ).writeAsBytes(_buildWav([12, -13, -21, 22, -23, 24]));
      final pause = SemanticAudioPause(
        intentId: 'authored-pause',
        output: _frames(4, 7),
      );
      final assembler = ExportedAudioAssembler();
      addTearDown(assembler.shutdown);
      final result = await assembler.assemble(
        _request(
          dir,
          [left.path, right.path],
          placements: [
            [_placed(0, 0, 4, 0, 4), _placed(0, 4, 5, 4, 5, pause: pause)],
            [
              AudioPlacement.silence(output: _frames(5, 7), pause: pause),
              _placed(1, 7, 11, 2, 6),
            ],
          ],
        ),
      );
      expect(
        await File(result.outputPath).readAsBytes(),
        _buildWav([10, -11, 12, -13, 0, 0, 0, -21, 22, -23, 24]),
      );
      final json =
          jsonDecode(await File(result.sidecarPath).readAsString()) as Map;
      final chunks = (json['chunks'] as List).cast<Map>();
      expect(json['frameCount'], 11);
      expect(chunks.map((c) => c['frameCount']), [5, 6]);
      expect(chunks.last['placements'], [
        {
          'startFrame': 5,
          'endFrame': 7,
          'pauseIntentId': 'authored-pause',
          'pauseStartFrame': 4,
          'pauseEndFrame': 7,
        },
        {
          'startFrame': 7,
          'endFrame': 11,
          'assetId': 'chunk-1',
          'assetStartFrame': 2,
          'assetEndFrame': 6,
        },
      ]);
    },
  );

  test(
    'reject placement with unresolved rate conversion or duplicate pause',
    () async {
      final dir = await Directory.systemTemp.createTemp('invalid-placement-');
      addTearDown(() => dir.delete(recursive: true));
      final source = await File(
        '${dir.path}/input.wav',
      ).writeAsBytes(_buildWav([10, -11, 12, -13]));
      final assembler = ExportedAudioAssembler();
      addTearDown(assembler.shutdown);
      final pause = SemanticAudioPause(intentId: 'same', output: _frames(0, 2));
      final duplicate = SemanticAudioPause(
        intentId: 'same',
        output: _frames(2, 4),
      );
      for (final placements in [
        [_placed(0, 0, 4, 0, 2, sourceRate: 12000)],
        [
          AudioPlacement.silence(output: pause.output, pause: pause),
          AudioPlacement.silence(output: duplicate.output, pause: duplicate),
        ],
        [_placed(0, 1, 4, 1, 4)],
        [
          AudioPlacement.silence(output: _frames(0, 1), pause: pause),
          _placed(0, 1, 4, 1, 4),
        ],
      ]) {
        await expectLater(
          assembler.assemble(
            _request(dir, [source.path], placements: [placements]),
          ),
          throwsStateError,
        );
        expect(await File('${dir.path}/out.wav').exists(), isFalse);
        expect(await File('${dir.path}/out.json').exists(), isFalse);
        expect(await _stagingDirectories(dir), isEmpty);
      }
    },
  );

  test('stale placed copy retires before overwriting existing files', () async {
    final dir = await Directory.systemTemp.createTemp('stale-placement-');
    addTearDown(() => dir.delete(recursive: true));
    final source = await File(
      '${dir.path}/input.wav',
    ).writeAsBytes(_buildWav([10, -11, 12, -13]));
    final originalAudio = await File(
      '${dir.path}/out.wav',
    ).writeAsString('old wav');
    final originalJson = await File(
      '${dir.path}/out.json',
    ).writeAsString('old json');
    var current = true;
    final assembler = ExportedAudioAssembler(
      onProgress: (progress) {
        if (progress.stage == 'copying') current = false;
      },
    );
    addTearDown(assembler.shutdown);
    await expectLater(
      assembler.assemble(
        _request(
          dir,
          [source.path],
          placements: [
            [_placed(0, 0, 4, 0, 4)],
          ],
        ),
        isCurrent: () => current,
      ),
      throwsA(isA<ExportAssemblyCancelled>()),
    );
    expect(await originalAudio.readAsString(), 'old wav');
    expect(await originalJson.readAsString(), 'old json');
    expect(await _stagingDirectories(dir), isEmpty);
  });
}

AudioFrameInterval _frames(int start, int end, {int sampleRate = 24000}) =>
    AudioFrameInterval(start: start, end: end, sampleRate: sampleRate);

AudioPlacement _placed(
  int chunk,
  int start,
  int end,
  int sourceStart,
  int sourceEnd, {
  int sourceRate = 24000,
  SemanticAudioPause? pause,
}) => AudioPlacement.asset(
  output: _frames(start, end),
  asset: AudioAssetSlice(
    assetId: 'chunk-$chunk',
    frames: _frames(sourceStart, sourceEnd, sampleRate: sourceRate),
  ),
  pause: pause,
);

Uint8List _buildWav(List<int> samples, {int sampleRate = 24000}) {
  final pcm = Int16List.fromList(samples);
  final output = BytesBuilder(copy: false);

  void writeAscii(String text) => output.add(ascii.encode(text));
  void writeUint16(int value) {
    final data = ByteData(2)..setUint16(0, value, Endian.little);
    output.add(data.buffer.asUint8List());
  }

  void writeUint32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.little);
    output.add(data.buffer.asUint8List());
  }

  writeAscii('RIFF');
  writeUint32(36 + pcm.lengthInBytes);
  writeAscii('WAVE');
  writeAscii('fmt ');
  writeUint32(16);
  writeUint16(1);
  writeUint16(1);
  writeUint32(sampleRate);
  writeUint32(sampleRate * 2);
  writeUint16(2);
  writeUint16(16);
  writeAscii('data');
  writeUint32(pcm.lengthInBytes);
  output.add(pcm.buffer.asUint8List());

  return output.takeBytes();
}

ExportedAudioAssemblyRequest _request(
  Directory directory,
  List<String> paths, {
  String? output,
  List<List<AudioPlacement>>? placements,
}) => ExportedAudioAssemblyRequest(
  outputPath: output ?? '${directory.path}/out.wav',
  engineId: 'kokoro',
  engineVersion: 'test',
  documentId: 'doc',
  documentTitle: 'Title',
  sourceDescription: 'test',
  voiceId: 'af_bella',
  rate: 1,
  normalizationVersion: 'v1',
  chunks: [
    for (var index = 0; index < paths.length; index++)
      ExportedAudioChunk(
        chunkId: 'chunk-$index',
        cacheKey: 'key-$index',
        audioPath: paths[index],
        duration: const Duration(seconds: 99),
        segmentIds: ['s-$index'],
        startWordIndex: index,
        endWordIndex: index + 1,
        voiceId: 'af_bella',
        placements: placements?[index],
      ),
  ],
);

Future<List<FileSystemEntity>> _stagingDirectories(Directory directory) async =>
    directory
        .list()
        .where((entry) => entry.path.contains('.readaloud-export-'))
        .toList();
