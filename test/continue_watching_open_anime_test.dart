// 0.2.34: "Open Anime" in the Continue Watching long-press menu.
//
// User report 2026-12-03: tapping a Continue Watching card
// resumes playback, so there was no way to reach the episode
// list from Continue Watching. The sheet now has "Open Anime"
// first (above "Move to Watching"): it opens the Detail
// screen for that anime WITHOUT playing — onOpenAnime, never
// onWatchNow.
import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/screens/home_screen.dart';
import 'package:anibee/services/airing_service.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async => null,
    );
  });

  const Anime anime = Anime(
    id: 'cw-open-anime-test',
    anilistId: 20975,
    title: 'Open Anime Test Title',
    rating: 7.5,
    year: 2025,
    episodeCount: 12,
    genres: <String>['Fantasy'],
    synopsis: '',
    gradient: <Color>[Colors.black],
    seasonNumber: 2,
  );

  AniListService emptyService() {
    return AniListService(
      client: MockClient((http.Request req) async {
        return http.Response(
          jsonEncode(<String, dynamic>{
            'data': <String, dynamic>{
              'Page': <String, dynamic>{'media': <dynamic>[]},
            },
          }),
          200,
        );
      }),
    );
  }

  testWidgets('long-press -> Open Anime opens Detail, never plays',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final SettingsStore store = await SettingsStore.load();
    await store.recordWatch(
      anime: anime,
      episode: 1,
      positionSeconds: 300,
      durationSeconds: 1400,
    );

    Anime? opened;
    bool watchNowCalled = false;
    final AniListService anilist = emptyService();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomeScreen(
            store: store,
            anilist: anilist,
            airing: AiringService(anilist: anilist),
            airingNotifications: null,
            onOpenAnime: (Anime a) => opened = a,
            onWatchNow: (_) => watchNowCalled = true,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('CONTINUE WATCHING'), findsOneWidget);
    expect(find.text(anime.title), findsOneWidget);

    // Long-press opens the sheet; Open Anime is first,
    // above Move to Watching.
    await tester.longPress(find.text(anime.title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Open Anime'), findsOneWidget);
    expect(find.text('Move to Watching'), findsOneWidget);

    await tester.tap(find.text('Open Anime'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Detail opened for THIS anime (id + season carried),
    // playback never started, card stays in the row.
    expect(opened, isNotNull);
    expect(opened!.id, anime.id);
    expect(opened!.anilistId, anime.anilistId);
    expect(opened!.seasonNumber, anime.seasonNumber);
    expect(watchNowCalled, isFalse);
    expect(find.text('Open Anime'), findsNothing);
    expect(find.text(anime.title), findsOneWidget);
    expect(store.watchHistory, hasLength(1));
  });
}
