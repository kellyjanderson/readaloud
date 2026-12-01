import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/services/prepared_document_snapshot.dart';
import 'package:read_aloud/src/models/radoc_audio_manifest.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/radoc_audio_package.dart';
import 'package:read_aloud/src/services/radoc_flac_decoder.dart';
import 'package:read_aloud/src/services/reader_document_serialization_service.dart';

const _frames = 1048777;
const _member = 'audio/scene.flac';
const _rawMember = 'raw/scene.wav';
const _source = 'portable-source-id';
const _prepared = 'prepared/0.json';
const _signature =
    'e4c6f7be4ceaf3cafbd360d914ad5a580e3872228afaac8eca7af587f06b998e';
const _codec = ReaderDocumentSerializationService();

void main() {
  late Directory directory;
  late RadocAudioPackage package;
  late Uint8List fixture;
  late Uint8List raw;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('radoc-flac-test-');
    package = RadocAudioPackage(cacheDirectory: directory);
    fixture = await File(
      'test/fixtures/radoc_flac/mono-24k.flac',
    ).readAsBytes();
    final format = PcmFormat(
      sampleRate: 24000,
      channelCount: 1,
      bitsPerSample: 16,
    );
    raw = Uint8List.fromList([...encodePcmWavHeader(format, 4), 1, 0, 0, 128]);
  });

  tearDown(() async {
    await package.dispose();
    await directory.delete(recursive: true);
  });

  Future<File> archive(
    Uint8List audio, {
    void Function(Map<String, dynamic>)? edit,
  }) async {
    final document = DocumentImportService().importPastedText('🚀 She spoke.');
    final json =
        jsonDecode(
              _codec.serializeToJsonString(
                document,
                userVoiceAssignments: {'cast_narrator': 'selected-voice'},
              ),
            )
            as Map<String, dynamic>;
    (json['baseSpeechAnnotations']['annotations'] as List).add({
      'annotationId': 'retained-direction',
      'segmentId': document.speechDocument.segments.first.segmentId,
      'kind': 'deliveryIntent',
      'startWord': 0,
      'endWord': 1,
      'confidence': 1.0,
      'source': 'userOverride',
      'deliveryIntent': 'whispered',
    });
    final members = <String, List<int>>{
      _prepared: utf8.encode(jsonEncode(json)),
      _member: audio,
      _rawMember: raw,
    };
    final manifest = RadocAudioManifest(
      documentId: 'portable-document',
      sourceId: _source,
      preparationComplete: true,
      totalWords: document.wordCount,
      intent: {'title': 'Manifest title', 'bookFrameOffset': 0},
      preparedRanges: [
        RadocPreparedRange(
          member: _prepared,
          startWord: 0,
          endWord: document.wordCount,
          sourceLocator: 'original-chapter',
        ),
      ],
      analysisMembers: const [],
      scenes: [
        RadocAudioScene(
          sceneId: 'first',
          startWord: 0,
          endWord: document.wordCount,
          audioMember: _member,
          rawAudioMember: _rawMember,
          dependencyDigest: List.filled(64, '3').join(),
          dependencies: {
            'directions': ['whispered'],
          },
          provenance: {'trailingSilenceMicros': 15000},
          sampleRate: 24000,
          channels: 1,
          frameCount: _frames,
          isFlac: true,
        ),
      ],
      members: members.entries.map(
        (entry) => RadocAudioMember(
          name: entry.key,
          sizeBytes: entry.value.length,
          sha256: sha256.convert(entry.value).toString(),
        ),
      ),
      formatVersion: RadocAudioManifest.losslessVersion,
    ).toJson();
    edit?.call(manifest);
    members[RadocAudioManifest.manifestMember] = utf8.encode(
      jsonEncode(manifest),
    );
    final zip = Archive();
    for (final entry in members.entries) {
      zip.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return File(
      '${directory.path}/draft.radoc',
    ).writeAsBytes(ZipEncoder().encode(zip));
  }

  group('macOS arm64 FLAC book profile', skip: !RadocFlacDecoder.isSupported, () {
    test(
      'normal package demand preserves PCM and D03 canonical positions',
      () async {
        final opened = <String>{};
        final book = await package.open(
          await archive(fixture),
          materializeOpeningRange: true,
          onProgress: (p) {
            if (p.member case final name?) opened.add(name);
          },
        );
        expect(opened, {RadocAudioManifest.manifestMember, _prepared});
        expect(book.openingRangePath, isNotNull);
        expect(book.manifest.formatVersion, 'radoc-v6');
        expect(book.manifest.intent, {
          'title': 'Manifest title',
          'bookFrameOffset': 0,
        });
        expect(book.manifest.scenes.single.frameCount, _frames);
        expect(
          book.manifest.scenes.single.provenance['trailingSilenceMicros'],
          15000,
        );
        final range = await IndexedSavedPreparedRanges(package, book).readRange(
          1,
          expectedSourceRevision: const PreparedSourceRevision(_source),
        );
        expect(range.range.anchor.sourceLocator, 'original-chapter');
        expect(
          range.range.mappings.first.display.endUtf16,
          '🚀 She spoke.'.length,
        );
        expect(
          range.range.directions.single.toJson()['deliveryIntent'],
          'whispered',
        );
        expect(range.userVoiceAssignments, {'cast_narrator': 'selected-voice'});

        final decoded = <RadocPackageProgress>[];
        final file = await package.materializeMember(
          book,
          _member,
          onProgress: (p) {
            if (p.stage == 'decode') decoded.add(p);
          },
        );
        final wav = await file.readAsBytes();
        final header = ByteData.sublistView(wav);
        expect(header.getUint32(24, Endian.little), 24000);
        expect(header.getUint32(40, Endian.little), _frames * 2);
        expect(wav.length, 44 + _frames * 2);
        expect(
          sha256.convert(Uint8List.sublistView(wav, 44)).toString(),
          _signature,
        );
        expect(decoded.first.completed, 0);
        expect(decoded.map((p) => p.total).toSet(), {_frames});
        expect(decoded[1].completed, inInclusiveRange(1, _frames - 1));
        expect(decoded.last.completed, _frames);

        final rawWav = await package.materializeMember(book, _rawMember);
        expect(await rawWav.readAsBytes(), raw);
      },
    );

    test(
      'fixture without metadata and with an unknown optional block seeks exactly',
      () async {
        final audioStart = _audioStart(fixture);
        final streamInfo = Uint8List.sublistView(fixture, 0, 42).toList();
        final noTags = Uint8List.fromList([
          ...streamInfo..[4] |= 128,
          ...fixture.sublist(audioStart),
        ]);
        Uint8List withOptional(int type) => Uint8List.fromList([
          ...streamInfo..[4] &= 127,
          128 | type,
          0,
          0,
          7,
          ...ascii.encode('rAoDxzy'),
          ...fixture.sublist(audioStart),
        ]);
        for (final member in [
          fixture,
          noTags,
          withOptional(2),
          withOptional(42),
        ]) {
          final book = await package.open(await archive(member));
          for (final (first, count) in [
            (0, 7),
            (4095, 4099),
            (524287, 1001),
            (_frames - 207, 207),
          ]) {
            expect(
              await package.readFlacFrames(
                book,
                _member,
                firstFrame: first,
                frameCount: count,
              ),
              _expected(first, count),
            );
          }
        }
      },
    );

    test(
      'seek credit rejects negative, outside, zero and oversized windows',
      () async {
        final book = await package.open(await archive(fixture));
        for (final (first, count) in [
          (-1, 1),
          (_frames, 1),
          (_frames - 1, 2),
          (0, 0),
          (0, RadocAudioPackage.maxFlacWindowFrames + 1),
        ]) {
          await expectLater(
            package.readFlacFrames(
              book,
              _member,
              firstFrame: first,
              frameCount: count,
            ),
            throwsA(_error('Invalid FLAC frame window')),
          );
        }
      },
    );

    test(
      'an in-bounds inaccurate index cannot shift decoded samples',
      () async {
        final inaccurate = Uint8List.fromList(fixture);
        final index = ByteData.sublistView(inaccurate);
        // A real frame offset paired with the wrong sample number.
        index.setUint64(64, 528384);
        final book = await package.open(await archive(inaccurate));
        const first = 528385;
        expect(
          await package.readFlacFrames(
            book,
            _member,
            firstFrame: first,
            frameCount: 7,
          ),
          _expected(first, 7),
        );
      },
    );

    test(
      'FLAC demand rejects hash, STREAMINFO, seek table and PCM corruption',
      () async {
        Future<void> rejects(
          Uint8List bytes,
          String reason, {
          void Function(Map<String, dynamic>)? edit,
        }) async {
          final book = await package.open(await archive(bytes, edit: edit));
          expect(
            (await IndexedSavedPreparedRanges(
              package,
              book,
            ).readRange(1)).range.anchor.sourceLocator,
            'original-chapter',
          );
          await expectLater(
            package.materializeMember(book, _member),
            throwsA(_error(reason)),
          );
          expect(
            directory
                .listSync(recursive: true)
                .where((item) => item.path.contains('/pending-')),
            isEmpty,
          );
        }

        await rejects(
          fixture,
          'SHA-256 mismatch',
          edit: (manifest) {
            final members = (manifest['members'] as List)
                .cast<Map<String, dynamic>>();
            members.firstWhere((item) => item['name'] == _member)['sha256'] =
                '0' * 64;
          },
        );
        await rejects(
          fixture,
          'STREAMINFO differs',
          edit: (manifest) {
            _format(manifest)['frameCount'] = _frames - 1;
          },
        );
        final badOffset = Uint8List.fromList(fixture);
        ByteData.sublistView(badOffset).setUint64(54, fixture.length);
        await rejects(badOffset, 'Invalid FLAC seek table point');
        final badPcmDigest = Uint8List.fromList(fixture)..[26] ^= 1;
        await rejects(badPcmDigest, 'decoded PCM integrity failed');
        final badMetadata = Uint8List.fromList(fixture)..[43] = 0xff;
        await rejects(badMetadata, 'Invalid FLAC metadata bounds');
        await rejects(
          Uint8List.sublistView(fixture, 0, fixture.length - 30),
          'FLAC',
        );
      },
    );

    test(
      'obsolete decode leaves no result, then a new seek succeeds',
      () async {
        final book = await package.open(await archive(fixture));
        var current = true;
        await expectLater(
          package.materializeMember(
            book,
            _member,
            isCurrent: () => current,
            onProgress: (p) {
              if (p.stage == 'decode' && p.completed > 0) current = false;
            },
          ),
          throwsA(isA<RadocPackageCancelled>()),
        );
        expect(
          directory
              .listSync(recursive: true)
              .where(
                (item) =>
                    item.path.endsWith('.wav') ||
                    item.path.contains('/pending-'),
              ),
          isEmpty,
        );
        expect(
          await package.readFlacFrames(
            book,
            _member,
            firstFrame: 524287,
            frameCount: 3,
          ),
          _expected(524287, 3),
        );
      },
    );

    test(
      'decoded compatibility projection obeys member bounds before demand',
      () async {
        final index = await archive(fixture);
        final limited = RadocAudioPackage(
          limits: const RadocPackageLimits(maxMemberBytes: 1024 * 1024),
        );
        try {
          await expectLater(
            limited.open(index),
            throwsA(_error('FLAC frame count exceeds limit')),
          );
        } finally {
          await limited.dispose();
        }
      },
    );
  });

  test(
    'unknown version, codec and unsupported FLAC settings are refused',
    () async {
      for (final edit in <void Function(Map<String, dynamic>)>[
        (m) => m['version'] = 'radoc-v7',
        (m) => m['version'] = 'radoc-v5',
        (m) => _format(m)['container'] = 'alac',
        (m) => _format(m)['bitsPerSample'] = 24,
        (m) => _format(m)['sampleRate'] = 48000,
        (m) => _format(m)['channels'] = 2,
        (m) => (m['scenes'] as List).single['rawAudioMember'] = _member,
      ]) {
        await expectLater(
          package.open(await archive(fixture, edit: edit)),
          throwsA(isA<RadocPackageException>()),
        );
      }
    },
  );

  test(
    'unsupported runtime gives an actionable FLAC capability error',
    () async {
      await expectLater(
        package.open(await archive(fixture)),
        throwsA(_error('FLAC books require macOS arm64')),
      );
    },
    skip: RadocFlacDecoder.isSupported,
  );
}

Matcher _error(String message) => isA<RadocPackageException>().having(
  (error) => error.message,
  'message',
  contains(message),
);

Map<String, dynamic> _format(Map<String, dynamic> manifest) =>
    (manifest['scenes'] as List).single['format'] as Map<String, dynamic>;

int _audioStart(Uint8List bytes) {
  final fields = ByteData.sublistView(bytes);
  var offset = 4;
  while (true) {
    final block = fields.getUint32(offset);
    offset += 4 + (block & 0xffffff);
    if ((block & 0x80000000) != 0) return offset;
  }
}

Uint8List _expected(int first, int count) {
  const values = [-32768, -12345, -1, 0, 1, 12345, 32767];
  final pcm = ByteData(count * 2);
  for (var index = 0; index < count; index++) {
    final frame = first + index;
    final block = frame ~/ 4096;
    final offset = frame % 4096;
    final marker = block % 16 == 0 && offset < 7 ? offset : 0;
    pcm.setInt16(
      index * 2,
      values[(block * 3 + marker) % values.length],
      Endian.little,
    );
  }
  return pcm.buffer.asUint8List();
}
