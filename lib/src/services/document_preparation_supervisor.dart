import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/document_preparation.dart';
import '../models/reader_operation.dart';
import '../models/document_import_exception.dart';
import '../models/reader_document.dart';
import 'document_import_service.dart';
import 'prepared_document_snapshot.dart';
import 'reader_document_serialization_service.dart';
import 'reader_document_repository.dart';
import 'file_source_revision.dart';

/// Main-isolate owner of one active operation and one latest pending request.
/// Native PDF extraction drains in its adapter; only pure Dart work is killed.
class DocumentPreparationSupervisor {
  DocumentPreparationSupervisor({
    this.timeout = const Duration(minutes: 2),
    PdfTextExtractor? pdfTextExtractor,
    this.testImporter,
    this.repository,
    this.resumeInterruptedFiles = false,
    this.workerEntryPoint = documentPreparationWorker,
  }) : _pdfTextExtractor =
           pdfTextExtractor ??
           const PdfrxPdfTextExtractor(deferFormatting: true);

  final Duration timeout;
  final ReaderDocumentRepository? repository;
  final bool resumeInterruptedFiles;
  final PdfTextExtractor _pdfTextExtractor;

  /// Compatibility seam for controllable importer tests; never sent to workers.
  final DocumentImportService? testImporter;
  final void Function(DocumentPreparationWorkerInput) workerEntryPoint;
  _PreparationJob? _active;
  _PreparationJob? _pending;
  bool _closed = false;
  Future<void>? _shutdown;
  Object? _lastDrainError;
  Object? get lastDrainError => _lastDrainError;

  int get activeCount => _active == null ? 0 : 1;
  int get pendingCount => _pending == null ? 0 : 1;

  Future<DocumentPreparationResult> prepare(
    DocumentPreparationRequest request, {
    Future<Uint8List> Function()? acquireBytes,
  }) => _admit(request, acquireBytes: acquireBytes);

  Future<DocumentPreparationResult> prepareRanges(
    DocumentPreparationRequest request, {
    Future<Uint8List> Function()? acquireBytes,
    String? cacheKey,
    Future<void> Function(DocumentIdentityMigration)? onIdentityMigration,
    required Future<void> Function(DocumentPreparationPublication)
    onPublication,
    void Function(PreparationProgress)? onProgress,
    void Function(CharacterDiscoveryPublication)? onCharacterDiscovery,
    Future<void> Function()? acquireSource,
    Future<void> Function()? onDrained,
  }) {
    if (testImporter != null) {
      return prepare(request, acquireBytes: acquireBytes);
    }
    return _admit(
      request,
      acquireBytes: acquireBytes,
      cacheKey: cacheKey,
      onIdentityMigration: onIdentityMigration,
      onPublication: onPublication,
      onProgress: onProgress,
      onCharacterDiscovery: onCharacterDiscovery,
      acquireSource: acquireSource,
      onDrained: onDrained,
    );
  }

  Future<DocumentPreparationResult> _admit(
    DocumentPreparationRequest request, {
    Future<Uint8List> Function()? acquireBytes,
    String? cacheKey,
    Future<void> Function(DocumentIdentityMigration)? onIdentityMigration,
    Future<void> Function(DocumentPreparationPublication)? onPublication,
    void Function(PreparationProgress)? onProgress,
    void Function(CharacterDiscoveryPublication)? onCharacterDiscovery,
    Future<void> Function()? acquireSource,
    Future<void> Function()? onDrained,
  }) {
    final job = _PreparationJob(
      request,
      acquireBytes,
      onPublication,
      onProgress,
      acquireSource,
      onDrained,
      cacheKey,
      onIdentityMigration,
      onCharacterDiscovery,
    );
    if (_closed) {
      job.finish(DocumentPreparationOutcome.cancelled);
    } else if (_active == null) {
      _launch(job);
    } else {
      _pending?.finish(DocumentPreparationOutcome.cancelled);
      _pending = job;
      // Suppress active publication immediately, but drain its native bridge.
      _active!.cancel();
    }
    return job.result.future;
  }

  void cancel() {
    _pending?.finish(DocumentPreparationOutcome.cancelled);
    _pending = null;
    _active?.cancel();
  }

  Future<void> shutdown() => _shutdown ??= _close();

  Future<void> _close() async {
    _closed = true;
    cancel();
    await _active?.drained.future;
  }

  void _launch(_PreparationJob job) {
    _active = job;
    unawaited(_execute(job));
  }

