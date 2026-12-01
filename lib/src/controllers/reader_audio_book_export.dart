part of 'reader_controller.dart';

extension ReaderAudioBookPersistence on ReaderController {
  /// Copy only verified, still-matching complete book audio. The ordinary
  /// synthesis export handles gaps, stale derivatives and incompatible PCM.
  Future<TtsExportResult?> _tryExportResolvedAudioBook(
    _ReaderAudioBook session,
    String outputPath, {
    required String title,
    required String voiceId,
    required double rate,
    required AudioExportFormat format,
    required bool Function() current,
    required void Function(RadocPackageProgress) onProgress,
    required FlacExportProgress? onFlacProgress,
  }) async {
    final manifest = session.book.manifest;
    if (!manifest.renderingComplete ||
        manifest.scenes.isEmpty ||
        voiceAssignmentState.hasPending) {
      return null;
    }
    final first = manifest.scenes.first;
    final raw = first.dependencies['raw'] as Map?;
    final engineId = raw?['engineId'];
    final engineVersion = raw?['engineVersion'];
    final normalizationVersion = raw?['normalizationVersion'];
    if (engineId is! String ||
        engineId.isEmpty ||
        engineVersion is! String ||
        engineVersion.isEmpty ||
        normalizationVersion is! String ||
        normalizationVersion.isEmpty) {
      return null;
    }
    void requireCurrent() {
      if (!current()) throw const PlanningCancelled();
    }

    final reader = RadocAudioPackage();
    final assembler = ExportedAudioAssembler(
      onProgress: (progress) {
        // The request-specific callback reports encoding and verification
        // separately, with the frame counts known to the worker.
        if (format == AudioExportFormat.flac &&
            progress.stage != 'ready' &&
            progress.stage != 'copying') {
          return;
        }
        onProgress(
          RadocPackageProgress(
            stage: switch (progress.stage) {
              'copying' => 'Copying placed audio',
              'staged' => 'Publishing WAV and metadata',
              _ => 'Preparing audio assembly',
            },
            completed:
                progress.completedChunks ??
                (progress.stage == 'staged' ? manifest.scenes.length : 0),
            total: null,
            unit: 'scenes',
          ),
        );
      },
    );
    try {
      onProgress(
        const RadocPackageProgress(
          stage: 'Checking saved audio',
          completed: 0,
          total: null,
          unit: 'scenes',
        ),
      );
      final handle = await reader.open(
        File(session.book.packagePath),
        isCurrent: current,
      );
      requireCurrent();
      if (handle.manifestDigest != session.book.manifestDigest) {
        throw const FormatException('Audio book changed while reading.');
      }
      final chunks = <ExportedAudioChunk>[];
      var frame = 0;
      String? previousRaw;
      for (final archived in manifest.scenes) {
        final matched = await _findBookScene(
          session,
          archived.startWord,
          current,
        );
        requireCurrent();
        if (matched == null) return null;
        final scene = matched.scene;
        final raw = scene.dependencies['raw'] as Map?;
        final provenance = scene.provenance;
        final identity = provenance['rawArtifactIdentity'];
        // A local replacement can supply exact WAV frames only if its span,
        // format and complete predecessor chain still match this rendition.
        if (scene.startWord != archived.startWord ||
            scene.endWord != archived.endWord ||
            scene.frameCount <= 0 ||
            scene.sampleRate != first.sampleRate ||
            scene.channels != first.channels ||
            raw?['engineId'] != engineId ||
            raw?['engineVersion'] != engineVersion ||
            raw?['normalizationVersion'] != normalizationVersion ||
            raw?['synthesisRate'] != rate ||
            provenance['boundaryPolicyVersion'] !=
                SynthesisBoundaryPolicy.version ||
            scene.dependencies['boundaryPolicyVersion'] !=
                SynthesisBoundaryPolicy.version ||
            identity is! String ||
            identity.isEmpty ||
            provenance['predecessorRawArtifactIdentity'] != previousRaw ||
            scene.dependencies['predecessorRawArtifactIdentity'] !=
                previousRaw) {
          return null;
        }
        previousRaw = identity;
        final file = switch (matched.audio) {
          final GeneratedSceneAudio asset =>
            await reader.materializeGeneratedSceneAudio(
              handle,
              asset,
              isCurrent: current,
              onProgress: onProgress,
            ),
          null => await reader.materializeMember(
            handle,
            scene.audioMember,
            isCurrent: current,
          ),
        };
        requireCurrent();
        final turns = (scene.provenance['sceneTurns'] as List?) ?? const [];
        final end = frame + scene.frameCount;
        chunks.add(
          ExportedAudioChunk(
            chunkId: scene.sceneId,
            cacheKey: scene.dependencyDigest,
            audioPath: file.path,
            duration: Duration(
              microseconds: (scene.frameCount * 1000000 / scene.sampleRate)
                  .round(),
            ),
            segmentIds: const [],
            startWordIndex: scene.startWord,
            endWordIndex: scene.endWord,
            voiceId: voiceId,
            sceneTurns: [
              for (final turn in turns)
                NativeSpeechTurn.fromMap(
                  Map<String, dynamic>.from(turn as Map),
                ),
            ],
            placements: [
              AudioPlacement.asset(
                output: AudioFrameInterval(
                  start: frame,
                  end: end,
                  sampleRate: scene.sampleRate,
                ),
                asset: AudioAssetSlice(
                  assetId: scene.sceneId,
                  frames: AudioFrameInterval(
                    start: 0,
                    end: scene.frameCount,
                    sampleRate: scene.sampleRate,
                  ),
                ),
              ),
            ],
          ),
        );
        frame = end;
        onProgress(
          RadocPackageProgress(
            stage: 'Checking saved audio',
            completed: chunks.length,
            total: null,
            unit: 'scenes',
          ),
        );
      }
      requireCurrent();
      return await assembler.assemble(
        ExportedAudioAssemblyRequest(
          outputPath: outputPath,
          format: format,
          engineId: engineId,
          engineVersion: engineVersion,
          documentId: manifest.documentId,
          documentTitle: title,
          sourceDescription: 'Saved audio book',
          voiceId: voiceId,
          rate: rate,
          normalizationVersion: normalizationVersion,
          chunks: chunks,
        ),
        isCurrent: current,
        onFlacProgress: onFlacProgress,
      );
    } on ExportAssemblyCancelled {
      throw const PlanningCancelled();
    } finally {
      try {
        await assembler.shutdown();
      } finally {
        await reader.dispose();
      }
    }
  }

