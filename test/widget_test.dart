import 'dart:async';
import 'package:read_aloud/src/services/work_character_store.dart';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/controllers/reader_controller.dart';
import 'package:read_aloud/src/models/reader_appearance_mode.dart';
import 'package:read_aloud/src/models/reader_resume_state.dart';
import 'package:read_aloud/src/models/voice_profile.dart';
import 'package:read_aloud/src/models/voice_assignment_state.dart';
import 'package:read_aloud/src/screens/read_aloud_screen.dart';
import 'package:read_aloud/src/screens/open_source_notices_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:read_aloud/src/app.dart';
import 'package:read_aloud/src/services/reader_preferences_service.dart';
import 'package:read_aloud/src/services/rendered_scene_repository.dart';
import 'package:read_aloud/src/theme/read_aloud_theme.dart';
import 'package:read_aloud/src/services/tts_engine.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const menuChannel = MethodChannel('flutter/menu');

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      menuChannel,
      (_) async => null,
    );
  });

  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(menuChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Settings exposes Cancel while loading and Retry after cancellation',
    (tester) async {
      final loading = _FailedSessionEngine();
      final controller = ReaderController(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: _AccessibleTtsEngine(),
        engineFactory: (_, _) => loading,
        enablePlatformIntakeChannels: false,
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('reader-overflow-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      final switching = controller.setTtsEngineId('fish_drama3');
      await tester.pump();
      await tester.pump();
      expect(
        tester
            .widget<DropdownButtonFormField<String>>(
              find.byKey(const Key('tts-engine-settings-dropdown')),
            )
            .initialValue,
        'fish_drama3',
      );
      final cancel = find.text('Cancel speech engine preparation');
      expect(cancel, findsOneWidget);
      await tester.ensureVisible(cancel);
      await tester.tap(cancel);
      await tester.pump();
      expect(find.text('Retry speech engine'), findsOneWidget);
      expect(find.text('Cancel speech engine preparation'), findsNothing);
      loading.release.complete();
      await switching;
      await tester.pumpAndSettle();
      expect(controller.engineSession.active, isNull);
      expect(controller.startupError, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('transport exposes actions and state through semantics', (
    tester,
  ) async {
    final engine = _AccessibleTtsEngine();
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: engine,
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump();

    for (final label in [
      'Play',
      'Back 30 seconds',
      'Forward 30 seconds',
      'Character Voices',
    ]) {
      final data = tester
          .getSemantics(find.bySemanticsLabel(label))
          .getSemanticsData();
      expect(data.flagsCollection.isButton, isTrue, reason: label);
      expect(data.flagsCollection.isEnabled, Tristate.isTrue, reason: label);
      expect(data.hasAction(SemanticsAction.tap), isTrue, reason: label);
    }
    tester.semantics.tap(find.semantics.byLabel('Play'));
    await _awaitSpeak(tester, engine);
    await tester.pump();
    expect(engine.speakCount, 1);
    final buffering = tester
        .getSemantics(find.bySemanticsLabel('Cancel pending Play'))
        .getSemanticsData();
    expect(buffering.value, 'Waiting for speech; activate to cancel');
    expect(buffering.flagsCollection.isEnabled, Tristate.isTrue);
    expect(buffering.hasAction(SemanticsAction.tap), isTrue);

    engine.start();
    await tester.pump();
    expect(find.bySemanticsLabel('Pause'), findsOneWidget);
    tester.semantics.tap(find.semantics.byLabel('Pause'));
    await tester.pump();
    expect(engine.pauseCount, 1);
    expect(find.bySemanticsLabel('Play'), findsOneWidget);

    tester.semantics.tap(find.semantics.byLabel('Character Voices'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Voice Management'), findsOneWidget);
  });

  testWidgets(
    'unknown saved engine stays visible and unavailable in Settings',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'reader.ttsEngineId': 'future_engine_variant',
      });
      final controller = ReaderController(
        preferencesService: _MemoryReaderPreferencesService(
          engineId: 'future_engine_variant',
        ),
        ttsEngine: _AccessibleTtsEngine(),
        enablePlatformIntakeChannels: false,
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reader-overflow-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      expect(find.text('future_engine_variant (unavailable)'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SelectableText &&
              (w.data?.contains(
                    'Saved engine future_engine_variant is unavailable',
                  ) ??
                  false),
        ),
        findsOneWidget,
      );
      expect(controller.selectedTtsEngineId, 'future_engine_variant');
      expect(controller.engineSession.active, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Voxtral precision choice is saved and applies without restart', (
    tester,
  ) async {
    final preferences = _MemoryReaderPreferencesService();
    final controller = ReaderController(
      preferencesService: preferences,
      ttsEngine: _AccessibleTtsEngine(),
      engineFactory: (_, _) => _AccessibleTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tts-engine-settings-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Voxtral TTS 4B').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('voxtral-precision-settings-dropdown')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fast (4-bit)').last);
    await tester.pumpAndSettle();
    expect((await preferences.load()).voxtralQuantizationBits, 4);
    expect(controller.ttsEngineRestartRequired, isFalse);
    expect(
      find.textContaining('Changes apply in this session'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Qwen Base selection persists and shows its reference library', (
    tester,
  ) async {
    final preferences = _MemoryReaderPreferencesService();
    final controller = ReaderController(
      preferencesService: preferences,
      ttsEngine: _AccessibleTtsEngine(),
      engineFactory: (_, _) => _AccessibleTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('tts-engine-settings-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Qwen3-TTS 1.7B Base').last);
    await tester.pumpAndSettle();
    expect((await preferences.load()).ttsEngineId, 'qwen3_tts_base_1_7b');
    expect(find.textContaining('43 reference voices'), findsOneWidget);
    expect(controller.ttsEngineRestartRequired, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'settings distinguishes selected, failed and last working engine',
    (tester) async {
      final loading = _FailedSessionEngine();
      final controller = ReaderController(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: _AccessibleTtsEngine(),
        engineFactory: (_, _) => loading,
        enablePlatformIntakeChannels: false,
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('reader-overflow-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings').last);
      await tester.pumpAndSettle();
      final switching = controller.setTtsEngineId('fish_drama3');
      await tester.pump();
      await tester.pump();
      expect(controller.selectedTtsEngineId, 'fish_drama3');
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SelectableText &&
              (w.data?.contains('Selected: Fish Audio Drama 3') ?? false),
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SelectableText &&
              (w.data?.contains('No active engine') ?? false),
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SelectableText &&
              (w.data?.contains('reload required') ?? false),
        ),
        findsOneWidget,
      );
      loading.release.complete();
      await switching;
      await tester.pump();
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && (w.data?.contains('failed.') ?? false),
        ),
        findsOneWidget,
      );
      expect(find.text('Retry speech engine'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('transport supports keyboard focus and activation', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final engine = _AccessibleTtsEngine();
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: engine,
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump();
    var focused = false;
    // The selectable diagnostics and Copy action also participate in traversal.
    for (var step = 0; step < 20; step += 1) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      focused =
          tester
              .getSemantics(find.bySemanticsLabel('Play'))
              .getSemanticsData()
              .flagsCollection
              .isFocused ==
          Tristate.isTrue;
      if (focused) break;
    }
    expect(focused, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await _awaitSpeak(tester, engine);
    await tester.pump();
    expect(engine.speakCount, 1);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('renders the reader shell', (WidgetTester tester) async {
    await tester.pumpWidget(_testApp());
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Read Aloud'), findsWidgets);
    expect(find.text('Reader Controls'), findsNothing);
    expect(find.text('For Probe'), findsNothing);
    expect(
      tester
          .widgetList<Title>(find.byType(Title))
          .any((widget) => widget.title == 'Read Aloud - For Probe'),
      isTrue,
    );
    expect(
      find.textContaining('Rich document surface with room for images'),
      findsNothing,
    );
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byKey(const Key('reader-overflow-menu')), findsOneWidget);
    expect(find.byKey(const Key('transport-capsule')), findsOneWidget);
    expect(find.byKey(const Key('transport-back')), findsOneWidget);
    expect(find.byKey(const Key('transport-center')), findsOneWidget);
    expect(find.byKey(const Key('transport-forward')), findsOneWidget);
    expect(find.text('Play'), findsNothing);
    expect(find.byKey(const Key('character-voices-entry')), findsOneWidget);
    expect(find.text('Character Voices'), findsOneWidget);
    expect(find.textContaining('Narrator:'), findsNothing);
    expect(find.textContaining('words'), findsNothing);
    expect(find.byType(SelectionArea), findsWidgets);
    expect(
      tester
          .widget<MaterialApp>(find.byType(MaterialApp))
          .theme
          ?.textTheme
          .bodyMedium
          ?.fontFamily,
      kUiFontFamily,
    );
  });

  testWidgets('does not overflow on short desktop-sized windows', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 420));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(_testApp());
    await tester.pump(const Duration(milliseconds: 300));

    expect(tester.takeException(), isNull);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byKey(const Key('reader-overflow-menu')), findsOneWidget);
    expect(find.byKey(const Key('transport-capsule')), findsOneWidget);
    expect(find.text('Play'), findsNothing);
    expect(find.text('For Probe'), findsNothing);
    expect(find.byKey(const Key('character-voices-entry')), findsOneWidget);
    expect(find.textContaining('words'), findsNothing);
  });

  testWidgets('opens voice management from the integrated voice affordance', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('character-voices-entry')));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('Voice Management'), findsOneWidget);
  });

  testWidgets(
    'defaults to system appearance and keeps appearance settings off the primary surface',
    (WidgetTester tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      addTearDown(
        () => tester.platformDispatcher.clearPlatformBrightnessTestValue(),
      );

      await tester.pumpWidget(_testApp());
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        ThemeMode.system,
      );
      expect(
        Theme.of(tester.element(find.byType(Scaffold))).brightness,
        Brightness.dark,
      );
      expect(find.text('Appearance'), findsNothing);

      await tester.tap(find.byKey(const Key('reader-overflow-menu')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Live Feed'), findsOneWidget);
      expect(find.text('Reader Options'), findsOneWidget);
      expect(find.text('Studio'), findsNothing);
    },
  );

  testWidgets('reader options expose a multi-voice toggle', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump();

    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reader Options'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('multi-voice-toggle')), findsOneWidget);
    expect(find.text('Multi-Voice Reading'), findsOneWidget);
    expect(find.text('Narrator Voice'), findsOneWidget);
    expect(find.text('Set Character Voices'), findsOneWidget);
  });

  testWidgets('mobile overflow menu groups commands by domain', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeExportCapableTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();

    expect(find.text('Document'), findsOneWidget);
    expect(find.text('Output'), findsOneWidget);
    expect(find.text('Live Input'), findsOneWidget);
    expect(find.text('Settings'), findsNWidgets(2));
    expect(find.text('Help'), findsOneWidget);
    expect(find.text('Open Source Notices'), findsOneWidget);
    expect(find.text('Workspace'), findsNothing);
    expect(find.byType(PopupMenuDivider), findsAtLeastNWidgets(3));
    final document = controller.document;
    await tester.ensureVisible(find.text('Open Source Notices'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open Source Notices'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(OpenSourceNoticesScreen), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(identical(controller.document, document), isTrue);
  });

  testWidgets('reader options are grouped into named sections', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reader Options'));
    await tester.pumpAndSettle();

    final scrollable = find
        .descendant(
          of: find.byKey(const Key('reader-options-sheet')),
          matching: find.byType(Scrollable),
        )
        .first;

    expect(find.text('Voices and Reading'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Sleep and Timing'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Sleep and Timing'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Diagnostics'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Diagnostics'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Document Source'),
      200,
      scrollable: scrollable,
    );
    expect(find.text('Document Source'), findsOneWidget);
  });

  testWidgets(
    'reader and dialog bind requested-effective feedback and named recovery actions',
    (tester) async {
      final controller = _AssignmentUiController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 300));
      controller.updateAssignment(VoiceAssignmentPhase.pending);
      await tester.pump();
      expect(
        find.text('Voice selection saved — ready for Play'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('character-voices-entry')));
      await tester.pumpAndSettle();
      expect(find.text('Current: Bella (en-US)'), findsOneWidget);
      expect(find.text('Pending: am_michael'), findsOneWidget);
      expect(find.byKey(const Key('apply-voice-assignments')), findsNothing);
      controller.updateAssignment(
        VoiceAssignmentPhase.preparing,
        initial: true,
      );
      await tester.pump();
      expect(find.byKey(const Key('retry-voice-assignments')), findsNothing);
      controller.updateAssignment(VoiceAssignmentPhase.failed);
      await tester.pump();
      await tester.tap(find.text('Retry voice change'));
      expect(controller.retryCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('model progress is inline without a duplicate toast', (
    tester,
  ) async {
    final engine = _DownloadProgressEngine();
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: engine,
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));
    engine.report(
      const TtsResourceProgress(
        stage: 'modelDownload',
        message: 'Downloading speech model files…',
        completed: 25,
        total: 100,
      ),
    );
    controller.showStatusMessage('Downloading speech model files…');
    await tester.pump();
    expect(find.byKey(const Key('status-toast')), findsNothing);
    expect(find.text('Downloading speech model files…'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      .25,
    );
  });

  testWidgets('status toast uses a floating themed feedback surface', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));
    final shellTopBefore = tester.getTopLeft(
      find.byKey(const Key('reader-surface-shell')),
    );

    controller.showStatusMessage('Temporary message');
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const Key('status-toast')), findsOneWidget);
    expect(find.text('Temporary message'), findsOneWidget);
    expect(
      tester.getTopLeft(find.byKey(const Key('reader-surface-shell'))),
      shellTopBefore,
    );
  });

  testWidgets('save-audio startup failures surface through the toast layer', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeExportCapableTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(ReadAloudApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save Audio'));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const Key('status-toast')), findsOneWidget);
    expect(
      find.text(
        'Could not open Save Audio right now. Try choosing the destination again.',
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets(
    'modal controls cover reader toast and dismissal preserves reader layout',
    (WidgetTester tester) async {
      final semantics = tester.ensureSemantics();
      final controller = ReaderController(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: _FakeTtsEngine(),
        enablePlatformIntakeChannels: false,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(ReadAloudApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byKey(const Key('character-voices-entry')));
      await tester.pumpAndSettle();

      controller.showStatusMessage('Temporary message');
      await tester.pump();

      expect(find.text('Voice Management'), findsOneWidget);
      expect(find.byKey(const Key('status-toast')), findsOneWidget);
      expect(find.text('Temporary message'), findsOneWidget);
      expect(find.byKey(const Key('status-toast')).hitTestable(), findsNothing);
      final closeDialog = find.byTooltip('Close voice management');
      expect(closeDialog.hitTestable(), findsOneWidget);
      expect(
        tester.getSemantics(closeDialog).label,
        contains('Close voice management'),
      );
      await tester.tap(closeDialog);
      await tester.pumpAndSettle();
      expect(find.text('Voice Management'), findsNothing);
      expect(
        find.byKey(const Key('status-toast')).hitTestable(),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(find.byTooltip('Dismiss status message')).label,
        contains('Dismiss status message'),
      );
      await tester.tap(find.byTooltip('Dismiss status message'));
      await tester.pump();
      expect(find.byKey(const Key('status-toast')), findsNothing);
      semantics.dispose();
    },
  );

  testWidgets('dark appearance uses a dark reader surface shell', (
    WidgetTester tester,
  ) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(
      () => tester.platformDispatcher.clearPlatformBrightnessTestValue(),
    );

    await tester.pumpWidget(_testApp());
    await tester.pump(const Duration(milliseconds: 300));

    final shell = tester.widget<DecoratedBox>(
      find.byKey(const Key('reader-surface-shell')),
    );
    final decoration = shell.decoration as BoxDecoration;

    expect(decoration.color, ReadAloudThemeTokens.dark.readerSurface);
  });

  testWidgets('reader options no longer surface live input controls', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(home: ReadAloudScreen(controller: controller)),
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('reader-overflow-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reader Options'));
    await tester.pumpAndSettle();

    expect(find.text('Live Read'), findsNothing);
    expect(find.text('Choose Live File'), findsNothing);
    expect(find.text('Stop Live Mode'), findsNothing);
  });

  testWidgets('explicit appearance overrides change the shell theme', (
    WidgetTester tester,
  ) async {
    final controller = ReaderController(
      preferencesService: _MemoryReaderPreferencesService(),
      ttsEngine: _FakeTtsEngine(),
      enablePlatformIntakeChannels: false,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(_TestAppearanceShell(controller: controller));
    await tester.pump();

    await controller.setAppearanceMode(ReaderAppearanceMode.light);
    await tester.pump();

    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.light,
    );

    await controller.setAppearanceMode(ReaderAppearanceMode.dark);
    await tester.pump();

    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.dark,
    );
  });

  testWidgets('speech progress does not resend unchanged native menus', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final menuUpdates = <MethodCall>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(menuChannel, (
        call,
      ) async {
        if (call.method == 'Menu.setMenus') menuUpdates.add(call);
        return null;
      });
      final engine = _AccessibleTtsEngine();
      final controller = ReaderController(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: engine,
        enablePlatformIntakeChannels: false,
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(home: ReadAloudScreen(controller: controller)),
      );
      await tester.pumpAndSettle();
      controller.togglePlayback();
      await _awaitSpeak(tester, engine);
      expect(engine.speakCount, 1);
      engine.start();
      await tester.pump();

      expect(menuUpdates, isNotEmpty);
      final updatesBeforeProgress = menuUpdates.length;
      var progressNotifications = 0;
      controller.addListener(() => progressNotifications++);
      for (var index = 0; index < 3; index++) {
        final span = controller.document.wordSpans[index];
        engine.progress(
          TtsProgressUpdate(
            startOffset: span.start,
            endOffset: span.end,
            word: controller.document.speakableText.substring(
              span.start,
              span.end,
            ),
            wordStartIndex: index,
            wordEndIndex: index + 1,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(controller.currentWordIndex, index + 1);
      }
      expect(progressNotifications, greaterThanOrEqualTo(3));
      await tester.pump(const Duration(milliseconds: 500));
      expect(menuUpdates, hasLength(updatesBeforeProgress));
      expect(tester.takeException(), isNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'native menus update for document export and live input state changes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final menuUpdates = <MethodCall>[];
        binding.defaultBinaryMessenger.setMockMethodCallHandler(menuChannel, (
          call,
        ) async {
          if (call.method == 'Menu.setMenus') menuUpdates.add(call);
          return null;
        });
        final controller = _DesktopMenuController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(home: ReadAloudScreen(controller: controller)),
        );
        await tester.pumpAndSettle();
        expect(menuUpdates, isNotEmpty);

        Map<Object?, Object?> item(String label) => _serializedMenuItems(
          menuUpdates.last.arguments,
        ).singleWhere((item) => item['label'] == label);

        Future<void> expectMenuUpdate(VoidCallback change) async {
          final previousUpdates = menuUpdates.length;
          change();
          await tester.pump();
          expect(menuUpdates, hasLength(previousUpdates + 1));
          // Repeating the same state still notifies listeners, but does not
          // require another native menu update.
          controller.updateMenuState();
          await tester.pump();
          expect(menuUpdates, hasLength(previousUpdates + 1));
        }

        expect(item('Save Audio Book...')['enabled'], isFalse);
        expect(item('Save Audio...')['enabled'], isFalse);
        expect(item('Save Audio as FLAC...')['enabled'], isFalse);
        await expectMenuUpdate(
          () => controller.updateMenuState(completeDocument: true),
        );
        expect(item('Save Audio Book...')['enabled'], isTrue);
        expect(item('Save Audio...')['enabled'], isFalse);
        await expectMenuUpdate(
          () => controller.updateMenuState(audioExport: true),
        );
        expect(item('Save Audio...')['enabled'], isTrue);
        expect(item('Save Audio as FLAC...')['enabled'], isTrue);
        await expectMenuUpdate(
          () => controller.updateMenuState(exporting: true),
        );
        expect(item('Save Audio Book...')['enabled'], isFalse);
        expect(item('Saving Audio...')['enabled'], isFalse);
        expect(item('Save Audio as FLAC...')['enabled'], isFalse);
        await expectMenuUpdate(
          () => controller.updateMenuState(exporting: false),
        );
        expect(item('Save Audio Book...')['enabled'], isTrue);
        expect(item('Save Audio...')['enabled'], isTrue);
        await expectMenuUpdate(
          () => controller.updateMenuState(completeDocument: false),
        );
        expect(item('Save Audio Book...')['enabled'], isFalse);
        expect(item('Save Audio as FLAC...')['enabled'], isFalse);
        await expectMenuUpdate(
          () => controller.updateMenuState(liveInput: true),
        );
        expect(item('Stop Live Feed')['enabled'], isTrue);
        await expectMenuUpdate(
          () => controller.updateMenuState(liveInput: false),
        );
        expect(item('Live Feed...')['enabled'], isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'native Save Audio invokes a picker for the explicitly chosen format',
    (tester) async {
      FilePickerMacOS.registerWith();
      const pickerChannel = MethodChannel(
        'miguelruivo.flutter.plugins.filepicker',
      );
      String? pickerAnswer;
      final pickerCalls = <Map<Object?, Object?>>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(pickerChannel, (
        call,
      ) async {
        expect(call.method, 'saveFile');
        pickerCalls.add(call.arguments as Map<Object?, Object?>);
        return pickerAnswer;
      });
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          pickerChannel,
          null,
        ),
      );
      final menuUpdates = <MethodCall>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(menuChannel, (
        call,
      ) async {
        if (call.method == 'Menu.setMenus') menuUpdates.add(call);
        return null;
      });
      final controller = _DesktopMenuController()
        ..updateMenuState(audioExport: true, completeDocument: true);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(home: ReadAloudScreen(controller: controller)),
      );
      await tester.pumpAndSettle();

      Future<void> select(String title, String? answer) async {
        pickerAnswer = answer;
        final item = _serializedMenuItems(
          menuUpdates.last.arguments,
        ).singleWhere((item) => item['label'] == title);
        await binding.defaultBinaryMessenger.handlePlatformMessage(
          menuChannel.name,
          menuChannel.codec.encodeMethodCall(
            MethodCall('Menu.selectedCallback', item['id']),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      await select('Save Audio as FLAC...', null);
      expect(controller.exportRequests, isEmpty);
      await select('Save Audio as FLAC...', '/chosen/Book.FLAC');
      await select('Save Audio...', '/chosen/Book');
      expect(pickerCalls.map((call) => call['allowedExtensions']), [
        ['flac'],
        ['flac'],
        ['wav'],
      ]);
      expect(pickerCalls.first['fileName'], endsWith('.flac'));
      expect(pickerCalls.last['fileName'], endsWith('.wav'));
      expect(controller.exportRequests, [
        ('/chosen/Book.FLAC', AudioExportFormat.flac),
        ('/chosen/Book.wav', AudioExportFormat.wav),
      ]);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'desktop shell hides the overflow menu and registers native menus',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      final controller = ReaderController(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: _FakeTtsEngine(),
        enablePlatformIntakeChannels: false,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(home: ReadAloudScreen(controller: controller)),
      );
      await tester.pump();

      expect(find.byKey(const Key('reader-overflow-menu')), findsNothing);
      expect(find.byType(PlatformMenuBar), findsOneWidget);
      expect(find.byType(AppBar), findsNothing);

      final menuBar = tester.widget<PlatformMenuBar>(
        find.byType(PlatformMenuBar),
      );
      final labels = _collectMenuLabels(menuBar.menus).toList(growable: false);

      expect(labels, contains('Read Aloud'));
      expect(labels, contains('File'));
      expect(labels, contains('Open Document...'));
      expect(labels, contains('Paste Text...'));
      expect(labels, contains('Load Sample'));
      expect(labels, contains('Save Audio...'));
      expect(labels, contains('Reader Options...'));
      expect(labels, contains('Help'));
      expect(labels, contains('Open Source Notices'));

      final help = menuBar.menus.whereType<PlatformMenu>().singleWhere(
        (menu) => menu.label == 'Help',
      );
      help.menus.single.onSelected!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(OpenSourceNoticesScreen), findsOneWidget);
      final document = controller.document;
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(OpenSourceNoticesScreen), findsNothing);
      expect(identical(controller.document, document), isTrue);

      debugDefaultTargetPlatformOverride = null;
    },
  );
}

ReadAloudApp _testApp() {
  final controller = ReaderController(
    preferencesService: _MemoryReaderPreferencesService(),
    ttsEngine: _FakeTtsEngine(),
    enablePlatformIntakeChannels: false,
  );
  addTearDown(controller.dispose);
  return ReadAloudApp(controller: controller);
}

Iterable<String> _collectMenuLabels(Iterable<PlatformMenuItem> items) sync* {
  for (final item in items) {
    if (item is PlatformMenu) {
      if (item.label.isNotEmpty) {
        yield item.label;
      }
      yield* _collectMenuLabels(item.menus);
      continue;
    }
    if (item is PlatformMenuItemGroup) {
      yield* _collectMenuLabels(item.members);
      continue;
    }
    if (item.label.isNotEmpty) {
      yield item.label;
    }
  }
}

Iterable<Map<Object?, Object?>> _serializedMenuItems(Object? value) sync* {
  if (value is Map) {
    yield value;
    for (final child in value.values) {
      yield* _serializedMenuItems(child);
    }
  } else if (value is Iterable) {
    for (final child in value) {
      yield* _serializedMenuItems(child);
    }
  }
}

class _DesktopMenuController extends ReaderController {
  _DesktopMenuController()
    : super(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: _FakeTtsEngine(),
        enablePlatformIntakeChannels: false,
      );

  bool _exporting = false;
  bool _completeDocument = false;
  bool _audioExport = false;
  bool _liveInput = false;
  final exportRequests = <(String, AudioExportFormat)>[];

  @override
  bool get isExporting => _exporting;
  @override
  bool get hasCompleteDocumentSnapshot => _completeDocument;
  @override
  bool get canExportAudio => _audioExport;
  @override
  bool get canExportFlac => _audioExport;
  @override
  bool get isLiveReadEnabled => _liveInput;

  @override
  Future<TtsExportResult?> exportAudioToPath(
    String outputPath, {
    AudioExportFormat format = AudioExportFormat.wav,
    Future<void>? cancelled,
    void Function(StoredRenderedScene)? onCommittedScene,
  }) async {
    exportRequests.add((outputPath, format));
    return null;
  }

  void updateMenuState({
    bool? exporting,
    bool? completeDocument,
    bool? audioExport,
    bool? liveInput,
  }) {
    _exporting = exporting ?? _exporting;
    _completeDocument = completeDocument ?? _completeDocument;
    _audioExport = audioExport ?? _audioExport;
    _liveInput = liveInput ?? _liveInput;
    notifyListeners();
  }
}

class _TestAppearanceShell extends StatelessWidget {
  const _TestAppearanceShell({required this.controller});

  final ReaderController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        return MaterialApp(
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          themeMode: controller.appearanceMode.themeMode,
          home: const Scaffold(body: Text('Appearance Shell')),
        );
      },
    );
  }
}

