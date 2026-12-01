import 'package:read_aloud/src/models/character.dart';
import 'package:read_aloud/src/models/cast_voice_assignment.dart';
import 'package:read_aloud/src/services/kokoro_voice_catalog.dart';
import 'package:read_aloud/src/services/mlx_speech_worker_processor.dart';
import 'package:read_aloud/src/services/mlx_voice_library.dart';
import 'package:read_aloud/src/services/work_character_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:read_aloud/src/models/reader_appearance_mode.dart';
import 'package:read_aloud/src/models/reader_resume_state.dart';
import 'package:read_aloud/src/services/reader_preferences_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('ReaderPreferencesService', () {
    test(
      'Activity defaults quiet and persists an explicit expanded choice',
      () async {
        final service = ReaderPreferencesService();
        expect((await service.load()).activityExpanded, isFalse);
        await service.save(
          activityExpanded: true,
          fontFamily: 'serif',
          fontScale: 1,
          appearanceMode: ReaderAppearanceMode.system,
          multiVoiceEnabled: true,
          voiceSpeeds: {},
          storedDocumentCastVoiceAssignments: {},
        );
        expect((await service.load()).activityExpanded, isTrue);
      },
    );
    test('narrator engine scopes preserve unresolved and legacy IDs', () async {
      final service = ReaderPreferencesService();
      await service.save(
        ttsEngineId: 'kokoro',
        selectedVoiceId: 'legacy-unavailable',
        narratorVoiceIds: {
          'kokoro': 'legacy-unavailable',
          'fish_drama3': 'fish-reference',
        },
        fontFamily: 'serif',
        fontScale: 1,
        appearanceMode: ReaderAppearanceMode.system,
        multiVoiceEnabled: true,
        voiceSpeeds: {},
        storedDocumentCastVoiceAssignments: {},
      );
      final restored = await service.load();
      expect(restored.selectedVoiceId, 'legacy-unavailable');
      expect(restored.narratorVoiceIds, {
        'kokoro': 'legacy-unavailable',
        'fish_drama3': 'fish-reference',
      });
    });

    test(
      'legacy Kokoro profile and edited cast retain their preset IDs',
      () async {
        const workId = 'legacy-book';
        const castId = 'cast_character_mara';
        const narrator = 'af_bella';
        const savedCastVoice = 'am_michael';
        const editedCastVoice = 'am_fenrir';
        SharedPreferences.setMockInitialValues({
          'reader.ttsEngineId': 'kokoro',
          'reader.selectedVoiceId': narrator,
          'reader.voiceSpeeds': '{"af_bella":1.15,"am_michael":0.9}',
          'reader.storedDocumentCastVoiceAssignments':
              '{"$workId":{"$castId":"$savedCastVoice"}}',
          'reader.sourceVoiceDocumentIds': '{"legacy-source":"$workId"}',
        });
        final service = ReaderPreferencesService();
        final profile = await service.load();
        final cast = profile.characterSnapshot!.restore();
        final kokoroVoices = KokoroVoiceCatalog.profilesForIds(
          KokoroVoiceCatalog.bundledVoiceIds,
        );
        CastVoiceAssignment? resolveKokoro(WorkCharacterStore owner) => owner
            .resolve(
              workId: workId,
              engineId: 'kokoro',
              voices: kokoroVoices,
              narratorVoiceId: narrator,
            )
            .forCastId(castId);

        expect(profile.ttsEngineId, 'kokoro');
        expect(profile.selectedVoiceId, narrator);
        expect(resolveKokoro(cast)?.effectiveVoiceId, savedCastVoice);

        await MlxVoiceLibrary.load();
        const fishEngine = 'fish_drama3_4bit';
        final fishVoices = mlxVoicesFor(fishEngine);
        final fishVoiceIds = fishVoices.map((voice) => voice.id).toSet();
        expect(fishVoiceIds, isNotEmpty);
        expect(
          fishVoiceIds.intersection({
            narrator,
            savedCastVoice,
            editedCastVoice,
          }),
          isEmpty,
        );

        final fishAssignment = cast
            .resolve(
              workId: workId,
              engineId: fishEngine,
              voices: fishVoices,
              narratorVoiceId: defaultVoiceIdFor(fishEngine),
            )
            .forCastId(castId)!;
        expect(
          fishAssignment.decisionKind,
          VoiceAssignmentDecisionKind.automatic,
        );
        expect(fishVoiceIds, contains(fishAssignment.effectiveVoiceId));
        expect(cast.selections(workId), {castId: savedCastVoice});

        cast.select(workId, castId, editedCastVoice);
        await service.save(
          ttsEngineId: profile.ttsEngineId,
          selectedVoiceId: profile.selectedVoiceId,
          narratorVoiceIds: const {'kokoro': narrator},
          fontFamily: profile.fontFamily,
          fontScale: profile.fontScale,
          appearanceMode: profile.appearanceMode,
          multiVoiceEnabled: profile.multiVoiceEnabled,
          voiceSpeeds: profile.voiceSpeeds,
          storedDocumentCastVoiceAssignments: cast.legacySelections,
          sourceVoiceDocumentIds: profile.sourceVoiceDocumentIds,
          characterSnapshot: cast.snapshot(),
        );

        final restored = await ReaderPreferencesService().load();
        final restoredCast = restored.characterSnapshot!.restore();
        expect(restored.ttsEngineId, 'kokoro');
        expect(restored.selectedVoiceId, narrator);
        expect(restored.narratorVoiceIds, {'kokoro': narrator});
        expect(restored.voiceSpeeds, {narrator: 1.15, savedCastVoice: 0.9});
        expect(restored.sourceVoiceDocumentIds, {'legacy-source': workId});
        expect(resolveKokoro(restoredCast)?.effectiveVoiceId, editedCastVoice);
        final selection = restoredCast.character(workId, castId)!.selectedVoice;
        expect(selection.mode, VoiceSelectionMode.explicit);
        expect(selection.revision, 2);
      },
    );

    test(
      'VS17 migration writes one owner; Reset and aliases survive a preference reload',
      () async {
        SharedPreferences.setMockInitialValues({
          'reader.storedDocumentCastVoiceAssignments':
              '{"old-work":{"cast_narrator":"voice-a"}}',
        });
        final service = ReaderPreferencesService();
        final initial = await service.load();
        final owner = WorkCharacterStore()
          ..migrateLegacy(initial.storedDocumentCastVoiceAssignments);
        owner.select('old-work', 'cast_narrator', null);
        owner.associate('old-work', 'canonical');
        await service.save(
          fontFamily: 'serif',
          fontScale: 1,
          appearanceMode: ReaderAppearanceMode.system,
          multiVoiceEnabled: true,
          voiceSpeeds: {},
          storedDocumentCastVoiceAssignments: {},
          characterSnapshot: owner.snapshot(),
        );
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.containsKey('reader.storedDocumentCastVoiceAssignments'),
          isFalse,
        );
        final restored = (await service.load()).characterSnapshot!.restore();
        restored.migrateLegacy(initial.storedDocumentCastVoiceAssignments);
        expect(
          restored.character('canonical', 'cast_narrator')!.selectedVoice.mode,
          VoiceSelectionMode.automatic,
        );
        expect(
          restored
              .character('canonical', 'cast_narrator')!
              .selectedVoice
              .revision,
          2,
        );
      },
    );

    test(
      'VS18 unreadable future character storage is preserved and cannot be overwritten by defaults',
      () async {
        const text = '{"schema":999,"valuable":"future data"}';
        SharedPreferences.setMockInitialValues({
          'reader.workCharacters.v1': text,
        });
        final service = ReaderPreferencesService();
        await expectLater(service.load(), throwsFormatException);
        await expectLater(
          service.save(
            fontFamily: 'serif',
            fontScale: 1,
            appearanceMode: ReaderAppearanceMode.system,
            multiVoiceEnabled: true,
            voiceSpeeds: {},
            storedDocumentCastVoiceAssignments: {},
            characterSnapshot: WorkCharacterStore().snapshot(),
          ),
          throwsStateError,
        );
        expect(
          (await SharedPreferences.getInstance()).getString(
            'reader.workCharacters.v1',
          ),
          text,
        );
      },
    );
    test('persists the selected Voxtral precision', () async {
      final service = ReaderPreferencesService();
      for (final bits in [4, 0]) {
        await service.save(
          voxtralQuantizationBits: bits,
          fontFamily: ReaderPreferences.defaultFontFamily,
          fontScale: 1,
          appearanceMode: ReaderAppearanceMode.system,
          multiVoiceEnabled: true,
          voiceSpeeds: {},
          storedDocumentCastVoiceAssignments: {},
        );
        expect((await service.load()).voxtralQuantizationBits, bits);
      }
    });
    test('loads defaults when no preferences are stored', () async {
      final service = ReaderPreferencesService();
      final preferences = await service.load();

      expect(preferences.voxtralQuantizationBits, 0);
      expect(preferences.hasExplicitTtsEngineChoice, false);

      expect(preferences.fontFamily, ReaderPreferences.defaultFontFamily);
      expect(preferences.fontScale, ReaderPreferences.defaultFontScale);
      expect(preferences.appearanceMode, ReaderAppearanceMode.system);
      expect(
        preferences.multiVoiceEnabled,
        ReaderPreferences.defaultMultiVoiceEnabled,
      );
      expect(preferences.selectedVoiceId, isNull);
      expect(preferences.voiceSpeeds, isEmpty);
      expect(preferences.storedDocumentCastVoiceAssignments, isEmpty);
      expect(preferences.sourceVoiceDocumentIds, isEmpty);
      expect(preferences.resumeState, isNull);
      expect(preferences.lastOpenedDocumentPath, isNull);
      expect(preferences.lastOpenedDocumentAccessToken, isNull);
      expect(preferences.lastOpenedDirectoryPath, isNull);
      expect(preferences.lastOpenedDirectoryAccessToken, isNull);
    });

    test(
      'unset, explicit Kokoro and unknown choices survive saves distinctly',
      () async {
        final service = ReaderPreferencesService();
        for (final id in ['', 'kokoro', 'future_engine_variant']) {
          await service.save(
            ttsEngineId: id,
            fontFamily: 'serif',
            fontScale: 1,
            appearanceMode: ReaderAppearanceMode.system,
            multiVoiceEnabled: true,
            voiceSpeeds: {},
            storedDocumentCastVoiceAssignments: {},
          );
          final value = await service.load();
          expect(value.ttsEngineId, id);
          expect(value.hasExplicitTtsEngineChoice, id.isNotEmpty);
          expect(
            (await SharedPreferences.getInstance()).containsKey(
              'reader.ttsEngineId',
            ),
            id.isNotEmpty,
          );
        }
      },
    );

    test('persists last opened document and folder paths', () async {
      final service = ReaderPreferencesService();

      await service.save(
        selectedVoiceId: 'af_bella',
        sourceVoiceDocumentIds: const {'source-revision': 'doc_love'},
        voiceSpeeds: const <String, double>{'af_bella': 1.15},
        fontFamily: 'sans-serif',
        fontScale: 1.2,
        appearanceMode: ReaderAppearanceMode.dark,
        multiVoiceEnabled: false,
        storedDocumentCastVoiceAssignments: const <String, Map<String, String>>{
          'doc_love': <String, String>{
            'cast_narrator': 'af_heart',
            'cast_character_jennifer': 'am_michael',
          },
        },
        resumeState: const ReaderResumeState(
          documentPath: '/tmp/books/love.txt',
          wordIndex: 42,
          wordIndexWithinSegment: 3,
          segmentTextAnchor: 'A remembered sentence anchor.',
          anchorWordText: 'sentence',
        ),
        lastOpenedDocumentPath: '/tmp/books/love.txt',
        lastOpenedDocumentAccessToken: 'bookmark-token',
        lastOpenedDirectoryPath: '/tmp/books',
        lastOpenedDirectoryAccessToken: 'folder-bookmark-token',
      );

      final preferences = await service.load();
      expect(preferences.selectedVoiceId, 'af_bella');
      expect(preferences.sourceVoiceDocumentIds, {
        'source-revision': 'doc_love',
      });
      expect(preferences.voiceSpeeds['af_bella'], 1.15);
      expect(preferences.fontFamily, 'sans-serif');
      expect(preferences.fontScale, 1.2);
      expect(preferences.appearanceMode, ReaderAppearanceMode.dark);
      expect(preferences.multiVoiceEnabled, isFalse);
      expect(
        preferences.storedDocumentCastVoiceAssignments,
        const <String, Map<String, String>>{
          'doc_love': <String, String>{
            'cast_narrator': 'af_heart',
            'cast_character_jennifer': 'am_michael',
          },
        },
      );
      expect(preferences.resumeState, isNotNull);
      expect(preferences.resumeState!.documentPath, '/tmp/books/love.txt');
      expect(preferences.resumeState!.wordIndex, 42);
      expect(preferences.resumeState!.wordIndexWithinSegment, 3);
      expect(
        preferences.resumeState!.segmentTextAnchor,
        'A remembered sentence anchor.',
      );
      expect(preferences.resumeState!.anchorWordText, 'sentence');
      expect(preferences.lastOpenedDocumentPath, '/tmp/books/love.txt');
      expect(preferences.lastOpenedDocumentAccessToken, 'bookmark-token');
      expect(preferences.lastOpenedDirectoryPath, '/tmp/books');
      expect(
        preferences.lastOpenedDirectoryAccessToken,
        'folder-bookmark-token',
      );
    });
  });
}