  /// Playback and export each await one callback on their own producer tail:
  /// one can publish while the other waits. Keep cancellable waiting outside
  /// Lock's non-removable queue so retired callers detach without queued I/O.
  Future<void> _admitRenderedScene(
    TtsFinalizedAudioScene scene, {
    required bool Function() isCurrent,
    required Future<void> Function() publish,
  }) async {
    if (!isCurrent()) return;
    while (_renderedScenePublicationLock.locked) {
      final previous = _renderedScenePublication!;
      final ready = await Future.any([
        previous.then((_) => true),
        scene.cancelled.then((_) => false),
      ]);
      if (!ready || !isCurrent()) return;
    }
    if (!isCurrent()) return;
    final completed = Completer<void>();
    _renderedScenePublication = completed.future;
    try {
      // No await separates the unlocked check from lock acquisition on the
      // controller isolate. The maintained lock owns active work, never waits.
      await _renderedScenePublicationLock.synchronized(publish);
    } finally {
      // Failure belongs to this producer; another caller waits only for drain.
      completed.complete();
    }
  }

  Future<void> _ensureSceneRepository() async {
    if (_renderedScenes != null) return;
    try {
      final support = await getApplicationSupportDirectory();
      if (!_disposed) {
        _renderedScenes ??= RenderedSceneRepository(
          Directory(p.join(support.path, 'rendered-scenes')),
        );
      }
    } on MissingPluginException {
      // Platform-free tests inject their store. Real application builds provide
      // path_provider; a failed durable publication is still an actionable error.
    }
  }

  Map<String, dynamic> _bookIntent() => {
    'defaultVoiceId': _selectedVoiceId,
    'multiVoice': _isMultiVoiceEnabled,
    'rate': currentSpeed,
    'engineId': _engineId(),
    'voices': [
      for (final v in _voices)
        {
          'id': v.id,
          'label': v.label,
          'locale': v.locale,
          'gender': v.gender?.name,
        },
    ],
    'characterSelections': Map<String, String>.of(
      _characters.selections(_voicePreferenceDocumentId),
    ),
  };