  Future<void> _execute(_PreparationJob job) async {
    var timer = Timer(timeout, () => job.cancel(timedOut: true));
    StreamIterator<PdfTextExtractionPage>? pdfPages;
    ReaderDocumentCheckpoint? checkpoint;
    Future<void>? checkpointCommit;
    PreparedCheckpointResume? resume;
    _AcquisitionProof? acquisitionProof;
    try {
      var request = job.request;
      final pathRevision =
          request.sourcePath != null &&
          isFileSourceRevision(request.sourceRevision);
      Future<void> validatePath() async {
        if (pathRevision) {
          await requireFileSourceRevision(
            request.sourcePath!,
            request.sourceRevision!,
          );
        }
      }

      if (pathRevision) await validatePath();
      if (job.result.isCompleted) return;
      // Only source-owner revisions admit reuse. A local path generation is
      // checked before/after acquisition and every bounded replay publication.
      if (repository != null &&
          job.cacheKey != null &&
          request.sourceRevision != null &&
          job.onPublication != null) {
        final cache = await repository!.open(
          sourceKey: job.cacheKey!,
          sourceRevision: request.effectiveSourceRevision,
        );
        if (job.result.isCompleted) return;
        if (cache != null && cache.isComplete && cache.rangeCount > 0) {
          Future<CanonicalPreparationPublication> readRange(int sequence) =>
              cache.readCanonicalPublication(
                sequence,
                request: request,
                isCurrent: () => !job.result.isCompleted,
              );
          CanonicalPreparationPublication? first;
          try {
            first = await readRange(1);
          } on FormatException {
            /* rebuild before publishing */
          }
          if (job.result.isCompleted) return;
          if (first != null) {
            ReaderDocument? last;
            for (var sequence = 1; sequence <= cache.rangeCount; sequence++) {
              final publication = sequence == 1
                  ? first
                  : await readRange(sequence);
              if (job.result.isCompleted) return;
              timer.cancel();
              await Future.any<void>([
                Future<void>.sync(() => job.onPublication!(publication)),
                job.result.future.then<void>((_) {}),
              ]);
              if (job.result.isCompleted) return;
              timer = Timer(timeout, () => job.cancel(timedOut: true));
              last = publication.fragment;
            }
            final migration = cache.identityMigration(request);
            if (migration != null && job.onIdentityMigration != null) {
              await Future.any<void>([
                Future<void>.sync(() => job.onIdentityMigration!(migration)),
                job.result.future.then<void>((_) {}),
              ]);
              if (job.result.isCompleted) return;
            }
            job.result.complete(
              DocumentPreparationResult(
                request: request.identityOnly,
                outcome: DocumentPreparationOutcome.ready,
                document: last,
                workerName: 'prepared-range-cache',
              ),
            );
            return;
          }
        }
        checkpoint = await repository!.begin(
          sourceKey: job.cacheKey!,
          request: request,
        );
        job.cancelCheckpoint = checkpoint.cancel;
        if (job.result.isCompleted) return;
        if (resumeInterruptedFiles &&
            pathRevision &&
            _isSupportedRangeFormat(request.fileName) &&
            cache != null &&
            !cache.isComplete) {
          resume = await checkpoint.restorePrefix(
            cache,
            onVerified: (count) {
              if (job.result.isCompleted) return;
              timer.cancel();
              timer = Timer(timeout, () => job.cancel(timedOut: true));
              job.report(
                PreparationProgress(
                  stage: PreparationStage.persistence,
                  state: PreparationWorkState.working,
                  completed: count,
                  unit: 'verified ranges',
                  scope: 'checkpoint verification',
                ),
              );
            },
          );
          if (job.result.isCompleted) return;
          if (resume != null) {
            final restored = await repository!.open(
              sourceKey: job.cacheKey!,
              sourceRevision: request.effectiveSourceRevision,
            );
            if (job.result.isCompleted) return;
            if (restored == null || restored.path != checkpoint.path) {
              throw StateError('Verified checkpoint prefix was superseded');
            }
            for (var i = 1; i <= resume.rangeCount; i++) {
              final publication = await restored.readCanonicalPublication(
                i,
                request: request,
                isCurrent: () => !job.result.isCompleted,
              );
              if (job.result.isCompleted) return;
              timer.cancel();
              await Future.any<void>([
                Future<void>.sync(() => job.onPublication!(publication)),
                job.result.future.then<void>((_) {}),
              ]);
              if (job.result.isCompleted) return;
              timer = Timer(timeout, () => job.cancel(timedOut: true));
            }
          }
        }
      }
      if (job.acquireSource != null) await job.acquireSource!();
      if (pathRevision) await validatePath();
      if (job.result.isCompleted) return;
      job.report(
        const PreparationProgress(
          stage: PreparationStage.acquisition,
          state: PreparationWorkState.working,
          completed: 0,
          unit: 'bytes',
        ),
      );
      if (job.acquireBytes != null &&
          !(job.onPublication != null &&
              request.sourcePath != null &&
              _isSupportedRangeFormat(request.fileName))) {
        final bytes = await job.acquireBytes!();
        if (job.result.isCompleted) return;
        request = DocumentPreparationRequest(
          ownerId: request.ownerId,
          revision: request.revision,
          kind: request.kind,
          fileName: request.fileName,
          bytes: bytes.asUnmodifiableView(),
          text: request.text,
          watchSession: request.watchSession,
          sourcePath: request.sourcePath,
          sourceRevision: request.sourceRevision,
          alignChapterBoundaries: request.alignChapterBoundaries,
        );
      }

      PdfTextExtractionResult? pdf;
      final progressivePdf =
          job.onPublication != null &&
          testImporter == null &&
          request.kind == DocumentPreparationKind.bytes &&
          request.fileName!.toLowerCase().endsWith('.pdf') &&
          _pdfTextExtractor is PdfrxPdfTextExtractor;
      if (progressivePdf) {
        pdfPages = StreamIterator(
          _pdfTextExtractor.streamPages(
            fileName: request.fileName!,
            sourcePath: request.sourcePath,
            bytes: request.bytes,
          ),
        );
      }
      if (!progressivePdf &&
          testImporter == null &&
          request.kind == DocumentPreparationKind.bytes &&
          request.fileName!.toLowerCase().endsWith('.pdf')) {
        // pdfrx owns its native worker and disposal. Timeout is terminal to the
        // caller, but this slot remains occupied until extraction has drained.
        pdf = await _pdfTextExtractor.extract(
          fileName: request.fileName!,
          bytes: request.bytes!,
        );
      }
      if (job.result.isCompleted) return;
      if (testImporter != null) {
        final document = await _import(request, testImporter!);
        if (!job.result.isCompleted) {
          job.result.complete(
            DocumentPreparationResult(
              request: request,
              outcome: DocumentPreparationOutcome.ready,
              document: freezePreparedDocument(document),
              workerName: 'test-adapter',
            ),
          );
        }
        return;
      }
      final port = ReceivePort();
      job.port = port;
      final response = Completer<Object?>();
      final exited = Completer<void>();
      var sequence = resume?.rangeCount ?? 0;
      var discoverySequence = 0;
      SendPort? credit;
      final subscription = port.listen((message) {
        if (message is SendPort) {
          credit = message;
          return;
        }
        if (message is _PdfPageDemand && pdfPages != null) {
          () async {
            try {
              final available = await pdfPages!.moveNext();
              if (!job.result.isCompleted) {
                message.reply.send(available ? pdfPages.current : null);
              }
            } catch (error) {
              if (!job.result.isCompleted) {
                job.finish(DocumentPreparationOutcome.failed, error: '$error');
                job.abort?.call();
              }
            }
          }();
          return;
        }

        if (message is _AcquisitionProof) {
          if (!job.result.isCompleted &&
              _sameReceipt(message.receipt, request)) {
            acquisitionProof = message;
          }
          return;
        }
        if (message is CharacterDiscoveryPublication) {
          if (!job.result.isCompleted &&
              _sameRequest(message.request, request) &&
              message.sequence == sequence + 1 &&
              message.sequence > discoverySequence) {
            discoverySequence = message.sequence;
            try {
              job.onCharacterDiscovery?.call(message);
            } catch (error) {
              job.finish(DocumentPreparationOutcome.failed, error: '$error');
              job.abort?.call();
            }
          }
          return;
        }
        if (message is DocumentPreparationPublication) {
          if (job.result.isCompleted ||
              !_sameRequest(message.request, request) ||
              message.sequence != sequence + 1) {
            return;
          }
          sequence = message.sequence;
          timer.cancel(); // Consumer demand may be paused indefinitely.
          // Exactly one unacknowledged fragment. The consumer controls ahead
          // work by completing its callback; stale callbacks cannot grant credit.
          Future<void>.sync(() async {
            if (checkpoint != null) {
              final write = checkpoint.commit(message);
              checkpointCommit = write;
              try {
                await write;
              } finally {
                if (identical(checkpointCommit, write)) checkpointCommit = null;
              }
              if (job.result.isCompleted) return;
              job.report(
                PreparationProgress(
                  stage: PreparationStage.persistence,
                  state: PreparationWorkState.working,
                  completed: message.sequence,
                  unit: 'ranges',
                ),
              );
            }
            if (!job.result.isCompleted) await job.onPublication?.call(message);
          }).then(
            (_) {
              if (!job.result.isCompleted) {
                timer = Timer(timeout, () => job.cancel(timedOut: true));
                credit?.send(sequence);
              }
            },
            onError: (Object error, StackTrace stack) {
              job.finish(DocumentPreparationOutcome.failed, error: '$error');
              job.abort?.call();
            },
          );
          return;
        }

        if (message == null && !exited.isCompleted) exited.complete();
        if (!response.isCompleted) response.complete(message);
      });
      job.abort = () {
        job.isolate?.kill(priority: Isolate.immediate);
        if (!response.isCompleted) response.complete(null);
      };
      try {
        job.isolate = await Isolate.spawn(
          workerEntryPoint,
          DocumentPreparationWorkerInput(
            request,
            pdf,
            port.sendPort,
            incremental: job.onPublication != null,
            nativePdf: progressivePdf,
            resume: resume,
          ),
          onError: port.sendPort,
          onExit: port.sendPort,
          debugName: 'document-preparation-${request.revision}',
        );
        if (job.result.isCompleted) job.abort!();
        final message = await response.future;
        if (job.result.isCompleted) return;
        if (message is DocumentPreparationResult &&
            message.request.ownerId == request.ownerId &&
            message.request.revision == request.revision &&
            message.request.kind == request.kind &&
            message.request.watchSession == request.watchSession) {
          if (message.outcome == DocumentPreparationOutcome.ready) {
            await validatePath();
            if (job.result.isCompleted) return;
          }
          if (message.outcome == DocumentPreparationOutcome.ready &&
              checkpoint != null &&
              (acquisitionProof != null || pathRevision)) {
            job.report(
              PreparationProgress(
                stage: PreparationStage.persistence,
                state: PreparationWorkState.working,
                completed: checkpoint.committedRangeCount,
                total: checkpoint.committedRangeCount,
                unit: 'ranges',
                operationState: OperationState.finalizing,
              ),
            );
            await checkpoint.complete(
              receipt: acquisitionProof?.receipt,
              provisionalDocumentId: acquisitionProof?.provisionalDocumentId,
            );
            if (job.result.isCompleted) return;
            job.report(
              PreparationProgress(
                stage: PreparationStage.persistence,
                state: PreparationWorkState.complete,
                completed: checkpoint.committedRangeCount,
                total: checkpoint.committedRangeCount,
                unit: 'ranges',
              ),
            );
          } else if (checkpoint != null &&
              message.outcome == DocumentPreparationOutcome.ready) {
            job.report(
              PreparationProgress(
                stage: PreparationStage.persistence,
                state: PreparationWorkState.waiting,
                completed: checkpoint.committedRangeCount,
                unit: 'ranges',
                waitingReason:
                    'Source adapter cannot attest complete acquired-byte coverage',
              ),
            );
          }
          final proof = acquisitionProof;
          if (message.outcome == DocumentPreparationOutcome.ready &&
              proof != null &&
              job.onIdentityMigration != null) {
            final migration = _migration(
              proof.receipt,
              proof.provisionalDocumentId,
              request,
            );
            if (migration != null) {
              await Future.any<void>([
                Future<void>.sync(() => job.onIdentityMigration!(migration)),
                job.result.future.then<void>((_) {}),
              ]);
            }
            if (job.result.isCompleted) return;
          }
          job.result.complete(message);
        } else {
          job.finish(
            DocumentPreparationOutcome.failed,
            error:
                'Preparation worker exited or returned an invalid result: $message',
          );
        }
      } finally {
        job.isolate?.kill(priority: Isolate.immediate);
        if (job.isolate != null) await exited.future;
        await subscription.cancel();
        port.close();
        job.abort = null;
      }
    } catch (error) {
      job.finish(DocumentPreparationOutcome.failed, error: '$error');
    } finally {
      timer.cancel();
      checkpoint?.cancel();
      try {
        await checkpointCommit;
      } catch (_) {
        // The owning publication already handles a write failure.
      }
      try {
        await pdfPages?.cancel();
      } catch (error) {
        _lastDrainError = error;
      }
      try {
        await job.onDrained?.call();
      } catch (error) {
        _lastDrainError = error;
      }
      job.drained.complete();
      _active = null;
      final next = _pending;
      _pending = null;
      if (next != null && !_closed) _launch(next);
    }
  }
}

