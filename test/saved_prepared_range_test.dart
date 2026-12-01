import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/document_preparation.dart';
import 'package:read_aloud/src/models/radoc_audio_manifest.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/file_source_revision.dart';
import 'package:read_aloud/src/services/pcm_wav.dart';
import 'package:read_aloud/src/services/prepared_document_snapshot.dart';
import 'package:read_aloud/src/services/radoc_audio_package.dart';
import 'package:read_aloud/src/services/reader_document_repository.dart';
import 'package:read_aloud/src/services/reader_document_serialization_service.dart';

const _codec = ReaderDocumentSerializationService();
const _choices = {'cast_narrator': 'selected-voice'};

void main() {
  late Directory directory;
  late RadocAudioPackage package;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('saved-range-');
    package = RadocAudioPackage(cacheDirectory: directory);
  });

  tearDown(() async {
    await package.dispose();
    await directory.delete(recursive: true);
  });

  test('legacy v1–v4 use the version reader and retain saved intent', () async {
    PreparedSourceRevision? previous;
    for (final version in [1, 2, 3, 4]) {
      final source = _rangeJson(version: version);
      final file = await File(
        '${directory.path}/book.radoc',
      ).writeAsString(source);
      final result = await _codec.readLegacyRange(file);
      _expectIntent(result);
      expect(result.range.bounds.wordStart, 0);
      expect(result.range.coverage.audio, RangeCoverage.absent);
      expect(result.range.anchor.revision, isNot(previous));
      expect(result.range.anchor.revision.value, startsWith('radoc-json:'));
      final moved = await file.rename('${directory.path}/moved.radoc');
      expect(
        (await _codec.readLegacyRange(moved)).range.anchor,
        result.range.anchor,
      );
      previous = result.range.anchor.revision;
    }
  });

  test(
    'v5 seeks past a malformed member and reads legacy WAV on demand',
    () async {
      final file = File('${directory.path}/indexed.radoc');
      final waveform = [
        ...encodePcmWavHeader(
          PcmFormat(sampleRate: 24000, channelCount: 1, bitsPerSample: 16),
          4,
        ),
        0,
        16,
        0,
        32,
      ];
      final members = {
        'prepared/0.json': await File(
          '${directory.path}/bad.json',
        ).writeAsString('malformed snapshot'),
        'prepared/1.json': await File(
          '${directory.path}/valid.json',
        ).writeAsString(_rangeJson()),
        'audio/scene.wav': await File(
          '${directory.path}/original.wav',
        ).writeAsBytes(waveform),
      };
      Future<void> writeBook(String sourceId) async {
        await package.export(
          destination: file,
          manifest: _manifest(sourceId, includeMalformedOpening: true),
          members: members,
        );
      }

      await writeBook('book-source');
      final handle = await package.open(file);
      final reader = IndexedSavedPreparedRanges(package, handle);
      final demanded = <String>{};
      final result = await reader.readRange(
        2,
        expectedSourceRevision: const PreparedSourceRevision('book-source'),
        onProgress: (progress) {
          if (progress.member case final member?) demanded.add(member);
        },
      );
      _expectIntent(result);
      expect(demanded, {'manifest.json', 'prepared/1.json'});
      expect(result.range.anchor.sourceLocator, 'chapter-two');
      expect(result.range.anchor.sourceUnit, endsWith('prepared/1.json'));
      expect(result.range.containsWord(4), isTrue);
      expect(result.range.containsWord(3), isFalse);
      expect(result.range.bounds.continuesParagraph, isTrue);
      expect(result.range.coverage.audio, RangeCoverage.unknown);

      await expectLater(reader.readRange(1), throwsFormatException);
      expect((await reader.readRange(2)).range.anchor, result.range.anchor);
      expect(
        await (await package.materializeMember(
          handle,
          'audio/scene.wav',
        )).readAsBytes(),
        waveform,
      );

      await expectLater(
        reader.readRange(
          2,
          expectedSourceRevision: const PreparedSourceRevision('other-source'),
        ),
        throwsFormatException,
      );
      var current = true;
      final obsolete = expectLater(
        reader.readRange(
          2,
          isCurrent: () => current,
          onProgress: (_) => current = false,
        ),
        throwsA(isA<RadocPackageCancelled>()),
      );
      await expectLater(reader.readRange(2), throwsStateError);
      await obsolete;
      expect((await reader.readRange(2)).range.anchor, result.range.anchor);

      await writeBook('replacement-source');
      await expectLater(
        reader.readRange(2),
        throwsA(
          isA<RadocPackageException>().having(
            (error) => error.message,
            'message',
            contains('manifest changed'),
          ),
        ),
      );
    },
  );

  test(
    'v5 and checkpoints use the same verified opaque file revision',
    () async {
      final file = await File(
        '${directory.path}/source.txt',
      ).writeAsString('She spoke.');
      final revision = (await fileSourceRevision(file.path))!;
      final repository = ReaderDocumentRepository(
        '${directory.path}/checkpoint',
      );
      final request = DocumentPreparationRequest(
        ownerId: 'saved-range-test',
        revision: 1,
        kind: DocumentPreparationKind.bytes,
        sourcePath: file.path,
        sourceRevision: revision,
      );
      final source = _rangeJson();
      final document = _codec.deserializeFromJsonString(source);
      final checkpoint = await repository.begin(
        sourceKey: 'source',
        request: request,
      );
      await checkpoint.commit(
        DocumentPreparationPublication(
          request: request,
          sequence: 1,
          range: PreparedDocumentRange(
            sourceStart: 0,
            sourceEnd: 10,
            sourceLocator: 'chapter-two',
            wordStart: 0,
            wordEnd: document.wordCount,
            segmentStart: 0,
            segmentEnd: document.speechDocument.segments.length,
          ),
          fragment: document,
          coverage: const {
            PreparationStage.normalization,
            PreparationStage.mapping,
            PreparationStage.analysis,
            PreparationStage.pronunciation,
          },
          progress: const [],
          isLast: false,
        ),
      );
      final cache = (await repository.open(
        sourceKey: 'source',
        sourceRevision: revision,
      ))!;
      expect(cache.isComplete, isFalse);
      final cached = await cache.readCanonicalRange(1, request: request);
      expect(cached.anchor.revision.value, startsWith('file-stat-v2-sha256:'));
      expect(cached.anchor.revision.value, isNot(contains(file.path)));
      expect(cached.coverage.audio, RangeCoverage.absent);

      final bookFile = File('${directory.path}/book.radoc');
      await package.export(
        destination: bookFile,
        manifest: _manifest(revision),
        members: {
          'prepared/1.json': await File(
            '${directory.path}/valid.json',
          ).writeAsString(source),
        },
      );
      final reader = IndexedSavedPreparedRanges(
        package,
        await package.open(bookFile),
      );
      final saved = await reader.readRange(
        1,
        expectedSourceRevision: cached.anchor.revision,
      );
      expect(saved.range.anchor.revision, cached.anchor.revision);
      expect(saved.range.anchor.sourceLocator, cached.anchor.sourceLocator);
      expect(saved.range.mappings, cached.mappings);
      expect(
        saved.range.directions.map((value) => value.toJson()),
        cached.directions.map((value) => value.toJson()),
      );
      expect(
        saved.range.fragment.characterCastRegistry.entries.map((e) => e.castId),
        cached.fragment.characterCastRegistry.entries.map((e) => e.castId),
      );

      await file.writeAsString('A newer generation has different content.');
      final nextRevision = (await fileSourceRevision(file.path))!;
      expect(
        canonicalPreparedSourceRevision(nextRevision),
        isNot(cached.anchor.revision),
      );
      await expectLater(
        cache.readCanonicalRange(1, request: request),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        await repository.open(sourceKey: 'source', sourceRevision: revision),
        isNotNull,
      );
    },
    skip: !Platform.isMacOS,
  );
}