  Map<String, dynamic> _bookPublicationIntent(_ReaderAudioBook? imported) {
    final intent = _bookIntent();
    if (imported == null) return intent;
    if (imported.publicationEngineOverride case final engine?) {
      intent['engineId'] = engine;
    } else {
      final published = imported.book.manifest.intent;
      if (published['engineId'] case final String engine
          when engine.isNotEmpty) {
        final catalogue = published['voices'] as List?;
        if (intent['engineId'] != engine) {
          // A different offline player cannot supply this engine's profiles.
          intent['voices'] = catalogue ?? const [];
        } else if (catalogue != null) {
          // Existing scenes share these exact descriptions. Loading a model
          // may refresh display metadata while rendering just one passage.
          // Its new scene captures that catalogue independently.
          final publishedIds = {
            for (final voice in catalogue.cast<Map>()) voice['id'],
          };
          final selectedIds = {
            intent['defaultVoiceId'],
            ...(intent['characterSelections'] as Map<String, String>).values,
          };
          intent['voices'] = [
            ...catalogue,
            for (final voice in (intent['voices'] as List).cast<Map>())
              if (selectedIds.contains(voice['id']) &&
                  !publishedIds.contains(voice['id']))
                voice,
          ];
        }
        intent['engineId'] = engine;
      }
    }
    return intent;
  }

  Future<void> Function(TtsFinalizedAudioScene) _renderedSceneWriter({
    ReaderDocument? document,
    int? sourceWordOffset,
    Map<String, dynamic>? preservedIntent,
    bool Function()? isCurrent,
    void Function(StoredRenderedScene)? onPersisted,
    ({Directory directory, void Function(TransientRenderedScene) accept})?
    fallback,
  }) {
    final capturedDocument = document ?? _document;
    final capturedOffset =
        sourceWordOffset ?? _activePreparedRange?.range.wordStart ?? 0;
    final source =
        _activeSourceRevision ??
        _document.normalizedImportResult.sourceFingerprint;
    final intent = Map<String, dynamic>.from(preservedIntent ?? _bookIntent());
    final revision = _documentRevision;
    final epoch = _engineEpoch;
    return (scene) {
      bool current() =>
          !_disposed &&
          epoch == _engineEpoch &&
          revision == _documentRevision &&
          scene.isCurrent() &&
          (isCurrent?.call() ?? true);
      return _admitRenderedScene(
        scene,
        isCurrent: current,
        publish: () async {
          var repository = _renderedScenes;
          if (repository == null) {
            try {
              final support = await getApplicationSupportDirectory();
              if (!current()) {
                return;
              }
              repository = _renderedScenes ??= RenderedSceneRepository(
                Directory(p.join(support.path, 'rendered-scenes')),
              );
            } on MissingPluginException {
              // Platform-free legacy fakes have no support directory. Native app
              // persistence failures propagate through the engine's error boundary.
              if (!kDebugMode) rethrow;
              return;
            }
          }
          final ticket = beginReadingStage(
            PreparationStage.persistence,
            producerId: 'rendered-scene-store',
            scope: 'Saved scene output',
          );
          publishReadingStage(
            ticket,
            const PreparationProgress(
              stage: PreparationStage.persistence,
              state: PreparationWorkState.working,
              completed: 0,
              total: 1,
              unit: 'scenes',
            ),
          );
          try {
            final saved = await repository.publish(
              isCurrent == null
                  ? scene
                  : _sceneWithPublicationOwner(scene, current),
              sourceId: source,
              fallback: fallback,
              intent: {
                ...intent,
                'canonicalDirections': _canonicalSceneDirections(
                  capturedDocument,
                  capturedOffset,
                  scene.startWordIndex,
                  scene.endWordIndex,
                ),
              },
            );
            if (saved != null) onPersisted?.call(saved);
            if (!current()) {
              return;
            }
            if (saved == null) {
              publishReadingStage(
                ticket,
                const PreparationProgress(
                  stage: PreparationStage.persistence,
                  state: PreparationWorkState.failed,
                  completed: 0,
                  total: 1,
                  unit: 'scenes',
                  error: 'This audio format cannot be cached as FLAC.',
                ),
              );
              return;
            }
            publishReadingStage(
              ticket,
              const PreparationProgress(
                stage: PreparationStage.persistence,
                state: PreparationWorkState.complete,
                completed: 1,
                total: 1,
                unit: 'scenes',
              ),
            );
          } catch (error) {
            if (!current()) {
              return;
            }
            publishReadingStage(
              ticket,
              PreparationProgress(
                stage: PreparationStage.persistence,
                state: PreparationWorkState.failed,
                completed: 0,
                total: 1,
                unit: 'scenes',
                error: '$error',
              ),
            );
            rethrow;
          }
        },
      );
    };
  }

