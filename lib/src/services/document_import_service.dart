import 'dart:convert';
import 'dart:io' as io;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:html/parser.dart' as html_parser;
import 'package:html/dom.dart' as html_dom;
import 'package:pdfrx/pdfrx.dart';
import 'package:xml/xml_events.dart';

import '../models/character_cast_registry.dart';
import '../models/display_document.dart';
import '../models/document_import_exception.dart';
import '../models/import_diagnostic.dart';
import '../models/normalized_import_result.dart';
import '../models/position_map.dart';
import '../models/reader_document.dart';
import '../models/speech_document.dart';
import '../models/speech_annotation.dart';
import 'base_speech_annotation_inference_service.dart';
import 'character_cast_registry_service.dart';
import 'document_voice_attribution_service.dart';
import 'document_time_pronunciation_planner_service.dart';
import 'english_pronunciation_profile_selector.dart';
import 'english_suffix_allomorph_module.dart';
import 'english_speech_preprocessor.dart';
import 'pronunciation_resource_layering_service.dart';
import 'speaker_attribution_service.dart';

abstract class PdfTextExtractor {
  Future<PdfTextExtractionResult> extract({
    required String fileName,
    required Uint8List bytes,
  });
}

class PdfTextExtractionResult {
  const PdfTextExtractionResult({required this.pages});

  final List<PdfTextExtractionPage> pages;
}

class PdfTextExtractionPage {
  const PdfTextExtractionPage({
    required this.pageIndex,
    required this.fullText,
    this.rawText,
  });

  final int pageIndex;
  final String fullText;
  final PdfPageRawText? rawText;
}

/// Bounded adapter output before analysis. Locators identify source members and
/// blocks; publication offsets concatenate adapter text in UTF-16 coordinates,
/// including a newline for structural-only units, rather than raw byte offsets.
class DocumentImportUnit {
  const DocumentImportUnit({
    required this.text,
    this.html,
    this.locator,
    this.type = ReaderDocumentType.plainText,
    this.title,
    this.attachments = const [],
    this.diagnostics = const [],
    this.metadataOnly = false,
  });
  final String text;
  final String? html;
  final String? locator;
  final ReaderDocumentType type;
  final String? title;
  final List<ReaderAttachment> attachments;
  final List<ImportDiagnostic> diagnostics;

  /// A source-located metadata/diagnostic event has no display or speech body.
  final bool metadataOnly;
}

class PdfrxPdfTextExtractor implements PdfTextExtractor {
  const PdfrxPdfTextExtractor({this.deferFormatting = false});
  final bool deferFormatting;

  Stream<PdfTextExtractionPage> streamPages({
    required String fileName,
    String? sourcePath,
    Uint8List? bytes,
  }) async* {
    PdfDocument? document;
    try {
      await pdfrxFlutterInitialize();
      document = sourcePath != null
          ? await PdfDocument.openFile(sourcePath, useProgressiveLoading: true)
          : await PdfDocument.openData(bytes!, sourceName: fileName);
      for (var index = 0; index < document.pages.length; index++) {
        final text = await document.pages[index].loadText();
        yield PdfTextExtractionPage(
          pageIndex: index,
          fullText: text?.fullText ?? '',
          rawText: text,
        );
      }
    } finally {
      // Cancellation stops new pages; an in-flight native page is drained
      // before document disposal and before the supervisor admits a successor.
      await document?.dispose();
    }
  }

  @override
  Future<PdfTextExtractionResult> extract({
    required String fileName,
    required Uint8List bytes,
  }) async {
    PdfDocument? document;

    try {
      await pdfrxFlutterInitialize();
      document = await PdfDocument.openData(bytes, sourceName: fileName);
      final pages = <PdfTextExtractionPage>[];
      for (
        var pageIndex = 0;
        pageIndex < document.pages.length;
        pageIndex += 1
      ) {
        final page = document.pages[pageIndex];
        final pageText = await page.loadText();
        pages.add(
          PdfTextExtractionPage(
            pageIndex: pageIndex,
            fullText: pageText?.fullText ?? '',
            rawText: pageText,
          ),
        );
      }
      final raw = PdfTextExtractionResult(pages: pages);
      return deferFormatting
          ? raw
          : await Isolate.run(() => formatPdfExtraction(raw));
    } finally {
      await document?.dispose();
    }
  }
}

/// Uses pdfrx's existing reading-order formatter with data only. Native PDF
/// objects never cross this boundary. Called by the preparation worker.
Future<PdfTextExtractionResult> formatPdfExtraction(
  PdfTextExtractionResult raw,
) async {
  final pages = <PdfTextExtractionPage>[];
  for (final page in raw.pages) {
    final text = page.rawText == null
        ? page.fullText
        : (await _ExtractedPdfPage(
            page.pageIndex + 1,
            page.rawText!,
          ).loadStructuredText()).fullText;
    pages.add(PdfTextExtractionPage(pageIndex: page.pageIndex, fullText: text));
  }
  return PdfTextExtractionResult(pages: List.unmodifiable(pages));
}

/// The pinned pdfrx formatter consumes only pageNumber and loadText. Any future
/// attempt to reach a native/rendering API fails visibly rather than crossing
/// thread affinity. This adapter deliberately owns no native handle.
class _ExtractedPdfPage implements PdfPage {
  const _ExtractedPdfPage(this.pageNumber, this.raw);
  @override
  final int pageNumber;
  final PdfPageRawText raw;
  @override
  Future<PdfPageRawText?> loadText() async => raw;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'Prepared PDF text adapter: ${invocation.memberName}',
  );
}

class DocumentImportService {
  DocumentImportService({
    BaseSpeechAnnotationInferenceService? annotationInferenceService,
    SpeakerAttributionService? speakerAttributionService,
    CharacterCastRegistryService? characterCastRegistryService,
    DocumentVoiceAttributionService? documentVoiceAttributionService,
    DocumentTimePronunciationPlannerService? pronunciationPlannerService,
    EnglishPronunciationProfileSelector? pronunciationProfileSelector,
    PronunciationResourceLayeringService? pronunciationResourceLayeringService,
    PdfTextExtractor? pdfTextExtractor,
  }) : _annotationInferenceService =
           annotationInferenceService ??
           const BaseSpeechAnnotationInferenceService(),
       _speakerAttributionService =
           speakerAttributionService ?? const SpeakerAttributionService(),
       _characterCastRegistryService =
           characterCastRegistryService ?? const CharacterCastRegistryService(),
       _documentVoiceAttributionService =
           documentVoiceAttributionService ??
           const DocumentVoiceAttributionService(),
       _pronunciationPlannerService =
           pronunciationPlannerService ??
           const DocumentTimePronunciationPlannerService(),
       _pronunciationProfileSelector =
           pronunciationProfileSelector ??
           const EnglishPronunciationProfileSelector(),
       _pronunciationResourceLayeringService =
           pronunciationResourceLayeringService ??
           const PronunciationResourceLayeringService(),
       _pdfTextExtractor = pdfTextExtractor ?? const PdfrxPdfTextExtractor();

  CharacterCastRegistry? _incrementalRegistry;
  List<SpeechSegment> _precedingSegments = const [];
  List<SpeechAnnotation> _precedingDialogueAnnotations = const [];
  String? _incrementalSession;
  bool _buildingFragment = false;
  List<SpeechSegment> _followingSegments = const [];
  String _fragmentIdentityNamespace = '';
  void Function(CharacterCastRegistry)? _onCharacterDiscovery;

  /// Worker-owned bounded adapter. Range-local IDs never alias earlier ranges.
  /// The publication envelope carries global coordinates without re-importing
  /// a growing prefix. The registry carries identities, not the source text.
  ReaderDocument importTextFragment({
    required String text,
    required String title,
    required String sessionId,
    required int sourceStart,
    void Function(CharacterCastRegistry)? onCharacterDiscovery,
    DocumentImportUnit? unit,
    DocumentImportUnit? followingUnit,
    String? completeSourceFingerprint,
  }) {
    if (_incrementalSession != sessionId) {
      _incrementalSession = sessionId;
      _incrementalRegistry = null;
      _precedingSegments = const [];
      _precedingDialogueAnnotations = const [];
    }
    final recovered = _recoverPlainTextStructure(text);
    _followingSegments = const [];
    if (followingUnit != null) {
      final next = _recoverPlainTextStructure(followingUnit.text);
      _followingSegments = _NormalizedDocumentFactory(
        title: followingUnit.title ?? title,
        type: followingUnit.type,
        sourceUri: null,
        identityNamespace: 'r${sourceStart + text.length}_',
        sourceFingerprint:
            '${completeSourceFingerprint ?? sessionId}:range:${sourceStart + text.length}',
        displayHtml: followingUnit.html ?? next.displayHtml,
        speakableText: next.speakableText,
        normalizationVersion: _normalizationVersion,
        diagnostics: const [],
        includeTitleFallback: !followingUnit.metadataOnly,
      ).build().speechDocument.segments.take(12).toList(growable: false);
    }
    _fragmentIdentityNamespace = 'r${sourceStart}_';
    _buildingFragment = true;
    _onCharacterDiscovery = onCharacterDiscovery;
    try {
      return _buildReaderDocument(
        title: unit?.title ?? title,
        type: unit?.type ?? ReaderDocumentType.plainText,
        displayHtml: unit?.html ?? recovered.displayHtml,
        speakableText: recovered.speakableText,
        sourceDescriptor: _ImportSourceDescriptor(
          sourceFingerprint:
              sourceStart == 0 && completeSourceFingerprint != null
              ? completeSourceFingerprint
              : '${completeSourceFingerprint ?? sessionId}:range:$sourceStart',
        ),
        sourceDescription: 'Incremental source range at $sourceStart',
        attachments: unit?.attachments ?? const [],
        diagnostics: unit?.diagnostics ?? const [],
        includeTitleFallback: !(unit?.metadataOnly ?? false),
      );
    } finally {
      _buildingFragment = false;
      _onCharacterDiscovery = null;
      _followingSegments = const [];
    }
  }

  String completeBytesFingerprint(String fileName, Uint8List bytes) =>
      _sourceDescriptorForBytes(
        fileName: fileName,
        bytes: bytes,
      ).sourceFingerprint;
  String completeTextFingerprint(String text, {required bool shared}) =>
      _sourceDescriptorForText(
        title: shared ? 'Shared Text' : 'Pasted Text',
        text: text,
        mode: shared ? 'shared-text' : 'pasted-text',
      ).sourceFingerprint;

  /// Uses the pinned archive directory reader, platform streaming DEFLATE and
  /// xml event decoder. Only metadata precedes the first container member;
  /// members, XML paragraphs and HTML blocks advance under consumer demand.
  Stream<DocumentImportUnit> streamUnits({
    required String fileName,
    String? sourcePath,
    Uint8List? bytes,
    bool alignChapterBoundaries = false,
    void Function(List<int>)? onAcquiredBytes,
    void Function()? onAcquiredEof,
  }) async* {
    // Observer sees the same sequential bytes yielded to the decoder. ZIP
    // random-access readers intentionally make no full-byte receipt claim.
    final extension = _extensionOf(fileName);
    Stream<String> decoded() => _importByteStream(
      sourcePath,
      bytes,
      onBytes: onAcquiredBytes,
      onEof: onAcquiredEof,
    ).transform(const Utf8Decoder(allowMalformed: true));
    if (extension == 'html' || extension == 'htm') {
      try {
        await for (final unit in _htmlUnits(decoded(), locator: fileName)) {
          yield unit;
        }
      } catch (error) {
        throw DocumentImportException(
          code: 'html_parse_failed',
          message:
              'Read Aloud could not parse this HTML into a bounded document.',
          fileName: fileName,
          cause: error,
        );
      }
      return;
    }
    if (extension == 'rtf') {
      final decoder = _IncrementalRtfDecoder(fileName: fileName);
      Stream<String> text() async* {
        await for (final part in decoded()) {
          yield decoder.add(part);
        }
        yield decoder.add('', isLast: true);
      }

      await for (final part in boundedProseUnits(
        text(),
        alignChapterBoundaries: alignChapterBoundaries,
      )) {
        yield DocumentImportUnit(text: part, locator: fileName);
      }
      return;
    }
    if (extension != 'docx' && extension != 'epub') {
      await for (final part in boundedProseUnits(
        decoded(),
        alignChapterBoundaries: alignChapterBoundaries,
      )) {
        yield _plainTextUnit(part, locator: fileName);
      }
      return;
    }
    final InputStream input = sourcePath != null
        ? InputFileStream(sourcePath)
        : InputMemoryStream(bytes!);
    try {
      final archive = ZipDecoder().decodeStream(input);
      final entries = {
        for (final entry in archive.files)
          _normalizeArchivePath(entry.name): entry,
      };
      if (extension == 'docx') {
        final entry = entries['word/document.xml'];
        if (entry == null) {
          throw DocumentImportException(
            code: 'docx_missing_document_xml',
            message: 'DOCX word/document.xml is missing.',
            fileName: fileName,
          );
        }
        final title = await _docxTitle(entries) ?? fileName;
        var published = false;
        await for (final unit in _docxUnits(
          _archiveText(entry),
          locator: entry.name,
        )) {
          published = true;
          yield _copyImportUnit(unit, title: title);
        }
        if (!published) {
          yield DocumentImportUnit(
            text: '',
            html: '',
            title: title,
            locator: entry.name,
            type: ReaderDocumentType.html,
            metadataOnly: true,
          );
        }
      } else {
        await for (final unit in _epubUnits(entries, fileName: fileName)) {
          yield unit;
        }
      }
    } on DocumentImportException {
      rethrow;
    } catch (error) {
      throw DocumentImportException(
        code: '${extension}_parse_failed',
        message:
            'Read Aloud could not parse this ${extension.toUpperCase()} into a valid document.',
        fileName: fileName,
        cause: error,
      );
    } finally {
      await input.close();
    }
  }