class _PreparationJob {
  _PreparationJob(
    this.request,
    this.acquireBytes,
    this.onPublication,
    this.onProgress,
    this.acquireSource,
    this.onDrained,
    this.cacheKey,
    this.onIdentityMigration,
    this.onCharacterDiscovery,
  );
  final Future<void> Function(DocumentIdentityMigration)? onIdentityMigration;
  final String? cacheKey;
  final Future<void> Function()? acquireSource;
  final Future<void> Function()? onDrained;
  final Future<void> Function(DocumentPreparationPublication)? onPublication;
  final void Function(PreparationProgress)? onProgress;
  final void Function(CharacterDiscoveryPublication)? onCharacterDiscovery;
  final Future<Uint8List> Function()? acquireBytes;
  final DocumentPreparationRequest request;
  final result = Completer<DocumentPreparationResult>();
  final drained = Completer<void>();
  Isolate? isolate;
  ReceivePort? port;
  void Function()? abort;
  void Function()? cancelCheckpoint;

  void report(PreparationProgress progress) {
    if (result.isCompleted) return;
    onProgress?.call(
      progress.owned(
        operationId: request.operationId,
        ownerEpoch: request.revision,
      ),
    );
  }

  void finish(DocumentPreparationOutcome outcome, {String? error}) {
    if (!result.isCompleted) {
      result.complete(
        DocumentPreparationResult(
          request: request,
          outcome: outcome,
          error: error,
        ),
      );
    }
  }