class _MemoryReaderPreferencesService extends ReaderPreferencesService {
  _MemoryReaderPreferencesService({String engineId = ''})
    : _preferences = ReaderPreferences(
        ttsEngineId: engineId,
        fontFamily: ReaderPreferences.defaultFontFamily,
        fontScale: ReaderPreferences.defaultFontScale,
        appearanceMode: ReaderAppearanceMode.system,
        multiVoiceEnabled: ReaderPreferences.defaultMultiVoiceEnabled,
        voiceSpeeds: <String, double>{},
        storedDocumentCastVoiceAssignments: <String, Map<String, String>>{},
      );
  ReaderPreferences _preferences;

  @override
  Future<ReaderPreferences> load() async => _preferences;

  @override
  Future<void> save({
    bool activityExpanded = false,
    String ttsEngineId = ReaderPreferences.defaultTtsEngineId,
    int voxtralQuantizationBits = 0,
    required String fontFamily,
    required double fontScale,
    required ReaderAppearanceMode appearanceMode,
    required bool multiVoiceEnabled,
    required Map<String, double> voiceSpeeds,
    required Map<String, Map<String, String>>
    storedDocumentCastVoiceAssignments,
    Map<String, String> sourceVoiceDocumentIds = const {},
    CharacterStoreSnapshot? characterSnapshot,
    ReaderResumeState? resumeState,
    String? selectedVoiceId,
    Map<String, String> narratorVoiceIds = const {},
    String? lastOpenedDocumentPath,
    String? lastOpenedDocumentAccessToken,
    String? lastOpenedDirectoryPath,
    String? lastOpenedDirectoryAccessToken,
  }) async {
    _preferences = ReaderPreferences(
      activityExpanded: activityExpanded,
      ttsEngineId: ttsEngineId,
      voxtralQuantizationBits: voxtralQuantizationBits,
      selectedVoiceId: selectedVoiceId,
      narratorVoiceIds: Map.of(narratorVoiceIds),
      voiceSpeeds: Map<String, double>.from(voiceSpeeds),
      fontFamily: fontFamily,
      fontScale: fontScale,
      appearanceMode: appearanceMode,
      multiVoiceEnabled: multiVoiceEnabled,
      storedDocumentCastVoiceAssignments: Map<String, Map<String, String>>.from(
        storedDocumentCastVoiceAssignments.map(
          (key, value) => MapEntry(key, Map<String, String>.from(value)),
        ),
      ),
      sourceVoiceDocumentIds: Map.of(sourceVoiceDocumentIds),
      resumeState: resumeState,
      lastOpenedDocumentPath: lastOpenedDocumentPath,
      lastOpenedDocumentAccessToken: lastOpenedDocumentAccessToken,
      lastOpenedDirectoryPath: lastOpenedDirectoryPath,
      lastOpenedDirectoryAccessToken: lastOpenedDirectoryAccessToken,
    );
  }
}

