import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/document_preparation.dart';
import 'package:read_aloud/src/services/document_import_service.dart';
import 'package:read_aloud/src/services/document_preparation_supervisor.dart';
import 'package:read_aloud/src/services/file_source_revision.dart';
import 'package:read_aloud/src/services/prepared_document_snapshot.dart';
import 'package:read_aloud/src/services/reader_document_repository.dart';

const _sentence = '🚀 Cafe\u0301 rose.';
const _coverage = (
  text: RangeCoverage.complete,
  analysis: RangeCoverage.complete,
  audio: RangeCoverage.absent,
);

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

String _rtf(int paragraphs) =>
    '{\\rtf1 ${List.filled(paragraphs, r'Cafe rose.\par\par ').join()}}';

Uint8List _zip(Map<String, String> members) {
  final archive = Archive();
  for (final entry in members.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

DocumentPreparationRequest _request(
  String name,
  Uint8List bytes, {
  int revision = 1,
}) => DocumentPreparationRequest(
  ownerId: 'source-range',
  revision: revision,
  kind: DocumentPreparationKind.bytes,
  fileName: name,
  bytes: bytes,
  sourceRevision: 'source-$name',
  watchSession: 7,
);

class _DemandPdf extends PdfrxPdfTextExtractor {
  var requestedPages = 0;
  bool disposed = false;

  @override
  Stream<PdfTextExtractionPage> streamPages({
    required String fileName,
    String? sourcePath,
    Uint8List? bytes,
  }) async* {
    try {
      requestedPages++;
      yield const PdfTextExtractionPage(pageIndex: 0, fullText: _sentence);
      requestedPages++;
      yield const PdfTextExtractionPage(
        pageIndex: 1,
        fullText: 'Last PDF page.',
      );
    } finally {
      disposed = true;
    }
  }
}

void main() {
  final repeatedText = List.filled(540, '$_sentence\n\n').join();
  final epub = _zip({
    'META-INF/container.xml':
        '<container><rootfiles><rootfile full-path="OPS/book.opf"/></rootfiles></container>',
    'OPS/book.opf':
        '<package><manifest><item id="one" href="one.xhtml"/>'
        '<item id="two" href="two.xhtml"/></manifest>'
        '<spine><itemref idref="one"/><itemref idref="two"/></spine></package>',
    'OPS/one.xhtml': '<p>$_sentence</p>',
    'OPS/two.xhtml': '<p>Last EPUB chapter.</p>',
  });
  final docx = _zip({
    'word/document.xml':
        '<w:document xmlns:w="urn:w"><w:body>'
        '<w:p><w:r><w:t>$_sentence</w:t></w:r></w:p>'
        '<w:p><w:r><w:t>Last DOCX paragraph.</w:t></w:r></w:p>'
        '</w:body></w:document>',
  });

  for (final (name, bytes, locator) in [
    ('book.txt', _bytes(repeatedText), 'book.txt'),
    ('book.md', _bytes(repeatedText), 'book.md'),
    ('book.rtf', _bytes(_rtf(540)), 'book.rtf'),
    (
      'book.html',
      _bytes('<p>$_sentence</p><p>Last HTML paragraph.</p>'),
      'book.html:block0',
    ),
    ('book.docx', docx, 'word/document.xml:p0:part0'),
    ('book.epub', epub, 'OPS/one.xhtml:block0'),
  ]) {
    test(
      '$name produces contiguous canonical windows with source locators',
      () async {
        final supervisor = DocumentPreparationSupervisor();
        addTearDown(supervisor.shutdown);
        final request = _request(name, bytes);
        final publications = <DocumentPreparationPublication>[];
        final result = await supervisor.prepareRanges(
          request,
          onPublication: (value) async => publications.add(value),
        );
        expect(
          result.outcome,
          DocumentPreparationOutcome.ready,
          reason: result.error,
        );
        expect(
          publications,
          everyElement(isA<CanonicalPreparationPublication>()),
        );
        final windows = publications.cast<CanonicalPreparationPublication>();
        expect(windows.length, greaterThan(1));
        expect(windows.first.isLast, isFalse);
        expect(windows.last.isLast, isTrue);
        expect(windows.first.canonicalRange.anchor.sourceLocator, locator);
        if (name.endsWith('epub')) {
          expect(
            windows.last.canonicalRange.anchor.sourceLocator,
            'OPS/two.xhtml:block0',
          );
        }
        var nextSource = 0;
        var nextWord = 0;
        var nextSegment = 0;
        for (final (index, publication) in windows.indexed) {
          final window = publication.canonicalRange;
          expect(publication.sequence, index + 1);
          expect(publication.request.operationId, request.operationId);
          expect(publication.request.bytes, isNull);
          expect(window.coverage, _coverage);
          expect(window.bounds, same(publication.range));
          expect(window.fragment, same(publication.fragment));
          expect(window.anchor, (
            revision: canonicalPreparedSourceRevision(
              request.effectiveSourceRevision,
            ),
            sourceUnit: 'utf16',
            sourceLocator: window.bounds.sourceLocator,
            sourceOffset: nextSource,
          ));
          expect(window.bounds.wordStart, nextWord);
          expect(window.bounds.segmentStart, nextSegment);
          expect(
            window.mappings.length,
            window.fragment.positionMap.entries.length,
          );
          expect(window.containsWord(nextWord - 1), isFalse);
          expect(window.containsWord(nextWord), isTrue);
          expect(window.containsWord(window.bounds.wordEnd), isFalse);
          nextSource = window.bounds.sourceEnd;
          nextWord = window.bounds.wordEnd;
          nextSegment = window.bounds.segmentEnd;
        }
        if (!name.endsWith('rtf')) {
          final window = windows.first.canonicalRange;
          final span = window.mappings.first.display;
          final block = window.fragment.displayDocument.blocks.firstWhere(
            (value) => value.blockId == span.id,
          );
          expect(
            block.plainText.substring(span.startUtf16, span.endUtf16),
            _sentence,
          );
        }
      },
    );
  }

  for (final (extension, contents) in [
    ('txt', repeatedText * 20),
    ('md', repeatedText * 20),
    ('rtf', _rtf(12000)),
  ]) {
    test('$extension exposes a bounded unit without raw source EOF', () async {
      final bytes = _bytes(contents);
      var acquired = 0;
      var eof = false;
      final first = await DocumentImportService()
          .streamUnits(
            fileName: 'source.$extension',
            bytes: bytes,
            onAcquiredBytes: (chunk) => acquired += chunk.length,
            onAcquiredEof: () => eof = true,
          )
          .first;
      expect(first.text, isNotEmpty);
      expect(acquired, lessThan(bytes.length));
      expect(eof, isFalse);
    });
  }

  test(
    'DOCX publishes a canonical paragraph before a late XML refusal',
    () async {
      final paragraph = '<w:p><w:r><w:t>$_sentence</w:t></w:r></w:p>';
      final bytes = _zip({
        'word/document.xml':
            '<w:document xmlns:w="urn:w"><w:body>$paragraph$paragraph'
            '${' ' * 32000}<w:p>',
      });
      final supervisor = DocumentPreparationSupervisor();
      addTearDown(supervisor.shutdown);
      final publications = <DocumentPreparationPublication>[];
      final result = await supervisor.prepareRanges(
        _request('late.docx', bytes),
        onPublication: (value) async => publications.add(value),
      );
      expect(result.outcome, DocumentPreparationOutcome.failed);
      expect(result.importFailure?.code, 'docx_parse_failed');
      expect(publications, isNotEmpty);
      final publication = publications.first as CanonicalPreparationPublication;
      expect(
        publication.canonicalRange.anchor.sourceLocator,
        'word/document.xml:p0:part0',
      );
      expect(publication.fragment.speakableText, _sentence);
      expect(publication.isLast, isFalse);
    },
  );

  test(
    'HTML heuristic clipping preserves complete Unicode characters',
    () async {
      final supervisor = DocumentPreparationSupervisor();
      addTearDown(supervisor.shutdown);
      final publications = <DocumentPreparationPublication>[];
      final result = await supervisor.prepareRanges(
        _request('wrapped.html', _bytes('<pre>AA  🚀</pre><pre>AA 🚀</pre>')),
        onPublication: (value) async => publications.add(value),
      );
      expect(
        result.outcome,
        DocumentPreparationOutcome.ready,
        reason: result.error,
      );
      final window = (publications.single as CanonicalPreparationPublication)
          .canonicalRange;
      expect(window.fragment.speakableText, 'AA 🚀\n\nAA 🚀');
      expect(window.mappings, hasLength(2));
      for (final (index, expectedDisplay) in ['AA  🚀', 'AA 🚀'].indexed) {
        final span = window.mappings[index].display;
        final display = window.fragment.displayDocument.blocks
            .singleWhere((block) => block.blockId == span.id)
            .plainText;
        expect(
          display.substring(span.startUtf16, span.endUtf16),
          expectedDisplay,
        );
      }
      expect(window.mappings.first.confidence, lessThanOrEqualTo(0.55));
      expect(window.mappings.last.confidence, 0.95);
    },
  );

  test(
    'PDF first canonical page is published before another page is demanded',
    () async {
      final extractor = _DemandPdf();
      final supervisor = DocumentPreparationSupervisor(
        pdfTextExtractor: extractor,
      );
      addTearDown(supervisor.shutdown);
      final first = Completer<CanonicalPreparationPublication>();
      final rearm = Completer<void>();
      final publications = <CanonicalPreparationPublication>[];
      final result = supervisor.prepareRanges(
        _request('book.pdf', Uint8List(0)),
        onPublication: (value) async {
          final publication = value as CanonicalPreparationPublication;
          publications.add(publication);
          if (publication.sequence == 1) {
            first.complete(publication);
            await rearm.future;
          }
        },
      );
      final initial = await Future.any([
        first.future,
        result.then(
          (value) => throw StateError('PDF did not publish: ${value.error}'),
        ),
      ]);
      expect(extractor.requestedPages, 1);
      expect(initial.isLast, isFalse);
      expect(initial.canonicalRange.anchor.sourceLocator, 'page:0');
      expect(initial.canonicalRange.fragment.speakableText, _sentence);
      rearm.complete();
      expect((await result).outcome, DocumentPreparationOutcome.ready);
      await supervisor.shutdown();
      expect(extractor.disposed, isTrue);
      expect(extractor.requestedPages, 2);
      expect(publications.last.canonicalRange.anchor.sourceLocator, 'page:1');
      expect(
        publications.last.canonicalRange.containsWord(initial.range.wordEnd),
        isTrue,
      );
    },
  );

  test(
    'replacing a PDF while credit is held rejects stale results and errors',
    () async {
      final extractor = _DemandPdf();
      final supervisor = DocumentPreparationSupervisor(
        pdfTextExtractor: extractor,
      );
      addTearDown(supervisor.shutdown);
      final first = Completer<CanonicalPreparationPublication>();
      final obsolete = Completer<void>();
      final seen = <(int, int)>[];
      final old = supervisor.prepareRanges(
        _request('book.pdf', Uint8List(0)),
        onPublication: (value) {
          seen.add((value.request.revision, value.sequence));
          first.complete(value as CanonicalPreparationPublication);
          return obsolete.future;
        },
      );
      await Future.any([
        first.future,
        old.then(
          (value) => throw StateError('PDF did not publish: ${value.error}'),
        ),
      ]);
      final replacement = await supervisor.prepareRanges(
        _request('replacement.txt', _bytes('Latest source.'), revision: 2),
        onPublication: (value) async {
          seen.add((value.request.revision, value.sequence));
          expect(value, isA<CanonicalPreparationPublication>());
        },
      );
      // A failed callback is handled by the old job after replacement completes.
      obsolete.completeError(StateError('stale consumer'));
      expect((await old).outcome, DocumentPreparationOutcome.cancelled);
      expect(replacement.outcome, DocumentPreparationOutcome.ready);
      await supervisor.shutdown();
      expect(seen, [(1, 1), (2, 1)]);
      expect(extractor.requestedPages, 1);
      expect(extractor.disposed, isTrue);
    },
  );

  test(
    'checkpoint replay keeps source windows on the same canonical coordinates',
    () async {
      final directory = await Directory.systemTemp.createTemp('source-ranges-');
      addTearDown(() => directory.delete(recursive: true));
      final source = await File(
        '${directory.path}/book.txt',
      ).writeAsString(repeatedText);
      final generation = (await fileSourceRevision(source.path))!;
      final supervisor = DocumentPreparationSupervisor(
        repository: ReaderDocumentRepository('${directory.path}/checkpoints'),
      );
      addTearDown(supervisor.shutdown);
      Future<
        ({
          DocumentPreparationResult result,
          List<CanonicalPreparedRange> ranges,
        })
      >
      prepare(int revision) async {
        final ranges = <CanonicalPreparedRange>[];
        final result = await supervisor.prepareRanges(
          DocumentPreparationRequest(
            ownerId: 'checkpoint-range',
            revision: revision,
            kind: DocumentPreparationKind.bytes,
            fileName: 'book.txt',
            sourcePath: source.path,
            sourceRevision: generation,
          ),
          cacheKey: 'canonical-source',
          acquireBytes: () async =>
              throw StateError('Whole-byte capture requested'),
          onPublication: (value) async {
            expect(value.request.revision, revision);
            ranges.add(
              (value as CanonicalPreparationPublication).canonicalRange,
            );
          },
        );
        return (result: result, ranges: ranges);
      }

      final cold = await prepare(1);
      final warm = await prepare(2);
      expect(
        cold.result.outcome,
        DocumentPreparationOutcome.ready,
        reason: cold.result.error,
      );
      expect(
        warm.result.outcome,
        DocumentPreparationOutcome.ready,
        reason: warm.result.error,
      );
      expect(warm.result.workerName, 'prepared-range-cache');
      expect(cold.ranges.length, greaterThan(1));
      expect(warm.ranges.length, cold.ranges.length);
      for (final (index, original) in cold.ranges.indexed) {
        final reopened = warm.ranges[index];
        expect(reopened.anchor, original.anchor);
        expect(
          reopened.anchor.revision.value,
          startsWith('file-stat-v2-sha256:'),
        );
        expect(reopened.anchor.revision.value, isNot(contains(source.path)));
        expect(reopened.mappings, original.mappings);
        expect(reopened.coverage, original.coverage);
        expect(reopened.bounds.wordStart, original.bounds.wordStart);
        expect(reopened.bounds.wordEnd, original.bounds.wordEnd);
      }
    },
    skip: !Platform.isMacOS,
  );
}