  /// Explicit publishing enumerates committed ranges sequentially. PCM and
  /// prepared graph serialization stay on their existing worker paths. A book
  /// with no rendered output retains the legacy JSON export route.
  Future<File?> _exportAudioBookToPath(
    String outputPath,
    int revision, {
    bool force = false,
    void Function(ReadingStageTicket)? onOperation,
    List<RenderedSceneEvidence>? completedRendering,
    bool Function()? conversionIsCurrent,
    void Function(RadocPackageProgress)? onConversionProgress,
    void Function(int)? onAnalysisMembers,
  }) async {
    final imported = _audioBook;
    final intent = completedRendering == null
        ? _bookPublicationIntent(imported)
        : _bookIntent();
    final assignment = voiceAssignmentState.requestedRevision;
    final speed = currentSpeed;
    final epoch = _engineEpoch;
    bool current() =>
        !_disposed &&
        revision == _documentRevision &&
        assignment == voiceAssignmentState.requestedRevision &&
        speed == currentSpeed &&
        epoch == _engineEpoch &&
        conversionIsCurrent?.call() != false;
    void requireCurrent() {
      if (!current()) throw const PlanningCancelled();
    }

    final source =
        imported?.book.manifest.sourceId ??
        _activeSourceRevision ??
        _document.normalizedImportResult.sourceFingerprint;
    // A cold plain-document session may already have committed scenes from an
    // earlier run, without opening a v5 book or producing new audio this run.
    await _ensureSceneRepository();
    requireCurrent();
    var repository = _renderedScenes;
    // A separate read owner never competes with the serialized publication
    // callback. Both observe immutable, atomically committed generations.
    RenderedSceneRepository? reader;
    final stored = <StoredRenderedScene>[];
    if (repository != null) {
      reader = RenderedSceneRepository(repository.root);
      try {
        stored.addAll(await reader.scenesForSource(source, isCurrent: current));
      } finally {
        await reader.dispose();
      }
    }
    if (completedRendering != null) {
      final verified = {
        for (final scene in completedRendering)
          (scene.sceneId, scene.dependencyDigest),
      };
      stored.removeWhere(
        (scene) => !verified.contains((scene.sceneId, scene.dependencyDigest)),
      );
    }
    requireCurrent();
    if (!force && imported == null && stored.isEmpty) return null;
    return _trackBookOperation<File?>(revision, 'Save audio book', (
      report,
    ) async {
      final stage = await Directory.systemTemp.createTemp('radoc-publish-');
      final transport = RadocAudioPackage(
        createExportStage: Platform.isMacOS && completedRendering == null
            ? const RadocExportStaging().createStage
            : null,
        onProgress: (progress) {
          report(progress);
          onConversionProgress?.call(progress);
        },
      );
      RadocAudioBook? importedHandle;
      try {
        if (imported != null) {
          importedHandle = await transport.open(
            File(imported.book.packagePath),
            isCurrent: current,
          );
          if (importedHandle.manifestDigest != imported.book.manifestDigest) {
            throw const FormatException(
              'The source audio book changed. Reopen it before publishing.',
            );
          }
        }
        final members = <String, File>{};
        final generatedAudioMembers = <String, GeneratedSceneAudio>{};
        final ranges = <RadocPreparedRange>[];
        final count = _publicationSequence == 0 ? 1 : _publicationSequence;
        var totalWords = 0;
        for (var i = 1; i <= count; i++) {
          requireCurrent();
          final range = _publicationSequence == 0
              ? null
              : await readPreparedRange(i);
          requireCurrent();
          final document = range?.fragment ?? _document;
          _characters.restoreDocument(
            _voicePreferenceDocumentId,
            document.characterCastRegistry,
          );
          final selections = Map<String, String>.of(
            _characters.selections(_voicePreferenceDocumentId),
          );
          final start = range?.range.wordStart ?? 0;
          final end = range?.range.wordEnd ?? document.wordCount;
          if (start != totalWords) {
            throw const FormatException(
              'Prepared publishing ranges have a gap.',
            );
          }
          final member = 'prepared/$i.json';
          // Preserve each range's explicit choices. Later range Characters keep
          // their choices in their own range and the shared registry.
          final file = await const ReaderDocumentSerializationService()
              .writeToFile(
                document: document,
                outputPath: p.join(stage.path, '$i.json'),
                isCurrent: current,
                characters: _characters.registry(
                  _voicePreferenceDocumentId,
                  documentId: document.displayDocument.documentId,
                ),
                userVoiceAssignments: {
                  for (final entry in selections.entries)
                    if (document.characterCastRegistry.entries.any(
                          (c) => c.castId == entry.key,
                        ) ||
                        document.characterCastRegistry.castIdRedirects
                            .containsKey(entry.key))
                      entry.key: entry.value,
                },
              );
          members[member] = file;
          ranges.add(
            RadocPreparedRange(
              member: member,
              startWord: start,
              endWord: end,
              sourceLocator: range?.range.sourceLocator,
              continuesParagraph: range?.range.continuesParagraph ?? false,
              continuesWord: range?.range.continuesWord ?? false,
            ),
          );
          totalWords = end;
        }
        final scenes = <RadocAudioScene>[];
        // Old package scenes remain valid data even when changed intent makes
        // them temporarily unsuitable for playback. New versions replace only
        // overlapping native source spans; unrelated files retain exact bytes.
        if (importedHandle != null && completedRendering == null) {
          for (final scene in importedHandle.manifest.scenes) {
            if (stored.any(
              (s) =>
                  s.startWordIndex < scene.endWord &&
                  scene.startWord < s.endWordIndex,
            )) {
              continue;
            }
            members[scene.audioMember] = await transport.materializeMember(
              importedHandle,
              scene.audioMember,
              isCurrent: current,
            );
            if (scene.rawAudioMember case final raw?) {
              members[raw] = await transport.materializeMember(
                importedHandle,
                raw,
                isCurrent: current,
              );
            }
            scenes.add(
              _bookSceneForPublication(
                scene,
                intent,
                sourceBookIntent: importedHandle.manifest.intent,
              ),
            );
          }
        }
        for (final s in stored) {
          final scene = _publishedScene(s);
          generatedAudioMembers[scene.audioMember] = s.audio;
          if (s.rawAudio case final raw?) {
            generatedAudioMembers[scene.rawAudioMember!] = raw;
          }
          scenes.add(
            _bookSceneForPublication(
              scene,
              intent,
              sourceBookIntent: importedHandle?.manifest.intent,
            ),
          );
        }
        for (final s
            in completedRendering?.whereType<TransientRenderedScene>() ??
                const <TransientRenderedScene>[]) {
          final scene = _publishedScene(s);
          members[scene.audioMember] = File(s.audioPath);
          if (s.rawAudioPath case final raw?) {
            members[scene.rawAudioMember!] = File(raw);
          }
          scenes.add(_bookSceneForPublication(scene, intent));
        }
        scenes.sort((a, b) => a.startWord.compareTo(b.startWord));
        final analysis = <String>[];
        // Preserve already-published independent analysis members byte for byte.
        if (importedHandle != null) {
          for (final member in importedHandle.manifest.analysisMembers) {
            members[member] = await transport.materializeMember(
              importedHandle,
              member,
              isCurrent: current,
            );
            analysis.add(member);
          }
        }
        final analysisRepository = _preparation.repository?.analysis;
        if (analysisRepository != null) {
          final records = await analysisRepository.recordsForSource(source);
          for (final record in records) {
            final member = 'analysis/${record.key}.json';
            if (members.containsKey(member)) continue;
            final filePath = p.join(stage.path, '${record.key}.analysis.json');
            await _writeBookAnalysisFile(filePath, record);
            members[member] = File(filePath);
            analysis.add(member);
          }
        }
        requireCurrent();
        final manifest = RadocAudioManifest(
          documentId: sessionDocumentId,
          sourceId: source,
          preparationComplete:
              _preparationComplete || _hasCompleteDocumentSnapshot,
          totalWords: totalWords,
          preparedRanges: ranges,
          analysisMembers: analysis,
          scenes: scenes,
          intent: intent,
        );
        if (completedRendering != null &&
            (manifest.totalWords == 0 || !manifest.renderingComplete)) {
          throw const FormatException(
            'Offline conversion has uncovered rendered words. Retry to complete the audio book.',
          );
        }
        onAnalysisMembers?.call(analysis.length);
        await transport.export(
          destination: File(outputPath),
          manifest: manifest,
          members: members,
          generatedAudioMembers: generatedAudioMembers,
          isCurrent: current,
        );
        // Once the worker admits its atomic rename, later cancellation cannot
        // revoke that publication. Preserve the result for the offline owner.
        if (completedRendering == null) requireCurrent();
        if (current()) _statusMessage = 'Saved audio book to $outputPath.';
        return File(outputPath);
      } finally {
        await transport.dispose();
        await stage.delete(recursive: true);
      }
    }, onOperation: onOperation);
  }
}

