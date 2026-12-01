part of 'reader_controller.dart';

/// One document owns its package worker and materialized audio until the player
/// has stopped. Viewport reads use separate short-lived workers, admitted by the
/// controller's existing eight-read bound; audio continuation has one consumer.
class _ReaderAudioBook {
  _ReaderAudioBook(
    this.package,
    this.book,
    this.engineAtOpen,
    this.sourceLease,
  );
  final RadocAudioPackage package;
  final RadocAudioBook book;
  String engineAtOpen;
  String? publicationEngineOverride;
  final DocumentAccessLease? sourceLease;
  bool current = true;
  bool chapterAnalysisRequested = false;
  Future<_BookAudio>? boundaryWork;
  final List<Directory> transientRenderStages = [];
  Completer<void>? renderCancellation;
  Future<void>? renderWork;
  _BookRenderStream? renderStream;
  ({int word, _BookScene? scene})? demandedPredecessor;
  ({String sceneId, int intent, _BookSceneSource source})? activeSceneSource;
  void cancelRender() {
    final cancellation = renderCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    unawaited(renderStream?.cancelConsumer());
  }

  Future<void>? _closing;
  Future<ReaderDocument>? exportDocumentWork;

  Future<void> dispose() => _closing ??= _close();
  Future<void> _close() async {
    current = false;
    cancelRender();
    try {
      await renderWork;
    } catch (_) {
      /* The stream's owner reports the failed render. */
    }
    await package.cancelAndDrain();
    try {
      await boundaryWork;
    } catch (_) {
      /* already reported to request */
    }
    try {
      await exportDocumentWork;
    } catch (_) {
      // Save Audio owns the terminal assembly result.
    }
    try {
      await package.dispose();
    } finally {
      try {
        for (final stage in transientRenderStages) {
          await stage.delete(recursive: true);
        }
      } finally {
        await sourceLease?.close();
      }
    }
  }
}

extension ReaderAudioBookSupport on ReaderController {
  /// An explicit launch input may warm synthesis after document intake.
  Future<void> completeInitialIntake() async {
    if (_disposed ||
        _modelPreparationCancelled ||
        _isImporting ||
        !isDocumentPrepared ||
        _audioBook != null ||
        _synthesisInitialized ||
        !deferInitialSynthesis) {
      return;
    }
    await retryInitialization();
  }

  Future<T> _trackBookOperation<T>(
    int revision,
    String scope,
    Future<T> Function(void Function(RadocPackageProgress)) action, {
    void Function(ReadingStageTicket)? onOperation,
  }) async {
    final ticket = beginReadingStage(
      PreparationStage.persistence,
      producerId: 'audio-book-package',
      scope: scope,
    );
    onOperation?.call(ticket);
    var latest = const PreparationProgress(
      stage: PreparationStage.persistence,
      state: PreparationWorkState.working,
      completed: 0,
      unit: 'members',
      operationState: OperationState.queued,
    );
    publishReadingStage(ticket, latest);
    try {
      final result = await action((progress) {
        if (_disposed || revision != _documentRevision) return;
        latest = PreparationProgress(
          stage: PreparationStage.persistence,
          state: PreparationWorkState.working,
          completed: progress.completed,
          total: progress.total,
          unit: progress.unit,
          waitingReason: progress.stage,
          operationState: progress.total == null
              ? OperationState.finalizing
              : null,
        );
        publishReadingStage(ticket, latest);
      });
      publishReadingStage(
        ticket,
        latest.withState(PreparationWorkState.complete),
      );
      return result;
    } catch (error) {
      final cancelled =
          error is RadocPackageCancelled ||
          error is PlanningCancelled ||
          revision != _documentRevision ||
          _disposed;
      publishReadingStage(
        ticket,
        PreparationProgress(
          stage: PreparationStage.persistence,
          state: cancelled
              ? PreparationWorkState.cancelled
              : PreparationWorkState.failed,
          completed: latest.completed,
          total: latest.total,
          unit: latest.unit,
          error: cancelled ? null : '$error',
        ),
      );
      rethrow;
    }
  }

  Future<void> _openAudioBook(String path, int revision) async {
    bool current() => !_disposed && revision == _documentRevision;
    await _trackBookOperation<void>(revision, 'Open audio book', (
      report,
    ) async {
      await _ensureSceneRepository();
      _requireRevision(revision);
      final package = RadocAudioPackage();
      DocumentAccessLease? lease;
      _ReaderAudioBook? session;
      try {
        try {
          final token = await _documentAccessService
              .createPersistentRestoreToken(path);
          if (token != null) {
            lease = await _documentAccessService.openPersistentRestoreToken(
              token,
            );
          }
        } on MissingPluginException {
          // Platform-free tests have no security-scoped file access service.
        }
        _requireRevision(revision);
        final book = await package.open(
          File(path),
          materializeOpeningRange: true,
          isCurrent: current,
          onProgress: report,
        );
        _requireRevision(revision);
        if (book.manifest.preparedRanges.isEmpty ||
            book.manifest.preparedRanges.first.startWord != 0) {
          throw const FormatException(
            'This audio book has no prepared opening range.',
          );
        }
        final openingPath = book.openingRangePath;
        if (openingPath == null) {
          throw const FormatException('Missing opening range.');
        }
        final opening = await _readBookRangeFile(openingPath);
        _requireRevision(revision);
        session = _ReaderAudioBook(package, book, _selectedTtsEngineId, lease);
        _audioBook = session;
        if (_startupSupersededByBook) {
          _operations.stopBlockingOwner(OperationOwnerKind.model);
          _speechResourceProgress = null;
          _isInitializing = false;
          _startupError = null;
        }
        characterAnalysis.loadBookRecord = (request, isCurrent) async {
          final member =
              'analysis/${DocumentAnalysisRecord.requestKey(request)}.json';
          if (!book.manifest.analysisMembers.contains(member)) return null;
          final reader = RadocAudioPackage();
          try {
            final handle = await reader.open(File(path), isCurrent: isCurrent);
            if (handle.manifestDigest != book.manifestDigest) {
              throw const FormatException('Saved analysis book changed.');
            }
            final file = await reader.materializeMember(
              handle,
              member,
              isCurrent: isCurrent,
            );
            final recordPath = file.path;
            return await _readBookAnalysisFile(recordPath);
          } finally {
            await reader.dispose();
          }
        };
        _activeSourceRevision = book.manifest.sourceId;
        _activePreparationRequest = DocumentPreparationRequest(
          ownerId: _preparationOwner,
          revision: revision,
          kind: DocumentPreparationKind.bytes,
          fileName: p.basename(path),
          sourcePath: path,
          sourceRevision: book.manifest.sourceId,
        );
        _publicationSequence = book.manifest.preparedRanges.length;
        _preparedWordCount = book.manifest.preparedRanges.last.endWord;
        _preparationComplete = book.manifest.preparationComplete;
        final first = _publishBookRange(session, 1, opening);
        _documentIdentityRedirects[first.fragment.displayDocument.documentId] =
            book.manifest.documentId;
        // These are published voice descriptions, not claims that models exist.
        final intent = book.manifest.intent;
        final profiles = (intent['voices'] as List? ?? const []).map((v) {
          final m = Map<String, dynamic>.from(v as Map);
          return VoiceProfile(
            id: m['id'] as String,
            label: m['label'] as String,
            locale: m['locale'] as String? ?? '',
            rawValue: const {},
            gender: m['gender'] == null
                ? null
                : VoiceGender.values.byName(m['gender'] as String),
            description:
                'Published book voice. Rendering requires its speech model.',
          );
        }).toList();
        if (profiles.isNotEmpty) _voices = List.unmodifiable(profiles);
        if (intent['defaultVoiceId'] case final String voice) {
          _selectedVoiceId = voice;
        }
        if (intent['multiVoice'] case final bool multi) {
          _isMultiVoiceEnabled = multi;
        }
        if (intent['rate'] case final num rate) {
          if (_selectedVoiceId != null) {
            _voiceSpeeds[_selectedVoiceId!] = rate.toDouble();
          }
        }
        await _replaceDocument(
          first.fragment,
          revision: revision,
          sourcePath: path,
          restoreCharacters: true,
        );
        _requireRevision(revision);
        _sessionDocumentId = book.manifest.documentId;
        _preparationComplete = book.manifest.preparationComplete;
        _hasCompleteDocumentSnapshot =
            book.manifest.preparationComplete &&
            book.manifest.preparedRanges.length == 1;
        await _rememberOpenedDocumentPath(path, revision: revision);
        _requireRevision(revision);
        _notifyAudioBookChanged();
      } catch (_) {
        if (identical(_audioBook, session)) _audioBook = null;
        if (session != null) {
          await session.dispose();
        } else {
          await package.dispose();
          await lease?.close();
        }
        rethrow;
      }
    });
  }