  static const _normalizationVersion = 'read-aloud-normalization-v1';

  /// Maximum source RTF groups, excluding the decoder's synthetic root.
  /// Excess nesting is a typed import refusal before another group is retained.
  static const maxRtfGroupNesting = 256;
  static const supportedExtensions = <String>[
    'txt',
    'text',
    'md',
    'markdown',
    'html',
    'htm',
    'epub',
    'pdf',
    'docx',
    'rtf',
    'radoc',
  ];

  final BaseSpeechAnnotationInferenceService _annotationInferenceService;
  final SpeakerAttributionService _speakerAttributionService;
  final CharacterCastRegistryService _characterCastRegistryService;
  final DocumentVoiceAttributionService _documentVoiceAttributionService;
  final DocumentTimePronunciationPlannerService _pronunciationPlannerService;
  final EnglishPronunciationProfileSelector _pronunciationProfileSelector;
  final PronunciationResourceLayeringService
  _pronunciationResourceLayeringService;
  final PdfTextExtractor _pdfTextExtractor;

  Future<ReaderDocument> importBytes({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final sourceDescriptor = _sourceDescriptorForBytes(
      fileName: fileName,
      bytes: bytes,
    );
    final extension = _extensionOf(fileName);
    switch (extension) {
      case 'txt':
      case 'text':
      case 'md':
      case 'markdown':
        return _collectImport(fileName, bytes, sourceDescriptor);
      case 'html':
      case 'htm':
        return _collectImport(fileName, bytes, sourceDescriptor);
      case 'epub':
        return _collectImport(fileName, bytes, sourceDescriptor);
      case 'pdf':
        return _importPdf(fileName, bytes, sourceDescriptor);
      case 'docx':
        return _collectImport(fileName, bytes, sourceDescriptor);
      case 'rtf':
        return _importRtf(fileName, bytes, sourceDescriptor);
      default:
        return _unsupportedDocument(fileName, sourceDescriptor);
    }
  }

  ReaderDocument importPastedText(String text) => _importTextEntry(
    text,
    title: 'Pasted Text',
    mode: 'pasted-text',
    description: 'Pasted into Read Aloud',
  );

  ReaderDocument importSharedText(String text) => _importTextEntry(
    text,
    title: 'Shared Text',
    mode: 'shared-text',
    description: 'Shared into Read Aloud',
  );

  ReaderDocument _importTextEntry(
    String text, {
    required String title,
    required String mode,
    required String description,
  }) {
    final unit = _plainTextUnit(text);
    return _buildReaderDocument(
      title: title,
      type: unit.type,
      displayHtml: unit.html!,
      speakableText: _recoverPlainTextStructure(text).speakableText,
      sourceDescriptor: _sourceDescriptorForText(
        title: title,
        text: text,
        mode: mode,
      ),
      sourceDescription: description,
      diagnostics: unit.diagnostics,
    );
  }

  Future<ReaderDocument> _importPdf(
    String fileName,
    Uint8List bytes,
    _ImportSourceDescriptor sourceDescriptor,
  ) async {
    final diagnostics = <ImportDiagnostic>[];

    try {
      final extraction = await _pdfTextExtractor.extract(
        fileName: fileName,
        bytes: bytes,
      );
      final speakablePages = <String>[];
      final normalizedPageBlocks = <String>[];

      for (final page in extraction.pages) {
        if (_looksLikeSuspiciousReadingOrder(page.fullText)) {
          diagnostics.add(
            ImportDiagnostic(
              severity: ImportDiagnosticSeverity.warning,
              code: 'reading_order_suspect',
              message:
                  'Extracted PDF line order may not reflect the intended reading order.',
              sourceLocator: 'page:${page.pageIndex}',
            ),
          );
        }
        final normalized = _normalizeReadableText(page.fullText);
        normalizedPageBlocks.add(
          '<div data-read-aloud-kind="page-break" data-page-index="${page.pageIndex}"></div>',
        );
        if (normalized.isNotEmpty) {
          speakablePages.add(normalized);
          for (final paragraph in normalized.split(RegExp(r'\n\s*\n'))) {
            final cleaned = paragraph.trim();
            if (cleaned.isEmpty) {
              continue;
            }
            normalizedPageBlocks.add(
              '<p data-page-index="${page.pageIndex}">${const HtmlEscape().convert(cleaned)}</p>',
            );
          }
        }
      }

      final pageCount = extraction.pages.length;
      final speakableText = speakablePages.join('\n\n').trim();
      final extractionNote = speakableText.isEmpty
          ? 'No extractable text was found for text-to-speech yet.'
          : 'Readable text was extracted for playback.';
      if (speakableText.isEmpty) {
        diagnostics.add(
          const ImportDiagnostic(
            severity: ImportDiagnosticSeverity.warning,
            code: 'missing_text_layer',
            message: 'The PDF did not expose extractable text for playback.',
          ),
        );
      } else {
        diagnostics.add(
          const ImportDiagnostic(
            severity: ImportDiagnosticSeverity.info,
            code: 'fallback_paragraph_grouping',
            message:
                'PDF paragraph recovery used lightweight extracted-text heuristics.',
          ),
        );
      }

      return _buildReaderDocument(
        title: fileName,
        type: ReaderDocumentType.pdf,
        displayHtml:
            '''
<article>
  <h1>${const HtmlEscape().convert(fileName)}</h1>
  <p>$extractionNote</p>
  ${normalizedPageBlocks.join('\n  ')}
</article>
''',
        speakableText: speakableText,
        sourceDescriptor: sourceDescriptor,
        diagnostics: diagnostics,
        presentation: ReaderDocumentPresentation.pdf,
        pdfData: bytes,
        sourceDescription:
            'PDF import, $pageCount page${pageCount == 1 ? '' : 's'}',
      );
    } on DocumentImportException {
      rethrow;
    } catch (error) {
      throw DocumentImportException(
        code: 'pdf_parse_failed',
        message: 'Read Aloud could not parse this PDF into a valid document.',
        fileName: fileName,
        cause: error,
      );
    }
  }

  ReaderDocument _importRtf(
    String fileName,
    Uint8List bytes,
    _ImportSourceDescriptor sourceDescriptor,
  ) {
    final raw = utf8.decode(bytes, allowMalformed: true);
    final recovered = _recoverPlainTextStructure(
      _decodeRtf(raw, fileName: fileName),
    );
    return _buildReaderDocument(
      title: fileName,
      type: ReaderDocumentType.plainText,
      displayHtml: recovered.displayHtml,
      speakableText: recovered.speakableText,
      sourceDescriptor: sourceDescriptor,
      sourceDescription: 'RTF import',
      diagnostics: const [
        ImportDiagnostic(
          severity: ImportDiagnosticSeverity.warning,
          code: 'lossy_conversion',
          message: 'RTF formatting is flattened during v1 import.',
        ),
        ImportDiagnostic(
          severity: ImportDiagnosticSeverity.info,
          code: 'fallback_paragraph_grouping',
          message:
              'Flattened RTF paragraph grouping used lightweight line-wrap recovery heuristics.',
        ),
      ],
    );
  }

  ReaderDocument _unsupportedDocument(
    String fileName,
    _ImportSourceDescriptor sourceDescriptor,
  ) {
    return _buildReaderDocument(
      title: fileName,
      type: ReaderDocumentType.unsupported,
      displayHtml: '''
<article>
  <h1>Unsupported Format</h1>
  <p>Read Aloud does not know how to import this document yet.</p>
</article>
''',
      speakableText: 'This document format is not supported yet.',
      sourceDescriptor: sourceDescriptor,
      sourceDescription: 'Unsupported file type',
      diagnostics: const [
        ImportDiagnostic(
          severity: ImportDiagnosticSeverity.warning,
          code: 'unsupported_structure',
          message: 'The document format is not supported yet.',
        ),
      ],
    );
  }

  /// Explicit whole-file compatibility API. Interactive preparation consumes
  /// these same events directly and never enters this accumulating collector.
  Future<ReaderDocument> _collectImport(
    String fileName,
    Uint8List bytes,
    _ImportSourceDescriptor sourceDescriptor,
  ) async {
    final units = await streamUnits(fileName: fileName, bytes: bytes).toList();
    final extension = _extensionOf(fileName);
    final type = extension == 'epub'
        ? ReaderDocumentType.epub
        : const {'docx', 'html', 'htm'}.contains(extension)
        ? ReaderDocumentType.html
        : ReaderDocumentType.plainText;
    final title =
        units.map((unit) => unit.title).whereType<String>().firstOrNull ??
        fileName;
    final html = StringBuffer('<article>');
    final text = <String>[];
    final attachments = <ReaderAttachment>[];
    final diagnostics = <ImportDiagnostic>[];
    for (final unit in units) {
      attachments.addAll(unit.attachments);
      diagnostics.addAll(unit.diagnostics);
      if (unit.metadataOnly) continue;
      final recovered = _recoverPlainTextStructure(unit.text);
      html.write(unit.html ?? recovered.displayHtml);
      if (unit.text.trim().isNotEmpty) {
        text.add(
          unit.type == ReaderDocumentType.plainText
              ? recovered.speakableText
              : unit.text,
        );
      }
    }
    html.write('</article>');
    return _buildReaderDocument(
      title: title,
      type: type,
      displayHtml: html.toString(),
      speakableText: text.join('\n\n'),
      sourceDescriptor: sourceDescriptor,
      sourceDescription: '${extension.toUpperCase()} import',
      attachments: attachments,
      diagnostics: diagnostics,
      includeTitleFallback:
          units.isEmpty || units.any((unit) => !unit.metadataOnly),
    );
  }

  ReaderDocument _buildReaderDocument({
    required String title,
    required ReaderDocumentType type,
    required String displayHtml,
    required String speakableText,
    required _ImportSourceDescriptor sourceDescriptor,
    ReaderDocumentPresentation presentation = ReaderDocumentPresentation.html,
    Uint8List? pdfData,
    String? sourceDescription,
    List<ReaderAttachment> attachments = const <ReaderAttachment>[],
    List<ImportDiagnostic> diagnostics = const <ImportDiagnostic>[],
    bool includeTitleFallback = true,
  }) {
    final normalized = _NormalizedDocumentFactory(
      title: title,
      identityNamespace: _buildingFragment ? _fragmentIdentityNamespace : '',
      type: type,
      sourceUri: sourceDescriptor.sourceUri,
      sourceFingerprint: sourceDescriptor.sourceFingerprint,
      displayHtml: displayHtml,
      speakableText: speakableText,
      diagnostics: diagnostics,
      normalizationVersion: _normalizationVersion,
      includeTitleFallback: includeTitleFallback,
    ).build();
    final baseSpeechAnnotations = _annotationInferenceService.infer(
      speechDocument: normalized.speechDocument,
      displayDocument: normalized.displayDocument,
    );
    final discovered = _characterCastRegistryService.discover(
      speechDocument: normalized.speechDocument,
      speakers: _speakerAttributionService.discoverSpeakers(
        normalized.speechDocument,
      ),
      previousRegistry: _buildingFragment ? _incrementalRegistry : null,
    );
    final currentSegmentIds = normalized.speechDocument.segments
        .map((segment) => segment.segmentId)
        .toSet();
    final discoveredHere = discovered.entries
        .where(
          (entry) =>
              entry.roleKind == CastEntryRoleKind.narrator ||
              entry.identityProfile?.evidenceSpans.any(
                    (span) => currentSegmentIds.contains(span.segmentId),
                  ) ==
                  true ||
              !(_incrementalRegistry?.entries.any(
                    (old) => old.castId == entry.castId,
                  ) ??
                  false),
        )
        .toList();
    _onCharacterDiscovery?.call(
      CharacterCastRegistry(
        documentId: discovered.documentId,
        registryVersion: discovered.registryVersion,
        entries: discoveredHere,
        castIdRedirects: discovered.castIdRedirects,
      ),
    );
    final dialogueAttributions = _speakerAttributionService.attribute(
      speechDocument: normalized.speechDocument,
      baseAnnotations: baseSpeechAnnotations,
      contextAnnotations: _buildingFragment
          ? _precedingDialogueAnnotations
          : const [],
      contextSegments: _buildingFragment ? _precedingSegments : const [],
      followingContextSegments: _buildingFragment
          ? _followingSegments
          : const [],
    );
    var characterCastRegistry = _characterCastRegistryService.build(
      dialogueAttributions: dialogueAttributions,
      speechDocument: normalized.speechDocument,
      previousRegistry: discovered,
      // Halos can add evidence absent from the fast current-range pass.
      discoveredProfiles:
          _precedingSegments.isEmpty && _followingSegments.isEmpty
          ? {
              for (final entry in discovered.characterEntries)
                if (entry.identityProfile != null)
                  entry.castId: entry.identityProfile!,
            }
          : const {},
      contextSegments: _buildingFragment ? _precedingSegments : const [],
      followingContextSegments: _buildingFragment
          ? _followingSegments
          : const [],
    );
    if (_buildingFragment) {
      _incrementalRegistry = characterCastRegistry;
      // The publication contains current identities/evidence upserts, rather
      // than transferring the growing complete registry on every range.
      final currentIds = normalized.speechDocument.segments
          .map((s) => s.segmentId)
          .toSet();
      final labels = dialogueAttributions.outcomes
          .map((o) => o.speakerReference?.normalizedLabel)
          .whereType<String>()
          .toSet();
      final localEntries = characterCastRegistry.entries
          .where(
            (entry) =>
                entry.roleKind == CastEntryRoleKind.narrator ||
                entry.observedAliases.any(
                  (alias) => labels.contains(alias.toLowerCase()),
                ) ||
                (entry.identityProfile?.evidenceSpans.any(
                      (span) => currentIds.contains(span.segmentId),
                    ) ??
                    false),
          )
          .toList(growable: false);
      final localIds = localEntries.map((entry) => entry.castId).toSet();
      characterCastRegistry = CharacterCastRegistry(
        documentId: characterCastRegistry.documentId,
        registryVersion: characterCastRegistry.registryVersion,
        entries: localEntries,
        castIdRedirects: Map.fromEntries(
          characterCastRegistry.castIdRedirects.entries.where(
            (entry) => localIds.contains(entry.value),
          ),
        ),
      );
      final context = [
        ..._precedingSegments,
        ...normalized.speechDocument.segments,
      ];
      _precedingSegments = List.unmodifiable(
        context.skip(math.max(0, context.length - 12)),
      );
      final retainedIds = _precedingSegments.map((s) => s.segmentId).toSet();
      _precedingDialogueAnnotations = List.unmodifiable(
        [
          ..._precedingDialogueAnnotations,
          ...baseSpeechAnnotations.annotations.where(
            (a) => a.kind == SpeechAnnotationKind.dialogueSpan,
          ),
        ].where((a) => retainedIds.contains(a.segmentId)),
      );
    }
    final documentVoiceAttribution = _documentVoiceAttributionService.build(
      DocumentVoiceAttributionInput(
        speechDocument: normalized.speechDocument,
        baseAnnotations: baseSpeechAnnotations,
        dialogueAttributions: dialogueAttributions,
        characterCastRegistry: characterCastRegistry,
      ),
    );
    final selectedProfile = _pronunciationProfileSelector.select(
      const EnglishPronunciationProfileSelectionInput(engineId: 'kokoro'),
    );
    final mergedPronunciationResources = _pronunciationResourceLayeringService
        .merge(PronunciationResourceLayeringInput(profile: selectedProfile));
    final basePronunciationArtifacts = _pronunciationPlannerService.plan(
      DocumentTimePronunciationPlannerInput(
        speechDocument: normalized.speechDocument,
        baseAnnotations: baseSpeechAnnotations,
        positionMap: normalized.positionMap,
        normalizationVersion: _normalizationVersion,
        selectedProfile: selectedProfile,
        mergedPronunciationResources: mergedPronunciationResources,
        enabledDocumentTimeRuleModules: const <EnglishSuffixAllomorphModule>[
          EnglishSuffixAllomorphModule(),
        ],
        diagnostics: normalized.diagnostics,
      ),
    );

    return ReaderDocument.fromNormalized(
      title: title,
      type: type,
      normalizedImportResult: normalized,
      baseSpeechAnnotations: baseSpeechAnnotations,
      dialogueAttributions: dialogueAttributions,
      characterCastRegistry: characterCastRegistry,
      documentVoiceAttribution: documentVoiceAttribution,
      basePronunciationArtifacts: basePronunciationArtifacts,
      presentation: presentation,
      pdfData: pdfData,
      sourceDescription: sourceDescription,
      attachments: attachments,
    );
  }
}

class _EpubAsset {
  const _EpubAsset({
    required this.href,
    required this.mediaType,
    required this.properties,
  });

