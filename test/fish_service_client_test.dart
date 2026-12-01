import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/speech_annotation.dart';
import 'package:read_aloud/src/services/audio_artifact_store.dart';
import 'package:read_aloud/src/services/fish_service_client.dart';
import 'package:read_aloud/src/services/generated_audio_cache.dart';
import 'package:read_aloud/src/services/mlx_speech_worker_processor.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';
import 'package:read_aloud/src/services/speech_audio_packet.dart';
import 'package:read_aloud/src/services/speech_worker_pipeline.dart';

const serviceChannel = MethodChannel('readaloud/fish_service');
const lifecycleChannel = MethodChannel('read_aloud/mlx_tts_lifecycle');
const checkpoint = '2b0c8028998533972e77359cce56b8bf1c5d6d4a';
const repository = 'mlx-community/fish-audio-drama-3-4bit';
const client = FishServiceClient(pollInterval: Duration.zero);
const leaseIdentity = <String, Object>{
  'sessionId': 'client-a',
  'generation': 'service-generation-a',
  'modelIdentity':
      'fish-service-v1/native/$sharedNativeFishEngineId@$checkpoint',
};

Map<String, Object?> arguments(MethodCall call) =>
    Map<String, Object?>.from(call.arguments as Map);

Map<String, Object?> requestReply(MethodCall call, String status) {
  final args = arguments(call);
  return {
    ...leaseIdentity,
    'revision': args['revision'],
    'requestId': args['requestId'],
    'status': status,
  };
}

Map<String, Object?> pcm(MethodCall call, int index, Uint8List bytes) => {
  ...requestReply(call, 'pcm'),
  'packetIndex': index,
  'channels': 1,
  'sampleRate': 44100,
  'pcm': bytes,
};

Future<FishServiceLease> open() => client.open(
  backend: FishServiceBackend.native,
  modelId: sharedNativeFishEngineId,
  checkpoint: checkpoint,
);

FishServiceRender render(FishServiceLease lease) => lease.render(
  priority: FishServicePriority.playback,
  text: 'A specific passage.',
  voiceId: 'library_ava',
  referenceAudio: Uint8List.fromList([82, 73, 70, 70]),
  referenceText: 'The reference voice transcript.',
);