  void cancel({bool timedOut = false}) {
    cancelCheckpoint?.call();
    finish(
      timedOut
          ? DocumentPreparationOutcome.timedOut
          : DocumentPreparationOutcome.cancelled,
    );
    abort?.call();
  }
}

class DocumentPreparationWorkerInput {
  const DocumentPreparationWorkerInput(
    this.request,
    this.pdf,
    this.reply, {
    this.incremental = false,
    this.nativePdf = false,
    this.resume,
  });
  final bool incremental;
  final bool nativePdf;
  final PreparedCheckpointResume? resume;
  final DocumentPreparationRequest request;
  final PdfTextExtractionResult? pdf;
  final SendPort reply;
}

/// Entry point receives data only: no controller, callbacks or native handles.
void documentPreparationWorker(DocumentPreparationWorkerInput input) async {
  try {
    final importer = DocumentImportService(
      pdfTextExtractor: _ExtractedPdf(input.pdf),
    );
    if (input.incremental &&
        (_canStreamText(input.request) || input.nativePdf)) {
      await _publishTextRanges(input, importer);
      return;
    }
    final imported = await _import(input.request, importer);
    final ReaderDocument document;
    if (input.incremental) {
      final publication = _publication(
        input.request,
        imported,
        1,
        0,
        0,
        0,
        imported.speakableText.length,
        true,
      );
      final credits = ReceivePort();
      input.reply.send(credits.sendPort);
      input.reply.send(publication);
      try {
        if (await credits.first != publication.sequence) {
          throw StateError('Invalid preparation publication credit.');
        }
      } finally {
        credits.close();
      }
      document = publication.fragment;
    } else {
      document = freezePreparedDocument(imported);
    }
    final serialized = const ReaderDocumentSerializationService()
        .serializeToJsonString(document);
    Isolate.exit(
      input.reply,
      DocumentPreparationResult(
        request: input.request,
        outcome: DocumentPreparationOutcome.ready,
        document: document,
        serializedDocument: serialized,
        workerName: Isolate.current.debugName,
      ),
    );
  } catch (error) {
    Isolate.exit(
      input.reply,
      DocumentPreparationResult(
        request: input.incremental ? input.request.identityOnly : input.request,
        outcome: DocumentPreparationOutcome.failed,
        error: '$error',
        importFailure: error is DocumentImportException
            ? DocumentImportException(
                code: error.code,
                message: error.message,
                fileName: error.fileName,
              )
            : null,
      ),
    );
  }
}