  final String href;
  final String mediaType;
  final String properties;

  bool get isNavigationDocument => properties
      .split(RegExp(r'\s+'))
      .where((value) => value.isNotEmpty)
      .contains('nav');
}

class _ImportSourceDescriptor {
  const _ImportSourceDescriptor({
    required this.sourceFingerprint,
    this.sourceUri,
  });

  final String sourceFingerprint;
  final Uri? sourceUri;
}

String _extensionOf(String fileName) {
  final dotIndex = fileName.lastIndexOf('.');
  if (dotIndex == -1) return '';
  return fileName.substring(dotIndex + 1).toLowerCase();
}

_ImportSourceDescriptor _sourceDescriptorForBytes({
  required String fileName,
  required Uint8List bytes,
}) {
  final builder = BytesBuilder(copy: false)
    ..add(utf8.encode(fileName))
    ..addByte(0)
    ..add(bytes);
  final sourceFingerprint =
      'src_${crypto.sha256.convert(builder.toBytes()).toString().substring(0, 24)}';
  return _ImportSourceDescriptor(
    sourceFingerprint: sourceFingerprint,
    sourceUri: null,
  );
}

_ImportSourceDescriptor _sourceDescriptorForText({
  required String title,
  required String text,
  required String mode,
}) {
  final normalizedText = normalizeEnglishSpeechText(text).trim();
  final sourceFingerprint =
      'src_${_stableHash('$mode:$title:$normalizedText').substring(0, 24)}';
  return _ImportSourceDescriptor(
    sourceFingerprint: sourceFingerprint,
    sourceUri: null,
  );
}

String _normalizeArchivePath(String path) {
  return path.replaceAll('\\', '/');
}

String _resolveArchivePath(String basePath, String relativePath) {
  final normalizedBase = _normalizeArchivePath(basePath);
  final baseDirectory = normalizedBase.contains('/')
      ? normalizedBase.substring(0, normalizedBase.lastIndexOf('/') + 1)
      : '';
  return Uri.parse(baseDirectory).resolve(relativePath).path;
}

String _guessMimeType(String path) {
  switch (_extensionOf(path)) {
    case 'png':
      return 'image/png';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'gif':
      return 'image/gif';
    case 'svg':
      return 'image/svg+xml';
    case 'webp':
      return 'image/webp';
    default:
      return 'application/octet-stream';
  }
}

Future<String?> _docxTitle(Map<String, ArchiveFile> entries) async {
  final entry = entries['docProps/core.xml'];
  if (entry == null) return null;
  // Optional malformed metadata never invalidates otherwise usable body text.
  try {
    final title = StringBuffer();
    var seenTitle = false;
    var inTitle = false;
    await for (final events in _archiveText(
      entry,
    ).toXmlEvents(validateNesting: true, validateDocument: true)) {
      for (final event in events) {
        if (event is XmlStartElementEvent &&
            event.localName == 'title' &&
            !seenTitle) {
          seenTitle = true;
          inTitle = !event.isSelfClosing;
        } else if (event is XmlEndElementEvent && event.localName == 'title') {
          inTitle = false;
        } else if (event is XmlTextEvent && inTitle) {
          title.write(event.value);
        }
      }
    }
    final value = title.toString().trim();
    return value.isEmpty ? null : value;
  } catch (_) {
    return null;
  }
}

String _decodeRtf(String raw, {String? fileName}) => _normalizeRtfDecodedText(
  _IncrementalRtfDecoder(fileName: fileName).add(raw, isLast: true),
);

String _normalizeRtfDecodedText(String text) {
  final punctuationNormalized = normalizeEnglishSpeechText(text)
      .replaceAll(RegExp(r'[ \t]+\n'), '\n')
      .replaceAll(RegExp(r'\n[ \t]+'), '\n')
      .replaceAllMapped(RegExp(r'\s+([,.;:!?])'), (match) => match.group(1)!)
      .replaceAllMapped(RegExp(r'([(\["])[ \t]+'), (match) => match.group(1)!)
      .replaceAllMapped(RegExp(r'[ \t]+([)\]])'), (match) => match.group(1)!)
      .replaceAllMapped(
        RegExp(r"""([,.;:!?]["']?)([A-Za-z])"""),
        (match) => '${match.group(1)} ${match.group(2)}',
      )
      .replaceAllMapped(
        RegExp(r"([A-Za-z])\s*['’]\s*([A-Za-z])"),
        (match) => "${match.group(1)}'${match.group(2)}",
      )
      .replaceAllMapped(
        RegExp(r'([A-Za-z])\s*-\s*([A-Za-z])'),
        (match) => '${match.group(1)}-${match.group(2)}',
      );

  return _normalizeReadableText(punctuationNormalized);
}

void _appendRtfParagraphBreak(StringBuffer output) {
  if (output.isEmpty) {
    return;
  }

  final current = output.toString();
  if (current.endsWith('\n\n')) {
    return;
  }
  if (current.endsWith('\n')) {
    output.write('\n');
    return;
  }
  output.write('\n\n');
}

bool _isAsciiDigit(String value) {
  return value.codeUnitAt(0) >= 0x30 && value.codeUnitAt(0) <= 0x39;
}

bool _isAsciiLetter(String value) {
  final codeUnit = value.codeUnitAt(0);
  return (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7A);
}

int _skipRtfUnicodeFallback(String raw, int index, int count) {
  var cursor = index;
  var remaining = count;
  while (cursor < raw.length && remaining > 0) {
    final char = raw[cursor];
    if (char == '{' || char == '}' || char == '\\') {
      break;
    }
    cursor += 1;
    if (char != '\r' && char != '\n') {
      remaining -= 1;
    }
  }
  return cursor;
}

String _decodeRtfHexByte(int value) {
  switch (value) {
    case 0x80:
      return '€';
    case 0x82:
      return '‚';
    case 0x83:
      return 'ƒ';
    case 0x84:
      return '„';
    case 0x85:
      return '…';
    case 0x86:
      return '†';
    case 0x87:
      return '‡';
    case 0x88:
      return 'ˆ';
    case 0x89:
      return '‰';
    case 0x8A:
      return 'Š';
    case 0x8B:
      return '‹';
    case 0x8C:
      return 'Œ';
    case 0x91:
      return '‘';
    case 0x92:
      return '’';
    case 0x93:
      return '“';
    case 0x94:
      return '”';
    case 0x95:
      return '•';
    case 0x96:
      return '–';
    case 0x97:
      return '—';
    case 0x98:
      return '˜';
    case 0x99:
      return '™';
    case 0x9A:
      return 'š';
    case 0x9B:
      return '›';
    case 0x9C:
      return 'œ';
    case 0x9F:
      return 'Ÿ';
  }

  return latin1.decode([value]);
}

String? _rtfControlSymbolText(String symbol) {
  switch (symbol) {
    case '~':
      return ' ';
    case '_':
      return '-';
    case '-':
      return '';
  }
  return null;
}

const Set<String> _rtfIgnoredDestinationWords = {
  'annotation',
  'atnauthor',
  'atndate',
  'atnid',
  'atnparent',
  'atnref',
  'atrfend',
  'atrfstart',
  'bkmkend',
  'bkmkstart',
  'colortbl',
  'datastore',
  'fontemb',
  'fontfile',
  'fonttbl',
  'generator',
  'info',
  'listlevel',
  'listname',
  'listoverride',
  'listoverridetable',
  'listtable',
  'mmathPr',
  'object',
  'objclass',
  'objdata',
  'objname',
  'objtime',
  'pict',
  'private',
  'rsidtbl',
  'stylesheet',
  'themedata',
  'wgrffmtfilter',
  'xmlattrname',
  'xmlattrvalue',
  'xmlclose',
  'xmlname',
  'xmlnstbl',
  'xmlopen',
};

final class _RtfGroupState {
  _RtfGroupState.root() : ignorable = false;

  _RtfGroupState.childOf(_RtfGroupState parent) : ignorable = parent.ignorable;

  bool ignorable;
  bool atGroupStart = true;
  bool pendingStarDestination = false;

