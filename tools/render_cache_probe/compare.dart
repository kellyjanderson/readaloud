import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:read_aloud/src/services/audio_artifact_store.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';

const _rate = 24000;
const _headerBytes = 44;
const _repetitions = 20;
final _format = PcmFormat(
  sampleRate: _rate,
  channelCount: 1,
  bitsPerSample: 16,
);

Future<void> main() async {
  if (!RadocFlacDecoder.isSupported) {
    throw UnsupportedError('Run the cache probe on macOS arm64.');
  }
  final ava = File('assets/voice_library/ava.wav').readAsBytesSync();
  final david = File('assets/voice_library/david.wav').readAsBytesSync();
  for (final wav in [ava, david]) {
    _require(
      AudioArtifactStore.validateWav(wav).sampleRate == _rate,
      'Reference fixture is not canonical 24 kHz PCM16.',
    );
  }
  final pair = [
    Uint8List.sublistView(ava, _headerBytes),
    Uint8List(4800),
    Uint8List.sublistView(david, _headerBytes),
    Uint8List(4800),
  ];
  final pcm = BytesBuilder(copy: false);
  for (var copy = 0; copy < 6; copy++) {
    for (final bytes in pair) {
      pcm.add(bytes);
    }
  }
  // A signed sentinel makes the final packet short and directly comparable.
  pcm.add([0x00, 0x80, 0xff, 0x7f]);
  final combined = pcm.takeBytes();
  final longWav = BytesBuilder(copy: false)
    ..add(encodePcmWavHeader(_format, combined.length))
    ..add(combined);
  final avaReference = {'ava': sha256.convert(ava).toString()};
  final bothReferences = {
    ...avaReference,
    'david': sha256.convert(david).toString(),
  };
  final root = Directory.systemTemp.createTempSync('readaloud-c04a-');
  try {
    stdout.writeln(
      const JsonEncoder.withIndent('  ').convert({
        'system': Platform.operatingSystemVersion,
        'dart': Platform.version,
        'repetitions': _repetitions,
        'singleReference': await _compare(
          Directory('${root.path}/short'),
          ava,
          avaReference,
        ),
        'alternatingReferences': await _compare(
          Directory('${root.path}/long'),
          longWav.takeBytes(),
          bothReferences,
        ),
      }),
    );
  } finally {
    root.deleteSync(recursive: true);
  }
}