RadocAudioScene _bookSceneForPublication(
  RadocAudioScene scene,
  Map<String, dynamic> bookIntent, {
  Map<String, dynamic>? sourceBookIntent,
}) {
  final captured = _capturedBookSceneIntent(scene, sourceBookIntent);
  if (captured == null) return scene;
  // Published VoiceProfiles are read only from manifest.intent. Keep their
  // identical descriptions once, rather than once per native scene. All
  // scene-specific intent and exact raw model/capability/binding dependencies
  // remain captured; a different engine or catalogue never shares this copy.
  final intent = Map<String, dynamic>.from(captured);
  if (_bookSceneSharesEngine(scene, captured, bookIntent) &&
      captured['voices'] is List &&
      bookIntent['voices'] is List &&
      jsonEncode(captured['voices']) == jsonEncode(bookIntent['voices'])) {
    intent.remove('voices');
  }
  if (jsonEncode(intent) == jsonEncode(scene.provenance['intent'])) {
    return scene;
  }
  return RadocAudioScene(
    sceneId: scene.sceneId,
    startWord: scene.startWord,
    endWord: scene.endWord,
    audioMember: scene.audioMember,
    rawAudioMember: scene.rawAudioMember,
    dependencyDigest: scene.dependencyDigest,
    dependencies: scene.dependencies,
    provenance: {...scene.provenance, 'intent': intent},
    sampleRate: scene.sampleRate,
    channels: scene.channels,
    frameCount: scene.frameCount,
  );
}