Future<ReaderDocument> _import(
  DocumentPreparationRequest request,
  DocumentImportService importer,
) async => switch (request.kind) {
  DocumentPreparationKind.bytes => importer.importBytes(
    fileName: request.fileName!,
    bytes: request.bytes!,
  ),
  DocumentPreparationKind.pastedText => importer.importPastedText(
    request.text!,
  ),
  DocumentPreparationKind.sharedText => importer.importSharedText(
    request.text!,
  ),
  DocumentPreparationKind.sample => ReaderDocument.sample(),
};

class _ExtractedPdf implements PdfTextExtractor {
  const _ExtractedPdf(this.result);
  final PdfTextExtractionResult? result;
  @override
  Future<PdfTextExtractionResult> extract({
    required String fileName,
    required Uint8List bytes,
  }) async {
    if (result == null) {
      throw StateError('PDF extraction bridge was not supplied.');
    }
    return formatPdfExtraction(result!);
  }
}

bool _sameRequest(DocumentPreparationRequest a, DocumentPreparationRequest b) =>
    a.ownerId == b.ownerId &&
    a.revision == b.revision &&
    a.kind == b.kind &&
    a.watchSession == b.watchSession &&
    a.alignChapterBoundaries == b.alignChapterBoundaries &&
    a.effectiveSourceRevision == b.effectiveSourceRevision;

bool _isSupportedRangeFormat(String? name) => const {
  'txt',
  'text',
  'md',
  'markdown',
  'html',
  'htm',
  'epub',
  'docx',
  'rtf',
  'pdf',
}.contains(name?.split('.').last.toLowerCase());
bool _canStreamText(DocumentPreparationRequest request) =>
    request.kind == DocumentPreparationKind.pastedText ||
    request.kind == DocumentPreparationKind.sharedText ||
    (request.kind == DocumentPreparationKind.bytes &&
        !request.fileName!.toLowerCase().endsWith('.pdf') &&
        _isSupportedRangeFormat(request.fileName));