  Future<DocumentPreparationPublication?> _readAudioBookRange(
    _ReaderAudioBook session,
    int sequence,
    int revision,
  ) async {
    final manifest = session.book.manifest;
    final cached = _preparedRanges
        .where((r) => r.sequence == sequence)
        .firstOrNull;
    if (cached != null) return cached;
    if (sequence > manifest.preparedRanges.length) {
      if (manifest.preparationComplete) return null;
      throw StateError(
        'This book contains only part of the prepared source. Open the original document to continue preparation.',
      );
    }
    bool current() =>
        session.current && !_disposed && revision == _documentRevision;
    final descriptor = manifest.preparedRanges[sequence - 1];
    final reader = RadocAudioPackage();
    try {
      final handle = await reader.open(
        File(session.book.packagePath),
        isCurrent: current,
      );
      if (handle.manifestDigest != session.book.manifestDigest) {
        throw const FormatException(
          'Audio book changed while reading. Reopen it.',
        );
      }
      final file = await reader.materializeMember(
        handle,
        descriptor.member,
        isCurrent: current,
      );
      final restored = await _readBookRangeFile(file.path);
      _requireRevision(revision);
      if (!session.current) throw const PlanningCancelled();
      return _publishBookRange(session, sequence, restored);
    } finally {
      await reader.dispose();
    }
  }

  DocumentPreparationPublication _publishBookRange(
    _ReaderAudioBook session,
    int sequence,
    ({ReaderDocument document, Map<String, String> userVoiceAssignments})
    restored,
  ) {
    final manifest = session.book.manifest;
    final publication = _preparedBookRange(
      manifest,
      _activePreparationRequest!,
      sequence,
      restored.document,
    );
    _characters.migrateLegacy({
      manifest.documentId: restored.userVoiceAssignments,
    });
    _characters.restoreDocument(
      manifest.documentId,
      restored.document.characterCastRegistry,
    );
    _preparedRanges.add(publication);
    if (_preparedRanges.length > ReaderController.preparedRangeCapacity) {
      _preparedRanges.removeAt(
        identical(_preparedRanges.first, _activePreparedRange) ? 1 : 0,
      );
    }
    return publication;
  }

  /// Save Audio has one range reader per admitted export. It validates the
  /// package independently of the bounded playback/viewport range cache.
  Future<ReaderDocument> _completeBookExportDocument(
    _ReaderAudioBook session, {
    required bool Function() isCurrent,
    required void Function(RadocPackageProgress) onProgress,
  }) async {
    final work = _readCompleteBookExportDocument(
      session,
      request: _activePreparationRequest!,
      documentId:
          _resourceBindings.firstOrNull?.documentId ??
          _activePlaybackDocumentId ??
          _document.displayDocument.documentId,
      isCurrent: () => session.current && isCurrent(),
      onProgress: onProgress,
    );
    session.exportDocumentWork = work;
    try {
      return await work;
    } finally {
      session.exportDocumentWork = null;
    }
  }

  Future<ReaderDocument> _readCompleteBookExportDocument(
    _ReaderAudioBook session, {
    required DocumentPreparationRequest request,
    required String documentId,
    required bool Function() isCurrent,
    required void Function(RadocPackageProgress) onProgress,
  }) async {
    void requireCurrent() {
      if (!isCurrent()) throw const PlanningCancelled();
    }

    final reader = RadocAudioPackage();
    final ranges = <DocumentPreparationPublication>[];
    final choices = <Map<String, String>>[];
    final openedBook = session.book;
    final manifest = openedBook.manifest;
    final count = manifest.preparedRanges.length;
    late ReaderDocument document;
    try {
      onProgress(
        const RadocPackageProgress(
          stage: 'Checking audio book index',
          completed: 0,
          total: null,
          unit: 'ranges',
        ),
      );
      final handle = await reader.open(
        File(openedBook.packagePath),
        isCurrent: isCurrent,
      );
      requireCurrent();
      if (handle.manifestDigest != openedBook.manifestDigest) {
        throw const FormatException('Audio book changed while reading.');
      }
      for (var index = 0; index < count; index++) {
        onProgress(
          RadocPackageProgress(
            stage: 'Reading prepared range ${index + 1} of $count',
            completed: index,
            total: count,
            unit: 'ranges',
          ),
        );
        final file = await reader.materializeMember(
          handle,
          manifest.preparedRanges[index].member,
          isCurrent: isCurrent,
        );
        final restored = await _readBookRangeFile(file.path);
        requireCurrent();
        final previous = ranges.lastOrNull?.range;
        ranges.add(
          _preparedBookRange(
            manifest,
            request,
            index + 1,
            restored.document,
            sourceStart: previous?.sourceEnd ?? 0,
            segmentStart: previous?.segmentEnd ?? 0,
          ),
        );
        choices.add(restored.userVoiceAssignments);
      }
      onProgress(
        RadocPackageProgress(
          stage: 'Combining prepared text ranges',
          completed: count,
          total: null,
          unit: 'ranges',
        ),
      );
      requireCurrent();
      document = await _combineBookExportRanges(ranges, documentId);
    } finally {
      await reader.dispose();
    }
    requireCurrent();
    // Apply imported choices in range order, exactly as when reading a book.
    // The store gives this session's explicit local choices and Resets priority.
    for (var index = 0; index < ranges.length; index++) {
      _characters.migrateLegacy({manifest.documentId: choices[index]});
      _characters.restoreDocument(
        manifest.documentId,
        ranges[index].fragment.characterCastRegistry,
      );
    }
    return document;
  }

  DocumentPreparationPublication _preparedBookRange(
    RadocAudioManifest manifest,
    DocumentPreparationRequest request,
    int sequence,
    ReaderDocument document, {
    int sourceStart = 0,
    int segmentStart = 0,
  }) {
    final descriptor = manifest.preparedRanges[sequence - 1];
    if (document.wordCount != descriptor.endWord - descriptor.startWord) {
      throw const FormatException(
        'Prepared audio book range has incorrect word coverage.',
      );
    }
    return DocumentPreparationPublication(
      request: request,
      sequence: sequence,
      range: PreparedDocumentRange(
        sourceStart: sourceStart,
        sourceEnd: sourceStart + document.speakableText.length,
        sourceLocator: descriptor.sourceLocator,
        continuesParagraph: descriptor.continuesParagraph,
        continuesWord: descriptor.continuesWord,
        wordStart: descriptor.startWord,
        wordEnd: descriptor.endWord,
        segmentStart: segmentStart,
        segmentEnd: segmentStart + document.speechDocument.segments.length,
      ),
      fragment: document,
      coverage: const {
        PreparationStage.normalization,
        PreparationStage.mapping,
        PreparationStage.analysis,
        PreparationStage.pronunciation,
      },
      progress: const [],
      isLast:
          manifest.preparationComplete &&
          sequence == manifest.preparedRanges.length,
    );
  }

  /// Match only effective choices used by this scene. An unrelated Character
  /// edit cannot invalidate this scene. Native resource identities remain in
  /// dependencies; replay itself does not need the corresponding model.
  bool _bookSceneMatches(
    _ReaderAudioBook book,
    RadocAudioScene scene,
    _BookSceneSource source,
  ) {
    final intent =
        (scene.provenance['intent'] as Map?) ?? book.book.manifest.intent;
    if (_selectedTtsEngineId != book.engineAtOpen &&
        intent['engineId'] != _selectedTtsEngineId) {
      return false;
    }
    if (intent['rate'] != null &&
        (intent['rate'] as num).toDouble() != currentSpeed) {
      return false;
    }
    if (intent['multiVoice'] != null &&
        intent['multiVoice'] != _isMultiVoiceEnabled) {
      return false;
    }
    var turns =
        (scene.provenance['sceneTurns'] as List?) ??
        (scene.dependencies['sceneTurns'] as List?) ??
        const [];
    final raw = scene.dependencies['raw'] as Map?;
    if (turns.isEmpty && isDramaEngine(raw?['engineId'] as String? ?? '')) {
      turns = _legacyFishBookOwnership(scene, source);
    }
    if (turns.isEmpty &&
        intent['defaultVoiceId'] != null &&
        intent['defaultVoiceId'] != _selectedVoiceId) {
      return false;
    }
    final assignments = _characters.selections(_voicePreferenceDocumentId);
    for (final item in turns) {
      final turn = item as Map;
      final cast = turn['castId'] as String?;
      if (cast != null && assignments.containsKey(cast)) {
        if (assignments[cast] != turn['voice']) return false;
      } else if (intent['characterSelections'] is Map &&
          (intent['characterSelections'] as Map).containsKey(cast)) {
        return false;
      } else if (intent['defaultVoiceId'] != null &&
          intent['defaultVoiceId'] != _selectedVoiceId) {
        return false;
      }
    }
    return true;
  }