  void markContentSeen() {
    atGroupStart = false;
    pendingStarDestination = false;
  }
}

String _normalizeImportedText(String text) {
  return normalizeEnglishSpeechText(text)
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
}

String _normalizeReadableText(String text) {
  final normalized = _normalizeImportedText(text);
  if (normalized.isEmpty) {
    return '';
  }

  final paragraphMatches = RegExp(
    r'(?:^|\n\s*\n)(.*?)(?=(?:\n\s*\n)|$)',
    dotAll: true,
    multiLine: true,
  ).allMatches(normalized);

  final paragraphs = <String>[];
  for (final match in paragraphMatches) {
    final block = match.group(1)?.trim() ?? '';
    if (block.isEmpty) {
      continue;
    }
    paragraphs.add(_recoverWrappedParagraph(block));
  }
  if (paragraphs.isEmpty) {
    return _recoverWrappedParagraph(normalized);
  }
  return paragraphs.join('\n\n');
}

String _recoverWrappedParagraph(String block) {
  final lines = block
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList(growable: false);
  if (lines.isEmpty) {
    return '';
  }

  final buffer = StringBuffer(lines.first);
  for (var index = 1; index < lines.length; index += 1) {
    final previous = buffer.toString();
    final next = lines[index];
    if (_looksLikeHyphenatedWrap(previous, next)) {
      final current = buffer.toString();
      buffer
        ..clear()
        ..write(current.substring(0, current.length - 1))
        ..write(next);
      continue;
    }
    buffer.write(' ');
    buffer.write(next);
  }
  return buffer.toString();
}

bool _looksLikeHyphenatedWrap(String previous, String next) {
  if (!previous.endsWith('-') || next.isEmpty) {
    return false;
  }
  final previousBody = previous.substring(0, previous.length - 1);
  final lastChar = previousBody.isEmpty
      ? ''
      : previousBody[previousBody.length - 1];
  final firstChar = next[0];
  final isLetterPair =
      RegExp(r'[A-Za-z]').hasMatch(lastChar) &&
      RegExp(r'[a-z]').hasMatch(firstChar);
  return isLetterPair;
}

class _NormalizedDocumentFactory {
  _NormalizedDocumentFactory({
    required this.title,
    this.identityNamespace = '',
    required this.type,
    required this.sourceUri,
    required this.sourceFingerprint,
    required this.displayHtml,
    required this.speakableText,
    required this.diagnostics,
    required this.normalizationVersion,
    this.includeTitleFallback = true,
  });

  final String title;
  final String identityNamespace;
  final ReaderDocumentType type;
  final Uri? sourceUri;
  final String sourceFingerprint;
  final String displayHtml;
  final String speakableText;
  final List<ImportDiagnostic> diagnostics;
  final String normalizationVersion;
  final bool includeTitleFallback;

  NormalizedImportResult build() {
    final workingDiagnostics = List<ImportDiagnostic>.from(diagnostics);
    final documentId = 'doc_${_stableHash(sourceFingerprint).substring(0, 16)}';
    final parsed = html_parser.parse(displayHtml);
    final displayBuilder = _DisplayDocumentBuilder(
      documentId: documentId,
      identityNamespace: identityNamespace,
      sourceType: type.name,
      title: title,
      normalizationVersion: normalizationVersion,
      diagnostics: workingDiagnostics,
    );
    final root = parsed.body ?? parsed.documentElement;
    if (root != null) {
      for (final node in root.nodes) {
        displayBuilder.addNode(node);
      }
    }
    if (includeTitleFallback &&
        displayBuilder.blocks.isEmpty &&
        title.isNotEmpty) {
      displayBuilder.addTextBlock(
        kind: DisplayBlockKind.heading,
        text: title,
        attributes: const {'level': '1'},
      );
    }
    if (displayBuilder.blocks.isEmpty && speakableText.trim().isNotEmpty) {
      for (final paragraph in speakableText.trim().split(RegExp(r'\n\s*\n'))) {
        displayBuilder.addTextBlock(
          kind: DisplayBlockKind.paragraph,
          text: paragraph.trim(),
        );
      }
    }

    final speechSegments = <SpeechSegment>[];
    final positionEntries = <PositionMapEntry>[];
    final textBlocks = displayBuilder.blocks
        .where((block) => block.plainText.trim().isNotEmpty)
        .toList(growable: false);
    final paragraphs = speakableText.trim().isEmpty
        ? <String>[]
        : speakableText.trim().split(RegExp(r'\n\s*\n'));

    var segmentOrdinal = 0;
    var paragraphIndex = 0;
    final nextDisplaySearchOffset = <String, int>{};
    for (final paragraph in paragraphs) {
      final normalizedParagraph = paragraph.trim();
      if (normalizedParagraph.isEmpty) {
        continue;
      }
      final block = textBlocks.isEmpty
          ? null
          : textBlocks[paragraphIndex.clamp(0, textBlocks.length - 1)];
      final displayText = block?.plainText;
      final sentences = _splitSentences(normalizedParagraph);
      for (
        var sentenceIndex = 0;
        sentenceIndex < sentences.length;
        sentenceIndex += 1
      ) {
        final sentence = sentences[sentenceIndex];
        if (sentence.isEmpty) {
          continue;
        }
        final displayBlockId =
            block?.blockId ?? '${identityNamespace}b_$paragraphIndex';
        final matchStart = nextDisplaySearchOffset[displayBlockId] ?? 0;
        final sentenceDisplayStart = displayText == null
            ? 0
            : _matchOffset(displayText, sentence, matchStart);
        final sentenceDisplayEnd = sentenceDisplayStart + sentence.length;
        nextDisplaySearchOffset[displayBlockId] = math.max(
          matchStart,
          sentenceDisplayEnd,
        );
        final sentenceConfidence = displayText == null
            ? 0.45
            : _confidenceForMatch(displayText, sentence);
        final fragments = _splitMixedDialogueSentence(sentence);

        for (final fragment in fragments) {
          final segmentId = '${identityNamespace}s_$segmentOrdinal';
          final words = RegExp(
            r'\S+',
          ).allMatches(fragment.text).toList(growable: false);
          final requestedStart = sentenceDisplayStart + fragment.startOffset;
          final requestedEnd = sentenceDisplayStart + fragment.endOffset;
          // Heuristic paragraph recovery can disagree with source structure.
          // Keep its recovery anchor/uncertainty without emitting invalid
          // inline offsets or cutting a UTF-16 surrogate pair.
          final displayLimit = displayText?.length ?? requestedEnd;
          var displayStart = requestedStart.clamp(0, displayLimit);
          var displayEnd = requestedEnd.clamp(displayStart, displayLimit);
          if (displayText != null) {
            if (_splitsDisplaySurrogatePair(displayText, displayStart)) {
              displayStart--;
            }
            if (_splitsDisplaySurrogatePair(displayText, displayEnd)) {
              displayEnd++;
            }
          }
          final confidence =
              displayStart == requestedStart && displayEnd == requestedEnd
              ? sentenceConfidence
              : math.min(sentenceConfidence, 0.55);

          speechSegments.add(
            SpeechSegment(
              segmentId: segmentId,
              blockId: displayBlockId,
              ordinal: segmentOrdinal,
              paragraphIndex: paragraphIndex,
              sentenceIndex: sentenceIndex,
              normalizedText: fragment.text,
              wordCount: words.length,
              sourceRange: null,
              displayAnchor: DisplayAnchor(
                blockId: displayBlockId,
                startInlineOffset: math.max(0, displayStart),
                endInlineOffset: math.max(0, displayEnd),
              ),
              wordSpans: [
                for (
                  var wordIndex = 0;
                  wordIndex < words.length;
                  wordIndex += 1
                )
                  SpeechWordSpan(
                    wordIndexWithinSegment: wordIndex,
                    startUtf16: words[wordIndex].start,
                    endUtf16: words[wordIndex].end,
                    text: words[wordIndex].group(0)!,
                  ),
              ],
            ),
          );

          positionEntries.add(
            PositionMapEntry(
              entryId: '${identityNamespace}pm_$segmentOrdinal',
              displayBlockId: displayBlockId,
              speechSegmentId: segmentId,
              displayStart: math.max(0, displayStart),
              displayEnd: math.max(0, displayEnd),
              speechStartWord: 0,
              speechEndWord: words.length,
              confidence: confidence,
              recoveryAnchor: RecoveryAnchor(
                exact: fragment.text,
                prefix: _prefixFor(fragment.text),
                suffix: _suffixFor(fragment.text),
              ),
              sourceAnchor: _sourceAnchorForBlock(type, block),
            ),
          );
          if (block == null ||
              !_normalizeImportedText(
                block.plainText,
              ).contains(fragment.text)) {
            workingDiagnostics.add(
              ImportDiagnostic(
                severity: ImportDiagnosticSeverity.warning,
                code: 'low_mapping_confidence',
                message:
                    'A speech segment could not be aligned confidently to its display block.',
                relatedBlockId: displayBlockId,
                sourceLocator: segmentId,
              ),
            );
          }
          segmentOrdinal += 1;
        }
      }
      paragraphIndex += 1;
    }

    final displayDocument = DisplayDocument(
      documentId: documentId,
      sourceType: type.name,
      sourceUri: sourceUri,
      title: title,
      blocks: displayBuilder.blocks,
      assets: displayBuilder.assets,
      metadata: <String, String>{'sourceFingerprint': sourceFingerprint},
      normalizationVersion: normalizationVersion,
    );
    final speechDocument = SpeechDocument(
      documentId: documentId,
      sourceType: type.name,
      languageTag: 'en-US',
      segments: speechSegments,
      segmentIndexById: {
        for (var index = 0; index < speechSegments.length; index += 1)
          speechSegments[index].segmentId: index,
      },
      totalWordCount: speechSegments.fold<int>(
        0,
        (sum, segment) => sum + segment.wordCount,
      ),
      normalizationVersion: normalizationVersion,
    );
    final positionMap = PositionMap(
      documentId: documentId,
      mappingVersion: normalizationVersion,
      entries: positionEntries,
    );
    return NormalizedImportResult(
      documentId: documentId,
      sourceType: type.name,
      bestAvailableTitle: title,
      sourceUri: sourceUri,
      sourceFingerprint: sourceFingerprint,
      normalizationVersion: normalizationVersion,
      mappingVersion: normalizationVersion,
      displayDocument: displayDocument,
      speechDocument: speechDocument,
      positionMap: positionMap,
      diagnostics: workingDiagnostics,
    );
  }
}

class _DisplayDocumentBuilder {
  _DisplayDocumentBuilder({
    required this.documentId,
    this.identityNamespace = '',
    required this.sourceType,
    required this.title,
    required this.normalizationVersion,
    required this.diagnostics,
  });

  final String documentId;
  final String identityNamespace;
  final String sourceType;
  final String title;
  final String normalizationVersion;
  final List<ImportDiagnostic> diagnostics;

  final List<DisplayBlock> blocks = <DisplayBlock>[];
  final Map<String, DisplayAsset> assets = <String, DisplayAsset>{};

  int _blockOrdinal = 0;
  int _assetOrdinal = 0;