/// Pure Dart owner: one source unit and one bounded successor (each up to 8 Ki
/// UTF-16), one input IO chunk and one immutable publication. Waiting for
/// consumer credit also pauses openRead.
/// Kill on replacement/timeout closes the isolate's file handles; native PDF
/// cancellation retains the separate supervisor drain rule above.
Future<void> _publishTextRanges(
  DocumentPreparationWorkerInput input,
  DocumentImportService importer,
) async {
  final request = input.request;
  final credits = ReceivePort();
  final creditIterator = StreamIterator<dynamic>(credits);
  input.reply.send(credits.sendPort);
  var sequence = 0;
  var sourceStart = 0;
  var wordStart = 0;
  var segmentStart = 0;
  final resume = input.resume;
  ReaderDocument? last = resume?.lastDocument;
  DocumentImportUnit? previous;
  String? firstDocumentId = resume?.firstDocumentId;
  final acquisition = _AcquisitionHasher(request);
  var effectiveInput = input;
  String? completeSourceFingerprint;
  if (!input.nativePdf) {
    final text = request.text;
    Uint8List? completeBytes = request.bytes;
    if (text != null && text.length <= 8192) {
      completeSourceFingerprint = importer.completeTextFingerprint(
        text,
        shared: request.kind == DocumentPreparationKind.sharedText,
      );
    } else if (text == null) {
      if (completeBytes == null && request.sourcePath != null) {
        final builder = BytesBuilder(copy: false);
        await for (final bytes in File(request.sourcePath!).openRead(0, 8193)) {
          builder.add(bytes);
        }
        if (builder.length <= 8192) completeBytes = builder.takeBytes();
      }
      if (completeBytes != null && completeBytes.length <= 8192) {
        completeSourceFingerprint = importer.completeBytesFingerprint(
          request.fileName!,
          completeBytes,
        );
        effectiveInput = DocumentPreparationWorkerInput(
          DocumentPreparationRequest(
            ownerId: request.ownerId,
            revision: request.revision,
            kind: request.kind,
            fileName: request.fileName,
            bytes: completeBytes,
            sourceRevision: request.sourceRevision,
            watchSession: request.watchSession,
            alignChapterBoundaries: request.alignChapterBoundaries,
          ),
          input.pdf,
          input.reply,
          incremental: true,
        );
      }
    }
  }
  try {
    await for (final context in _contextUnits(
      _importUnits(effectiveInput, importer, acquisition),
      eagerLookahead: !input.nativePdf,
    )) {
      final unit = context.unit;
      final text = unit.text;
      if (resume != null && sequence < resume.rangeCount) {
        sequence++;
        sourceStart += text.length;
        previous = unit;
        if (sequence == resume.rangeCount) {
          if (sourceStart != resume.position.$1 ||
              unit.locator != resume.lastLocator) {
            throw const FormatException(
              'Source does not match checkpoint prefix',
            );
          }
          wordStart = resume.position.$2;
          segmentStart = resume.position.$3;
        }
        continue;
      }
      final document = importer.importTextFragment(
        text: text,
        title:
            request.fileName ??
            (request.kind == DocumentPreparationKind.sharedText
                ? 'Shared Text'
                : 'Pasted Text'),
        sessionId: request.operationId,
        sourceStart: sourceStart,
        onCharacterDiscovery: (registry) => input.reply.send(
          CharacterDiscoveryPublication(
            request: request.identityOnly,
            sequence: sequence + 1,
            registry: registry,
          ),
        ),
        unit: unit,
        followingUnit: context.following,
        completeSourceFingerprint: completeSourceFingerprint,
      );
      final followsProse =
          previous != null &&
          previous.locator == unit.locator &&
          (unit.type == ReaderDocumentType.plainText ||
              unit.type == ReaderDocumentType.pdf);
      final previousText = previous?.text ?? '';
      final publication = _publication(
        request,
        document,
        ++sequence,
        sourceStart,
        wordStart,
        segmentStart,
        sourceStart + text.length,
        context.isLast,
        sourceLocator: unit.locator,
        continuesParagraph:
            followsProse &&
            !RegExp(r'\n[ \t]*\n[ \t]*$').hasMatch(previousText),
        continuesWord:
            followsProse &&
            !RegExp(r'\s$').hasMatch(previousText) &&
            !RegExp(r'^\s').hasMatch(text),
      );
      input.reply.send(publication);
      if (!await creditIterator.moveNext() ||
          creditIterator.current != sequence) {
        throw StateError('Invalid preparation publication credit.');
      }
      sourceStart += text.length;
      wordStart += document.wordCount;
      segmentStart += document.speechDocument.segments.length;
      firstDocumentId ??= document.displayDocument.documentId;
      last = publication.fragment;
      previous = unit;
    }
    if (resume != null && sequence < resume.rangeCount) {
      throw const FormatException('Source ends before checkpoint prefix');
    }
    if (last == null) {
      throw StateError('No readable text was found in the source.');
    }
    if (!acquisition.finished &&
        request.bytes != null &&
        (!input.nativePdf || request.sourcePath == null)) {
      // Random-access containers can attest the immutable captured bytes they
      // consumed. File-backed ZIP/PDF adapters cannot attest full raw coverage.
      acquisition.addBytes(request.bytes!);
      acquisition.finish(DocumentIdentityIntegrityBasis.completeSourceBytes);
    }
    final receipt = acquisition.receipt;
    if (receipt != null) {
      input.reply.send(_AcquisitionProof(receipt, firstDocumentId!));
    }
    // EOF is terminal progress, not a second publication of the last fragment.
    input.reply.send(
      DocumentPreparationResult(
        request: request.identityOnly,
        outcome: DocumentPreparationOutcome.ready,
        document: last,
        workerName: Isolate.current.debugName,
      ),
    );
  } finally {
    await creditIterator.cancel();
    credits.close();
  }
}

