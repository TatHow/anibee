import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/screens/collection_screen.dart';
import 'package:anibee/screens/settings_screen.dart';
import 'package:anibee/services/error_log.dart';
import 'package:anibee/settings_store.dart';
import 'package:anibee/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Anime hostileAnime({
  required String id,
  int? anilistId,
  String title = 'Hostile title',
  String? posterUrl,
  List<Color> gradient = const <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
  int episodeCount = 0,
  int? currentEpisode,
  int? minutesLeft,
}) {
  return Anime(
    id: id,
    title: title,
    rating: double.nan,
    year: -1,
    episodeCount: episodeCount,
    genres: const <String>[],
    synopsis: '',
    gradient: gradient,
    posterUrl: posterUrl,
    anilistId: anilistId,
    currentEpisode: currentEpisode,
    minutesLeft: minutesLeft,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async => null,
    );
  });

  test(
    'duplicate synced AniList ids with different local ids do not throw',
    () {
      final Anime catalogue = hostileAnime(id: 'gintama', anilistId: 918);
      final Anime savedFromCatalogue = hostileAnime(
        id: 'gintama',
        anilistId: 918,
        title: 'Gintama saved',
      );
      final Anime savedFromAnilist = hostileAnime(
        id: 'anilist-918',
        anilistId: 918,
        title: 'Gintama synced',
      );

      final List<Anime> merged = CollectionScreen.mergeCatalogue(
        <Anime>[catalogue],
        <Anime>[savedFromCatalogue, savedFromAnilist],
      );

      expect(merged, hasLength(1));
      expect(merged.single.anilistId, 918);
    },
  );

  test('hostile persisted collection data is skipped per entry', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'synced_anime': jsonEncode(<String, Object?>{
        'good': hostileAnime(id: 'good', anilistId: 1).toJson(),
        'bad-types': <String, Object?>{
          'id': 42,
          'title': <String>['not', 'a', 'title'],
          'rating': 'high',
          'genres': 'Action',
          'synopsis': 7,
          'posterUrl': false,
          'isSaved': 'yes',
        },
        'also-good': hostileAnime(id: 'also-good', anilistId: 2).toJson(),
      }),
      'progress_eps': jsonEncode(<String, Object?>{'al:1': 3, 'bad': 'three'}),
      'list_status': jsonEncode(<String, Object?>{
        'al:1': 'watching',
        'al:2': 'not-a-real-status',
        'bad': 9,
      }),
    });

    final SettingsStore store = await SettingsStore.load();

    expect(store.syncedAnime.keys, containsAll(<String>['good', 'also-good']));
    expect(store.progressEpisodes['al:1'], 3);
    expect(store.listStatus['al:1'], 'watching');
    expect(store.listStatus.containsKey('al:2'), isFalse);
  });

  testWidgets('collection renders hostile real-world entries', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SettingsStore store = await SettingsStore.load();
    final List<Anime> entries = <Anime>[
      hostileAnime(id: 'gintama', anilistId: 918, title: 'Gintama'),
      hostileAnime(id: 'anilist-918', anilistId: 918, title: 'Gintama'),
      hostileAnime(
        id: 'empty-everything',
        title: '   ',
        posterUrl: '',
        gradient: const <Color>[],
        episodeCount: -5,
        currentEpisode: -2,
        minutesLeft: -30,
      ),
      hostileAnime(
        id: 'unicode',
        title: '進撃の巨人 🎬\uD800 broken surrogate',
        posterUrl: 'not a url',
        gradient: const <Color>[Colors.red],
        episodeCount: 1,
        currentEpisode: 999,
        minutesLeft: 999999,
      ),
    ];
    for (final Anime anime in entries) {
      await store.setListStatus(anime, 'watching');
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(Colors.white),
        home: Scaffold(
          body: CollectionScreen(
            store: store,
            onOpenAnime: (_) {},
            onBrowse: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(tester.takeException(), isNull);
    expect(find.text('Collection'), findsOneWidget);
    expect(find.textContaining('Watching ('), findsOneWidget);
  });

  test(
    'saving same AniList title under two local ids keeps one entry',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SettingsStore store = await SettingsStore.load();
      await store.setListStatus(
        hostileAnime(id: 'gintama', anilistId: 918, title: 'Gintama'),
        'watching',
      );
      await store.setListStatus(
        hostileAnime(id: 'anilist-918', anilistId: 918, title: 'Gintama'),
        'watching',
      );
      expect(store.syncedAnime, hasLength(1));
      expect(store.syncedAnime.values.single.anilistId, 918);
    },
  );

  testWidgets('captured error is readable from Settings About', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ErrorLog.record(
      FlutterErrorDetails(
        exception: StateError('collection boom'),
        stack: StackTrace.current,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(Colors.white),
        home: const Scaffold(
          body: SingleChildScrollView(
            child: SettingsAboutSection(versionLabel: '2.4.8'),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Last app error'), findsOneWidget);
    await tester.tap(find.text('Last app error'));
    await tester.pumpAndSettle();
    expect(find.textContaining('collection boom'), findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    ErrorLog.lastError.value = null;
  });
}