  void addNode(html_dom.Node node, {String? parentBlockId}) {
    if (node is html_dom.Text) {
      final text = node.text.trim();
      if (text.isNotEmpty) {
        addTextBlock(
          kind: DisplayBlockKind.paragraph,
          text: text,
          parentBlockId: parentBlockId,
        );
      }
      return;
    }

    if (node is! html_dom.Element) {
      return;
    }

    final tag = node.localName?.toLowerCase();
    if (tag == null) {
      return;
    }

    if (_isHiddenNode(node)) {
      return;
    }

    switch (tag) {
      case 'script':
      case 'style':
        return;
      case 'nav':
        diagnostics.add(
          const ImportDiagnostic(
            severity: ImportDiagnosticSeverity.info,
            code: 'navigation_content_skipped',
            message: 'Navigation scaffolding was excluded from body content.',
          ),
        );
        return;
      case 'article':
      case 'section':
      case 'div':
      case 'main':
      case 'body':
        if (node.attributes['data-read-aloud-kind'] ==
            'attachment-placeholder') {
          addStructuralBlock(
            kind: DisplayBlockKind.unsupported,
            attributes: {
              'tag': node.attributes['data-attachment-type'] ?? 'attachment',
              if ((node.attributes['data-label'] ?? '').isNotEmpty)
                'label': node.attributes['data-label']!,
            },
            parentBlockId: parentBlockId,
          );
          return;
        }
        if (node.attributes['data-read-aloud-kind'] == 'page-break') {
          addStructuralBlock(
            kind: DisplayBlockKind.pageBreak,
            attributes: {
              if ((node.attributes['data-page-index'] ?? '').isNotEmpty)
                'pageIndex': node.attributes['data-page-index']!,
            },
            parentBlockId: parentBlockId,
          );
          return;
        }
        for (final child in node.nodes) {
          addNode(child, parentBlockId: parentBlockId);
        }
        return;
      case 'h1':
      case 'h2':
      case 'h3':
      case 'h4':
      case 'h5':
      case 'h6':
        addTextBlock(
          kind: DisplayBlockKind.heading,
          text: _normalizeImportedText(node.text),
          attributes: {'level': tag.substring(1)},
          parentBlockId: parentBlockId,
        );
        return;
      case 'p':
        addTextBlock(
          kind: DisplayBlockKind.paragraph,
          text: _normalizeImportedText(node.text),
          attributes: {
            if ((node.attributes['data-page-index'] ?? '').isNotEmpty)
              'pageIndex': node.attributes['data-page-index']!,
          },
          parentBlockId: parentBlockId,
        );
        return;
      case 'blockquote':
        addTextBlock(
          kind: DisplayBlockKind.blockquote,
          text: _normalizeImportedText(node.text),
          parentBlockId: parentBlockId,
        );
        return;
      case 'figure':
        for (final child in node.nodes) {
          addNode(child, parentBlockId: parentBlockId);
        }
        return;
      case 'figcaption':
      case 'caption':
        addTextBlock(
          kind: DisplayBlockKind.paragraph,
          text: _normalizeImportedText(node.text),
          attributes: const {'role': 'caption'},
          parentBlockId: parentBlockId,
        );
        return;
      case 'pre':
      case 'code':
        addTextBlock(
          kind: DisplayBlockKind.codeBlock,
          text: node.text.trim(),
          parentBlockId: parentBlockId,
        );
        return;
      case 'ul':
      case 'ol':
        final listBlockId = addStructuralBlock(
          kind: tag == 'ol'
              ? DisplayBlockKind.orderedList
              : DisplayBlockKind.unorderedList,
        );
        for (final child in node.children.where(
          (child) => child.localName?.toLowerCase() == 'li',
        )) {
          addNode(child, parentBlockId: listBlockId);
        }
        return;
      case 'li':
        addTextBlock(
          kind: DisplayBlockKind.listItem,
          text: _normalizeImportedText(node.text),
          parentBlockId: parentBlockId,
        );
        return;
      case 'table':
        addTextBlock(
          kind: DisplayBlockKind.table,
          text: _normalizeImportedText(node.text),
          parentBlockId: parentBlockId,
        );
        return;
      case 'hr':
        addStructuralBlock(kind: DisplayBlockKind.separator);
        return;
      case 'img':
        addAssetBlock(
          kind: DisplayBlockKind.image,
          assetKind: DisplayAssetKind.image,
          sourceTag: tag,
          resolvedUri: node.attributes['src'],
          mimeType: _guessMimeType(node.attributes['src'] ?? ''),
          metadata: {
            if ((node.attributes['alt'] ?? '').trim().isNotEmpty)
              'alt': node.attributes['alt']!,
          },
          parentBlockId: parentBlockId,
        );
        return;
      case 'audio':
        addAssetBlock(
          kind: DisplayBlockKind.audio,
          assetKind: DisplayAssetKind.audio,
          sourceTag: tag,
          resolvedUri: node.attributes['src'],
          mimeType: null,
          metadata: const <String, String>{},
          parentBlockId: parentBlockId,
        );
        return;
      case 'video':
        addAssetBlock(
          kind: DisplayBlockKind.video,
          assetKind: DisplayAssetKind.video,
          sourceTag: tag,
          resolvedUri: node.attributes['src'],
          mimeType: null,
          metadata: {
            if ((node.attributes['poster'] ?? '').trim().isNotEmpty)
              'poster': node.attributes['poster']!,
          },
          parentBlockId: parentBlockId,
        );
        return;
      default:
        final text = _normalizeImportedText(node.text);
        if (text.isNotEmpty) {
          addTextBlock(
            kind: DisplayBlockKind.unsupported,
            text: text,
            attributes: {'tag': tag},
            parentBlockId: parentBlockId,
          );
          diagnostics.add(
            ImportDiagnostic(
              severity: ImportDiagnosticSeverity.warning,
              code: 'unsupported_structure',
              message:
                  'A visible source structure was preserved as an unsupported block.',
              sourceLocator: tag,
            ),
          );
        }
    }
  }

  void addTextBlock({
    required DisplayBlockKind kind,
    required String text,
    Map<String, String> attributes = const <String, String>{},
    String? parentBlockId,
  }) {
    final normalized = text.trim();
    if (normalized.isEmpty) {
      return;
    }
    blocks.add(
      DisplayBlock(
        blockId: '${identityNamespace}b_${_blockOrdinal++}',
        kind: kind,
        inlines: [
          DisplayInline(
            kind: DisplayInlineKind.text,
            text: normalized,
            attributes: const <String, String>{},
          ),
        ],
        attributes: attributes,
        assetId: null,
        parentBlockId: parentBlockId,
        ordinal: blocks.length,
      ),
    );
  }

  String addStructuralBlock({
    required DisplayBlockKind kind,
    Map<String, String> attributes = const <String, String>{},
    String? parentBlockId,
  }) {
    final blockId = '${identityNamespace}b_${_blockOrdinal++}';
    blocks.add(
      DisplayBlock(
        blockId: blockId,
        kind: kind,
        inlines: const [],
        attributes: attributes,
        assetId: null,
        parentBlockId: parentBlockId,
        ordinal: blocks.length,
      ),
    );
    return blockId;
  }

  void addAssetBlock({
    required DisplayBlockKind kind,
    required DisplayAssetKind assetKind,
    required String sourceTag,
    required String? resolvedUri,
    required String? mimeType,
    required Map<String, String> metadata,
    String? parentBlockId,
  }) {
    final uriText = (resolvedUri ?? '').trim();
    if (uriText.isEmpty) {
      final blockId = addStructuralBlock(
        kind: DisplayBlockKind.unsupported,
        attributes: {'tag': sourceTag},
        parentBlockId: parentBlockId,
      );
      diagnostics.add(
        ImportDiagnostic(
          severity: ImportDiagnosticSeverity.warning,
          code: 'missing_asset',
          message: 'A referenced media asset could not be resolved.',
          sourceLocator: sourceTag,
          relatedBlockId: blockId,
        ),
      );
      return;
    }
    final assetId = '${identityNamespace}a_${_assetOrdinal++}';
    assets[assetId] = DisplayAsset(
      assetId: assetId,
      kind: assetKind,
      resolvedUri: Uri.parse(uriText),
      mimeType: mimeType,
      metadata: metadata,
    );
    blocks.add(
      DisplayBlock(
        blockId: '${identityNamespace}b_${_blockOrdinal++}',
        kind: kind,
        inlines: const [],
        attributes: metadata,
        assetId: assetId,
        parentBlockId: parentBlockId,
        ordinal: blocks.length,
      ),
    );
  }
}

bool _isHiddenNode(html_dom.Element node) {
  if (node.attributes.containsKey('hidden')) {
    return true;
  }
  final style = node.attributes['style']?.toLowerCase() ?? '';
  return style.contains('display:none') || style.contains('visibility:hidden');
}

void _pruneHtmlForNormalization(
  html_dom.Element root, {
  required List<ImportDiagnostic> diagnostics,
}) {
  final removable = <html_dom.Element>[
    ...root.querySelectorAll('script'),
    ...root.querySelectorAll('style'),
  ];
  for (final element in removable) {
    element.remove();
  }

  final navigationNodes = root.querySelectorAll('nav');
  if (navigationNodes.isNotEmpty) {
    if (!diagnostics.any(
      (diagnostic) => diagnostic.code == 'navigation_content_skipped',
    )) {
      diagnostics.add(
        const ImportDiagnostic(
          severity: ImportDiagnosticSeverity.info,
          code: 'navigation_content_skipped',
          message: 'Navigation scaffolding was excluded from body content.',
        ),
      );
    }
    for (final node in navigationNodes) {
      node.remove();
    }
  }

  final hiddenNodes = root
      .querySelectorAll('[hidden]')
      .where((element) => element.parent != null)
      .toList(growable: false);
  for (final node in hiddenNodes) {
    node.remove();
  }

  final styledNodes = root.querySelectorAll('[style]');
  for (final node in styledNodes) {
    if (_isHiddenNode(node)) {
      node.remove();
    }
  }
}

SourceAnchor? _sourceAnchorForBlock(
  ReaderDocumentType type,
  DisplayBlock? block,
) {
  if (block == null) {
    return null;
  }
  if (type == ReaderDocumentType.pdf) {
    final pageIndex = int.tryParse(block.attributes['pageIndex'] ?? '');
    if (pageIndex != null) {
      return PdfSourceAnchor(
        pageIndex: pageIndex,
        sourceBlockId: block.blockId,
      );
    }
  }
  return null;
}

class _RecoveredTextDocument {
  const _RecoveredTextDocument({
    required this.displayHtml,
    required this.speakableText,
  });

  final String displayHtml;
  final String speakableText;
}

enum _RecoveredTextBlockKind { heading, paragraph, orderedList, unorderedList }

class _RecoveredTextBlock {
  const _RecoveredTextBlock.heading({
    required this.text,
    required this.headingLevel,
  }) : kind = _RecoveredTextBlockKind.heading,
       items = const <String>[];

  const _RecoveredTextBlock.paragraph({required this.text})
    : kind = _RecoveredTextBlockKind.paragraph,
      headingLevel = null,
      items = const <String>[];

  const _RecoveredTextBlock.list({required this.kind, required this.items})
    : text = '',
      headingLevel = null;

  final _RecoveredTextBlockKind kind;
  final String text;
  final int? headingLevel;
  final List<String> items;
}

_RecoveredTextDocument _recoverPlainTextStructure(String text) {
  final normalized = normalizeEnglishSpeechText(text);
  final lines = normalized.split('\n');
  final blocks = <_RecoveredTextBlock>[];
  final paragraphLines = <String>[];
  List<String>? listItems;
  _RecoveredTextBlockKind? listKind;

  void flushParagraph() {
    if (paragraphLines.isEmpty) {
      return;
    }
    final paragraph = _recoverWrappedParagraph(paragraphLines.join('\n'));
    if (paragraph.isNotEmpty) {
      blocks.add(_RecoveredTextBlock.paragraph(text: paragraph));
    }
    paragraphLines.clear();
  }

  void flushList() {
    final items = listItems;
    final kind = listKind;
    if (items == null || kind == null || items.isEmpty) {
      listItems = null;
      listKind = null;
      return;
    }
    final recoveredItems = items
        .map((item) => _recoverWrappedParagraph(item))
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (recoveredItems.isNotEmpty) {
      blocks.add(_RecoveredTextBlock.list(kind: kind, items: recoveredItems));
    }
    listItems = null;
    listKind = null;
  }

  for (final rawLine in lines) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      flushParagraph();
      flushList();
      continue;
    }

    final headingMatch = RegExp(r'^(#{1,6})\s+(.+)$').firstMatch(line);
    if (headingMatch != null || _sourceChapterLine.hasMatch(line)) {
      flushParagraph();
      flushList();
      blocks.add(
        _RecoveredTextBlock.heading(
          text: headingMatch?.group(2)?.trim() ?? line,
          headingLevel: headingMatch?.group(1)?.length ?? 1,
        ),
      );
      continue;
    }

    final unorderedMatch = RegExp(r'^[-*+]\s+(.+)$').firstMatch(line);
    if (unorderedMatch != null) {
      flushParagraph();
      if (listKind != _RecoveredTextBlockKind.unorderedList) {
        flushList();
        listKind = _RecoveredTextBlockKind.unorderedList;
        listItems = <String>[];
      }
      listItems!.add(unorderedMatch.group(1)!.trim());
      continue;
    }

    final orderedMatch = RegExp(r'^\d+[.)]\s+(.+)$').firstMatch(line);
    if (orderedMatch != null) {
      flushParagraph();
      if (listKind != _RecoveredTextBlockKind.orderedList) {
        flushList();
        listKind = _RecoveredTextBlockKind.orderedList;
        listItems = <String>[];
      }
      listItems!.add(orderedMatch.group(1)!.trim());
      continue;
    }

    if (listItems != null) {
      flushList();
    }
    if (paragraphLines.isNotEmpty &&
        _shouldStartNewParagraphFromLineBreak(
          previousLine: paragraphLines.last,
          currentLine: line,
        )) {
      flushParagraph();
    }
    paragraphLines.add(line);
  }

  flushParagraph();
  flushList();

  final htmlBuffer = StringBuffer('<article>');
  final speakableParts = <String>[];
  for (final block in blocks) {
    switch (block.kind) {
      case _RecoveredTextBlockKind.heading:
        final level = block.headingLevel!.clamp(1, 6);
        htmlBuffer.write(
          '<h$level>${const HtmlEscape().convert(block.text)}</h$level>',
        );
        speakableParts.add(block.text);
        break;
      case _RecoveredTextBlockKind.paragraph:
        htmlBuffer.write('<p>${const HtmlEscape().convert(block.text)}</p>');
        speakableParts.add(block.text);
        break;
      case _RecoveredTextBlockKind.orderedList:
        htmlBuffer.write('<ol>');
        for (final item in block.items) {
          htmlBuffer.write('<li>${const HtmlEscape().convert(item)}</li>');
          speakableParts.add(item);
        }
        htmlBuffer.write('</ol>');
        break;
      case _RecoveredTextBlockKind.unorderedList:
        htmlBuffer.write('<ul>');
        for (final item in block.items) {
          htmlBuffer.write('<li>${const HtmlEscape().convert(item)}</li>');
          speakableParts.add(item);
        }
        htmlBuffer.write('</ul>');
        break;
    }
  }
  htmlBuffer.write('</article>');

  return _RecoveredTextDocument(
    displayHtml: htmlBuffer.toString(),
    speakableText: speakableParts.join('\n\n').trim(),
  );
}

