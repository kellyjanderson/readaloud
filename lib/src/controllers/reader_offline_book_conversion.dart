part of 'reader_controller.dart';

/// One file-backed conversion in a dedicated headless controller. The reader's
/// import and range admission still own preparation. This caller grants demand
/// explicitly through EOF, then calls the existing export and package owners.
extension ReaderOfflineBookConversion on ReaderController {
  Future<File> convertOfflineBook({
    required File input,
    required File output,
    required Directory workDirectory,
    required Future<void> cancelled,
    required void Function(String) report,
    String? voiceId,
    double? speechRate,
  }) async {
    var active = true;
    var stopped = false;
    var preparationActive = false;
    Future<void>? preparationCancellation;
    unawaited(
      cancelled.then((_) {
        if (!active) return;
        stopped = true;
        if (preparationActive) {
          preparationCancellation = cancelDocumentPreparation();
        }
      }),
    );
    void requireCurrent() {
      if (stopped || _disposed) throw const PlanningCancelled();
    }

    Directory? renderStage;
    var verifiedCheckpointRanges = 0;
    void reportVerification() {
      final progress = _preparationProgress[PreparationStage.persistence];
      if (!preparationActive ||
          progress?.scope != 'checkpoint verification' ||
          progress!.completed <= verifiedCheckpointRanges) {
        return;
      }
      verifiedCheckpointRanges = progress.completed;
      report('Verified $verifiedCheckpointRanges checkpoint ranges.');
    }

    addListener(reportVerification);
    try {
      await requirePreservedDocumentExportPath(
        output.path,
        sourcePath: input.path,
        checkpointRoot: workDirectory.path,
      );
      requireCurrent();
      final previousRevision = _documentRevision;
      preparationActive = true;
      report('Preparing text ranges. Total unknown.');
      await importOpenedUris([input.absolute.uri]);
      requireCurrent();
      if (_documentRevision == previousRevision ||
          _preparedDocumentRevision != _documentRevision) {
        throw StateError(
          statusMessage ?? 'Could not open the source document.',
        );
      }
      if (_audioBook?.book.manifest.preparationComplete == false) {
        throw StateError('The source audio book has incomplete text coverage.');
      }
      final revision = _documentRevision;
      var ranges = 0;
      var verified = 0;
      while (_activePreparationRequest != null) {
        final range = await readPreparedRange(ranges + 1, cancelled: cancelled);
        requireCurrent();
        _requireRevision(revision);
        if (range == null) break;
        ranges++;
        if (range.progress.any((entry) => entry.scope == 'cache')) verified++;
        report('Text ranges $ranges. Reused $verified.');
        releasePreparedRange(ranges);
      }
      if (!hasCompleteDocumentSnapshot || !isPreparationComplete) {
        throw StateError('Text preparation did not reach verified EOF.');
      }
      preparationActive = false;
      report('Text EOF. Prepared $preparedWordCount words.');
      if (voiceId != null) {
        if (!voices.any((voice) => voice.id == voiceId)) {
          throw StateError('Voice not found: $voiceId');
        }
        await selectVoiceById(voiceId);
      }
      if (speechRate != null) {
        await setVoiceSpeed(speechRate.clamp(0.7, 1.4).toDouble());
      }
      requireCurrent();
      if (characterAnalysis.enabled && isDramaEngine(_engineId())) {
        report('Waiting for required chapter analysis and rendering.');
      } else {
        report('New provider analysis is disabled for this conversion.');
      }

      final scenes = <RenderedSceneEvidence>[];
      renderStage = await workDirectory.createTemp('render-');
      requireCurrent();
      void acceptScene(RenderedSceneEvidence scene) {
        scenes.add(scene);
        report('Verified rendered scenes ${scenes.length}. Total unknown.');
      }

      final result = await _exportAudioToPath(
        p.join(renderStage.path, 'staged.wav'),
        cancelled: cancelled,
        onCommittedScene: acceptScene,
        transientScenes: (directory: renderStage, accept: acceptScene),
      );
      requireCurrent();
      _requireRevision(revision);
      if (result == null) {
        throw StateError(statusMessage ?? 'Offline rendering failed.');
      }
      var previousProgress = '';
      final published = await _exportAudioBookToPath(
        output.path,
        revision,
        force: true,
        completedRendering: scenes,
        conversionIsCurrent: () => !stopped,
        onAnalysisMembers: (count) => report('Analysis members $count.'),
        onConversionProgress: (progress) {
          final message = progress.total == null
              ? 'Publishing ${progress.stage}. Waiting.'
              : 'Publishing ${progress.stage}. '
                    '${progress.completed}/${progress.total} ${progress.unit}.';
          if (message == previousProgress) return;
          previousProgress = message;
          report(message);
        },
      );
      if (published == null) {
        throw StateError('Complete audio book publication returned no output.');
      }
      report(
        'Rendering covers all prepared words. Published ${published.path}.',
      );
      return published;
    } finally {
      active = false;
      removeListener(reportVerification);
      try {
        await preparationCancellation;
      } finally {
        await renderStage?.delete(recursive: true);
      }
    }
  }

  /// The command owns this controller, so it can drain native resources before
  /// releasing its exclusive work-directory lock and retiring the controller.
  Future<void> shutdownOfflineBookConversion() async {
    try {
      await shutdownPreparation();
    } finally {
      if (_ttsEngine case final ResourcePreparationCapable engine) {
        await engine.shutdownResources();
      }
    }
  }
}