  /// Historical separate-turn Fish publications omitted turns from their raw
  /// dependencies, but retained the one actual resource in provenance. Recover
  /// only canonical ownership from the saved prepared source; never infer a
  /// speaker from prose, a current automatic choice or another Fish variant.
  /// The original dependency digest remains unchanged and is checked above.
  List<Map<String, Object?>> _legacyFishBookOwnership(
    RadocAudioScene scene,
    _BookSceneSource source,
  ) {
    const missing = FormatException(
      'This saved Fish passage lacks unambiguous voice ownership. '
      'Open the original document and prepare a new audio book.',
    );
    final raw = scene.dependencies['raw'] as Map;
    final capturedIntent = scene.provenance['intent'] as Map?;
    final engineId = raw['engineId'] as String;
    if (capturedIntent?['engineId'] != engineId ||
        !(raw['capabilityProfileId'] as String? ?? '').startsWith(
          '$engineId:',
        )) {
      throw missing;
    }
    final bindings = scene.provenance['bindings'] as List?;
    if (bindings == null || bindings.length != 1) throw missing;
    final binding = PreparedVoiceBinding.fromMap(bindings.single as Map);
    if (binding.engineVersion != raw['engineVersion'] ||
        binding.voiceId.isEmpty ||
        binding.voiceDigest.isEmpty ||
        binding.modelDigest.isEmpty) {
      throw missing;
    }
    var covered = scene.startWord;
    final result = <Map<String, Object?>>[];
    for (final prepared in source.ranges) {
      final document = prepared.fragment;
      if (binding.documentId != document.displayDocument.documentId) {
        throw missing;
      }
      final offset = prepared.range.wordStart;
      for (final range in document.documentVoiceAttribution.ranges) {
        final start = math.max(scene.startWord, range.startWordIndex + offset);
        final end = math.min(scene.endWord, range.endWordIndex + offset);
        if (start >= end) continue;
        if (start != covered) throw missing;
        result.add({
          'castId': capturedIntent?['multiVoice'] == false
              ? null
              : range.castId,
          'voice': binding.voiceId,
        });
        covered = end;
      }
    }
    if (covered != scene.endWord || result.isEmpty) throw missing;
    return result;
  }

  Future<_BookScene?> _findBookScene(
    _ReaderAudioBook session,
    int word,
    bool Function() current, {
    Future<void>? cancelled,
  }) async {
    final descriptor = session.book.manifest.scenes
        .where((s) => s.startWord <= word && word < s.endWord)
        .firstOrNull;
    final start = descriptor?.startWord ?? word;
    Future<_BookSceneSource?> matchingSource(RadocAudioScene scene) async {
      if (artifactIdentity(scene.dependencies) != scene.dependencyDigest) {
        return null;
      }
      final source = await _readBookSceneSource(
        session,
        scene.startWord,
        scene.endWord,
        current,
        cancelled: cancelled,
      );
      if (source == null ||
          !_bookSceneSourceMatches(scene, source) ||
          !_bookSceneMatches(session, scene, source)) {
        return null;
      }
      return source;
    }

    final repository = _renderedScenes;
    if (repository != null) {
      final reader = RenderedSceneRepository(repository.root);
      try {
        final saved = await reader.sceneStartingAt(
          session.book.manifest.sourceId,
          start,
          isCurrent: current,
          cancelled: cancelled,
        );
        if (saved != null) {
          final scene = _publishedScene(saved);
          final source = await matchingSource(scene);
          if (source != null) {
            return _BookScene(
              scene,
              audio: saved.audio,
              rawAudio: saved.rawAudio,
              source: source,
            );
          }
        }
      } on FormatException catch (error) {
        // The generated cache is disposable. A portable member or a new
        // bounded render can recover this passage independently.
        _logDiagnostic('Generated scene cache read failed', error: error);
      } finally {
        await reader.dispose();
      }
    }
    if (descriptor == null) return null;
    final source = await matchingSource(descriptor);
    return source == null ? null : _BookScene(descriptor, source: source);
  }

  Future<_BookSceneSource?> _readBookSceneSource(
    _ReaderAudioBook book,
    int startWord,
    int endWord,
    bool Function() current, {
    Future<void>? cancelled,
  }) async {
    final descriptors = book.book.manifest.preparedRanges;
    final first = descriptors.indexWhere(
      (r) => r.startWord <= startWord && startWord < r.endWord,
    );
    if (first < 0 || endWord <= startWord) return null;
    var nextWord = startWord;
    var count = 0;
    for (var index = first; nextWord < endWord; index++) {
      if (index >= descriptors.length) return null;
      final descriptor = descriptors[index];
      if (index != first &&
          (descriptor.startWord != nextWord || descriptor.continuesWord)) {
        return null;
      }
      if (++count > ReaderController.preparedRangeCapacity) {
        throw const FormatException(
          'Saved scene exceeds prepared range limit.',
        );
      }
      nextWord = descriptor.endWord;
    }
    Future<_BookSceneSource> read([
      void Function(RadocPackageProgress)? report,
    ]) async {
      final ranges = <DocumentPreparationPublication>[];
      for (var index = first; index < first + count; index++) {
        if (!current()) throw const PlanningCancelled();
        report?.call(
          RadocPackageProgress(
            stage: 'Reading checked prepared text',
            completed: ranges.length,
            total: count,
            unit: 'ranges',
          ),
        );
        final range = await readPreparedRange(index + 1, cancelled: cancelled);
        if (!current() || range == null) throw const PlanningCancelled();
        ranges.add(range);
      }
      report?.call(
        RadocPackageProgress(
          stage: 'Prepared text read',
          completed: ranges.length,
          total: count,
          unit: 'ranges',
        ),
      );
      return _BookSceneSource(ranges, startWord, endWord);
    }

    final resident = _preparedRanges.where(
      (range) => first < range.sequence && range.sequence <= first + count,
    );
    return count > 1 && resident.length < count
        ? _trackBookOperation(_documentRevision, 'Read saved scene text', read)
        : read();
  }

  bool _bookSceneSourceMatches(RadocAudioScene scene, _BookSceneSource source) {
    // Native scenes join complete prepared segments with spaces. The prepared
    // surface retains paragraph breaks; compare that same textual projection,
    // while directions below retain their independent semantic identity.
    final sceneText = scene.provenance['text'] as String?;
    if (sceneText == null || _joinedBookSource(sceneText) != source.text) {
      return false;
    }
    final raw = scene.dependencies['raw'] as Map?;
    final directions = raw?['canonicalDirections'];
    return directions == null ||
        artifactIdentity(directions) == artifactIdentity(source.directions);
  }

  void _activateBookSceneRange(DocumentPreparationPublication range, int word) {
    if (!identical(_activePreparedRange, range)) {
      _resetFollowerProgressSynchronization();
      _spokenSelection = const SpokenSelection.none();
    }
    _document = range.fragment;
    _activePreparedRange = range;
    _currentWordIndex = word - range.range.wordStart;
    _utteranceStartOffset = 0;
    _mergeDiscoveredCast(
      range.fragment.characterCastRegistry,
      document: range.fragment,
    );
  }