Future<Map<String, Object>> _compare(
  Directory root,
  Uint8List wav,
  Map<String, String> references,
) async {
  final pcm = Uint8List.sublistView(wav, _headerBytes);
  final format = AudioArtifactStore.validateWav(wav);
  final frames = format.frames;
  final pcmHash = sha256.convert(pcm).toString();
  final wavHash = sha256.convert(wav);
  final provenance = {
    'engineId': 'synthetic-fixture',
    'synthesisIdentity': 'cache-probe-v1',
    'bindingFingerprint': artifactIdentity(references),
    'predecessor': artifactIdentity('preceding-render'),
    'boundaryPolicy': 'fixture-boundary-v1',
    'rate': 1.001,
    'fixturePcmSha256': pcmHash,
  };
  final identity = artifactIdentity(provenance);
  final wavStore = AudioArtifactStore(Directory('${root.path}/wav'));
  final timer = Stopwatch()..start();
  final existing = wavStore.publish(
    identity: identity,
    wav: wav,
    metadata: provenance,
  );
  final wavWriteUs = timer.elapsedMicroseconds;
  final source = File(existing.audioPath);
  final original = source.parent;
  final flacStore = Directory('${root.path}/flac')..createSync();
  final published = Directory('${flacStore.path}/$identity');
  final foreign = Directory('${flacStore.path}/.stage-foreign')..createSync();
  final manifest = File('${published.path}/manifest.json');
  final flac = File('${published.path}/audio.flac');

  // This standalone probe owns one stage at a time. Capture only immutable
  // fixture input and an invocation-local cancellation flag. Abort only at
  // checkpoints and release the stage after native writer/reader handles close.
  Future<void> publish({String? interrupt}) async {
    final privateStage = flacStore.createTempSync('.stage-');
    final audio = File('${privateStage.path}/audio.flac');
    var cancelled = false;
    Future<void> checkpoint() async {
      if (cancelled) throw const _Interrupted();
    }

    try {
      await stageVerifiedRadocFlac(
        source: source,
        destination: audio,
        frameCount: frames,
        checkpoint: checkpoint,
        onProgress: (stage, completed) async {
          if (stage == interrupt && completed > 0 && completed < frames) {
            cancelled = true;
          }
        },
      );
      final flush = audio.openSync(mode: FileMode.append);
      try {
        flush.flushSync();
      } finally {
        flush.closeSync();
      }
      final flacHash = await sha256.bind(audio.openRead()).first;
      final complete = {
        'codec': 'flac',
        'complete': true,
        'identity': identity,
        'frameCount': frames,
        'sampleRate': _rate,
        'flacBytes': audio.lengthSync(),
        'flacSha256': flacHash.toString(),
        'pcmSha256': pcmHash,
        'metadata': existing.metadata,
      };
      File('${privateStage.path}/manifest.json').writeAsStringSync(
        jsonEncode({'record': complete, 'sha256': artifactIdentity(complete)}),
        flush: true,
      );
      if (interrupt == 'commit') cancelled = true;
      await checkpoint();
      privateStage.renameSync(published.path);
    } finally {
      if (privateStage.existsSync()) privateStage.deleteSync(recursive: true);
    }
  }

  AudioArtifact oldWav() {
    final hit = wavStore.lookup(identity);
    _require(
      hit != null &&
          hit.audioPath == existing.audioPath &&
          hit.frames == frames &&
          hit.sampleRate == _rate &&
          artifactIdentity(hit.metadata) == artifactIdentity(existing.metadata),
      'Existing WAV path, provenance or format changed.',
    );
    return hit!;
  }

  for (final point in ['encode-flac', 'verify-flac', 'commit']) {
    var aborted = false;
    try {
      await publish(interrupt: point);
    } on _Interrupted {
      aborted = true;
    }
    _require(
      aborted && !published.existsSync(),
      'Partial publication at $point.',
    );
    _require(
      flacStore.listSync().single.path == foreign.path && original.existsSync(),
      'Abort affected another owner or leaked private stage at $point.',
    );
    oldWav();
  }
  timer.reset();
  await publish();
  final flacWriteUs = timer.elapsedMicroseconds;
  _require(flacStore.listSync().length == 2, 'Retry leaked private staging.');

  Future<RadocFlacDecoder> openValidatedFlac() async {
    final envelope = jsonDecode(manifest.readAsStringSync()) as Map;
    final record = envelope['record'] as Map;
    _require(
      envelope['sha256'] == artifactIdentity(record) &&
          record['identity'] == identity &&
          record['codec'] == 'flac' &&
          record['complete'] == true &&
          record['frameCount'] == frames &&
          record['sampleRate'] == _rate &&
          record['pcmSha256'] == pcmHash &&
          artifactIdentity(record['metadata']) ==
              artifactIdentity(existing.metadata),
      'Invalid FLAC cache provenance.',
    );
    _require(
      flac.lengthSync() == record['flacBytes'] &&
          (await sha256.bind(flac.openRead()).first).toString() ==
              record['flacSha256'],
      'Invalid FLAC cache payload.',
    );
    await inspectRadocFlac(
      flac,
      sampleRate: _rate,
      frameCount: frames,
      maxBlockFrames: RadocFlacDecoder.readCapacityFrames,
      checkpoint: () async {},
    );
    return RadocFlacDecoder(flac, sampleRate: _rate, frameCount: frames);
  }

  final starts = [1, 4095, frames ~/ 2, frames - 1001];
  const window = 1001;
  void checkWindow(Uint8List sample, int start) {
    _require(
      sample.length == window * 2 &&
          sha256.convert(sample) ==
              sha256.convert(
                Uint8List.sublistView(pcm, start * 2, (start + window) * 2),
              ),
      'PCM seek mismatch at frame $start.',
    );
  }

  Uint8List seekWav(RandomAccessFile input, int start) {
    input.setPositionSync(_headerBytes + start * 2);
    return input.readSync(window * 2);
  }

  Uint8List seekFlac(RadocFlacDecoder input, int start) {
    input.seek(start);
    return input.read(window);
  }

  final wavReopen = <int>[];
  final flacReopen = <int>[];
  final wavWarm = <int>[];
  final flacWarm = <int>[];
  for (final start in starts) {
    final wavTimes = <int>[];
    final flacTimes = <int>[];
    for (var run = 0; run < _repetitions; run++) {
      timer.reset();
      final file = File(oldWav().audioPath).openSync();
      try {
        final sample = seekWav(file, start);
        wavTimes.add(timer.elapsedMicroseconds);
        checkWindow(sample, start);
      } finally {
        file.closeSync();
      }
      timer.reset();
      final decoder = await openValidatedFlac();
      try {
        final sample = seekFlac(decoder, start);
        flacTimes.add(timer.elapsedMicroseconds);
        checkWindow(sample, start);
      } finally {
        decoder.close();
      }
    }
    wavReopen.add(_median(wavTimes));
    flacReopen.add(_median(flacTimes));
  }

  final file = source.openSync();
  final decoder = await openValidatedFlac();
  try {
    for (final start in starts) {
      final wavTimes = <int>[];
      final flacTimes = <int>[];
      for (var run = 0; run < _repetitions; run++) {
        // Reset away from the target so warm seek does not become a no-op.
        seekWav(file, 0);
        timer.reset();
        final oldSample = seekWav(file, start);
        wavTimes.add(timer.elapsedMicroseconds);
        checkWindow(oldSample, start);
        seekFlac(decoder, 0);
        timer.reset();
        final newSample = seekFlac(decoder, start);
        flacTimes.add(timer.elapsedMicroseconds);
        checkWindow(newSample, start);
      }
      wavWarm.add(_median(wavTimes));
      flacWarm.add(_median(flacTimes));
    }
  } finally {
    file.closeSync();
    decoder.close();
  }

  final materialized = File('${root.path}/consumer.wav');
  final replayTimes = <int>[];
  for (var run = 0; run < _repetitions; run++) {
    timer.reset();
    final reader = await openValidatedFlac();
    try {
      final writer = materialized.openSync(mode: FileMode.write);
      try {
        writer.writeFromSync(encodePcmWavHeader(_format, pcm.length));
        var remaining = frames;
        while (remaining > 0) {
          final block = reader.read(
            math.min(remaining, RadocFlacDecoder.readCapacityFrames),
          );
          _require(block.isNotEmpty, 'Materialized PCM ended early.');
          writer.writeFromSync(block);
          remaining -= block.length ~/ 2;
        }
        _require(
          reader.read(1).isEmpty,
          'Materialized PCM exceeds frame count.',
        );
      } finally {
        writer.closeSync();
      }
    } finally {
      reader.close();
    }
    replayTimes.add(timer.elapsedMicroseconds);
    _require(
      (await sha256.bind(materialized.openRead()).first) == wavHash,
      'FLAC did not reconstitute the identical canonical WAV.',
    );
  }

  final result = <String, Object>{
    'frames': frames,
    'pcmSha256': pcmHash,
    'wavGenerationBytes': _bytes(original),
    'flacGenerationBytes': _bytes(published),
    'consumerWavBytes': materialized.lengthSync(),
    'wavPublicationUs': wavWriteUs,
    'flacPublicationUs': flacWriteUs,
    'seekStarts': starts,
    'wavReopenValidatedMedianUs': wavReopen,
    'flacReopenValidatedMedianUs': flacReopen,
    'wavHandleWarmMedianUs': wavWarm,
    'flacHandleWarmMedianUs': flacWarm,
    'flacValidateAndMaterializeMedianUs': _median(replayTimes),
  };
  for (final tamper in [manifest, flac]) {
    final bytes = tamper.readAsBytesSync();
    final offset = tamper == manifest
        ? utf8.decode(bytes).indexOf('synthetic-fixture')
        : bytes.length - 1;
    final corrupted = Uint8List.fromList(bytes)..[offset] ^= 1;
    tamper.writeAsBytesSync(corrupted);
    var rejected = false;
    try {
      (await openValidatedFlac()).close();
    } on FormatException {
      rejected = true;
    }
    _require(rejected, 'Accepted corrupt cache entry: ${tamper.path}');
    oldWav();
    tamper.writeAsBytesSync(bytes);
  }
  return result;
}

int _median(List<int> values) => (values..sort())[values.length ~/ 2];

int _bytes(Directory generation) => generation
    .listSync()
    .whereType<File>()
    .fold(0, (total, file) => total + file.lengthSync());

void _require(bool condition, String message) {
  if (!condition) throw FormatException(message);
}

class _Interrupted implements Exception {
  const _Interrupted();
}