class _DownloadProgressEngine extends _FakeTtsEngine
    implements TtsResourceProgressCapable {
  void Function(TtsResourceProgress?)? _report;
  @override
  set onResourceProgress(void Function(TtsResourceProgress?)? callback) =>
      _report = callback;
  void report(TtsResourceProgress value) => _report?.call(value);
}

class _FakeTtsEngine implements TtsEngine {
  void Function(String message)? _onError;

  @override
  set onActivity(void Function(TtsPlaybackActivity activity)? callback) {}

  @override
  set onComplete(void Function()? callback) {}

  @override
  set onDebugTrace(void Function(TtsDebugTraceSnapshot trace)? callback) {}

  @override
  set onError(void Function(String message)? callback) => _onError = callback;

  @override
  set onProgress(void Function(TtsProgressUpdate update)? callback) {}

  @override
  set onStart(void Function()? callback) {}

  @override
  set onStatus(void Function(String? message)? callback) {}

  @override
  void dispose() {}

  @override
  Future<void> initialize() async {}

  @override
  Future<List<VoiceProfile>> loadVoices() async {
    return const <VoiceProfile>[
      VoiceProfile(
        id: 'af_bella',
        label: 'Bella',
        locale: 'en-US',
        rawValue: <String, dynamic>{'name': 'Bella', 'locale': 'en-US'},
      ),
    ];
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> selectVoice(VoiceProfile voice) async {}

  @override
  Future<void> setSpeechRate(double multiplier) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> speak(TtsSpeakRequest request) async {}

  @override
  Future<void> stop() async {}

  void emitError(String message) {
    _onError?.call(message);
  }
}

class _AccessibleTtsEngine extends _FakeTtsEngine {
  void Function()? _start;
  void Function(TtsPlaybackActivity)? _activity;
  void Function(TtsProgressUpdate)? _progress;
  final firstSpeak = Completer<void>();
  int speakCount = 0;
  int pauseCount = 0;