bool _shouldStartNewParagraphFromLineBreak({
  required String previousLine,
  required String currentLine,
}) {
  if (previousLine.isEmpty || currentLine.isEmpty) {
    return false;
  }
  if (_looksLikeHyphenatedWrap(previousLine, currentLine)) {
    return false;
  }
  if (!_endsWithTerminalPunctuation(previousLine)) {
    return false;
  }

  final normalizedCurrent = currentLine.trimLeft();
  if (normalizedCurrent.isEmpty) {
    return false;
  }

  final startsLikeContinuation = RegExp(
    r'''^[,;:)\]}]|^[a-z]''',
  ).hasMatch(normalizedCurrent);
  if (startsLikeContinuation) {
    return false;
  }

  return true;
}

bool _looksLikeSuspiciousReadingOrder(String rawText) {
  final lines = rawText
      .replaceAll('\r', '')
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList(growable: false);
  if (lines.length < 10) {
    return false;
  }

  final shortLines = lines.where((line) => line.length <= 44).length;
  final unpunctuatedLines = lines
      .where((line) => !_endsWithTerminalPunctuation(line))
      .length;
  final lowerCaseStarts = lines
      .skip(1)
      .where((line) => RegExp(r'^[a-z]').hasMatch(line))
      .length;

  return shortLines / lines.length >= 0.65 &&
      unpunctuatedLines / lines.length >= 0.6 &&
      lowerCaseStarts / (lines.length - 1) >= 0.5;
}

bool _endsWithTerminalPunctuation(String line) {
  if (line.isEmpty) {
    return false;
  }
  const terminalCharacters = '.!?:;,"\')]}';
  return terminalCharacters.contains(line[line.length - 1]);
}

List<String> _splitSentences(String paragraph) {
  final normalized = paragraph.trim();
  if (normalized.isEmpty) {
    return const <String>[];
  }
  final provisional =
      RegExp(r'''[^.!?]+(?:[.!?]+(?:["'”’)\]}]+)?(?=\s|$)|$)''', dotAll: true)
          .allMatches(normalized)
          .map((match) => match.group(0)!.trim())
          .where((sentence) => sentence.isNotEmpty)
          .toList(growable: false);
  if (provisional.isEmpty) {
    return <String>[normalized];
  }
  return _mergeDialogueSentenceFragments(provisional);
}

const String _dialogueNarrationSpeechVerbPattern =
    r'(said|says|say|asked|asks|ask|replied|replies|reply|whispered|whispers|whisper|yelled|yells|yell|cried|cries|cry|muttered|mutters|mutter|called|calls|call|answered|answers|answer|remarked|remarks|remark|added|adds|add|snapped|snaps|snap|continued|continues|continue|finished|finishes|finish|screamed|screams|scream|exclaimed|exclaims|exclaim|retorted|retorts|retort|shouted|shouts|shout|barked|barks|bark|hissed|hisses|hiss|growled|growls|growl)';

final RegExp _dialogueNarrationLeadPattern = RegExp(
  '^'
  '(?:'
  '[A-Z][A-Za-z\'’-]+(?:\\s+[A-Z][A-Za-z\'’-]+){0,2}'
  '(?:\\s+[a-z][A-Za-z\'’-]*){0,4}\\s+$_dialogueNarrationSpeechVerbPattern'
  '|'
  '$_dialogueNarrationSpeechVerbPattern'
  '(?:\\s+[a-z][A-Za-z\'’-]*){0,4}\\s+'
  '[A-Z][A-Za-z\'’-]+(?:\\s+[A-Z][A-Za-z\'’-]+){0,2}'
  ')\\b',
);

List<String> _mergeDialogueSentenceFragments(List<String> fragments) {
  final merged = <String>[];
  var buffer = fragments.first;

  for (final fragment in fragments.skip(1)) {
    if (_shouldMergeDialogueSentenceFragments(buffer, fragment)) {
      buffer = '$buffer $fragment';
      continue;
    }
    merged.add(buffer);
    buffer = fragment;
  }

  merged.add(buffer);
  return merged;
}

bool _shouldMergeDialogueSentenceFragments(String left, String right) {
  final normalizedLeft = left.trim();
  final normalizedRight = right.trim();
  if (normalizedLeft.isEmpty || normalizedRight.isEmpty) {
    return false;
  }
  if (_hasUnmatchedDialogueQuote(normalizedLeft)) {
    return true;
  }
  return _endsWithDialogueClosingQuote(normalizedLeft) &&
      _dialogueNarrationLeadPattern.hasMatch(normalizedRight);
}

bool _hasUnmatchedDialogueQuote(String text) {
  var openQuoteOffset = -1;
  for (var index = 0; index < text.length; index += 1) {
    final char = text[index];
    final isCurlyOpen = char == '“';
    final isCurlyClose = char == '”';
    final isStraightDouble = char == '"';
    if (!isCurlyOpen && !isCurlyClose && !isStraightDouble) {
      continue;
    }

    if (isCurlyOpen || (isStraightDouble && openQuoteOffset < 0)) {
      openQuoteOffset = index;
      continue;
    }

    if (openQuoteOffset >= 0) {
      openQuoteOffset = -1;
    }
  }
  return openQuoteOffset >= 0;
}

bool _endsWithDialogueClosingQuote(String text) {
  final trimmed = text.trimRight();
  if (trimmed.isEmpty) {
    return false;
  }
  final lastChar = trimmed[trimmed.length - 1];
  return lastChar == '"' || lastChar == '”';
}

List<_SpeechFragment> _splitMixedDialogueSentence(String sentence) {
  final quoteRanges = _quotedRanges(sentence);
  if (quoteRanges.isEmpty) {
    return <_SpeechFragment>[
      _SpeechFragment(
        text: sentence,
        startOffset: 0,
        endOffset: sentence.length,
      ),
    ];
  }

  final fragments = <_SpeechFragment>[];
  var cursor = 0;
  for (final range in quoteRanges) {
    final narration = _trimmedFragment(
      sentence,
      startOffset: cursor,
      endOffset: range.start,
    );
    if (narration != null) {
      fragments.add(narration);
    }

    final dialogue = _trimmedFragment(
      sentence,
      startOffset: range.start,
      endOffset: range.end,
    );
    if (dialogue != null) {
      fragments.add(dialogue);
    }
    cursor = range.end;
  }

  final trailingNarration = _trimmedFragment(
    sentence,
    startOffset: cursor,
    endOffset: sentence.length,
  );
  if (trailingNarration != null) {
    fragments.add(trailingNarration);
  }

  return fragments.isEmpty
      ? <_SpeechFragment>[
          _SpeechFragment(
            text: sentence,
            startOffset: 0,
            endOffset: sentence.length,
          ),
        ]
      : fragments;
}

List<_TextRange> _quotedRanges(String text) {
  final ranges = <_TextRange>[];
  int? openOffset;
  for (var index = 0; index < text.length; index += 1) {
    final char = text[index];
    final isCurlyOpen = char == '“';
    final isCurlyClose = char == '”';
    final isStraightDouble = char == '"';
    if (!isCurlyOpen && !isCurlyClose && !isStraightDouble) {
      continue;
    }

    if (isCurlyOpen || (isStraightDouble && openOffset == null)) {
      openOffset ??= index;
      continue;
    }

    if (openOffset != null) {
      ranges.add(_TextRange(start: openOffset, end: index + 1));
      openOffset = null;
    }
  }

  if (ranges.isEmpty) {
    return const <_TextRange>[];
  }

  final nonQuotedText = StringBuffer();
  var cursor = 0;
  for (final range in ranges) {
    if (range.start > cursor) {
      nonQuotedText.write(text.substring(cursor, range.start));
    }
    cursor = range.end;
  }
  if (cursor < text.length) {
    nonQuotedText.write(text.substring(cursor));
  }

  return nonQuotedText.toString().trim().isEmpty
      ? const <_TextRange>[]
      : ranges;
}

_SpeechFragment? _trimmedFragment(
  String sentence, {
  required int startOffset,
  required int endOffset,
}) {
  var start = startOffset;
  var end = endOffset;
  while (start < end && sentence[start].trim().isEmpty) {
    start += 1;
  }
  while (end > start && sentence[end - 1].trim().isEmpty) {
    end -= 1;
  }
  if (start >= end) {
    return null;
  }
  return _SpeechFragment(
    text: sentence.substring(start, end),
    startOffset: start,
    endOffset: end,
  );
}

class _TextRange {
  const _TextRange({required this.start, required this.end});

  final int start;
  final int end;
}

class _SpeechFragment {
  const _SpeechFragment({
    required this.text,
    required this.startOffset,
    required this.endOffset,
  });

  final String text;
  final int startOffset;
  final int endOffset;
}

bool _splitsDisplaySurrogatePair(String text, int offset) {
  if (offset == 0 || offset == text.length) return false;
  final previous = text.codeUnitAt(offset - 1);
  final current = text.codeUnitAt(offset);
  return previous >= 0xd800 &&
      previous <= 0xdbff &&
      current >= 0xdc00 &&
      current <= 0xdfff;
}

int _matchOffset(String blockText, String sentence, int startAt) {
  final normalizedBlock = _normalizeImportedText(blockText);
  final index = normalizedBlock.indexOf(
    sentence,
    startAt.clamp(0, normalizedBlock.length),
  );
  return index >= 0 ? index : 0;
}

double _confidenceForMatch(String blockText, String sentence) {
  final normalizedBlock = _normalizeImportedText(blockText);
  return normalizedBlock.contains(sentence) ? 0.95 : 0.55;
}

String? _prefixFor(String sentence) {
  if (sentence.length <= 24) {
    return null;
  }
  return sentence.substring(0, 24);
}

String? _suffixFor(String sentence) {
  if (sentence.length <= 24) {
    return null;
  }
  return sentence.substring(sentence.length - 24);
}

String _stableHash(String input) {
  return crypto.sha256.convert(utf8.encode(input)).toString();
}

Stream<List<int>> _importByteStream(
  String? path,
  Uint8List? bytes, {
  void Function(List<int>)? onBytes,
  void Function()? onEof,
}) async* {
  if (path != null) {
    await for (final chunk in io.File(path).openRead()) {
      onBytes?.call(chunk);
      yield chunk;
    }
  } else {
    for (var offset = 0; offset < bytes!.length; offset += 8192) {
      final chunk = bytes.sublist(
        offset,
        math.min(offset + 8192, bytes.length),
      );
      onBytes?.call(chunk);
      yield chunk;
    }
  }
  onEof?.call();
}

Stream<String> _archiveText(ArchiveFile entry) async* {
  final content = entry.rawContent;
  if (content == null) return;
  final raw = content.getStream(decompress: false);
  Stream<List<int>> compressed() async* {
    while (!raw.isEOS) {
      yield raw.readBytes(math.min(8192, raw.length)).toUint8List();
    }
  }

  Stream<List<int>> decoded;
  if (entry.compression == CompressionType.deflate) {
    decoded = compressed().transform(io.ZLibDecoder(raw: true));
  } else if (entry.compression == CompressionType.none) {
    decoded = compressed();
  } else {
    throw UnsupportedError(
      'Streaming ZIP compression ${entry.compression} is unavailable.',
    );
  }
  var crc = 0;
  var count = 0;
  Stream<List<int>> verified() async* {
    await for (final bytes in decoded) {
      crc = getCrc32(bytes, crc);
      count += bytes.length;
      yield bytes;
    }
    if (count != entry.size || crc != entry.crc32) {
      throw StateError('Archive member integrity failed: ${entry.name}');
    }
  }

  await for (final text in verified().transform(
    const Utf8Decoder(allowMalformed: true),
  )) {
    for (var start = 0; start < text.length;) {
      var end = math.min(start + 4096, text.length);
      if (end < text.length &&
          text.codeUnitAt(end - 1) >= 0xd800 &&
          text.codeUnitAt(end - 1) <= 0xdbff) {
        end--;
      }
      yield text.substring(start, end);
      start = end;
    }
  }
}

/// Application range policy on top of the platform decoder. Prefer a complete
/// paragraph/sentence, carry one bounded halo when no boundary has arrived.
final _sourceChapterLine = RegExp(
  r'^[ \t]*(?:#{1,6}[ \t]+)?(?:chapter|part|book)[ \t]+(?:\d+|[a-z-]+)(?:[ \t]*[:–—-][ \t]*[^\r\n.!?]+)?[ \t]*\r?$',
  caseSensitive: false,
  multiLine: true,
);