String _rangeJson({int version = 4}) {
  final document = DocumentImportService().importPastedText('🚀 She spoke.');
  final json =
      jsonDecode(
            _codec.serializeToJsonString(
              document,
              userVoiceAssignments: _choices,
            ),
          )
          as Map<String, dynamic>;
  json['formatVersion'] = 'radoc-v$version';
  (json['baseSpeechAnnotations']['annotations'] as List).add({
    'annotationId': 'saved-direction',
    'segmentId': document.speechDocument.segments.first.segmentId,
    'kind': 'deliveryIntent',
    'startWord': 0,
    'endWord': 1,
    'confidence': 1.0,
    'source': 'userOverride',
    'deliveryIntent': 'whispered',
  });
  return jsonEncode(json);
}

void _expectIntent(SavedPreparedRange result) {
  expect(result.userVoiceAssignments, _choices);
  expect(
    result.range.fragment.characterCastRegistry.entries.map((e) => e.castId),
    contains('cast_narrator'),
  );
  expect(
    result.range.directions.single.toJson()['deliveryIntent'],
    'whispered',
  );
  final mapping = result.range.mappings.first;
  expect(mapping.display.startUtf16, 0);
  expect(mapping.display.endUtf16, '🚀 She spoke.'.length);
}

RadocAudioManifest _manifest(
  String source, {
  bool includeMalformedOpening = false,
}) {
  final words = _codec.deserializeFromJsonString(_rangeJson()).wordCount;
  final start = includeMalformedOpening ? 4 : 0;
  return RadocAudioManifest(
    documentId: 'saved-book',
    sourceId: source,
    preparationComplete: true,
    totalWords: start + words,
    preparedRanges: [
      if (includeMalformedOpening)
        const RadocPreparedRange(
          member: 'prepared/0.json',
          startWord: 0,
          endWord: 4,
        ),
      RadocPreparedRange(
        member: 'prepared/1.json',
        startWord: start,
        endWord: start + words,
        sourceLocator: 'chapter-two',
        continuesParagraph: includeMalformedOpening,
      ),
    ],
    analysisMembers: const [],
    scenes: [
      if (includeMalformedOpening)
        RadocAudioScene(
          sceneId: 'saved-waveform',
          startWord: start,
          endWord: start + words,
          audioMember: 'audio/scene.wav',
          dependencyDigest: 'a' * 64,
          dependencies: const {},
          provenance: const {},
          sampleRate: 24000,
          channels: 1,
          frameCount: 2,
        ),
    ],
  );
}