  @override
  set onStart(void Function()? callback) => _start = callback;

  @override
  set onActivity(void Function(TtsPlaybackActivity)? callback) =>
      _activity = callback;

  @override
  set onProgress(void Function(TtsProgressUpdate)? callback) =>
      _progress = callback;

  void progress(TtsProgressUpdate update) => _progress?.call(update);

  @override
  Future<void> speak(TtsSpeakRequest request) async {
    speakCount += 1;
    if (!firstSpeak.isCompleted) firstSpeak.complete();
    _activity?.call(
      const TtsPlaybackActivity(phase: TtsPlaybackPhase.buffering),
    );
  }

  void start() {
    _activity?.call(const TtsPlaybackActivity(phase: TtsPlaybackPhase.playing));
    _start?.call();
  }

  @override
  Future<void> pause() async {
    pauseCount += 1;
    _activity?.call(const TtsPlaybackActivity.idle());
  }
}

class _FakeExportCapableTtsEngine extends _FakeTtsEngine
    implements AudioExportCapable {
  @override
  Future<TtsExportResult> exportAudio(TtsExportRequest request) async {
    return TtsExportResult(
      outputPath: request.outputPath,
      sidecarPath: '${request.outputPath}.json',
      duration: const Duration(seconds: 1),
      chunkCount: 1,
      voiceId: 'af_bella',
      rate: 1.0,
      engineId: 'fake',
      engineVersion: 'test',
    );
  }
}

Future<void> _awaitSpeak(
  WidgetTester tester,
  _AccessibleTtsEngine engine,
) async {
  for (var attempt = 0; attempt < 300 && engine.speakCount == 0; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
}

class _AssignmentUiController extends ReaderController {
  _AssignmentUiController()
    : super(
        preferencesService: _MemoryReaderPreferencesService(),
        ttsEngine: _FakeTtsEngine(),
        enablePlatformIntakeChannels: false,
      );
  VoiceAssignmentState snapshot = VoiceAssignmentState();
  int retryCalls = 0;
  @override
  VoiceAssignmentState get voiceAssignmentState => snapshot;
  void updateAssignment(VoiceAssignmentPhase phase, {bool initial = false}) {
    snapshot = VoiceAssignmentState(
      requestedRevision: 2,
      effectiveRevision: 1,
      requestedDefaultVoiceId: 'am_michael',
      effectiveDefaultVoiceId: 'af_bella',
      phase: phase,
      isInitialBuffering: initial,
    );
    notifyListeners();
  }

  @override
  Future<void> retryVoiceAssignments() async {
    retryCalls++;
  }
}

class _FailedSessionEngine extends _FakeTtsEngine {
  final release = Completer<void>();
  @override
  Future<void> initialize() async {
    await release.future;
    throw StateError('offline model unavailable');
  }
}