void main() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(serviceChannel, null);
    messenger.setMockMethodCallHandler(lifecycleChannel, null);
  });

  test(
    'unsupported host reports capability without opening a service lease',
    () async {
      messenger.setMockMethodCallHandler(serviceChannel, (call) async {
        expect(call.method, 'capabilities');
        return {
          'protocolVersion': 1,
          'native4Bit': false,
          'message': 'Native Fish requires macOS 15.',
        };
      });
      await expectLater(
        const FishServiceClient().requireNativeCapability(),
        throwsA(
          isA<FishServiceFailure>().having(
            (e) => e.code,
            'code',
            'unsupported_backend',
          ),
        ),
      );
    },
  );

  test('legacy 4-bit capability never admits another precision', () async {
    messenger.setMockMethodCallHandler(
      serviceChannel,
      (call) async => {'protocolVersion': 1, 'native4Bit': true, 'message': ''},
    );
    await client.requireNativeCapability();
    await expectLater(
      client.requireNativeCapability(modelId: 'fish_drama3_8bit'),
      throwsA(
        isA<FishServiceFailure>().having(
          (e) => e.code,
          'code',
          'unsupported_backend',
        ),
      ),
    );
  });

  test('a wrong-profile opening is retired before any render', () async {
    final methods = <String>[];
    messenger.setMockMethodCallHandler(serviceChannel, (call) async {
      methods.add(call.method);
      return {
        ...leaseIdentity,
        'status': call.method == 'close' ? 'closed' : 'ready',
      };
    });
    await expectLater(
      client.open(
        backend: FishServiceBackend.native,
        modelId: 'fish_drama3_8bit',
        checkpoint: 'fedc7cc92bab5a180709cbaae6208d10b390bb97',
      ),
      throwsA(
        isA<FishServiceFailure>().having(
          (e) => e.code,
          'code',
          'protocol_violation',
        ),
      ),
    );
    expect(methods, ['open', 'close']);
  });

  test('held consumer withholds the next pull and ordered EOF', () async {
    var pulls = 0;
    final arrived = Completer<void>();
    final credit = Completer<void>();
    final bytes = Uint8List.fromList([1, 0, 2, 0]);
    messenger.setMockMethodCallHandler(serviceChannel, (call) async {
      switch (call.method) {
        case 'open':
          expect(arguments(call), {
            'protocolVersion': 1,
            'backend': 'native',
            'modelId': sharedNativeFishEngineId,
            'checkpoint': checkpoint,
          });
          return {...leaseIdentity, 'status': 'waiting', 'stage': 'modelLoad'};
        case 'status':
          expect(arguments(call), leaseIdentity);
          return {...leaseIdentity, 'status': 'ready'};
        case 'submit':
          expect(arguments(call)['priority'], 'playback');
          return requestReply(call, 'queued');
        case 'pull':
          expect(arguments(call)['maxFrames'], fishServicePacketFrames);
          return switch (pulls++) {
            0 => {...requestReply(call, 'waiting'), 'stage': 'queued'},
            1 => pcm(call, 0, bytes),
            2 => {...requestReply(call, 'eof'), 'packetIndex': 1},
            _ => fail('Too many credits.'),
          };
        case 'close':
          return {...leaseIdentity, 'status': 'closed'};
      }
      fail('Unexpected method ${call.method}');
    });
    final lease = await open();
    final stages = <String>[];
    await lease.waitUntilReady((progress) => stages.add(progress.stage));
    final result = render(lease).receive(
      onPcm: (packet) async {
        expect(packet.index, 0);
        expect(packet.pcm, bytes);
        arrived.complete();
        await credit.future;
      },
      onWaiting: (progress) => stages.add(progress.stage),
    );
    await arrived.future;
    expect(pulls, 2);
    credit.complete();
    await result;
    expect(pulls, 3);
    expect(stages, ['modelLoad', 'queued']);
    await lease.close();
  });

  for (final staleError in [false, true]) {
    test(
      'cancel fences late ${staleError ? 'failure' : 'PCM'} from A → B → A',
      () async {
        final inFlight = Completer<MethodCall>();
        final obsolete = Completer<Object?>();
        final seen = <int>[];
        final operations = <String>[];
        final packetsByRequest = <int, int>{};
        messenger.setMockMethodCallHandler(serviceChannel, (call) async {
          final args = arguments(call);
          final revision = args['revision'] as int?;
          operations.add('${call.method}:$revision');
          switch (call.method) {
            case 'open':
              return {...leaseIdentity, 'status': 'ready'};
            case 'submit':
              return requestReply(call, 'queued');
            case 'pull':
              if (revision == 1) {
                inFlight.complete(call);
                return obsolete.future;
              }
              if (packetsByRequest.update(
                    revision!,
                    (n) => n + 1,
                    ifAbsent: () => 0,
                  ) ==
                  0) {
                return pcm(call, 0, Uint8List.fromList([revision, 0]));
              }
              return {...requestReply(call, 'eof'), 'packetIndex': 1};
            case 'cancel':
              return requestReply(call, 'cancelled');
            case 'close':
              return {...leaseIdentity, 'status': 'closed'};
          }
          fail('Unexpected method ${call.method}');
        });
        final lease = await open();
        final canceled = render(lease);
        final result = canceled.receive(
          onPcm: (_) async => fail('Obsolete audio was delivered'),
          onWaiting: (_) => fail('Obsolete progress was delivered'),
        );
        final check = expectLater(result, throwsA(isA<FishServiceCancelled>()));
        final lateCall = await inFlight.future;
        await canceled.cancel();
        await check;

        for (var n = 0; n < 2; n++) {
          final next = render(lease);
          await next.receive(
            onPcm: (packet) async => seen.add(packet.pcm[0]),
            onWaiting: (_) {},
          );
        }
        if (staleError) {
          obsolete.completeError(PlatformException(code: 'render_failed'));
        } else {
          obsolete.complete(pcm(lateCall, 0, Uint8List.fromList([1, 0])));
        }
        await lease.close();
        expect(seen, [2, 3]);
        expect(
          operations.indexOf('cancel:1'),
          lessThan(operations.indexOf('submit:2')),
        );
      },
    );
  }

  test(
    'rejects foreign envelopes and reconnects to a fresh generation',
    () async {
      var openings = 0;
      var pulls = 0;
      messenger.setMockMethodCallHandler(serviceChannel, (call) async {
        final generation = 'generation-$openings';
        final reply = {
          ...requestReply(call, 'queued'),
          'generation': generation,
        };
        switch (call.method) {
          case 'open':
            openings++;
            return {
              ...leaseIdentity,
              'generation': 'generation-$openings',
              'status': 'ready',
            };
          case 'submit':
            return reply;
          case 'pull':
            if (openings == 1) {
              return {
                ...pcm(call, 0, Uint8List.fromList([42, 0])),
                'generation': generation,
                'sessionId': 'client-b',
              };
            }
            return pulls++ == 0
                ? {
                    ...pcm(call, 0, Uint8List.fromList([42, 0])),
                    'generation': generation,
                  }
                : {...reply, 'status': 'eof', 'packetIndex': 1};
          case 'cancel':
            return {...reply, 'status': 'cancelled'};
          case 'close':
            return {
              ...leaseIdentity,
              'generation': generation,
              'status': 'closed',
            };
        }
        fail('Unexpected method ${call.method}');
      });
      final first = await open();
      await expectLater(
        render(first).receive(
          onPcm: (_) async => fail('Foreign PCM crossed the envelope fence'),
          onWaiting: (_) {},
        ),
        throwsA(
          isA<FishServiceFailure>().having(
            (failure) => failure.invalidatesSession,
            'invalidates session',
            true,
          ),
        ),
      );
      await first.close();

      final replacement = await open();
      expect(replacement.generation, isNot(first.generation));
      final samples = <int>[];
      await render(replacement).receive(
        onPcm: (packet) async => samples.add(packet.pcm[0]),
        onWaiting: (_) {},
      );
      expect(samples, [42]);
      await replacement.close();
    },
  );

  test(
    'Voxtral precision opt-ins have separate cache and service identities',
    () {
      expect(
        sharedNativeRuntimeFor(nativeVoxtralEngineId),
        nativeVoxtralFullSelected ? nativeVoxtralFullRuntime : null,
      );
      expect(
        sharedNativeLocalProfileFor(
          nativeVoxtralEngineId,
          quantizationBits: 4,
        )?.modelId,
        nativeVoxtralFastSelected ? nativeVoxtralFastModelId : null,
      );
      expect(
        mlxTtsVersionFor(4, engineId: nativeVoxtralEngineId),
        nativeVoxtralFastSelected
            ? nativeVoxtralFastRuntime
            : '$mlxTtsModelVersion-q4',
      );
      expect(
        mlxTtsVersionFor(4, engineId: nativeVoxtralEngineId),
        isNot(mlxTtsVersionFor(0, engineId: nativeVoxtralEngineId)),
      );
    },
  );

  test('MOSS native opt-in pins the codec in the artifact identity', () {
    expect(
      mlxTtsVersionFor(0, engineId: nativeMossEngineId),
      nativeMossSelected ? nativeMossRuntime : '$mlxTtsModelVersion-q0',
    );
    expect(nativeMossRuntime, endsWith(nativeMossCodecRevision));
    expect(
      sharedNativeLocalProfileFor(nativeMossEngineId, quantizationBits: 4),
      isNull,
    );
  });

  for (final (engine, repo, pin, bits) in [
    (sharedNativeFishEngineId, repository, checkpoint, 0),
    (
      'fish_drama3_8bit',
      'mlx-community/fish-audio-drama-3-8bit',
      'fedc7cc92bab5a180709cbaae6208d10b390bb97',
      0,
    ),
    if (nativeFishBf16Selected)
      (
        'fish_drama3',
        'mlx-community/fish-audio-drama-3-bf16',
        '8c5496f9af370bb9342ab98130b27b5389d1b1cb',
        0,
      ),
    if (nativeQwenBaseSelected)
      (
        nativeQwenBaseEngineId,
        'mlx-community/Qwen3-TTS-12Hz-1.7B-Base-bf16',
        nativeQwenBaseRevision,
        0,
      ),
    if (nativeQwenCustomVoiceSelected)
      (
        nativeQwenCustomVoiceEngineId,
        'mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16',
        nativeQwenCustomVoiceRevision,
        0,
      ),
    if (nativeMossSelected)
      (
        nativeMossEngineId,
        'OpenMOSS-Team/MOSS-TTS-v1.5',
        nativeMossRevision,
        0,
      ),
    if (nativeVoxtralFullSelected)
      (
        nativeVoxtralEngineId,
        'mlx-community/Voxtral-4B-TTS-2603-mlx-bf16',
        nativeVoxtralFullRevision,
        0,
      ),
    if (nativeVoxtralFastSelected)
      (
        nativeVoxtralEngineId,
        'mlx-community/Voxtral-4B-TTS-2603-mlx-bf16',
        nativeVoxtralFullRevision,
        4,
      ),
  ]) {
    test(
      'ordinary $engine (bits $bits) resource and raw PCM publication use only the shared service',
      () async {
        final profile = sharedNativeLocalProfileFor(
          engine,
          quantizationBits: bits,
        );
        final serviceModel = profile?.modelId ?? engine;
        final voiceId = switch (engine) {
          nativeQwenCustomVoiceEngineId => 'Vivian',
          nativeVoxtralEngineId => 'casual_female',
          _ => 'library_ava',
        };
        final preset = !usesReferenceVoiceLibrary(engine);
        final identity = {
          ...leaseIdentity,
          'modelIdentity': 'fish-service-v1/native/$serviceModel@$pin',
        };
        final fixture = Uint8List(fishServicePacketFrames * 2);
        for (var i = 0; i < fixture.length; i++) {
          fixture[i] = i % 251;
        }
        final sequenceByRequest = <int, int>{};
        final priorities = <String>[];
        final modelStages = <String>[];
        final picture = await Directory.systemTemp.createTemp(
          'shared-fish-audio-',
        );
        addTearDown(() => picture.delete(recursive: true));
        messenger.setMockMethodCallHandler(lifecycleChannel, (call) async {
          if (call.method == 'beginSpeechWork' ||
              call.method == 'endSpeechWork') {
            return null;
          }
          expect(profile, isNull);
          expect(call.method, 'resolveFishSnapshot');
          final args = arguments(call);
          return {
            'requestId': args['requestId'],
            'revision': args['revision'],
            'modelId': engine,
            'disposition': 'verified',
            'repo': repo,
            'modelRevision': pin,
          };
        });
        messenger.setMockMethodCallHandler(serviceChannel, (call) async {
          switch (call.method) {
            case 'capabilities':
              expect(arguments(call)['modelId'], serviceModel);
              return {
                'protocolVersion': 1,
                'nativeModels': [serviceModel],
              };
            case 'open':
              expect(arguments(call)['backend'], 'native');
              expect(arguments(call)['modelId'], serviceModel);
              expect(arguments(call)['checkpoint'], pin);
              return {...identity, 'status': 'ready'};
            case 'submit':
              final args = arguments(call);
              priorities.add(args['priority']! as String);
              expect(args['voiceId'], voiceId);
              if (preset) {
                expect(args.containsKey('referenceText'), isFalse);
                expect(args.containsKey('referenceAudio'), isFalse);
              } else {
                expect(args['referenceText'], contains('garden gate'));
                expect(
                  (args['referenceAudio'] as Uint8List).length,
                  greaterThan(44),
                );
              }
              expect(args['language'], 'en-us');
              return {...requestReply(call, 'queued'), ...identity};
            case 'pull':
              final revision = arguments(call)['revision']! as int;
              final index = sequenceByRequest.update(
                revision,
                (n) => n + 1,
                ifAbsent: () => 0,
              );
              if (index < 4) return {...pcm(call, index, fixture), ...identity};
              if (index == 4) {
                return {
                  ...pcm(call, index, Uint8List.fromList([12, 0])),
                  ...identity,
                };
              }
              return {
                ...requestReply(call, 'eof'),
                'packetIndex': index,
                ...identity,
              };
            case 'close':
              return {...identity, 'status': 'closed'};
          }
          fail('Unexpected method ${call.method}');
        });
        final processor = MlxSpeechWorkerChunkProcessor(
          engineId: engine,
          quantizationBits: bits,
          modelPath: '',
          pythonPath: '/never/launch/python',
          artifactStore: AudioArtifactStore(picture),
          fishServiceClient: client,
          onResourceProgress: (progress) => modelStages.add(progress!.stage),
        );
        addTearDown(processor.dispose);
        final binding = (await processor.prepareResources(
          documentId: 'doc',
          revision: 7,
          voiceIds: [voiceId],
        )).single;
        for (final exporting in [false, true]) {
          final events = <SpeechWorkerEvent>[];
          final packets = <SpeechAudioPacket>[];
          final request = SpeechWorkerChunkRequest(
            sessionId: 'reader-session',
            generationId: 'reader-intent-$exporting',
            chunkId: 'scene',
            segmentIds: const ['segment'],
            cacheKey: 'cache',
            boundaryClass: BreakClass.sentence,
            documentId: 'doc',
            normalizationVersion: '1',
            speakText: exporting ? 'Export words.' : 'Playback words.',
            tokens: const [],
            languageTag: 'en-us',
            voiceId: voiceId,
            rate: 1,
            forExport: exporting,
            expectedBindingFingerprint: binding.fingerprint,
            expectedBindingRevision: binding.bindingRevision,
            enableAudioPackets: true,
          );
          final rawIdentity = mlxRawAudioIdentity(
            request: request,
            binding: binding,
            engineId: engine,
            engineVersion: processor.runtimeVersion,
            modelIdentity: identity['modelIdentity'] as String?,
            referenceDigests: preset ? [] : [binding.voiceDigest],
          );
          final legacyWav = encodePcmWavHeader(
            PcmFormat(sampleRate: 24000, channelCount: 1, bitsPerSample: 16),
            400,
          );
          final legacy = AudioArtifactStore(picture).publish(
            identity: rawIdentity,
            wav: Uint8List(legacyWav.length + 400)..setAll(0, legacyWav),
            metadata: {'source': 'legacy'},
          );
          await processor.processWithAudioPackets(
            request,
            events.add,
            (packet) async => packets.add(packet),
          );
          final finalEvent = events.last;
          expect(
            finalEvent.type,
            SpeechWorkerEventType.completed,
            reason: finalEvent.message,
          );
          expect(finalEvent.streamedPacketCount, 2);
          expect(packets.map((packet) => packet.frameStart), [0, 16384]);
          final full = await readGeneratedAudioWav(finalEvent.audioPath!);
          expect(AudioArtifactStore.validateWav(full).frames, 16385);
          expect(full.sublist(44), [
            ...fixture,
            ...fixture,
            ...fixture,
            ...fixture,
            12,
            0,
          ]);
          expect(await File(legacy.audioPath).exists(), isTrue);
          if (RadocFlacDecoder.isSupported) {
            expect(isGeneratedFlacPath(finalEvent.audioPath!), isTrue);
            expect(
              (await GeneratedAudioCache(
                picture,
              ).lookup(rawIdentity))?.audioPath,
              finalEvent.audioPath,
            );
            expect(
              await File(
                '${File(finalEvent.audioPath!).parent.path}/audio.wav',
              ).exists(),
              isFalse,
            );
            final warm = <SpeechWorkerEvent>[];
            await processor.processWithAudioPackets(
              request,
              warm.add,
              (packet) async => fail('A warm hit must not render packet PCM.'),
            );
            expect(warm.map((event) => event.type), [
              SpeechWorkerEventType.cacheHit,
              SpeechWorkerEventType.completed,
            ]);
            expect(warm.last.audioPath, finalEvent.audioPath);
            expect(await readGeneratedAudioWav(warm.last.audioPath!), full);
          } else {
            expect(finalEvent.ownsTemporaryWav, isTrue);
            await AudioArtifactPins.adoptTemporary(
              finalEvent.audioPath!,
            ).releaseAndDrain();
          }
        }
        expect(priorities, ['playback', 'export']);
        expect(
          modelStages,
          containsAllInOrder(['modelCache', 'modelLoad', 'modelReady']),
        );
        await processor.dispose();
      },
    );
  }
}