Stream<String> boundedProseUnits(
  Stream<String> source, {
  bool alignChapterBoundaries = false,
}) async* {
  var pending = '';
  await for (final chunk in source) {
    pending += chunk;
    while (pending.isNotEmpty) {
      final prefix = pending.substring(0, math.min(pending.length, 8192));
      final chapterSearch = prefix.substring(0, math.min(prefix.length, 4096));
      final chapter = !alignChapterBoundaries
          ? null
          : _sourceChapterLine
                .allMatches(chapterSearch)
                .where(
                  (match) =>
                      match.start > 0 &&
                      match.end < chapterSearch.length &&
                      prefix.substring(0, match.start).trim().isNotEmpty,
                )
                .firstOrNull;
      if (chapter != null) {
        yield pending.substring(0, chapter.start);
        pending = pending.substring(chapter.start);
        continue;
      }
      if (pending.length < 4096) break;
      var end = pending.lastIndexOf('\n\n', 4096);
      if (end > 0) {
        end += 2;
      } else {
        final boundaries = RegExp(
          r'[.!?][”"\x27]?\s',
        ).allMatches(pending.substring(0, 4096));
        end = boundaries.isEmpty ? -1 : boundaries.last.end;
      }
      if (end <= 0 && pending.length < 8192) break;
      if (end <= 0) {
        final gap = RegExp(r'\s+').allMatches(prefix).lastOrNull;
        end = gap == null || gap.end < 4096 ? 8192 : gap.end;
        final code = pending.codeUnitAt(end - 1);
        if (code >= 0xd800 && code <= 0xdbff) end--;
      }
      yield pending.substring(0, end);
      pending = pending.substring(end);
    }
  }
  if (pending.trim().isNotEmpty) yield pending;
}

DocumentImportUnit _plainTextUnit(String text, {String? locator}) {
  final recovered = _recoverPlainTextStructure(text);
  return DocumentImportUnit(
    text: text,
    html: recovered.displayHtml,
    locator: locator,
    diagnostics: const [
      ImportDiagnostic(
        severity: ImportDiagnosticSeverity.info,
        code: 'fallback_paragraph_grouping',
        message:
            'Text paragraph grouping used lightweight line-wrap recovery heuristics.',
      ),
    ],
  );
}

DocumentImportUnit _copyImportUnit(
  DocumentImportUnit unit, {
  String? title,
  ReaderDocumentType? type,
  String? html,
  List<ReaderAttachment>? attachments,
  List<ImportDiagnostic>? diagnostics,
}) => DocumentImportUnit(
  text: unit.text,
  html: html ?? unit.html,
  locator: unit.locator,
  type: type ?? unit.type,
  title: title ?? unit.title,
  attachments: List.unmodifiable(attachments ?? unit.attachments),
  diagnostics: List.unmodifiable(diagnostics ?? unit.diagnostics),
  metadataOnly: unit.metadataOnly,
);

Stream<DocumentImportUnit> _epubUnits(
  Map<String, ArchiveFile> entries, {
  required String fileName,
}) async* {
  DocumentImportException missing(String code, String message) =>
      DocumentImportException(code: code, message: message, fileName: fileName);
  final container = entries['META-INF/container.xml'];
  if (container == null) {
    throw missing(
      'epub_missing_container',
      'EPUB container metadata is missing.',
    );
  }
  String? path;
  await for (final events in _archiveText(
    container,
  ).toXmlEvents(validateNesting: true, validateDocument: true)) {
    for (final event in events) {
      if (event is XmlStartElementEvent &&
          event.localName == 'rootfile' &&
          path == null) {
        path = event.attributes
            .where((a) => a.name == 'full-path')
            .firstOrNull
            ?.value;
      }
    }
  }
  if (path == null || path.isEmpty) {
    throw missing('epub_missing_package_path', 'EPUB package path is missing.');
  }
  final package = entries[_normalizeArchivePath(path)];
  if (package == null) {
    throw missing(
      'epub_missing_package_document',
      'EPUB package document is missing.',
    );
  }
  final assets = <String, _EpubAsset>{};
  final diagnostics = <ImportDiagnostic>[];
  var title = '';
  var inTitle = false;
  var seenTitle = false;
  var published = false;
  // OPF metadata/manifest precede the spine in the maintained EPUB format.
  // No chapter DOM or complete package/spine is retained before publication.
  await for (final events in _archiveText(
    package,
  ).toXmlEvents(validateNesting: true, validateDocument: true)) {
    for (final event in events) {
      if (event is XmlTextEvent && inTitle) title += event.value;
      if (event is XmlEndElementEvent && event.localName == 'title') {
        inTitle = false;
      }
      if (event is! XmlStartElementEvent) continue;
      final attributes = {for (final a in event.attributes) a.name: a.value};
      if (event.localName == 'title' && !seenTitle) {
        seenTitle = true;
        inTitle = !event.isSelfClosing;
      }
      if (event.localName == 'item') {
        final id = attributes['id'];
        final href = attributes['href'];
        if (id != null && href != null) {
          assets[id] = _EpubAsset(
            href: _resolveArchivePath(path, href),
            mediaType: attributes['media-type'] ?? '',
            properties: attributes['properties'] ?? '',
          );
        }
      } else if (event.localName == 'itemref') {
        final asset = assets[attributes['idref']];
        if (asset == null) {
          diagnostics.add(
            ImportDiagnostic(
              severity: ImportDiagnosticSeverity.warning,
              code: 'missing_asset',
              message: 'An EPUB spine reference could not be resolved.',
              sourceLocator: attributes['idref'],
            ),
          );
          continue;
        }
        if (asset.isNavigationDocument) {
          diagnostics.add(
            ImportDiagnostic(
              severity: ImportDiagnosticSeverity.info,
              code: 'navigation_content_skipped',
              message:
                  'An EPUB navigation document was excluded from body content.',
              sourceLocator: asset.href,
            ),
          );
          continue;
        }
        final chapter = entries[asset.href];
        if (chapter == null) {
          diagnostics.add(
            ImportDiagnostic(
              severity: ImportDiagnosticSeverity.warning,
              code: 'missing_asset',
              message: 'An EPUB spine member could not be resolved.',
              sourceLocator: asset.href,
            ),
          );
          continue;
        }
        await for (final unit in _htmlUnits(
          _archiveText(chapter),
          locator: asset.href,
        )) {
          published = true;
          final root = html_parser.parseFragment(unit.html!);
          final attachments = <ReaderAttachment>[];
          final localDiagnostics = [...diagnostics, ...unit.diagnostics];
          diagnostics.clear();
          for (final image in root.querySelectorAll('img')) {
            final src = image.attributes['src'];
            if (src == null ||
                src.isEmpty ||
                src.startsWith('data:') ||
                src.startsWith('http')) {
              continue;
            }
            final resolved = _resolveArchivePath(asset.href, src);
            final entry = entries[resolved];
            if (entry == null) {
              localDiagnostics.add(
                ImportDiagnostic(
                  severity: ImportDiagnosticSeverity.warning,
                  code: 'missing_asset',
                  message: 'An EPUB image resource could not be resolved.',
                  sourceLocator: resolved,
                ),
              );
              continue;
            }
            final bytes = entry.readBytes() ?? Uint8List(0);
            image.attributes['src'] =
                'data:${_guessMimeType(resolved)};base64,${base64Encode(bytes)}';
            attachments.add(
              ReaderAttachment(
                label: image.attributes['alt'] ?? resolved.split('/').last,
                type: ReaderAttachmentType.image,
                source: resolved,
              ),
            );
          }
          yield _copyImportUnit(
            unit,
            title: title.trim().isEmpty ? fileName : title.trim(),
            type: ReaderDocumentType.epub,
            html: root.outerHtml,
            attachments: attachments,
            diagnostics: localDiagnostics,
          );
        }
      }
    }
  }
  if (!published || diagnostics.isNotEmpty) {
    yield DocumentImportUnit(
      text: '',
      html: '',
      title: title.trim().isEmpty ? fileName : title.trim(),
      locator: path,
      type: ReaderDocumentType.epub,
      diagnostics: List.unmodifiable(diagnostics),
      metadataOnly: true,
    );
  }
}

Stream<DocumentImportUnit> _docxUnits(
  Stream<String> source, {
  required String locator,
}) async* {
  var inText = false;
  var paragraph = StringBuffer();
  var paragraphNumber = 0;
  var partNumber = 0;
  var hasImage = false;
  var tag = 'p';
  DocumentImportUnit? flush() {
    final text = _normalizeImportedText(paragraph.toString());
    paragraph = StringBuffer();
    if (text.isEmpty && !hasImage) return null;
    final media = hasImage;
    hasImage = false;
    final unit = DocumentImportUnit(
      text: text.isEmpty ? '\n' : text,
      html:
          '${media ? '<div data-read-aloud-kind="attachment-placeholder" data-attachment-type="image" data-label="Inline DOCX media"></div>' : ''}'
          '${text.isEmpty ? '' : '<$tag>${const HtmlEscape().convert(text)}</$tag>'}',
      locator: '$locator:p$paragraphNumber:part${partNumber++}',
      type: ReaderDocumentType.html,
      attachments: media
          ? const [
              ReaderAttachment(
                label: 'Inline DOCX media',
                type: ReaderAttachmentType.image,
              ),
            ]
          : const [],
      diagnostics: media
          ? [
              ImportDiagnostic(
                severity: ImportDiagnosticSeverity.info,
                code: 'lossy_conversion',
                message:
                    'DOCX inline media is preserved as an attachment placeholder in v1.',
                sourceLocator: '$locator:p$paragraphNumber',
              ),
            ]
          : const [],
    );
    return unit;
  }

  await for (final events in source.toXmlEvents(
    validateNesting: true,
    validateDocument: true,
  )) {
    for (final event in events) {
      if (event is XmlStartElementEvent) {
        if (event.localName == 't') inText = !event.isSelfClosing;
        if (event.localName == 'tab') paragraph.write(' ');
        if (event.localName == 'br' || event.localName == 'cr') {
          paragraph.write('\n');
        }
        if (event.localName == 'drawing' || event.localName == 'pict') {
          hasImage = true;
        }
        if (event.localName == 'numPr') tag = 'li';
        if (event.localName == 'pStyle') {
          final style =
              event.attributes
                  .where((a) => a.localName == 'val')
                  .firstOrNull
                  ?.value ??
              '';
          final heading = RegExp(
            r'^Heading([1-6])$',
            caseSensitive: false,
          ).firstMatch(style);
          if (heading != null) tag = 'h${heading.group(1)}';
        }
      } else if (event is XmlTextEvent && inText) {
        var remaining = event.value;
        while (remaining.isNotEmpty) {
          var end = math.min(8192 - paragraph.length, remaining.length);
          if (end < remaining.length &&
              end > 0 &&
              remaining.codeUnitAt(end - 1) >= 0xd800 &&
              remaining.codeUnitAt(end - 1) <= 0xdbff) {
            end--;
          }
          if (end == 0) {
            final unit = flush();
            if (unit != null) yield unit;
            continue;
          }
          paragraph.write(remaining.substring(0, end));
          remaining = remaining.substring(end);
          if (paragraph.length >= 8191) {
            final unit = flush();
            if (unit != null) yield unit;
          }
        }
      } else if (event is XmlEndElementEvent) {
        if (event.localName == 't') inText = false;
        if (event.localName == 'p') {
          final unit = flush();
          if (unit != null) yield unit;
          paragraphNumber++;
          partNumber = 0;
          tag = 'p';
        }
      }
      if (paragraph.length >= 8192) {
        final unit = flush();
        if (unit != null) yield unit;
      }
    }
  }
}