CanonicalPreparationPublication _publication(
  DocumentPreparationRequest request,
  ReaderDocument document,
  int sequence,
  int sourceStart,
  int wordStart,
  int segmentStart,
  int sourceEnd,
  bool isLast, {
  String? sourceLocator,
  bool continuesParagraph = false,
  bool continuesWord = false,
}) {
  const coverage = {
    PreparationStage.acquisition,
    PreparationStage.parsing,
    PreparationStage.normalization,
    PreparationStage.mapping,
    PreparationStage.analysis,
    PreparationStage.pronunciation,
  };
  return CanonicalPreparationPublication(
    DocumentPreparationPublication(
      request: request.identityOnly,
      sequence: sequence,
      range: PreparedDocumentRange(
        sourceStart: sourceStart,
        sourceEnd: sourceEnd,
        sourceLocator: sourceLocator,
        continuesParagraph: continuesParagraph,
        continuesWord: continuesWord,
        wordStart: wordStart,
        wordEnd: wordStart + document.wordCount,
        segmentStart: segmentStart,
        segmentEnd: segmentStart + document.speechDocument.segments.length,
      ),
      fragment: document,
      coverage: coverage,
      isLast: isLast,
      progress: [
        for (final stage in coverage)
          PreparationProgress(
            stage: stage,
            operationId: request.operationId,
            ownerEpoch: request.revision,
            state: isLast
                ? PreparationWorkState.complete
                : PreparationWorkState.working,
            completed: stage == PreparationStage.acquisition
                ? sourceEnd
                : wordStart + document.wordCount,
            unit: stage == PreparationStage.acquisition ? 'utf16' : 'words',
          ),
        // Downstream consumers publish their own tickets when work exists.
        // Source intake cannot claim idle demand for producers it does not own.
      ],
    ),
  );
}

Stream<String> _sourceText(
  DocumentPreparationRequest request,
  _AcquisitionHasher acquisition,
) async* {
  final text = request.text!;
  for (var offset = 0; offset < text.length; offset += 8192) {
    final part = text.substring(offset, (offset + 8192).clamp(0, text.length));
    acquisition.addText(part);
    yield part;
  }
  acquisition.finish(DocumentIdentityIntegrityBasis.completeSourceBytes);
}

class _PdfPageDemand {
  const _PdfPageDemand(this.reply);
  final SendPort reply;
}

Stream<DocumentImportUnit> _importUnits(
  DocumentPreparationWorkerInput input,
  DocumentImportService importer,
  _AcquisitionHasher acquisition,
) async* {
  final request = input.request;
  if (input.nativePdf) {
    final replies = ReceivePort();
    final iterator = StreamIterator<dynamic>(replies);
    try {
      while (true) {
        input.reply.send(_PdfPageDemand(replies.sendPort));
        if (!await iterator.moveNext() || iterator.current == null) break;
        final page = iterator.current as PdfTextExtractionPage;
        final formatted = await formatPdfExtraction(
          PdfTextExtractionResult(pages: [page]),
        );
        await for (final text in boundedProseUnits(
          Stream.value(formatted.pages.single.fullText),
        )) {
          yield DocumentImportUnit(
            text: text,
            locator: 'page:${page.pageIndex}',
            type: ReaderDocumentType.pdf,
          );
        }
      }
    } finally {
      await iterator.cancel();
      replies.close();
    }
  } else if (request.kind == DocumentPreparationKind.bytes) {
    yield* importer.streamUnits(
      fileName: request.fileName!,
      alignChapterBoundaries: request.alignChapterBoundaries,
      sourcePath: request.bytes == null ? request.sourcePath : null,
      bytes: request.bytes,
      onAcquiredBytes: acquisition.addBytes,
      onAcquiredEof: () => acquisition.finish(
        DocumentIdentityIntegrityBasis.committedAcquiredByteCoverage,
      ),
    );
  } else {
    await for (final text in boundedProseUnits(
      _sourceText(request, acquisition),
      alignChapterBoundaries: request.alignChapterBoundaries,
    )) {
      yield DocumentImportUnit(text: text);
    }
  }
}