  TtsProgressUpdate _mapCrossRangeBookProgress(TtsProgressUpdate update) {
    final active = _audioBook?.activeSceneSource;
    final word = update.wordStartIndex;
    if (active == null ||
        active.intent != _playbackIntent ||
        active.sceneId != update.chunkId ||
        word == null) {
      return update;
    }
    final range = active.source.rangeForWord(word);
    if (range == null) return update;
    if (!identical(_activePreparedRange, range)) {
      _activateBookSceneRange(range, word);
    }
    final local = word - range.range.wordStart;
    final span = range.fragment.wordSpans[local];
    // Rendered offsets describe the contiguous scene text. Display lookup
    // uses the active member's own segment IDs and character offsets instead.
    return TtsProgressUpdate(
      sceneTurns: update.sceneTurns,
      startOffset: span.start,
      endOffset: span.end,
      word: update.word,
      documentId: update.documentId,
      chunkId: update.chunkId,
      segmentId: range.fragment.segmentForWordIndex(local)?.segmentId,
      wordStartIndex: word,
      wordEndIndex: update.wordEndIndex,
      elapsedInChunk: update.elapsedInChunk,
      chunkAudioDuration: update.chunkAudioDuration,
      voiceId: update.voiceId,
      rate: update.rate,
      routeId: update.routeId,
      castId: update.castId,
      dialogueSpanId: update.dialogueSpanId,
    );
  }

  /// One missing native scene uses the existing export owner. It commits raw
  /// and finalized output before the rendered player admits it; the next
  /// scene is resolved afresh, so valid following audio never enters inference.
  Future<_BookRenderStream> _beginRenderBookScene(
    _ReaderAudioBook session,
    int word,
    bool Function() current, {
    Future<void>? cancelled,
    _BookScene? previous,
    bool prepareAhead = false,
    int? resumeWord,
  }) async {
    if (!prepareAhead) {
      _audioGapWord = resumeWord ?? word;
      _statusMessage = 'This passage needs audio. Preparing its speech model…';
      _notifyAudioBookChanged();
    }
    if (!_synthesisInitialized) {
      await Future.any<void>([
        _retryInitialization(isCurrent: current),
        cancelled ?? _playbackCancellation.future,
      ]);
    }
    if (!current()) throw const PlanningCancelled();
    if (_startupError != null) {
      throw StateError('This passage needs rendering: $_startupError');
    }
    final engine = _ttsEngine;
    if (engine is! AudioExportCapable) {
      throw StateError('The selected engine cannot render this audio book.');
    }
    final manifest = session.book.manifest;
    final index = manifest.preparedRanges.indexWhere(
      (r) => r.startWord <= word && word < r.endWord,
    );
    if (index < 0) throw StateError('No prepared text for this passage.');
    final range = await readPreparedRange(index + 1);
    if (!current() || range == null) throw const PlanningCancelled();
    final original = manifest.scenes
        .where((s) => s.startWord <= word && word < s.endWord)
        .firstOrNull;
    final following = manifest.scenes
        .where((s) => s.startWord > word && s.startWord < range.range.wordEnd)
        .firstOrNull;
    final sceneSource = await _readBookSceneSource(
      session,
      original?.startWord ?? word,
      original?.endWord ?? following?.startWord ?? range.range.wordEnd,
      current,
      cancelled: cancelled ?? _playbackCancellation.future,
    );
    if (sceneSource == null) {
      throw StateError('Saved scene has incompatible prepared source ranges.');
    }
    final document = await sceneSource.planningDocument(manifest.documentId);
    if (!current()) throw const PlanningCancelled();
    await _awaitChapterAnalysis(
      document,
      current: current,
      cancelled: cancelled,
    );
    final offset = sceneSource.ranges.first.range.wordStart;
    final start = sceneSource.startWord - offset;
    final end = sceneSource.endWord - offset;
    final base = _planningContext(fromStart: true, document: document);
    if (base == null) throw StateError('Choose a voice before rendering.');
    final source = base.realization;
    final bounded = _bookSpeechPrefix(source.speechDocument, end);
    final segment = document.segmentForWordIndex(start);
    if (segment == null) {
      throw StateError('Prepared scene has no source segment.');
    }
    final context = SpeechPlanningContext(
      engineVersion: base.engineVersion,
      routes: base.routes,
      fishSceneBoundaries: base.fishSceneBoundaries,
      realization: VoiceSessionRealizationInput(
        speechDocument: bounded,
        baseAnnotations: source.baseAnnotations,
        basePronunciationArtifacts: source.basePronunciationArtifacts,
        startSegmentId: segment.segmentId,
        voiceId: source.voiceId,
        engineId: source.engineId,
        rate: source.rate,
        narrationState: source.narrationState,
        selectedProfile: source.selectedProfile,
        mergedPronunciationResources: source.mergedPronunciationResources,
        enabledActiveRuleModules: source.enabledActiveRuleModules,
      ),
    );
    session.cancelRender();
    await session.renderWork?.catchError((Object _, StackTrace _) {});
    if (!current()) throw const PlanningCancelled();
    final cancellation = Completer<void>();
    session.renderCancellation = cancellation;
    final stream = _BookRenderStream(cancellation);
    session.renderStream = stream;
    if (cancelled != null) {
      unawaited(
        cancelled.then((_) {
          if (!cancellation.isCompleted) cancellation.complete();
        }),
      );
    }
    bool renderCurrent() => current() && !cancellation.isCompleted;
    final planner = SpeechPlanningSupervisor();
    unawaited(cancellation.future.then((_) => planner.cancel()));
    final previousTrailing =
        previous?.trailingMicros ??
        previous?.scene.provenance['trailingSilenceMicros'] as int?;
    Future<void> produce() async {
      Directory? staging;
      TransientRenderedScene? transient;
      _BookScene? finished;
      Object? failure;
      StackTrace? failureStack;
      try {
        final window = await planner.plan(context, maxChunks: 1);
        if (!renderCurrent()) throw const PlanningCancelled();
        if (window.plan.chunks.isEmpty) throw StateError('No planned scene.');
        final chunk = window.plan.chunks.single;
        // Native scene boundaries are whole prepared segments. Refuse an
        // incompatible historical partition instead of synthesizing past it.
        if (chunk.startWordIndex != start ||
            chunk.endWordIndex > end ||
            (sceneSource.ranges.length > 1 && chunk.endWordIndex != end)) {
          throw StateError('Saved scene boundaries need renewed preparation.');
        }
        staging = await Directory.systemTemp.createTemp('radoc-scene-render-');
        await (engine as AudioExportCapable).exportAudio(
          TtsExportRequest(
            text: document.speakableText,
            outputPath: p.join(staging.path, 'scene.wav'),
            documentId: manifest.documentId,
            documentTitle: document.title,
            sourceDescription: document.sourceDescription,
            sessionId: 'book_${_playbackIntent}_$word',
            normalizationVersion: bounded.normalizationVersion,
            chunkPlan: ChunkPlan(planId: window.plan.planId, chunks: [chunk]),
            speechDocument: bounded,
            ttsArtifactSet: window.realization.ttsArtifactSet,
            planningContext: context,
            sourceWordOffset: offset,
            assignmentRevision: voiceAssignmentState.requestedRevision,
            isCurrent: renderCurrent,
            cancelled: cancellation.future,
            predecessorRawArtifactIdentity:
                previous?.scene.provenance['rawArtifactIdentity'] as String?,
            predecessorTrailingSilence: previousTrailing == null
                ? null
                : Duration(microseconds: previousTrailing),
            onPlayablePacket: (packet) async {
              if (!renderCurrent()) throw const PlanningCancelled();
              if (!prepareAhead) stream.add(packet);
            },
            onRenderedScene: _renderedSceneWriter(
              document: document,
              sourceWordOffset: offset,
              fallback: (
                directory: staging,
                accept: (scene) => transient = scene,
              ),
            ),
          ),
        );
        if (!renderCurrent()) throw const PlanningCancelled();
        if (transient case final rendered?) {
          final descriptor = _publishedScene(rendered);
          final source = _BookSceneSource(
            sceneSource.ranges,
            descriptor.startWord,
            descriptor.endWord,
          );
          if (source.startWord != chunk.startWordIndex + offset ||
              source.endWord != chunk.endWordIndex + offset ||
              !_bookSceneSourceMatches(descriptor, source) ||
              !_bookSceneMatches(session, descriptor, source)) {
            throw const FormatException(
              'Rendered scene does not match source.',
            );
          }
          finished = _BookScene(
            descriptor,
            source: source,
            transient: rendered,
          );
          session.transientRenderStages.add(staging);
          staging = null;
        } else {
          finished = await _findBookScene(
            session,
            word,
            renderCurrent,
            cancelled: cancellation.future,
          );
        }
        if (finished == null) {
          throw StateError('Rendered scene was not committed.');
        }
        if (!prepareAhead) {
          _audioGapWord = null;
          _statusMessage = null;
          _notifyAudioBookChanged();
        }
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      } finally {
        try {
          await planner.shutdown();
          if (staging != null) await staging.delete(recursive: true);
        } catch (error, stack) {
          failure ??= error;
          failureStack ??= stack;
        } finally {
          if (identical(session.renderCancellation, cancellation)) {
            session.renderCancellation = null;
          }
        }
      }
      if (failure != null) {
        stream.fail(failure, failureStack!);
      } else {
        stream.complete(finished!);
      }
    }

    final work = produce();
    session.renderWork = work;
    unawaited(work);
    return stream;
  }

