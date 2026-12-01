import '../widgets/modernbooknlp_settings.dart';
import '../widgets/model_disk_capacity.dart';
import '../models/engine_session.dart';
import '../models/speech_engine_catalog.dart';
import '../models/speech_rate_capability.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controllers/reader_controller.dart';
import '../models/reader_appearance_mode.dart';
import '../models/reader_document.dart';
import '../models/voice_assignment_state.dart';
import '../services/tts_engine.dart';
import '../theme/read_aloud_theme.dart';
import '../widgets/document_surface.dart';
import '../widgets/range_document_surface.dart';
import '../widgets/preparation_status.dart';
import '../widgets/reading_focus_recenter_button.dart';
import '../widgets/voice_management_dialog.dart';
import 'open_source_notices_screen.dart';

enum _AppMenuAction {
  open,
  paste,
  sample,
  saveAudio,
  saveFlac,
  saveBook,
  readerOptions,
  settings,
  liveFeed,
  notices,
}

typedef _DesktopMenuInputs = ({
  TargetPlatform platform,
  bool isExporting,
  bool hasCompleteDocumentSnapshot,
  bool canExportAudio,
  bool canExportFlac,
  bool isLiveReadEnabled,
});

class ReadAloudScreen extends StatefulWidget {
  const ReadAloudScreen({
    super.key,
    this.initialInputPaths = const <String>[],
    this.controller,
  });

  final List<String> initialInputPaths;
  final ReaderController? controller;

  @override
  State<ReadAloudScreen> createState() => _ReadAloudScreenState();
}

class _ReadAloudScreenState extends State<ReadAloudScreen> {
  late final ReaderController _controller;
  late final ScrollController _ttsTraceScrollController;
  bool _isDraggingFiles = false;
  int _intakeIntent = 0;
  bool _noticesOpen = false;
  bool _saveDestinationOpen = false;
  _DesktopMenuInputs? _desktopMenuInputs;
  List<PlatformMenuItem>? _desktopMenus;

  @override
  void initState() {
    const MethodChannel('read_aloud/booknlp_lifecycle').setMethodCallHandler((
      call,
    ) async {
      if (call.method == 'shutdown') {
        await _controller.shutdownChapterAnalysis();
      }
    });
    super.initState();
    _controller = widget.controller ?? ReaderController();
    _ttsTraceScrollController = ScrollController();
    unawaited(_initializeController());
  }