/// html has no resumable public DOM API. This boundary adapter retains the open
/// inline/block stack, excludes non-content raw-text destinations, then lets the
/// maintained parser normalize each bounded fragment. Tags/entities are never
/// split. Open formatting is carried across a long paragraph publication.
Stream<DocumentImportUnit> _htmlUnits(
  Stream<String> source, {
  required String locator,
}) async* {
  var pending = '';
  var block = StringBuffer();
  final open = <String>[];
  final tagNames = <String>[];
  String? suppressed;
  var ordinal = 0;
  final diagnostics = <ImportDiagnostic>[];
  const voidTags = {
    'area',
    'base',
    'br',
    'col',
    'embed',
    'hr',
    'img',
    'input',
    'link',
    'meta',
    'param',
    'source',
    'track',
    'wbr',
  };
  const boundaries = {
    'p',
    'div',
    'section',
    'article',
    'li',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'blockquote',
    'tr',
  };
  // This stack carries fragment context, not a replacement HTML tree builder.
  // Apply the format's omitted-end-tag rules before counting retained nesting;
  // the maintained HTML parser still constructs/repairs each fragment's DOM.
  bool closeInScope(Set<String> targets, Set<String> scope) {
    for (var index = tagNames.length - 1; index >= 0; index--) {
      if (targets.contains(tagNames[index])) {
        final closed = tagNames.sublist(index);
        for (final tag in closed.reversed) {
          block.write('</$tag>');
        }
        final closedBlock = closed.any(boundaries.contains);
        if (closedBlock) block.write('\n\n');
        tagNames.removeRange(index, tagNames.length);
        open.removeRange(index, open.length);
        return closedBlock;
      }
      if (scope.contains(tagNames[index])) return false;
    }
    return false;
  }

  bool closeImplicitly(String incoming) {
    const scope = {
      'applet',
      'caption',
      'html',
      'table',
      'td',
      'th',
      'marquee',
      'object',
      'template',
    };
    const closesParagraph = {
      'address',
      'article',
      'aside',
      'blockquote',
      'details',
      'dialog',
      'div',
      'dl',
      'fieldset',
      'figcaption',
      'figure',
      'footer',
      'form',
      'h1',
      'h2',
      'h3',
      'h4',
      'h5',
      'h6',
      'header',
      'hgroup',
      'hr',
      'main',
      'menu',
      'nav',
      'ol',
      'p',
      'pre',
      'section',
      'table',
      'ul',
      'li',
      'dd',
      'dt',
    };
    var closedBlock = false;
    if (closesParagraph.contains(incoming)) {
      closedBlock = closeInScope({'p'}, {...scope, 'button'});
    }
    if (incoming == 'li') {
      return closeInScope({'li'}, {...scope, 'ol', 'ul', 'menu'}) ||
          closedBlock;
    }
    if (incoming == 'dd' || incoming == 'dt') {
      return closeInScope({'dd', 'dt'}, {...scope, 'dl'}) || closedBlock;
    }
    if (RegExp(r'^h[1-6]$').hasMatch(incoming) &&
        tagNames.isNotEmpty &&
        RegExp(r'^h[1-6]$').hasMatch(tagNames.last)) {
      return closeInScope({'h1', 'h2', 'h3', 'h4', 'h5', 'h6'}, scope) ||
          closedBlock;
    }
    if (incoming == 'option' || incoming == 'optgroup') {
      closeInScope({'option'}, {'select', 'datalist', 'optgroup'});
      if (incoming == 'optgroup') closeInScope({'optgroup'}, {'select'});
    }
    if ({'td', 'th', 'tr', 'tbody', 'thead', 'tfoot'}.contains(incoming)) {
      closedBlock = closeInScope({'td', 'th'}, {'table', 'tr'}) || closedBlock;
      if ({'tr', 'tbody', 'thead', 'tfoot'}.contains(incoming)) {
        closedBlock =
            closeInScope({'tr'}, {'table', 'tbody', 'thead', 'tfoot'}) ||
            closedBlock;
      }
      if ({'tbody', 'thead', 'tfoot'}.contains(incoming)) {
        closedBlock =
            closeInScope({'tbody', 'thead', 'tfoot'}, {'table'}) || closedBlock;
      }
    }
    return closedBlock;
  }

  DocumentImportUnit? flush() {
    if (block.isEmpty) return null;
    final raw =
        '${block.toString()}${tagNames.reversed.map((tag) => '</$tag>').join()}';
    final parsed = html_parser.parseFragment(raw);
    final wrapper = html_dom.Element.tag('article')
      ..nodes.addAll(parsed.nodes.toList());
    _pruneHtmlForNormalization(wrapper, diagnostics: diagnostics);
    // Reuse display block policy rather than DOM .text concatenation, which
    // loses boundaries around captions, list items and nested structures.
    final display = _DisplayDocumentBuilder(
      documentId: '',
      sourceType: ReaderDocumentType.html.name,
      title: '',
      normalizationVersion: DocumentImportService._normalizationVersion,
      diagnostics: [],
    )..addNode(wrapper);
    final text = display.blocks
        .where((block) => block.plainText.trim().isNotEmpty)
        .map((block) => _normalizeReadableText(block.plainText))
        .join('\n\n');
    block = StringBuffer()..writeAll(open);
    if (text.isEmpty &&
        wrapper.querySelector('img,audio,video,hr,[data-read-aloud-kind]') ==
            null) {
      return null;
    }
    final unitDiagnostics = List<ImportDiagnostic>.unmodifiable(diagnostics);
    diagnostics.clear();
    return DocumentImportUnit(
      text: text.isEmpty ? '\n' : text,
      diagnostics: unitDiagnostics,
      html: wrapper.outerHtml,
      locator: '$locator:block${ordinal++}',
      type: ReaderDocumentType.html,
    );
  }

  await for (final chunk in source) {
    pending += chunk;
    while (pending.isNotEmpty) {
      if (suppressed != null) {
        final end = pending.toLowerCase().indexOf('</$suppressed');
        if (end < 0) {
          // Keep only enough raw text to recognize a closing tag across input.
          pending = pending.substring(
            math.max(0, pending.length - suppressed.length - 4),
          );
          break;
        }
        pending = pending.substring(end);
        suppressed = null;
      }
      if (pending.startsWith('<!--')) {
        final end = pending.indexOf('-->');
        if (end < 0) break;
        pending = pending.substring(end + 3);
        continue;
      }
      if (pending.startsWith('<')) {
        var end = -1;
        String? quote;
        for (var i = 1; i < pending.length; i++) {
          final c = pending[i];
          if (quote != null) {
            if (c == quote) quote = null;
          } else if (c == '"' || c == "'") {
            quote = c;
          } else if (c == '>') {
            end = i + 1;
            break;
          }
        }
        if (end < 0) break;
        final raw = pending.substring(0, end);
        pending = pending.substring(end);
        final match = RegExp(r'^<\s*(/?)\s*([a-zA-Z0-9]+)').firstMatch(raw);
        if (match == null) continue;
        final tag = match.group(2)!.toLowerCase();
        final closing = match.group(1) == '/';
        final implicitBoundary = !closing && closeImplicitly(tag);
        if (!closing && const {'head', 'script', 'style'}.contains(tag)) {
          suppressed = tag;
          continue;
        }
        if (closing) {
          final index = tagNames.lastIndexOf(tag);
          if (index >= 0) {
            block.write(raw);
            if (boundaries.contains(tag)) block.write('\n\n');
            tagNames.removeRange(index, tagNames.length);
            open.removeRange(index, open.length);
          }
        } else {
          block.write(raw);
          if (tag == 'br') block.write('\n');
          if (!voidTags.contains(tag) && !raw.endsWith('/>')) {
            if (open.length >= 256) {
              throw const FormatException(
                'HTML token or nesting exceeds bounded parser capacity.',
              );
            }
            tagNames.add(tag);
            open.add(raw);
          }
        }
        // A complete paragraph is already a useful bounded unit, even when
        // short. Packing two short paragraphs together would make the
        // supervisor's successor lookup scan an arbitrary excluded tail.
        final completedParagraph =
            (closing && tag == 'p') || (implicitBoundary && tag != 'li');
        if (completedParagraph ||
            ((closing && boundaries.contains(tag) || implicitBoundary) &&
                block.length >= 1024) ||
            block.length >= 4096) {
          final unit = flush();
          if (unit != null) yield unit;
        }
      } else {
        var end = pending.indexOf('<');
        if (end < 0) end = pending.length;
        end = math.min(end, 4096);
        // Preserve an entity that straddles a stream/fragment boundary.
        final amp = pending.lastIndexOf('&', end - 1);
        if (amp >= 0 && !pending.substring(amp, end).contains(';')) {
          if (amp == 0 && pending.length < 64) break;
          if (amp > 0) end = amp;
        }
        if (end > 0 &&
            end < pending.length &&
            pending.codeUnitAt(end - 1) >= 0xd800 &&
            pending.codeUnitAt(end - 1) <= 0xdbff) {
          end--;
        }
        if (end == 0) break;
        block.write(pending.substring(0, end));
        pending = pending.substring(end);
        if (block.length >= 4096) {
          final unit = flush();
          if (unit != null) yield unit;
        }
      }
    }
    if (pending.length > 65536 || open.length > 256) {
      throw const FormatException(
        'HTML token or nesting exceeds bounded parser capacity.',
      );
    }
  }
  if (pending.isNotEmpty && suppressed == null) block.write(pending);
  final unit = flush();
  if (unit != null) yield unit;
  if (diagnostics.isNotEmpty) {
    yield DocumentImportUnit(
      text: '',
      html: '',
      locator: locator,
      type: ReaderDocumentType.html,
      diagnostics: List.unmodifiable(diagnostics),
      metadataOnly: true,
    );
  }
}

class _IncrementalRtfDecoder {
  _IncrementalRtfDecoder({this.fileName});
  final String? fileName;
  final groups = <_RtfGroupState>[_RtfGroupState.root()];
  var unicodeFallbackLength = 1;
  var carry = '';
  var _outputTail = '';
  String add(String chunk, {bool isLast = false}) {
    final raw = carry + chunk;
    var limit = isLast ? raw.length : math.max(0, raw.length - 256);
    if (!isLast) {
      final slash = raw.lastIndexOf('\\', limit);
      if (slash >= math.max(0, limit - 64)) limit = slash;
    }
    // Paragraph controls at a chunk boundary must see the previous output;
    // only the new suffix is emitted, so this neither drops nor repeats text.
    final prefixLength = _outputTail.length;
    final output = StringBuffer(_outputTail);
    for (var index = 0; index < limit; index += 1) {
      final group = groups.last;
      final char = raw[index];

      if (char == '{') {
        if (groups.length - 1 >= DocumentImportService.maxRtfGroupNesting) {
          throw DocumentImportException(
            code: 'rtf_nesting_limit',
            message:
                'RTF nesting exceeds the bounded parser limit of '
                '${DocumentImportService.maxRtfGroupNesting} source groups.',
            fileName: fileName,
          );
        }
        groups.add(_RtfGroupState.childOf(group));
        continue;
      }

      if (char == '}') {
        if (groups.length > 1) {
          groups.removeLast();
        }
        continue;
      }

      if (char == '\\') {
        if (index + 1 >= raw.length) {
          break;
        }

        final next = raw[index + 1];
        if (next == '\\' || next == '{' || next == '}') {
          group.markContentSeen();
          if (!group.ignorable) {
            output.write(next);
          }
          index += 1;
          continue;
        }

        if (next == '\'') {
          final hexEnd = index + 4;
          if (hexEnd <= raw.length) {
            final hex = raw.substring(index + 2, index + 4);
            final value = int.tryParse(hex, radix: 16);
            group.markContentSeen();
            if (!group.ignorable && value != null) {
              output.write(_decodeRtfHexByte(value));
            }
            index += 3;
            continue;
          }
        }

        if (next == '*') {
          group.pendingStarDestination = true;
          index += 1;
          continue;
        }

        if (!_isAsciiLetter(next)) {
          group.markContentSeen();
          if (!group.ignorable) {
            final symbolText = _rtfControlSymbolText(next);
            if (symbolText != null) {
              output.write(symbolText);
            }
          }
          index += 1;
          continue;
        }

        var cursor = index + 1;
        while (cursor < raw.length && _isAsciiLetter(raw[cursor])) {
          cursor += 1;
        }
        final word = raw.substring(index + 1, cursor);

        final parameterStart = cursor;
        if (cursor < raw.length &&
            (raw[cursor] == '-' || _isAsciiDigit(raw[cursor]))) {
          cursor += 1;
          while (cursor < raw.length && _isAsciiDigit(raw[cursor])) {
            cursor += 1;
          }
        }
        final parameter = parameterStart == cursor
            ? null
            : int.tryParse(raw.substring(parameterStart, cursor));

        if (cursor < raw.length && raw[cursor] == ' ') {
          cursor += 1;
        }

        final marksIgnorable =
            group.atGroupStart &&
            (group.pendingStarDestination ||
                _rtfIgnoredDestinationWords.contains(word));
        if (marksIgnorable) {
          group.ignorable = true;
        }
        group.markContentSeen();
        index = cursor - 1;

        if (group.ignorable) {
          continue;
        }

        switch (word) {
          case 'uc':
            unicodeFallbackLength = parameter ?? unicodeFallbackLength;
          case 'u':
            if (parameter == null) {
              continue;
            }
            final normalized = parameter < 0 ? parameter + 65536 : parameter;
            output.write(String.fromCharCode(normalized));
            index =
                _skipRtfUnicodeFallback(raw, cursor, unicodeFallbackLength) - 1;
          case 'par':
          case 'pard':
          case 'page':
          case 'sect':
            _appendRtfParagraphBreak(output);
          case 'line':
            output.write('\n');
          case 'tab':
            output.write('\t');
          case 'emdash':
            output.write('—');
          case 'endash':
            output.write('–');
          case 'lquote':
          case 'rquote':
            output.write("'");
          case 'ldblquote':
          case 'rdblquote':
            output.write('"');
          case 'bullet':
            output.write('•');
          case 'cell':
            output.write('\t');
          case 'row':
          case 'nestrow':
            output.write('\n');
        }
        continue;
      }

      if (char == '\r' || char == '\n') {
        if (!group.ignorable && !group.atGroupStart) {
          output.write(' ');
        }
        continue;
      }

      if ((char == ' ' || char == '\t') && group.atGroupStart) {
        continue;
      }

      group.markContentSeen();
      if (!group.ignorable) {
        output.write(char);
      }
    }
    carry = raw.substring(limit);
    final text = output.toString();
    _outputTail = text.substring(math.max(0, text.length - 2));
    return text.substring(prefixLength);
  }
}