  Future<bool> _startAudioBookPlayback(
    _ReaderAudioBook session,
    int playbackIntent,
  ) async {
    final revision = _documentRevision;
    final playbackCancelled = _playbackCancellation.future;
    // Keep initialization and any first missing-scene render on the user's
    // original Play clock. Readiness is not a new measurement start.
    _playbackRequestedAt ??= DateTime.now();
    bool current() =>
        session.current &&
        !_disposed &&
        revision == _documentRevision &&
        playbackIntent == _playbackIntent &&
        _resumeAfterPreparation;
    final manifest = session.book.manifest;
    var word =
        _audioGapWord ??
        (_currentWordIndex + (_activePreparedRange?.range.wordStart ?? 0));
    if (_playbackEndedAtDocumentEnd || word >= manifest.totalWords) word = 0;
    final firstScene = await _findBookScene(
      session,
      word,
      current,
      cancelled: playbackCancelled,
    );
    final bufferSynthesizedOpening = firstScene == null;
    _BookRenderStream? rendering;
    _BookPlaybackPart? firstPart;
    if (!current()) return true;
    const openingScope = 'Buffer opening audio';
    final lastOpening = _operations.currentInLane(
      '${OperationOwnerKind.readingStage.name}:${PreparationStage.synthesis.name}:$openingScope',
    );
    if (lastOpening != null) _operations.clearFailure(lastOpening);
    if (firstScene == null) {
      final publishedEngine = _demandedBookEngine(session);
      if (publishedEngine != null) {
        // Engine replacement advances intent. Requeue exactly this user's Play
        // after its owned replacement; a later Pause/open/selection wins.
        final oldEngine = _ttsEngine;
        await _setTtsEngineId(publishedEngine, preserveBookPlay: true);
        final expectedIntent =
            playbackIntent + (identical(oldEngine, _ttsEngine) ? 0 : 1);
        if (session.current &&
            !_disposed &&
            revision == _documentRevision &&
            _playbackIntent == expectedIntent &&
            _resumeAfterPreparation &&
            _selectedTtsEngineId == publishedEngine) {
          session.engineAtOpen = publishedEngine;
          _playbackStartPending = true;
        }
        return true;
      }
      rendering = await _beginRenderBookScene(
        session,
        word,
        current,
        previous: session.demandedPredecessor?.word == word
            ? session.demandedPredecessor?.scene
            : null,
      );
      session.demandedPredecessor = null;
      firstPart = await rendering.take();
      if (firstPart == null) throw StateError('Rendering produced no audio.');
      if (!current()) return true;
    }
    firstPart ??= _BookPlaybackPart.complete(firstScene!);
    final engine = _ttsEngine;
    if (engine is! RenderedAudioPlaybackCapable) {
      throw StateError('The selected player cannot open published audio.');
    }
    _audioGapWord = null;
    _statusMessage = null;
    _activePlaybackDocumentId = manifest.documentId;
    _activePlaybackIntent = playbackIntent;
    _acknowledgedPlaybackIntent = null;
    _playbackState = ReaderPlaybackPrimaryState.bufferingFirstChunk;
    _playbackEndedAtDocumentEnd = false;
    var sequence = 0;
    var wordEnd = firstPart.endWord;
    _BookScene? previousScene;
    ({String id, int word})? activeScene;
    late TtsRenderedAudioContinuation continuation;
    ({int word, Future<_BookScene> scene, Completer<void> cancel})? lookahead;
    ReadingStageTicket? openingBuffer;
    var openingMillis = 0;
    var openingAdmitted = false;
    int? openingGap;
    unawaited(
      playbackCancelled.then<void>((_) {
        lookahead?.cancel.complete();
        final ticket = openingBuffer;
        if (ticket == null || openingAdmitted) return;
        final failed =
            _playbackIntent == playbackIntent + 1 &&
            _playbackState == ReaderPlaybackPrimaryState.failed;
        publishReadingStage(
          ticket,
          PreparationProgress(
            stage: PreparationStage.synthesis,
            state: failed
                ? PreparationWorkState.failed
                : PreparationWorkState.cancelled,
            completed: openingMillis,
            unit: 'ms of audio',
            error: failed ? _statusMessage : null,
          ),
        );
      }),
    );

    void reportOpeningBuffer(Duration buffered, Duration? target) {
      if (!current()) return;
      final ticket = openingBuffer ??= beginReadingStage(
        PreparationStage.synthesis,
        producerId: 'book-opening-buffer',
        scope: openingScope,
      );
      openingMillis = buffered.inMilliseconds;
      publishReadingStage(
        ticket,
        PreparationProgress(
          stage: PreparationStage.synthesis,
          state: target == null
              ? PreparationWorkState.waiting
              : PreparationWorkState.working,
          completed: openingMillis,
          total: target?.inMilliseconds,
          unit: 'ms of audio',
          waitingReason: target == null
              ? 'Preparing the audio player…'
              : 'Buffering opening audio…',
        ),
      );
    }

    void acknowledgePlayback(RenderedAudioPlaybackAcknowledgment ack) {
      if (!current() ||
          ack.documentId != manifest.documentId ||
          ack.manifestIdentity != session.book.manifestDigest ||
          ack.intentRevision != playbackIntent) {
        return;
      }
      _acknowledgedPlaybackIntent = playbackIntent;
      if (openingGap != null && _audioGapWord == word) {
        _audioGapWord = openingGap;
      }
      if (openingBuffer case final ticket? when !openingAdmitted) {
        openingAdmitted = true;
        publishReadingStage(
          ticket,
          PreparationProgress(
            stage: PreparationStage.synthesis,
            state: PreparationWorkState.complete,
            completed: openingMillis,
            total: openingMillis,
            unit: 'ms of audio',
          ),
        );
      }
    }

    void prepareUpcomingGap() {
      final previous = previousScene;
      if (previous == null ||
          lookahead != null ||
          rendering != null ||
          _demandedBookEngine(session) != null ||
          !isDramaEngine(_selectedTtsEngineId) ||
          !current()) {
        return;
      }
      final gap = _upcomingBookGap(manifest, previous);
      if (gap == null) return;
      final cancel = Completer<void>();
      bool gapCurrent() => current() && !cancel.isCompleted;

      Future<_BookScene> prepare() async {
        // Reuse a valid rendering from an earlier play of the same package.
        final saved = await _findBookScene(
          session,
          gap.word,
          gapCurrent,
          cancelled: cancel.future,
        );
        if (!gapCurrent()) throw const PlanningCancelled();
        if (saved != null) return saved;
        final ticket = beginReadingStage(
          PreparationStage.synthesis,
          producerId: 'book-gap-lookahead',
          scope: 'Prepare upcoming passage',
        );
        var settled = false;
        void report(PreparationWorkState state, {String? error}) {
          if (settled) return;
          settled = state != PreparationWorkState.working;
          publishReadingStage(
            ticket,
            PreparationProgress(
              stage: PreparationStage.synthesis,
              state: state,
              completed: state == PreparationWorkState.complete ? 1 : 0,
              total: 1,
              unit: 'scenes',
              error: error,
            ),
          );
        }

        report(PreparationWorkState.working);
        unawaited(
          cancel.future.then((_) => report(PreparationWorkState.cancelled)),
        );
        try {
          final stream = await _beginRenderBookScene(
            session,
            gap.word,
            gapCurrent,
            cancelled: cancel.future,
            previous: gap.previous,
            prepareAhead: true,
          );
          final scene = await stream.result;
          if (!gapCurrent()) throw const PlanningCancelled();
          report(PreparationWorkState.complete);
          return scene;
        } catch (error) {
          if (!gapCurrent() || error is PlanningCancelled) {
            report(PreparationWorkState.cancelled);
          } else {
            report(PreparationWorkState.failed, error: '$error');
          }
          rethrow;
        }
      }

      final scene = prepare();
      // The consumer reports failure at this anchor if the intent survives.
      unawaited(scene.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
      lookahead = (word: gap.word, scene: scene, cancel: cancel);
    }

    int resumeWordForGap(int gapWord) {
      if (bufferSynthesizedOpening &&
          _acknowledgedPlaybackIntent != playbackIntent) {
        openingGap = gapWord;
        return word;
      }
      return gapWord;
    }

    void activate(String sceneId, _BookSceneSource source) {
      final identity = (id: sceneId, word: source.startWord);
      if (!current() || activeScene == identity) return;
      activeScene = identity;
      session.activeSceneSource = source.ranges.length == 1
          ? null
          : (sceneId: sceneId, intent: playbackIntent, source: source);
      _activateBookSceneRange(source.ranges.first, source.startWord);
      _notifyAudioBookChanged();
    }

    Future<TtsRenderedAudioRequest> request(
      _BookPlaybackPart part,
      int i,
    ) async {
      final bufferOpening = i == 0 && bufferSynthesizedOpening;
      if (part.packet case final packet?) {
        final source = await _readBookSceneSource(
          session,
          packet.startWordIndex,
          packet.endWordIndex,
          current,
          cancelled: playbackCancelled,
        );
        if (source == null || _joinedBookSource(packet.text) != source.text) {
          throw const FormatException('Packet scene does not match source.');
        }
        return TtsRenderedAudioRequest(
          documentId: manifest.documentId,
          manifestIdentity: session.book.manifestDigest,
          intentRevision: playbackIntent,
          sceneId: packet.sceneId,
          text: packet.text,
          startWordIndex: packet.startWordIndex,
          endWordIndex: packet.endWordIndex,
          sourceEndWordIndex: manifest.totalWords,
          startOffset: packet.startOffset,
          sceneTurns: packet.sceneTurns,
          audioPath: packet.packet.audioPath,
          audioPacket: packet.packet,
          sceneCompletion: packet.sceneCompletion,
          bufferSynthesizedOpening: bufferOpening,
          onOpeningBufferProgress: bufferOpening ? reportOpeningBuffer : null,
          boundaryClass: packet.boundaryClass,
          isInitialScene: packet.isInitialScene,
          previousTrailingSilence: packet.previousTrailingSilence,
          format: TtsRenderedAudioFormat(
            sampleRate: packet.packet.sampleRate,
            channels: packet.packet.channels,
            bitsPerSample: packet.packet.bitsPerSample,
          ),
          duration: packet.packet.duration,
          rangeSequence: i,
          isCurrent: current,
          continuation: continuation,
          onPlaybackReady: acknowledgePlayback,
          onRangeActive: () => activate(packet.sceneId, source),
        );
      }
      final value = part.scene!;
      final scene = value.scene;
      final source = value.source!;
      final evidence = scene.provenance;
      final text =
          evidence['text'] as String? ?? scene.dependencies['text'] as String?;
      if (text == null) {
        throw const FormatException('Audio scene is missing source text.');
      }
      final resolvedAudio = await _resolveBookAudio(
        session,
        value,
        previousScene,
        current,
      );
      final file = File(resolvedAudio.path);
      previousScene = _BookScene(
        value.scene,
        trailingMicros: resolvedAudio.trailingMicros,
      );
      if (!current()) throw const PlanningCancelled();
      final turnMaps = (evidence['sceneTurns'] as List?) ?? const [];
      return TtsRenderedAudioRequest(
        documentId: manifest.documentId,
        manifestIdentity: session.book.manifestDigest,
        intentRevision: playbackIntent,
        sceneId: scene.sceneId,
        text: text,
        startWordIndex: scene.startWord,
        endWordIndex: scene.endWord,
        sourceEndWordIndex: manifest.totalWords,
        startOffset: evidence['startOffset'] as int? ?? source.startOffset,
        sceneTurns: turnMaps
            .map(
              (t) =>
                  NativeSpeechTurn.fromMap(Map<String, dynamic>.from(t as Map)),
            )
            .toList(),
        audioPath: file.path,
        format: TtsRenderedAudioFormat(
          sampleRate: scene.sampleRate,
          channels: scene.channels,
          bitsPerSample: 16,
        ),
        duration: resolvedAudio.duration,
        bufferSynthesizedOpening: bufferOpening,
        onOpeningBufferProgress: bufferOpening ? reportOpeningBuffer : null,
        rangeSequence: i,
        isCurrent: current,
        continuation: continuation,
        onPlaybackReady: acknowledgePlayback,
        onRangeActive: () => activate(scene.sceneId, source),
      );
    }

    Future<TtsRenderedAudioRequest?> nextScene(
      int previous,
      Future<void> cancelled, [
      Future<void> Function()? awaitConsumed,
    ]) async {
      if (previous != sequence) {
        throw StateError('Out-of-order audio scene demand.');
      }
      var canceled = false;
      unawaited(
        cancelled.then((_) {
          canceled = true;
        }),
      );
      if (rendering case final active?) {
        final nextPacket = await active.take();
        if (canceled || !current()) throw const PlanningCancelled();
        if (nextPacket != null) {
          final result = await request(nextPacket, sequence + 1);
          if (canceled || !current()) throw const PlanningCancelled();
          ++sequence;
          return result;
        }
        previousScene = await active.result;
        wordEnd = previousScene!.scene.endWord;
        rendering = null;
      }
      if (wordEnd == manifest.totalWords && manifest.preparationComplete) {
        return null;
      }
      final next = await _findBookScene(
        session,
        wordEnd,
        () => !canceled && current(),
        cancelled: cancelled,
      );
      _BookPlaybackPart part;
      final prepared = lookahead;
      if (prepared != null && prepared.word == wordEnd) {
        if (next == null) _audioGapWord = resumeWordForGap(wordEnd);
        final scene = await Future.any<_BookScene?>([
          prepared.scene,
          cancelled.then((_) => null),
        ]);
        if (scene == null || canceled || !current()) {
          throw const PlanningCancelled();
        }
        lookahead = null;
        _audioGapWord = null;
        part = _BookPlaybackPart.complete(scene);
      } else if (next == null) {
        if (canceled || !current()) throw const PlanningCancelled();
        // A formerly valid predecessor may have been edited. Its actual
        // demand has priority and owns the sole render slot.
        prepared?.cancel.complete();
        lookahead = null;
        if (_demandedBookEngine(session) != null) {
          if (awaitConsumed == null) {
            throw StateError(
              'The player must confirm consumed audio before an engine handoff.',
            );
          }
          await Future.any<void>([
            awaitConsumed(),
            cancelled.then((_) => throw const PlanningCancelled()),
          ]);
          if (canceled || !current()) throw const PlanningCancelled();
          // The old player's consumer must settle before engine shutdown
          // joins it. Retire this continuation, then let the existing Play
          // driver perform the same fenced handoff as an opening gap.
          _audioGapWord = wordEnd;
          session.demandedPredecessor = (word: wordEnd, scene: previousScene);
          ++_playbackIntent;
          _playbackStartPending = true;
          unawaited(_drivePlaybackStarts());
          throw const PlanningCancelled();
        }
        rendering = await _beginRenderBookScene(
          session,
          wordEnd,
          () => !canceled && current(),
          cancelled: cancelled,
          previous: previousScene,
          resumeWord: resumeWordForGap(wordEnd),
        );
        final first = await rendering!.take();
        if (first == null) throw StateError('Rendering produced no audio.');
        part = first;
      } else {
        part = _BookPlaybackPart.complete(next);
      }
      if (canceled || !current()) throw const PlanningCancelled();
      if (part.startWord != wordEnd) {
        _audioGapWord = resumeWordForGap(wordEnd);
        throw StateError(
          'Audio ends at word $wordEnd. Press Play to render the next passage with its speech model.',
        );
      }
      final result = await request(part, sequence + 1);
      if (canceled || !current()) throw const PlanningCancelled();
      ++sequence;
      wordEnd = part.endWord;
      prepareUpcomingGap();
      return result;
    }

    continuation = TtsRenderedAudioContinuation(
      next: (previous, cancelled) => nextScene(previous, cancelled),
      nextWithConsumption: nextScene,
    );
    final first = await request(firstPart, 0);
    if (!current()) return true;
    prepareUpcomingGap();
    if (lookahead case final upcoming?) {
      // A short saved prefix may end before a cold render. Buffer just this
      // scene before starting and keep the original playback anchor.
      _statusMessage = 'Preparing audio for an upcoming passage…';
      _notifyAudioBookChanged();
      await Future.any<void>([
        upcoming.scene.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        playbackCancelled,
      ]);
      if (!current()) return true;
    }
    await (engine as RenderedAudioPlaybackCapable).playRendered(first);
    return true;
  }

  String? _demandedBookEngine(_ReaderAudioBook session) {
    final published = session.book.manifest.intent['engineId'] as String?;
    return published != null &&
            ReaderController._knownTtsEngineIds.contains(published) &&
            _selectedTtsEngineId == session.engineAtOpen &&
            _selectedTtsEngineId != published
        ? published
        : null;
  }
}

Future<({ReaderDocument document, Map<String, String> userVoiceAssignments})>
_readBookRangeFile(String path) => Isolate.run(
  () => decodeReaderDocumentWithPreferences(File(path).readAsStringSync()),
);

Future<ReaderDocument> _combineBookExportRanges(
  List<DocumentPreparationPublication> ranges,
  String documentId,
) => Isolate.run(
  () => const ReaderDocumentSerializationService().combinePreparedRanges(
    ranges,
    documentId: documentId,
  ),
);

Future<DocumentAnalysisRecord> _readBookAnalysisFile(String path) =>
    Isolate.run(
      () => DocumentAnalysisRecord.fromJson(
        jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>,
      ),
    );

class _BookScene {
  const _BookScene(
    this.scene, {
    this.audio,
    this.rawAudio,
    this.transient,
    this.trailingMicros,
    this.source,
  });
  final RadocAudioScene scene;
  final GeneratedSceneAudio? audio, rawAudio;
  final TransientRenderedScene? transient;
  final int? trailingMicros;
  final _BookSceneSource? source;
}

/// Verified members intersecting one scene, retaining each member's own
/// display coordinates and the scene's global source coordinates.
class _BookSceneSource {
  _BookSceneSource(this.ranges, this.startWord, this.endWord);
  final List<DocumentPreparationPublication> ranges;
  final int startWord, endWord;