// A compacted scene shares only its original root's descriptive catalogue.
// Restore that copy before moving the scene to another root or committing a
// new boundary derivative. Never borrow catalogue metadata across engines.
Map<String, dynamic>? _capturedBookSceneIntent(
  RadocAudioScene scene,
  Map<String, dynamic>? bookIntent,
) {
  final captured = scene.provenance['intent'];
  if (captured is! Map) return null;
  final intent = Map<String, dynamic>.from(captured);
  if (!intent.containsKey('voices') &&
      bookIntent != null &&
      bookIntent['voices'] is List &&
      _bookSceneSharesEngine(scene, intent, bookIntent)) {
    intent['voices'] = bookIntent['voices'];
  }
  return intent;
}

bool _bookSceneSharesEngine(
  RadocAudioScene scene,
  Map captured,
  Map bookIntent,
) {
  final engine = captured['engineId'];
  final raw = scene.dependencies['raw'];
  return engine is String &&
      engine.isNotEmpty &&
      engine == bookIntent['engineId'] &&
      raw is Map &&
      raw['engineId'] == engine;
}

Future<void> _writeBookAnalysisFile(
  String path,
  DocumentAnalysisRecord record,
) => Isolate.run(
  () => File(path).writeAsStringSync(jsonEncode(record.toJson()), flush: true),
);

// Preserve the accepted engine evidence byte-for-byte while narrowing durable
// admission independently of the already-captured WAV export's lifetime.
TtsFinalizedAudioScene _sceneWithPublicationOwner(
  TtsFinalizedAudioScene scene,
  bool Function() isCurrent,
) => TtsFinalizedAudioScene(
  documentId: scene.documentId,
  generationId: scene.generationId,
  sceneId: scene.sceneId,
  text: scene.text,
  engineSpeakText: scene.engineSpeakText,
  startWordIndex: scene.startWordIndex,
  endWordIndex: scene.endWordIndex,
  startOffset: scene.startOffset,
  sceneTurns: scene.sceneTurns,
  preparedBindings: scene.preparedBindings,
  audioPath: scene.audioPath,
  duration: scene.duration,
  engineId: scene.engineId,
  engineVersion: scene.engineVersion,
  normalizationVersion: scene.normalizationVersion,
  capabilityProfileId: scene.capabilityProfileId,
  synthesisIdentity: scene.synthesisIdentity,
  translationSignature: scene.translationSignature,
  synthesisRate: scene.synthesisRate,
  assignmentRevision: scene.assignmentRevision,
  cancelled: scene.cancelled,
  isCurrent: isCurrent,
  rawAudioPath: scene.rawAudioPath,
  rawArtifactIdentity: scene.rawArtifactIdentity,
  predecessorRawArtifactIdentity: scene.predecessorRawArtifactIdentity,
  boundaryPolicyVersion: scene.boundaryPolicyVersion,
  boundaryClass: scene.boundaryClass,
  trailingSilenceMicros: scene.trailingSilenceMicros,
);