class _ContextImportUnit {
  const _ContextImportUnit(this.unit, this.following, {required this.isLast});
  final DocumentImportUnit unit;
  final DocumentImportUnit? following;
  final bool isLast;
}

/// Text/container intake holds one bounded successor to distinguish EOF from
/// absence of an attribution halo. Native PDF pages retain demand acquisition:
/// ordinary pages do not wait on extraction of their successor. Unknown EOF
/// must never be advertised as the last range.
Stream<_ContextImportUnit> _contextUnits(
  Stream<DocumentImportUnit> source, {
  required bool eagerLookahead,
}) async* {
  final iterator = StreamIterator(source);
  DocumentImportUnit? pending;
  try {
    while (pending != null || await iterator.moveNext()) {
      final unit = pending ?? iterator.current;
      pending = null;
      final text = unit.text.trimRight();
      final quoteCount = RegExp('["“”]').allMatches(text).length;
      final needsFollowing =
          quoteCount.isOdd || RegExp(r'["”]\s*$').hasMatch(text);
      final checkedSuccessor = eagerLookahead || needsFollowing;
      if (checkedSuccessor && await iterator.moveNext()) {
        pending = iterator.current;
      }
      yield _ContextImportUnit(
        unit,
        needsFollowing ? pending : null,
        isLast: checkedSuccessor && pending == null,
      );
    }
  } finally {
    await iterator.cancel();
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// Pure worker owns the digest and exact sequential stream. No raw content is
/// returned to the UI. UTF8's chunked encoder preserves split surrogate pairs.
class _AcquisitionHasher {
  _AcquisitionHasher(this.request) {
    _hash = sha256.startChunkedConversion(_result);
    _text = utf8.encoder.startChunkedConversion(_ByteCountSink(this));
  }
  final DocumentPreparationRequest request;
  final _result = _DigestSink();
  late ByteConversionSink _hash;
  late StringConversionSink _text;
  int count = 0;
  bool _usedText = false;
  bool finished = false;
  SourceAcquisitionReceipt? receipt;
  void addBytes(List<int> bytes) {
    count += bytes.length;
    _hash.add(bytes);
  }

  void addText(String text) {
    _usedText = true;
    _text.add(text);
  }

  void finish(DocumentIdentityIntegrityBasis basis) {
    if (finished) return;
    if (_usedText) {
      _text.close();
    } else {
      _hash.close();
    }
    finished = true;
    receipt = SourceAcquisitionReceipt(
      ownerId: request.ownerId,
      documentRevision: request.revision,
      sourceRevision: request.effectiveSourceRevision,
      watchSession: request.watchSession,
      byteCount: count,
      sha256: _result.value.toString(),
      integrityBasis: basis,
    );
  }
}

class _ByteCountSink implements Sink<List<int>> {
  _ByteCountSink(this.owner);
  final _AcquisitionHasher owner;
  @override
  void add(List<int> bytes) => owner.addBytes(bytes);
  @override
  void close() => owner._hash.close();
}

class _AcquisitionProof {
  const _AcquisitionProof(this.receipt, this.provisionalDocumentId);
  final SourceAcquisitionReceipt receipt;
  final String provisionalDocumentId;
}

bool _sameReceipt(
  SourceAcquisitionReceipt receipt,
  DocumentPreparationRequest request,
) =>
    receipt.ownerId == request.ownerId &&
    receipt.documentRevision == request.revision &&
    receipt.sourceRevision == request.effectiveSourceRevision &&
    receipt.watchSession == request.watchSession;
DocumentIdentityMigration? _migration(
  SourceAcquisitionReceipt receipt,
  String provisionalId,
  DocumentPreparationRequest request,
) {
  if (!_sameReceipt(receipt, request)) return null;
  final canonicalId = receipt.byteCount <= 8192
      ? provisionalId
      : 'doc_acquired_${receipt.sha256}';
  if (canonicalId == provisionalId) return null;
  return DocumentIdentityMigration(
    ownerId: request.ownerId,
    documentRevision: request.revision,
    sourceRevision: request.effectiveSourceRevision,
    watchSession: request.watchSession ?? 0,
    provisionalDocumentId: provisionalId,
    canonicalDocumentId: canonicalId,
    integrityBasis: receipt.integrityBasis,
  );
}