  Future<ReaderDocument> planningDocument(String documentId) =>
      ranges.length == 1
      ? Future.value(ranges.single.fragment)
      : _combineBookSceneRanges(ranges, documentId);

  int get startOffset => ranges.first.fragment.charOffsetForWord(
    startWord - ranges.first.range.wordStart,
  );

  DocumentPreparationPublication? rangeForWord(int word) =>
      word < startWord || word >= endWord
      ? null
      : ranges
            .where((r) => r.range.wordStart <= word && word < r.range.wordEnd)
            .firstOrNull;

  String get text => _joinedBookSource(
    ranges
        .map((range) {
          final start = range.fragment.charOffsetForWord(
            math.max(0, startWord - range.range.wordStart),
          );
          final end = endWord >= range.range.wordEnd
              ? range.fragment.speakableText.length
              : range.fragment.charOffsetForWord(
                  endWord - range.range.wordStart,
                );
          return range.fragment.speakableText.substring(start, end);
        })
        .join(' '),
  );

  List<Map<String, Object?>> get directions => [
    for (final range in ranges)
      ..._canonicalSceneDirections(
        range.fragment,
        range.range.wordStart,
        startWord,
        endWord,
      ),
  ]..sort((a, b) => artifactIdentity(a).compareTo(artifactIdentity(b)));
}

Future<ReaderDocument> _combineBookSceneRanges(
  List<DocumentPreparationPublication> ranges,
  String documentId,
) => Isolate.run(
  () => const ReaderDocumentSerializationService().combineBookSceneRanges(
    ranges,
    documentId: documentId,
  ),
);

/// Inspect a bounded prefix of validated manifest metadata. The normal player
/// still checks each saved scene against its current source and voice intent.
({int word, _BookScene previous})? _upcomingBookGap(
  RadocAudioManifest manifest,
  _BookScene previous,
) {
  var word = previous.scene.endWord;
  final scenes = manifest.scenes;
  var low = 0;
  var high = scenes.length;
  while (low < high) {
    final middle = (low + high) ~/ 2;
    if (scenes[middle].startWord < word) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  if (low > 0 && scenes[low - 1].endWord > word) return null;
  const lookaheadScenes = 8;
  for (var offset = 0; offset < lookaheadScenes; offset++) {
    if (word >= manifest.preparedRanges.last.endWord) return null;
    final index = low + offset;
    if (index == scenes.length || scenes[index].startWord > word) {
      return (word: word, previous: previous);
    }
    previous = _BookScene(scenes[index]);
    word = previous.scene.endWord;
  }
  return null;
}

/// Playback metadata is either a committed scene or a packet from an owned
/// render. A packet never masquerades as a checksummed, complete package scene.
class _BookPlaybackPart {
  const _BookPlaybackPart.complete(this.scene) : packet = null;
  const _BookPlaybackPart.packet(this.packet) : scene = null;
  final _BookScene? scene;
  final TtsPlayableAudioPacket? packet;
  int get startWord => packet?.startWordIndex ?? scene!.scene.startWord;
  int get endWord => packet?.endWordIndex ?? scene!.scene.endWord;
}

/// One producer and one pull consumer. Dart's stream owns delivery/cancellation;
/// scene packet limits bound its queued metadata while the player is paused.
class _BookRenderStream {
  _BookRenderStream(this.cancellation) {
    _iterator = StreamIterator(_events.stream);
    unawaited(cancellation.future.then((_) => cancelConsumer()));
    // A replacement can abandon the result before it fails. Its stream/current
    // consumer still receives the error, without an unobserved future error.
    unawaited(
      _result.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
  }
  final Completer<void> cancellation;
  final _events = StreamController<_BookPlaybackPart>();
  late final StreamIterator<_BookPlaybackPart> _iterator;
  final _result = Completer<_BookScene>();
  int _packets = 0;
  bool _ended = false;
  Future<_BookScene> get result => _result.future;

  void add(TtsPlayableAudioPacket packet) {
    if (_ended || cancellation.isCompleted) throw const PlanningCancelled();
    if (++_packets > SpeechAudioPacket.maxPackets) {
      throw StateError('Native scene packet buffer limit exceeded.');
    }
    _events.add(_BookPlaybackPart.packet(packet));
  }

  void complete(_BookScene scene) {
    if (_ended) return;
    if (cancellation.isCompleted) {
      fail(const PlanningCancelled(), StackTrace.current);
      return;
    }
    _ended = true;
    _result.complete(scene);
    // A valid cache hit/legacy export can complete without producing packets.
    if (_packets == 0) _events.add(_BookPlaybackPart.complete(scene));
    unawaited(_events.close());
  }

  void fail(Object error, StackTrace stack) {
    if (_ended) return;
    _ended = true;
    _result.completeError(error, stack);
    if (!cancellation.isCompleted) _events.addError(error, stack);
    unawaited(_events.close());
  }

  Future<_BookPlaybackPart?> take() async {
    if (cancellation.isCompleted) throw const PlanningCancelled();
    final hasNext = await Future.any([
      _iterator.moveNext(),
      cancellation.future.then((_) => false),
    ]);
    if (cancellation.isCompleted) throw const PlanningCancelled();
    return hasNext ? _iterator.current : null;
  }

  Future<void> cancelConsumer() => _iterator.cancel();
}

String _joinedBookSource(String text) =>
    text.replaceAll(RegExp(r'\s+'), ' ').trim();

RadocAudioScene _publishedScene(RenderedSceneEvidence s) => RadocAudioScene(
  sceneId: s.sceneId,
  startWord: s.startWordIndex,
  endWord: s.endWordIndex,
  audioMember: 'audio/${s.sceneId}-${s.dependencyDigest}.wav',
  rawAudioMember: s.hasRawAudio ? 'raw/${s.rawDependencyDigest}.wav' : null,
  dependencyDigest: s.dependencyDigest,
  dependencies: s.dependencies,
  provenance: {
    ...s.provenance,
    'intent': s.intent,
    'text': s.text,
    'startOffset': s.startOffset,
    'sceneTurns': s.sceneTurns.map((t) => t.toMap()).toList(),
  },
  sampleRate: s.sampleRate,
  channels: s.channels,
  frameCount: s.frameCount,
);

class _BookAudio {
  const _BookAudio(this.path, this.duration, {this.trailingMicros});
  final String path;
  final Duration duration;
  final int? trailingMicros;
}

extension ReaderAudioBookBoundaries on ReaderController {
  Future<File> _materializeBookMember(
    _ReaderAudioBook session,
    String member,
    bool Function() current,
  ) => _trackBookOperation<File>(
    _documentRevision,
    'Read audio book member',
    (report) => session.package.materializeMember(
      session.book,
      member,
      isCurrent: current,
      onProgress: report,
    ),
  );

  Future<File> _materializeGeneratedBookAudio(
    _ReaderAudioBook session,
    GeneratedSceneAudio asset,
    bool Function() current,
  ) => _trackBookOperation<File>(
    _documentRevision,
    'Decode saved scene',
    (report) => session.package.materializeGeneratedSceneAudio(
      session.book,
      asset,
      isCurrent: current,
      onProgress: report,
    ),
  );

  Future<_BookAudio> _resolveBookAudio(
    _ReaderAudioBook session,
    _BookScene value,
    _BookScene? previous,
    bool Function() current,
  ) async {
    final scene = value.scene;
    final previousRaw =
        previous?.scene.provenance['rawArtifactIdentity'] as String?;
    final capturedPrevious =
        scene.provenance['predecessorRawArtifactIdentity'] as String?;
    final changedPredecessor =
        previous != null &&
        previousRaw != null &&
        previousRaw != capturedPrevious;
    if (!changedPredecessor) {
      final file = await _resolveBookWav(
        session,
        scene.audioMember,
        value.audio,
        value.transient?.audioPath,
        current,
      );
      return _BookAudio(
        file.path,
        Duration(
          microseconds: (scene.frameCount * 1000000 / scene.sampleRate).round(),
        ),
        trailingMicros: scene.provenance['trailingSilenceMicros'] as int?,
      );
    }
    final rawMember = scene.rawAudioMember;
    final boundary = scene.provenance['boundaryClass'] as String?;
    final trailing =
        previous.trailingMicros ??
        previous.scene.provenance['trailingSilenceMicros'] as int?;
    if (rawMember == null || boundary == null || trailing == null) {
      throw StateError(
        'The preceding scene changed, but this book lacks raw boundary evidence. Render this passage again.',
      );
    }
    final rawFile = await _resolveBookWav(
      session,
      rawMember,
      value.rawAudio,
      value.transient?.rawAudioPath,
      current,
    );
    if (!current()) throw const PlanningCancelled();
    // Existing native-rate boundary policy owns DSP. A single bounded scene
    // worker drains before package cleanup; Pause invalidates admission at once.
    final work = _correctBookBoundary(
      rawFile.path,
      scene.sceneId,
      boundary,
      trailing,
      previousRaw,
    );
    session.boundaryWork = work;
    final audio = await work;
    if (!current()) throw const PlanningCancelled();
    final raw = scene.dependencies['raw'] as Map?;
    final bindings = scene.provenance['bindings'] as List?;
    if (raw == null || bindings == null) {
      throw const FormatException('Missing reusable scene dependencies.');
    }
    final source = value.source!;
    final document = await source.planningDocument(
      session.book.manifest.documentId,
    );
    if (!current()) throw const PlanningCancelled();
    final cancelled = Completer<void>();
    await _renderedSceneWriter(
      document: document,
      sourceWordOffset: source.ranges.first.range.wordStart,
      preservedIntent: Map<String, dynamic>.from(
        _capturedBookSceneIntent(scene, session.book.manifest.intent) ??
            session.book.manifest.intent,
      ),
    )(
      TtsFinalizedAudioScene(
        documentId: session.book.manifest.documentId,
        generationId: 'book-boundary',
        sceneId: scene.sceneId,
        text: scene.provenance['text'] as String,
        engineSpeakText: raw['engineSpeakText'] as String,
        startWordIndex: scene.startWord,
        endWordIndex: scene.endWord,
        startOffset: scene.provenance['startOffset'] as int,
        sceneTurns: (scene.provenance['sceneTurns'] as List)
            .map(
              (t) =>
                  NativeSpeechTurn.fromMap(Map<String, dynamic>.from(t as Map)),
            )
            .toList(),
        preparedBindings: bindings
            .map((b) => PreparedVoiceBinding.fromMap(b as Map))
            .toList(),
        audioPath: audio.path,
        duration: audio.duration,
        engineId: raw['engineId'] as String,
        engineVersion: raw['engineVersion'] as String,
        normalizationVersion: raw['normalizationVersion'] as String,
        capabilityProfileId: raw['capabilityProfileId'] as String,
        synthesisIdentity: raw['synthesisIdentity'] as String,
        translationSignature: raw['translationSignature'] as String,
        synthesisRate: (raw['synthesisRate'] as num).toDouble(),
        assignmentRevision: voiceAssignmentState.requestedRevision,
        cancelled: cancelled.future,
        isCurrent: current,
        rawAudioPath: rawFile.path,
        rawArtifactIdentity: scene.provenance['rawArtifactIdentity'] as String?,
        predecessorRawArtifactIdentity: previousRaw,
        boundaryPolicyVersion: SynthesisBoundaryPolicy.version,
        boundaryClass: boundary,
        trailingSilenceMicros: audio.trailingMicros,
      ),
    );
    return audio;
  }

  Future<File> _resolveBookWav(
    _ReaderAudioBook session,
    String member,
    GeneratedSceneAudio? generated,
    String? transient,
    bool Function() current,
  ) async {
    if (transient != null) return File(transient);
    if (generated != null) {
      return _materializeGeneratedBookAudio(session, generated, current);
    }
    return _materializeBookMember(session, member, current);
  }
}

Future<_BookAudio> _correctBookBoundary(
  String rawPath,
  String sceneId,
  String boundary,
  int previousTrailing,
  String? previousRaw,
) => Isolate.run(() {
  final outcome = const SynthesisBoundaryPolicy().correctWavFileSync(
    chunkId: sceneId,
    wavFilePath: rawPath,
    boundaryClass: BreakClass.values.byName(boundary),
    isInitialChunk: false,
    isResumedChunk: false,
    previousTrailingSilence: Duration(microseconds: previousTrailing),
    previousArtifactIdentity: previousRaw,
  );
  final path = outcome.audioPath ?? rawPath;
  final format = AudioArtifactStore.validateWav(File(path).readAsBytesSync());
  return _BookAudio(
    path,
    Duration(
      microseconds: (format.frames * 1000000 / format.sampleRate).round(),
    ),
    trailingMicros: outcome.trailingSilenceAfter.inMicroseconds,
  );
});

List<Map<String, Object?>> _canonicalSceneDirections(
  ReaderDocument document,
  int offset,
  int startWord,
  int endWord,
) {
  final starts = <String, int>{};
  var word = offset;
  for (final segment in document.speechDocument.segments) {
    starts[segment.segmentId] = word;
    word += segment.wordCount;
  }
  final result = <Map<String, Object?>>[];
  for (final annotation in document.baseSpeechAnnotations.annotations) {
    if (annotation.deliveryIntent == null &&
        annotation.inflectionIntent == null) {
      continue;
    }
    final segmentStart = starts[annotation.segmentId];
    if (segmentStart == null) continue;
    final start = segmentStart + annotation.startWord;
    final end = segmentStart + annotation.endWord;
    if (start < endWord && end > startWord) {
      result.add({
        'startWord': start,
        'endWord': end,
        'source': annotation.source.name,
        'confidence': annotation.confidence,
        'delivery': annotation.deliveryIntent?.name,
        'inflection': annotation.inflectionIntent?.name,
      });
    }
  }
  result.sort((a, b) => artifactIdentity(a).compareTo(artifactIdentity(b)));
  return result;
}

// Keep prefix ordinals/word coordinates intact while preventing the planner
// from admitting an unaffected following scene. Runs on an already bounded
// prepared range; synthesis and realization remain worker-owned.
SpeechDocument _bookSpeechPrefix(SpeechDocument source, int endWord) {
  var count = 0;
  final segments = <SpeechSegment>[];
  for (final segment in source.segments) {
    if (count >= endWord) break;
    if (count + segment.wordCount > endWord) {
      throw StateError("Saved scene ends inside a prepared segment.");
    }
    segments.add(segment);
    count += segment.wordCount;
  }
  if (count != endWord) {
    throw StateError('Saved scene exceeds prepared source.');
  }
  return SpeechDocument(
    documentId: source.documentId,
    sourceType: source.sourceType,
    languageTag: source.languageTag,
    segments: List.unmodifiable(segments),
    segmentIndexById: {
      for (var i = 0; i < segments.length; i++) segments[i].segmentId: i,
    },
    totalWordCount: count,
    normalizationVersion: source.normalizationVersion,
  );
}