  @override
  void dispose() {
    const MethodChannel(
      'read_aloud/booknlp_lifecycle',
    ).setMethodCallHandler(null);
    _ttsTraceScrollController.dispose();
    if (widget.controller == null) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final usesDesktopNativeMenus = _usesDesktopNativeMenus();
        final tokens = readAloudThemeTokens(context);
        final isBuffering = _controller.isBufferingPlayback;
        final pendingPlayback =
            isBuffering || _controller.hasPendingPlaybackIntent;
        final transportEnabled =
            _controller.document.wordCount > 0 ||
            _controller.isImporting ||
            pendingPlayback;
        final reader = _buildReader(context);

        final scaffold = Scaffold(
          appBar: usesDesktopNativeMenus
              ? null
              : AppBar(
                  backgroundColor: Colors.transparent,
                  surfaceTintColor: Colors.transparent,
                  title: const Text('Read Aloud'),
                  actions: [
                    PopupMenuButton<_AppMenuAction>(
                      key: const Key('reader-overflow-menu'),
                      tooltip: 'Reader menu',
                      onSelected: _handleAppMenuAction,
                      itemBuilder: _buildMobileOverflowMenuEntries,
                    ),
                  ],
                ),
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final bodyContent = reader;
                final intakeSurface = DropTarget(
                  onDragEntered: (_) => setState(() => _isDraggingFiles = true),
                  onDragExited: (_) => setState(() => _isDraggingFiles = false),
                  onDragDone: (detail) {
                    ++_intakeIntent;
                    setState(() => _isDraggingFiles = false);
                    _controller.importDroppedFiles(detail.files);
                  },
                  child: Stack(
                    children: [
                      Positioned.fill(child: bodyContent),
                      if (_isDraggingFiles)
                        const Positioned.fill(child: _DropOverlay()),
                    ],
                  ),
                );

                return Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                  child: Column(
                    children: [
                      PreparationStatus(
                        progress: _controller.preparationProgress.values,
                        operations: _controller.feedbackOperations,
                        onClearFailure: _controller.clearFeedbackFailure,
                        activityExpanded: _controller.activityExpanded,
                        onActivityExpandedChanged: (value) =>
                            unawaited(_controller.setActivityExpanded(value)),
                        isImporting: _controller.isPreparingDocument,
                        isInitializing: _controller.isInitializing,
                        isComplete: _controller.isPreparationComplete,
                        resourceProgress: _controller.speechResourceProgress,
                        startupError: _controller.startupError,
                        message:
                            _controller.isPreparingDocument || pendingPlayback
                            ? _controller.statusMessage
                            : null,
                        onCancel: _controller.isPreparingDocument
                            ? () => unawaited(
                                _controller.cancelDocumentPreparation(),
                              )
                            : null,
                        onRetry: _controller.canRetryDocumentPreparation
                            ? () => unawaited(
                                _controller.retryDocumentPreparation(),
                              )
                            : null,
                        onRetryStartup: () =>
                            unawaited(_controller.retryInitialization()),
                      ),
                      const SizedBox(height: 12),
                      Expanded(child: intakeSurface),
                    ],
                  ),
                );
              },
            ),
          ),
          bottomNavigationBar: Material(
            color: tokens.chromeSurface,
            elevation: 12,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildPrimaryVoiceSelector(context),
                    _buildAssignmentStatus(context),
                    const SizedBox(height: 8),
                    _SegmentedTransportCapsule(
                      isBuffering: pendingPlayback,
                      isPlaying: _controller.isPlaying,
                      enabled: transportEnabled,
                      onJumpBack: transportEnabled && !pendingPlayback
                          ? () => _controller.jumpBySeconds(-30)
                          : null,
                      onTogglePlayback: transportEnabled
                          ? _controller.togglePlayback
                          : null,
                      onJumpForward: transportEnabled && !pendingPlayback
                          ? () => _controller.jumpBySeconds(30)
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        final shell = usesDesktopNativeMenus
            ? PlatformMenuBar(menus: _buildDesktopMenus(), child: scaffold)
            : scaffold;

        return Title(
          title: _controller.windowTitle,
          color: Theme.of(context).colorScheme.primary,
          child: shell,
        );
      },
    );
  }

  Future<void> _initializeController() async {
    unawaited(_controller.initialize());
    await _controller.intakeReady;
    if (!mounted || _intakeIntent != 0) {
      return;
    }
    if (widget.initialInputPaths.isNotEmpty) {
      await _controller.importFilePaths(widget.initialInputPaths);
      if (mounted &&
          _intakeIntent == 0 &&
          _controller.document.type != ReaderDocumentType.sample) {
        await _controller.completeInitialIntake();
      }
    } else {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _intakeIntent != 0) {
        return;
      }
      // Passive restore displays the last document. Play can demand synthesis
      // if the user resumes it.
      await _controller.restoreLastOpenedDocument();
    }
  }

  bool _usesDesktopNativeMenus() {
    return !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  }

  List<PopupMenuEntry<_AppMenuAction>> _buildMobileOverflowMenuEntries(
    BuildContext context,
  ) {
    return <PopupMenuEntry<_AppMenuAction>>[
      const _OverflowMenuSectionLabel(label: 'Document'),
      const PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.open,
        child: Text('Open Document'),
      ),
      const PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.paste,
        child: Text('Paste Text'),
      ),
      const PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.sample,
        child: Text('Load Sample'),
      ),
      const PopupMenuDivider(),
      const _OverflowMenuSectionLabel(label: 'Output'),
      PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.saveBook,
        enabled:
            !_controller.isExporting && _controller.hasCompleteDocumentSnapshot,
        child: const Text('Save Audio Book'),
      ),
      PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.saveAudio,
        enabled: !_controller.isExporting && _controller.canExportAudio,
        child: Text(_controller.isExporting ? 'Saving Audio...' : 'Save Audio'),
      ),
      const PopupMenuDivider(),
      const _OverflowMenuSectionLabel(label: 'Live Input'),
      PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.liveFeed,
        child: Text(
          _controller.isLiveReadEnabled ? 'Stop Live Feed' : 'Live Feed',
        ),
      ),
      const PopupMenuDivider(),
      const _OverflowMenuSectionLabel(label: 'Settings'),
      const PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.settings,
        child: Text('Settings'),
      ),
      const PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.readerOptions,
        child: Text('Reader Options'),
      ),
      const PopupMenuDivider(),
      const _OverflowMenuSectionLabel(label: 'Help'),
      const PopupMenuItem<_AppMenuAction>(
        value: _AppMenuAction.notices,
        child: Text('Open Source Notices'),
      ),
    ];
  }

  List<PlatformMenuItem> _buildDesktopMenus() {
    final inputs = (
      platform: defaultTargetPlatform,
      isExporting: _controller.isExporting,
      hasCompleteDocumentSnapshot: _controller.hasCompleteDocumentSnapshot,
      canExportAudio: _controller.canExportAudio,
      canExportFlac: _controller.canExportFlac,
      isLiveReadEnabled: _controller.isLiveReadEnabled,
    );
    if (_desktopMenuInputs == inputs) {
      return _desktopMenus!;
    }

    // PlatformMenuBar compares descendant identities. Preserve them through
    // speech/download progress so AppKit only rebuilds when menu inputs change.
    final menus = <PlatformMenuItem>[
      PlatformMenu(
        label: 'Read Aloud',
        menus: _buildDesktopApplicationMenuItems(),
      ),
      PlatformMenu(label: 'File', menus: _buildDesktopFileMenuItems()),
      PlatformMenu(
        label: 'Help',
        menus: [
          PlatformMenuItem(
            label: 'Open Source Notices',
            onSelected: () =>
                unawaited(_handleAppMenuAction(_AppMenuAction.notices)),
          ),
        ],
      ),
    ];
    _desktopMenuInputs = inputs;
    return _desktopMenus = menus;
  }

  List<PlatformMenuItem> _buildDesktopApplicationMenuItems() {
    final items = <PlatformMenuItem>[
      if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.about))
        const PlatformProvidedMenuItem(
          type: PlatformProvidedMenuItemType.about,
        ),
      PlatformMenuItemGroup(
        members: <PlatformMenuItem>[
          PlatformMenuItem(
            label: 'Settings...',
            onSelected: () {
              unawaited(_handleAppMenuAction(_AppMenuAction.settings));
            },
          ),
          PlatformMenuItem(
            label: 'Reader Options...',
            shortcut: SingleActivator(LogicalKeyboardKey.comma, meta: true),
            onSelected: () {
              unawaited(_handleAppMenuAction(_AppMenuAction.readerOptions));
            },
          ),
        ],
      ),
    ];

    if (PlatformProvidedMenuItem.hasMenu(
      PlatformProvidedMenuItemType.servicesSubmenu,
    )) {
      items.add(
        const PlatformProvidedMenuItem(
          type: PlatformProvidedMenuItemType.servicesSubmenu,
        ),
      );
    }

    final windowItems = <PlatformMenuItem>[
      if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.hide))
        const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
      if (PlatformProvidedMenuItem.hasMenu(
        PlatformProvidedMenuItemType.hideOtherApplications,
      ))
        const PlatformProvidedMenuItem(
          type: PlatformProvidedMenuItemType.hideOtherApplications,
        ),
      if (PlatformProvidedMenuItem.hasMenu(
        PlatformProvidedMenuItemType.showAllApplications,
      ))
        const PlatformProvidedMenuItem(
          type: PlatformProvidedMenuItemType.showAllApplications,
        ),
      if (PlatformProvidedMenuItem.hasMenu(PlatformProvidedMenuItemType.quit))
        const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit),
    ];
    if (windowItems.isNotEmpty) {
      items.add(PlatformMenuItemGroup(members: windowItems));
    }
    return items;
  }

  List<PlatformMenuItem> _buildDesktopFileMenuItems() {
    return <PlatformMenuItem>[
      PlatformMenuItemGroup(
        members: <PlatformMenuItem>[
          PlatformMenuItem(
            label: 'Open Document...',
            shortcut: SingleActivator(LogicalKeyboardKey.keyO, meta: true),
            onSelected: () {
              unawaited(_handleAppMenuAction(_AppMenuAction.open));
            },
          ),
          PlatformMenuItem(
            label: 'Paste Text...',
            onSelected: () {
              unawaited(_handleAppMenuAction(_AppMenuAction.paste));
            },
          ),
          PlatformMenuItem(
            label: 'Load Sample',
            onSelected: () {
              unawaited(_handleAppMenuAction(_AppMenuAction.sample));
            },
          ),
        ],
      ),
      PlatformMenuItemGroup(
        members: <PlatformMenuItem>[
          PlatformMenuItem(
            label: 'Save Audio Book...',
            shortcut: const SingleActivator(
              LogicalKeyboardKey.keyS,
              meta: true,
            ),
            onSelected:
                !_controller.isExporting &&
                    _controller.hasCompleteDocumentSnapshot
                ? () => unawaited(_handleAppMenuAction(_AppMenuAction.saveBook))
                : null,
          ),
          PlatformMenuItem(
            label: _controller.isExporting
                ? 'Saving Audio...'
                : 'Save Audio...',
            shortcut: SingleActivator(
              LogicalKeyboardKey.keyS,
              meta: true,
              shift: true,
            ),
            onSelected: !_controller.isExporting && _controller.canExportAudio
                ? () {
                    unawaited(_handleAppMenuAction(_AppMenuAction.saveAudio));
                  }
                : null,
          ),
          PlatformMenuItem(
            label: 'Save Audio as FLAC...',
            onSelected:
                !_controller.isExporting &&
                    _controller.canExportFlac &&
                    _controller.hasCompleteDocumentSnapshot
                ? () => unawaited(_handleAppMenuAction(_AppMenuAction.saveFlac))
                : null,
          ),
        ],
      ),
      PlatformMenuItemGroup(
        members: <PlatformMenuItem>[
          PlatformMenuItem(
            label: _controller.isLiveReadEnabled
                ? 'Stop Live Feed'
                : 'Live Feed...',
            onSelected: () {
              unawaited(_handleAppMenuAction(_AppMenuAction.liveFeed));
            },
          ),
        ],
      ),
    ];
  }

  Future<void> _saveAudio(AudioExportFormat format) async {
    if (_saveDestinationOpen) return;
    _saveDestinationOpen = true;
    final revision = _controller.documentRevision;
    final flac = format == AudioExportFormat.flac;
    final wavName = _controller.suggestedAudioExportFileName;
    try {
      final pickedPath = await FilePicker.platform.saveFile(
        dialogTitle: flac ? 'Save Audio as FLAC' : 'Save Audio',
        fileName: flac
            ? '${wavName.substring(0, wavName.length - 4)}.flac'
            : wavName,
        type: FileType.custom,
        allowedExtensions: <String>[format.name],
      );
      if (!mounted || pickedPath == null || pickedPath.trim().isEmpty) {
        return;
      }
      if (revision != _controller.documentRevision) {
        _controller.showStatusMessage(
          'The document changed. Choose Save Audio again.',
        );
        return;
      }
      // macOS grants the selected URL. Preserve that exact destination for
      // FLAC and let admission surface an inconsistent extension.
      final outputPath = !flac && !pickedPath.toLowerCase().endsWith('.wav')
          ? '$pickedPath.wav'
          : pickedPath;
      await _controller.exportAudioToPath(outputPath, format: format);
    } catch (error) {
      if (!mounted) {
        return;
      }
      _controller.showStatusMessage(
        flac
            ? 'Could not open the FLAC save dialog. Try choosing the destination again.'
            : _saveAudioDialogFailureMessage(error),
      );
    } finally {
      _saveDestinationOpen = false;
    }
  }

  Future<void> _saveBook() async {
    if (_saveDestinationOpen) return;
    _saveDestinationOpen = true;
    try {
      final picked = await FilePicker.platform.saveFile(
        dialogTitle: 'Save Audio Book',
        fileName:
            '${_controller.document.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}.radoc',
        type: FileType.custom,
        allowedExtensions: const ['radoc'],
      );
      if (picked == null || picked.trim().isEmpty) return;
      await _controller.exportDocumentToPath(
        picked.toLowerCase().endsWith('.radoc') ? picked : '$picked.radoc',
        audioBook: true,
      );
    } catch (error) {
      if (mounted) {
        _controller.showStatusMessage('Could not save the audio book: $error');
      }
    } finally {
      _saveDestinationOpen = false;
    }
  }

  Future<void> _handleAppMenuAction(_AppMenuAction action) async {
    switch (action) {
      case _AppMenuAction.notices:
        if (_noticesOpen) return;
        _noticesOpen = true;
        try {
          await Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const OpenSourceNoticesScreen(),
            ),
          );
        } finally {
          _noticesOpen = false;
        }
      case _AppMenuAction.open:
        ++_intakeIntent;
        await _controller.importDocument();
      case _AppMenuAction.paste:
        ++_intakeIntent;
        await _showPasteDialog();
      case _AppMenuAction.sample:
        ++_intakeIntent;
        await _controller.loadSampleDocument();
      case _AppMenuAction.saveAudio:
        if (_controller.isExporting || !_controller.canExportAudio) {
          return;
        }
        await _saveAudio(AudioExportFormat.wav);
      case _AppMenuAction.saveFlac:
        if (_controller.isExporting ||
            !_controller.canExportFlac ||
            !_controller.hasCompleteDocumentSnapshot) {
          return;
        }
        await _saveAudio(AudioExportFormat.flac);
      case _AppMenuAction.saveBook:
        if (_controller.isExporting ||
            !_controller.hasCompleteDocumentSnapshot) {
          return;
        }
        await _saveBook();
      case _AppMenuAction.readerOptions:
        await _showReaderOptionsSheet();
      case _AppMenuAction.settings:
        await _showSettingsDialog();
      case _AppMenuAction.liveFeed:
        if (_controller.isLiveReadEnabled) {
          await _controller.stopLiveRead();
          return;
        }
        await _controller.pickAndStartLiveRead();
    }
  }

  Future<void> _showReaderOptionsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        final maxHeight = math.min(
          MediaQuery.of(context).size.height * 0.88,
          720.0,
        );
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: SizedBox(
              height: maxHeight,
              child: ListenableBuilder(
                listenable: _controller,
                builder: (context, _) => _buildControls(context),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showSettingsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          var selectedEngineId = _controller.selectedTtsEngineId;
          var selectedBits = _controller.voxtralQuantizationBits;
          return StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              title: const Text('Settings'),
              content: SizedBox(
                width: 420,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Text-to-speech engine'),
                      const SizedBox(height: 8),
                      DropdownButtonFormField<String>(
                        key: const Key('tts-engine-settings-dropdown'),
                        initialValue: selectedEngineId,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          border: OutlineInputBorder(),
                        ),
                        items:
                            <String, String>{
                                  ...speechEngineLabels,
                                  if (!speechEngineLabels.containsKey(
                                    selectedEngineId,
                                  ))
                                    selectedEngineId:
                                        '$selectedEngineId (unavailable)',
                                }.entries
                                .map(
                                  (entry) => DropdownMenuItem(
                                    value: entry.key,
                                    enabled: speechEngineLabels.containsKey(
                                      entry.key,
                                    ),
                                    child: Text(
                                      entry.value,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                )
                                .toList(),
                        onChanged: (engineId) async {
                          if (engineId == null) return;
                          setDialogState(() => selectedEngineId = engineId);
                          await _controller.setTtsEngineId(engineId);
                          if (!dialogContext.mounted) return;
                          setDialogState(() {});
                        },
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        height: 64,
                        child: SingleChildScrollView(
                          child: Text(switch (selectedEngineId) {
                            'fish_drama3' ||
                            'fish_drama3_8bit' ||
                            'fish_drama3_4bit' =>
                              'Fish Official reference voices plus the existing voice bank. Memory needs vary; smaller variants may still exceed available memory. Choose whether to download missing files.',
                            'qwen3_tts_base_1_7b' || 'moss_tts_8b' =>
                              '43 reference voices, including 13 Fish voices. Choose and preview them in Voice Management; the same library is available for character assignments.',
                            'qwen3_tts_1_7b' =>
                              '9 fixed speakers. Below the required 30 voices; use Qwen Base for the larger reference library.',
                            'voxtral_4b' =>
                              '20 presets. Below the required 30 voices; this local runtime cannot create reference voices.',
                            _ =>
                              '54 catalog voices across languages. Manage and preview voices in Voice Management.',
                          }),
                        ),
                      ),
                      if (selectedEngineId == 'voxtral_4b') ...[
                        const SizedBox(height: 16),
                        const Text('Voxtral performance'),
                        const SizedBox(height: 8),
                        DropdownButtonFormField<int>(
                          key: const Key('voxtral-precision-settings-dropdown'),
                          initialValue: selectedBits,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 4,
                              child: Text('Fast (4-bit)'),
                            ),
                            DropdownMenuItem(
                              value: 0,
                              child: Text('Full precision'),
                            ),
                          ],
                          onChanged: (bits) async {
                            if (bits == null) return;
                            await _controller.setVoxtralQuantizationBits(bits);
                            if (!dialogContext.mounted) return;
                            setDialogState(() => selectedBits = bits);
                          },
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Fast mode trades some model precision for faster speech generation. Changes apply in this session.',
                        ),
                      ],
                      ModelDiskCapacity(engineId: selectedEngineId),
                      const SizedBox(height: 16),
                      ModernBookNlpSettings(
                        analysis: _controller.characterAnalysis,
                        setEnabled: _controller.setChapterAnalysisEnabled,
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 170,
                        child: ListenableBuilder(
                          listenable: _controller,
                          builder: (context, _) {
                            final progress = _controller.speechResourceProgress;
                            return SingleChildScrollView(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SelectableText(
                                    'Selected: ${_ttsEngineLabel(_controller.selectedTtsEngineId)}. '
                                    '${_controller.engineSession.active == null ? 'No active engine' : 'Active: ${_ttsEngineLabel(_controller.engineSession.active!.engineId)}'}. '
                                    '${_controller.engineSession.phase.name}. '
                                    '${_controller.engineSelectionReason ?? ''} '
                                    '${_controller.startupError ?? progress?.message ?? ''}'
                                    '${_controller.engineSession.active == null && _controller.engineSession.lastWorking != null ? ' Last working: ${_ttsEngineLabel(_controller.engineSession.lastWorking!.engineId)} (reload required).' : ''}',
                                  ),
                                  if (_controller.engineSession.phase ==
                                      EngineSessionPhase.deferred) ...[
                                    const Text(
                                      'Speech model is not loaded yet. '
                                      'Saved audio can play without it.',
                                    ),
                                    TextButton(
                                      onPressed:
                                          _controller.retryInitialization,
                                      child: const Text(
                                        'Load selected speech engine',
                                      ),
                                    ),
                                  ],
                                  if (progress != null &&
                                      _controller.startupError == null)
                                    MeasuredProgress(
                                      fraction: progress.fraction,
                                      label: resourceProgressLabel(progress),
                                    ),
                                  if (_controller.isInitializing)
                                    TextButton(
                                      onPressed: _controller
                                          .cancelSpeechResourcePreparation,
                                      child: const Text(
                                        'Cancel speech engine preparation',
                                      ),
                                    ),
                                  if (_controller.startupError != null ||
                                      _controller.engineSession.phase ==
                                          EngineSessionPhase.cancelled)
                                    TextButton(
                                      onPressed:
                                          _controller.retryInitialization,
                                      child: const Text('Retry speech engine'),
                                    ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Done'),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  String _ttsEngineLabel(String engineId) =>
      speechEngineLabels[engineId] ?? engineId;

  Widget _buildAssignmentStatus(BuildContext context) {
    final state = _controller.voiceAssignmentState;
    final managerLabel = _controller.isMultiVoiceEnabled
        ? 'Character Voices'
        : 'Voice options';
    final label = switch (state.phase) {
      VoiceAssignmentPhase.current => 'Current voice choices',
      VoiceAssignmentPhase.pending => 'Voice selection saved — ready for Play',
      VoiceAssignmentPhase.preparing =>
        state.isInitialBuffering
            ? 'Preparing latest voice choices before playback'
            : 'Preparing voice change',
      VoiceAssignmentPhase.applying => 'Applying voice change and rebuffering',
      VoiceAssignmentPhase.failed =>
        'Voice change failed — open $managerLabel to retry',
    };
    return SizedBox(
      height: math.max(40, MediaQuery.textScalerOf(context).scale(14) * 2.8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          liveRegion: true,
          child: Tooltip(
            message: label,
            child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
        ),
      ),
    );
  }

  Widget _buildPrimaryVoiceSelector(BuildContext context) {
    if (_controller.isMultiVoiceEnabled) {
      return _buildCastEntrypoint(context);
    }

    final tokens = readAloudThemeTokens(context);
    final selectedVoiceId = _controller.selectedVoice?.id;
    final voices = _controller.voices;
    final canManageVoices = _controller.canManageVoices;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.elevatedSurface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: tokens.border),
      ),
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 4, top: 4, bottom: 4),
        child: Row(
          children: [
            Expanded(
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: selectedVoiceId,
                  hint: const Text('Select voice'),
                  items: voices
                      .map(
                        (voice) => DropdownMenuItem<String>(
                          value: voice.id,
                          child: Text(
                            voice.displayName,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      )
                      .toList(growable: false),
                  onChanged: voices.isEmpty
                      ? null
                      : _controller.selectVoiceById,
                ),
              ),
            ),
            if (canManageVoices) ...[
              const SizedBox(width: 4),
              VerticalDivider(width: 1, thickness: 1, color: tokens.border),
              IconButton(
                tooltip: 'Voice options',
                onPressed: _showVoiceManagerDialog,
                icon: const Icon(Icons.tune),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCastEntrypoint(BuildContext context) {
    final tokens = readAloudThemeTokens(context);

    return Material(
      color: tokens.elevatedSurface,
      borderRadius: BorderRadius.circular(16),
      child: Semantics(
        button: true,
        enabled: true,
        child: InkWell(
          key: const Key('character-voices-entry'),
          onTap: _showVoiceManagerDialog,
          focusColor: Theme.of(
            context,
          ).colorScheme.primary.withValues(alpha: 0.24),
          borderRadius: BorderRadius.circular(16),
          child: Ink(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: tokens.border),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              child: Row(
                children: [
                  Icon(
                    Icons.record_voice_over_outlined,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Character Voices',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    Icons.tune,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildControls(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = readAloudThemeTokens(context);
    final remaining = _controller.sleepTimerRemaining;
    final rateCapability = SpeechRateCapability.forEngine(
      _controller.runningTtsEngineId,
    );
    final rateLabel = rateCapability == null
        ? 'Voice Speed'
        : 'Model Speech Rate';
    final speedLabel = '${_controller.currentSpeed.toStringAsFixed(2)}×';
    final voiceSelectorLabel = _controller.isMultiVoiceEnabled
        ? 'Narrator Voice'
        : 'Voice';

    return DecoratedBox(
      key: const Key('reader-options-sheet'),
      decoration: BoxDecoration(
        color: tokens.dialogSurface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: tokens.border),
        boxShadow: [
          BoxShadow(
            blurRadius: 24,
            color: tokens.surfaceShadow,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: ListView(
        primary: false,
        padding: const EdgeInsets.all(20),
        children: [
          Text('Reader Options', style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            'Secondary reading preferences, timing controls, diagnostics, and source details live here so the main Reader surface can stay calm.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 20),
          _ReaderOptionsSectionCard(
            title: 'Voices and Reading',
            description:
                'Control narrator behavior, appearance, and how the document feels while you read.',
            child: Column(
              children: [
                DropdownButtonFormField<String>(
                  key: ValueKey(_controller.selectedVoice?.id ?? 'no-voice'),
                  initialValue: _controller.selectedVoice?.id,
                  decoration: InputDecoration(labelText: voiceSelectorLabel),
                  items: _controller.voices
                      .map(
                        (voice) => DropdownMenuItem<String>(
                          value: voice.id,
                          child: Text(
                            voice.displayName,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      )
                      .toList(),
                  onChanged: _controller.voices.isEmpty
                      ? null
                      : _controller.selectVoiceById,
                ),
                const SizedBox(height: 12),
                SwitchListTile.adaptive(
                  key: const Key('multi-voice-toggle'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Multi-Voice Reading'),
                  subtitle: Text(
                    _controller.isMultiVoiceEnabled
                        ? 'Narration stays with the narrator voice while quoted dialogue routes through the cast.'
                        : 'Use one narrator voice for the whole document.',
                  ),
                  value: _controller.isMultiVoiceEnabled,
                  onChanged: _controller.voices.isEmpty
                      ? null
                      : (enabled) {
                          unawaited(_controller.setMultiVoiceEnabled(enabled));
                        },
                ),
                if (_controller.canManageVoices) ...[
                  const SizedBox(height: 8),
                  Text(
                    _controller.isMultiVoiceEnabled
                        ? 'Use the integrated character voices control on the primary bar, or manage narrator and cast voices here.'
                        : 'Use the integrated voice options control on the primary bar to manage available voices.',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
                if (_controller.isMultiVoiceEnabled) ...[
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: _controller.voices.isEmpty
                          ? null
                          : _showVoiceManagerDialog,
                      icon: const Icon(Icons.record_voice_over_outlined),
                      label: const Text('Set Character Voices'),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                _LabeledSlider(
                  key: const Key('reader-model-speech-rate'),
                  label: rateLabel,
                  valueLabel: speedLabel,
                  value: _controller.currentSpeed,
                  min: rateCapability?.minimumModelRate ?? 0.7,
                  max: rateCapability?.maximumModelRate ?? 1.4,
                  onChanged: _controller.voices.isEmpty
                      ? null
                      : _controller.setVoiceSpeed,
                ),
                if (rateCapability != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      [
                        'Changes how Kokoro generates speech.',
                        if (rateCapability.bakesModelRateIntoExport)
                          'New exports include this rate.',
                        if (!rateCapability.hasPitchPreservingListeningSpeed)
                          'Pitch-preserving listening speed is unavailable.',
                      ].join(' '),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                const SizedBox(height: 16),
                DropdownButtonFormField<String>(
                  key: ValueKey(_controller.fontFamily),
                  initialValue: _controller.fontFamily,
                  decoration: const InputDecoration(labelText: 'Reading Font'),
                  items: const [
                    DropdownMenuItem(value: 'serif', child: Text('Serif')),
                    DropdownMenuItem(
                      value: 'sans-serif',
                      child: Text('Sans Serif'),
                    ),
                    DropdownMenuItem(
                      value: 'monospace',
                      child: Text('Monospace'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    _controller.setFontFamily(value);
                  },
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<ReaderAppearanceMode>(
                  key: ValueKey(_controller.appearanceMode),
                  initialValue: _controller.appearanceMode,
                  decoration: const InputDecoration(labelText: 'Appearance'),
                  items: ReaderAppearanceMode.values
                      .map(
                        (mode) => DropdownMenuItem<ReaderAppearanceMode>(
                          value: mode,
                          child: Text(mode.label),
                        ),
                      )
                      .toList(growable: false),
                  onChanged: (value) {
                    if (value == null) return;
                    unawaited(_controller.setAppearanceMode(value));
                  },
                ),
                const SizedBox(height: 16),
                _LabeledSlider(
                  label: 'Font Scale',
                  valueLabel: '${_controller.fontScale.toStringAsFixed(2)}x',
                  value: _controller.fontScale,
                  min: 0.9,
                  max: 1.6,
                  onChanged: _controller.setFontScale,
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _ReaderOptionsSectionCard(
            title: 'Sleep and Timing',
            description:
                'Set playback wind-down behavior and inspect the timing model behind jumping and follow-along.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DropdownButtonFormField<Duration?>(
                  key: ValueKey(_controller.sleepTimerDuration?.inSeconds ?? 0),
                  initialValue: _controller.sleepTimerDuration,
                  decoration: const InputDecoration(labelText: 'Sleep Timer'),
                  items: const [
                    DropdownMenuItem<Duration?>(
                      value: null,
                      child: Text('Off'),
                    ),
                    DropdownMenuItem<Duration?>(
                      value: Duration(minutes: 15),
                      child: Text('15 minutes'),
                    ),
                    DropdownMenuItem<Duration?>(
                      value: Duration(minutes: 30),
                      child: Text('30 minutes'),
                    ),
                    DropdownMenuItem<Duration?>(
                      value: Duration(minutes: 45),
                      child: Text('45 minutes'),
                    ),
                    DropdownMenuItem<Duration?>(
                      value: Duration(minutes: 60),
                      child: Text('60 minutes'),
                    ),
                  ],
                  onChanged: _controller.setSleepTimer,
                ),
                if (remaining != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _controller.isFadingOut
                        ? 'Sleep timer is fading playback out.'
                        : 'Sleep timer remaining: ${_formatDuration(remaining)}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
                const SizedBox(height: 16),
                Text(
                  'Current estimate: ${_controller.wordsPerSecond.toStringAsFixed(2)} words/sec',
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 6),
                Text(
                  'Jump buttons use the observed timing from the current reading session.',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _ReaderOptionsSectionCard(
            title: 'Diagnostics',
            description:
                'Inspect the live TTS input trace and current session metadata without turning the main reader into a debug surface.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_controller.ttsDebugTraceLogPath != null) ...[
                  Text(
                    'Voice: ${_controller.ttsDebugTraceVoiceId ?? 'unknown'}',
                    style: theme.textTheme.bodySmall,
                  ),
                  if (_controller.ttsDebugTraceStartedAt != null)
                    Text(
                      'Started: ${_controller.ttsDebugTraceStartedAt!.toLocal().toIso8601String()}',
                      style: theme.textTheme.bodySmall,
                    ),
                  const SizedBox(height: 4),
                  SelectableText(
                    _controller.ttsDebugTraceLogPath!,
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                ] else ...[
                  Text(
                    'No TTS trace has been captured yet. Start playback to create a session log.',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                ],
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: tokens.technicalSurface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: tokens.border),
                  ),
                  child: SizedBox(
                    height: 220,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Scrollbar(
                        controller: _ttsTraceScrollController,
                        child: SingleChildScrollView(
                          controller: _ttsTraceScrollController,
                          reverse: true,
                          child: SelectionArea(
                            child: SelectableText(
                              _controller.ttsDebugTraceLines.isEmpty
                                  ? 'Waiting for a TTS trace...'
                                  : _controller.ttsDebugTraceLines.join('\n'),
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontFamily: kTechnicalFontFamily,
                                color: tokens.technicalOnSurface,
                                height: 1.35,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _ReaderOptionsSectionCard(
            title: 'Document Source',
            description:
                'Review the current source metadata and related attachments for the open document.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _controller.document.sourceDescription ??
                      'No source metadata',
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: _controller.document.attachments
                      .map(
                        (attachment) => Chip(
                          avatar: Icon(
                            _iconForAttachment(attachment.type),
                            size: 18,
                          ),
                          label: Text(attachment.label),
                        ),
                      )
                      .toList(),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReader(BuildContext context) {
    final tokens = readAloudThemeTokens(context);
    final document = _controller.document;
    return DecoratedBox(
      key: const Key('reader-surface-shell'),
      decoration: BoxDecoration(
        color: tokens.readerSurface,
        borderRadius: BorderRadius.circular(32),
        border: Border.all(color: tokens.readerBorder),
        boxShadow: [
          BoxShadow(
            blurRadius: 28,
            color: tokens.surfaceShadow,
            offset: const Offset(0, 14),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Stack(
          children: [
            Positioned.fill(
              child: _controller.hasRangeDocument
                  ? RangeDocumentSurface(
                      key: ValueKey(
                        'book-${_controller.preparedDocumentRevision}',
                      ),
                      controller: _controller,
                    )
                  : DocumentSurface(
                      document: document,
                      onSeek: (word) => unawaited(
                        _controller.seekToWord(word, document: document),
                      ),
                      fontFamily: _controller.fontFamily,
                      fontScale: _controller.fontScale,
                      spokenSelection: _controller.spokenSelection,
                      focusedDisplayBlockId:
                          _controller.readingFocusState.activeDisplayBlockId,
                      autoFollowActive:
                          _controller.readingFocusState.shouldAutoFollow,
                      followRequestTick:
                          _controller.readingFocusState.recenterRequestTick,
                      onManualScrollWhileFollowing:
                          _controller.suspendReaderFollow,
                    ),
            ),
            if (_controller.readingFocusState.canRecenter)
              Positioned(
                right: 12,
                bottom: 12,
                child: ReadingFocusRecenterButton(
                  onPressed: _controller.resumeReaderFollow,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _showPasteDialog() async {
    final controller = TextEditingController();

    final route = DialogRoute<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Paste Text'),
          content: SizedBox(
            width: 640,
            child: TextField(
              autofocus: true,
              controller: controller,
              maxLines: 16,
              decoration: const InputDecoration(
                labelText: 'Document text',
                hintText: 'Paste a document, article, or chapter here…',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: Navigator.of(context).pop,
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.of(context).pop();
                await _controller.importPastedText(controller.text);
              },
              child: Text('Load'),
            ),
          ],
        );
      },
    );
    await Navigator.of(context).push(route);
    await route.completed;
    controller.dispose();
  }

  Future<void> _showVoiceManagerDialog() async {
    await showDialog<void>(
      context: context,
      builder: (context) {
        return AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            return VoiceManagementDialog(
              engineName: _ttsEngineLabel(_controller.runningTtsEngineId),
              isCharacterModeEnabled: _controller.isMultiVoiceEnabled,
              voiceLibrary: _controller.voiceLibrary,
              availableVoices: _controller.voices,
              characterCastRegistry: _controller.voiceCastRegistry,
              isCastDiscoveryComplete: _controller.isVoiceCastComplete,
              castVoiceAssignments: _controller.castVoiceAssignments,
              selectedVoiceId: _controller.selectedVoice?.id,
              assignmentState: _controller.voiceAssignmentState,
              onRetryAssignments: () {
                unawaited(_controller.retryVoiceAssignments());
              },
              previewStateForVoice: _controller.previewStateForVoice,
              onClose: Navigator.of(context).pop,
              onSelectLibraryVoice: (voiceId) {
                unawaited(_controller.selectVoiceById(voiceId));
              },
              onInstallVoice: (voiceId) {
                unawaited(_controller.installVoice(voiceId));
              },
              onToggleVoicePreview: (voiceId) {
                unawaited(_controller.toggleVoicePreview(voiceId));
              },
              onAssignCastVoice: (castId, voiceId) {
                unawaited(_controller.assignVoiceToCast(castId, voiceId));
              },
              onClearCastVoiceOverride: (castId) {
                unawaited(_controller.clearCastVoiceOverride(castId));
              },
            );
          },
        );
      },
    );
  }
}

class _DropOverlay extends StatelessWidget {
  const _DropOverlay();

  @override
  Widget build(BuildContext context) {
    final tokens = readAloudThemeTokens(context);
    return IgnorePointer(
      child: Container(
        decoration: BoxDecoration(
          color: tokens.dropOverlaySurface,
          borderRadius: BorderRadius.circular(32),
          border: Border.all(color: tokens.dropOverlayBorder, width: 2.5),
        ),
        margin: const EdgeInsets.all(6),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.file_download_outlined, size: 44),
                const SizedBox(height: 12),
                Text(
                  'Drop Files To Import',
                  style: Theme.of(context).textTheme.titleLarge,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  'Read Aloud will open the first supported document and keep the same reading pipeline as picker and share intake.',
                  style: Theme.of(context).textTheme.bodyMedium,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LabeledSlider extends StatelessWidget {
  const _LabeledSlider({
    super.key,
    required this.label,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label)),
            Text(valueLabel),
          ],
        ),
        Semantics(
          label: label,
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
            semanticFormatterCallback: (value) =>
                '${value.toStringAsFixed(2)} times',
          ),
        ),
      ],
    );
  }
}

class _ReaderOptionsSectionCard extends StatelessWidget {
  const _ReaderOptionsSectionCard({
    required this.title,
    required this.description,
    required this.child,
  });

  final String title;
  final String description;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = readAloudThemeTokens(context);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.elevatedSurface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: tokens.border),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(description, style: theme.textTheme.bodySmall),
            const SizedBox(height: 16),
            child,
          ],
        ),
      ),
    );
  }
}

class _SegmentedTransportCapsule extends StatelessWidget {
  const _SegmentedTransportCapsule({
    required this.isBuffering,
    required this.isPlaying,
    required this.enabled,
    required this.onJumpBack,
    required this.onTogglePlayback,
    required this.onJumpForward,
  });

  final bool isBuffering;
  final bool isPlaying;
  final bool enabled;
  final VoidCallback? onJumpBack;
  final VoidCallback? onTogglePlayback;
  final VoidCallback? onJumpForward;

  @override
  Widget build(BuildContext context) {
    final tokens = readAloudThemeTokens(context);
    return Material(
      key: const Key('transport-capsule'),
      color: tokens.elevatedSurface,
      borderRadius: BorderRadius.circular(18),
      child: Ink(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: tokens.border),
        ),
        child: SizedBox(
          height: 68,
          child: Row(
            children: [
              Expanded(
                flex: 3,
                child: _TransportSegment(
                  key: const Key('transport-back'),
                  icon: Icons.replay_30,
                  label: 'Back 30 seconds',
                  onPressed: onJumpBack,
                  enabled: enabled,
                  alignment: Alignment.centerLeft,
                ),
              ),
              _TransportDivider(color: tokens.border),
              Expanded(
                flex: 5,
                child: _TransportSegment(
                  key: const Key('transport-center'),
                  icon: isBuffering
                      ? Icons.close
                      : isPlaying
                      ? Icons.pause
                      : Icons.play_arrow,
                  label: isBuffering
                      ? 'Cancel pending Play'
                      : isPlaying
                      ? 'Pause'
                      : 'Play',
                  status: isBuffering
                      ? 'Waiting for speech; activate to cancel'
                      : null,
                  onPressed: onTogglePlayback,
                  enabled: enabled,
                  alignment: Alignment.center,
                  isPrimary: true,
                  child: Icon(
                    isBuffering
                        ? Icons.close
                        : isPlaying
                        ? Icons.pause
                        : Icons.play_arrow,
                  ),
                ),
              ),
              _TransportDivider(color: tokens.border),
              Expanded(
                flex: 3,
                child: _TransportSegment(
                  key: const Key('transport-forward'),
                  icon: Icons.forward_30,
                  label: 'Forward 30 seconds',
                  onPressed: onJumpForward,
                  enabled: enabled,
                  alignment: Alignment.centerRight,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TransportSegment extends StatelessWidget {
  const _TransportSegment({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    required this.enabled,
    required this.alignment,
    this.isPrimary = false,
    this.child,
    this.status,
  });

  final IconData icon;
  final String label;
  final String? status;
  final VoidCallback? onPressed;
  final bool enabled;
  final Alignment alignment;
  final bool isPrimary;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final available = enabled && onPressed != null;
    final foreground = available
        ? (isPrimary ? colorScheme.primary : colorScheme.onSurface)
        : colorScheme.onSurface.withValues(alpha: 0.38);
    return Semantics(
      button: true,
      enabled: available,
      label: label,
      value: status,
      child: InkWell(
        onTap: available ? onPressed : null,
        focusColor: colorScheme.primary.withValues(alpha: 0.24),
        borderRadius: BorderRadius.circular(16),
        child: ExcludeSemantics(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: alignment,
              child: IconTheme(
                data: IconThemeData(
                  size: isPrimary ? 28 : 24,
                  color: foreground,
                ),
                child: child ?? Icon(icon),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TransportDivider extends StatelessWidget {
  const _TransportDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      margin: const EdgeInsets.symmetric(vertical: 12),
      color: color.withValues(alpha: 0.6),
    );
  }
}

class _OverflowMenuSectionLabel extends PopupMenuEntry<_AppMenuAction> {
  const _OverflowMenuSectionLabel({required this.label});

  final String label;

  @override
  double get height => 30;

  @override
  bool represents(_AppMenuAction? value) => false;

  @override
  State<_OverflowMenuSectionLabel> createState() =>
      _OverflowMenuSectionLabelState();
}

class _OverflowMenuSectionLabelState extends State<_OverflowMenuSectionLabel> {
  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
        child: Text(
          widget.label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            fontWeight: FontWeight.w700,
            letterSpacing: 0.3,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

String _formatDuration(Duration duration) {
  final minutes = duration.inMinutes;
  final seconds = duration.inSeconds % 60;
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

IconData _iconForAttachment(ReaderAttachmentType type) {
  switch (type) {
    case ReaderAttachmentType.image:
      return Icons.image_outlined;
    case ReaderAttachmentType.audio:
      return Icons.graphic_eq;
    case ReaderAttachmentType.video:
      return Icons.movie_outlined;
    case ReaderAttachmentType.other:
      return Icons.attach_file;
  }
}

String _saveAudioDialogFailureMessage(Object error) {
  final normalized = error.toString().toLowerCase();
  if (normalized.contains('not implemented') ||
      normalized.contains('missingpluginexception') ||
      normalized.contains('unavailable')) {
    return 'Save Audio is not available right now.';
  }
  return 'Could not open Save Audio right now. Try choosing the destination again.';
}
