import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/player/trailer_player.dart';
import 'package:anibee/screens/detail_screen.dart';
import 'package:anibee/services/airing_notifications.dart';
import 'package:anibee/services/airing_service.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/services/app_services.dart';
import 'package:anibee/services/debrid_service.dart';
import 'package:anibee/services/download_service.dart';
import 'package:anibee/services/miruro_resolver.dart';
import 'package:anibee/services/oauth_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2.4 season reliability: the Demon Slayer phone report — Detail
/// opened on one flat 001-063 list with NO season pills, and "kavi
/// dikhrha kavi nahi" (sometimes the pills showed, sometimes not).
///
/// Root causes (all three fixed in 2.4):
/// 1. The catalogue entry carried the merged franchise total (63)
///    instead of S1's 26, so the opening list was flat 001-063.
/// 2. The season walk swallowed every failure: one 429'd hop
///    truncated the chain to < 2 and the selector silently never
///    appeared — indistinguishable from a genuinely single-season
///    title, and a later reopen (rate limit cleared) showed the
///    pills, hence the intermittency.
/// 3. Even when the chain landed, the episode list was never
///    rebuilt from the current season's true episode count.
///
/// Harness copied from detail_season_selector_test.dart.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  setUpAll(() {
    MediaKit.ensureInitialized();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.alexmercerind/media_kit_video'),
      (MethodCall call) async {
        if (call.method == 'VideoOutputManager.Create') {
          final Map<Object?, Object?> args =
              call.arguments as Map<Object?, Object?>;
          final int handle = int.parse(args['handle'] as String);
          await messenger.handlePlatformMessage(
            'com.alexmercerind/media_kit_video',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('VideoOutput.Resize', <String, Object>{
                'handle': handle,
                'rect': <String, Object>{
                  'left': 0.0,
                  'top': 0.0,
                  'width': 800.0,
                  'height': 600.0,
                },
                'id': 1,
              }),
            ),
            null,
          );
        }
        return null;
      },
    );
  });

  // Demon Slayer exactly as the phone opened it: the merged 63
  // (the catalogue said 63 before 2.4 fixed it to 26) with the
  // correct S1 anilistId. The chain must rebuild the list to 26.
  const Anime demonSlayer = Anime(
    id: 'demon-slayer',
    title: 'Demon Slayer: Kimetsu no Yaiba',
    rating: 4.3,
    year: 2019,
    episodeCount: 63,
    genres: <String>['Action'],
    synopsis: 'Test anime for the season reliability test.',
    gradient: <Color>[Color(0xFF2A2A3A), Color(0xFF101018)],
    anilistId: 101922,
  );

  // The real chain (verified against Kitsu 2026-12-05): S1 101922
  // (26) -> Mugen Train movie 112151 (1) -> S2 Yuukaku 142329 (11)
  // -> S3 Katanakaji 145139 (11) -> S4 Hashira Geiko 166240 (8).
  // The movie sits between S1 and S2 in the relation graph; the
  // walk passes through it and the displayed chain drops it.
  const Map<int, ({String format, int episodes, int? prequel, int? sequel})>
  chain = <int, ({String format, int episodes, int? prequel, int? sequel})>{
    101922: (format: 'TV', episodes: 26, prequel: null, sequel: 112151),
    112151: (format: 'MOVIE', episodes: 1, prequel: 101922, sequel: 142329),
    142329: (format: 'TV', episodes: 11, prequel: 112151, sequel: 145139),
    145139: (format: 'TV', episodes: 11, prequel: 142329, sequel: 166240),
    166240: (format: 'TV', episodes: 8, prequel: 145139, sequel: null),
  };

  Map<String, dynamic> relationsJson(int id) {
    final ({String format, int episodes, int? prequel, int? sequel}) node =
        chain[id]!;
    final List<Map<String, dynamic>> edges = <Map<String, dynamic>>[];
    if (node.prequel != null) {
      edges.add(<String, dynamic>{
        'relationType': 'PREQUEL',
        'node': <String, dynamic>{
          'id': node.prequel,
          'title': <String, dynamic>{
            'romaji': 'Demon Slayer',
            'english': 'Demon Slayer',
          },
          'format': chain[node.prequel]!.format,
          'episodes': chain[node.prequel]!.episodes,
          'seasonYear': 2019,
        },
      });
    }
    if (node.sequel != null) {
      edges.add(<String, dynamic>{
        'relationType': 'SEQUEL',
        'node': <String, dynamic>{
          'id': node.sequel,
          'title': <String, dynamic>{
            'romaji': 'Demon Slayer',
            'english': 'Demon Slayer',
          },
          'format': chain[node.sequel]!.format,
          'episodes': chain[node.sequel]!.episodes,
          'seasonYear': 2020,
        },
      });
    }
    return <String, dynamic>{
      'data': <String, dynamic>{
        'Media': <String, dynamic>{
          'id': id,
          'title': <String, dynamic>{
            'romaji': 'Demon Slayer: Kimetsu no Yaiba',
            'english': 'Demon Slayer: Kimetsu no Yaiba',
          },
          'format': node.format,
          'episodes': node.episodes,
          'seasonYear': 2019,
          'relations': <String, dynamic>{'edges': edges},
        },
      },
    };
  }

  /// Mock AniList serving the Demon Slayer chain. [failFirst]
  /// rate-limits (429) the first N relation requests, then succeeds
  /// — the hop retry must recover. [failAll] 429s everything, so
  /// the walk fails and the retry row must appear; flip [failAll]
  /// off mid-test to simulate the rate limit clearing.
  ///
  /// The failures apply to the season-walk (relations) queries
  /// ONLY — the Detail page also calls mediaById for its header,
  /// and that call succeeding is not what this test is about.
  AniListService mockAnilist({int failFirst = 0, bool Function()? failAll}) {
    int relationRequests = 0;
    return AniListService(
      seasonRetryDelays: const <Duration>[Duration.zero],
      client: MockClient((http.Request req) async {
        final String body = req.body;
        final RegExpMatch? m = RegExp(r'Media\(id:(\d+)').firstMatch(body);
        if (m != null) {
          final int id = int.parse(m.group(1)!);
          if (chain.containsKey(id)) {
            final bool isRelations = body.contains('relations{edges');
            if (isRelations) {
              relationRequests++;
              if ((failAll != null && failAll()) ||
                  relationRequests <= failFirst) {
                return http.Response('rate limited', 429);
              }
            }
            return http.Response(jsonEncode(relationsJson(id)), 200);
          }
        }
        return http.Response('{"data":{}}', 200);
      }),
    );
  }

  AppServices servicesFor(AniListService anilist) {
    return AppServices(
      anilist: anilist,
      miruro: MiruroResolver(anilist: anilist),
      debrid: DebridService(),
      oauth: OAuthService(),
      downloads: DownloadService(),
      airing: AiringService(anilist: anilist),
      airingNotifications: AiringNotifications(),
    );
  }

  /// Wait until [condition] holds, advancing fake time (the 1 s hop
  /// retry runs on the fake clock) and letting the mock HTTP chain
  /// progress, like detail_season_selector_test's pumpDetail loop.
  Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
    for (int i = 0; i < 200; i++) {
      if (condition()) return;
      await tester.runAsync(
        () => Future.delayed(const Duration(milliseconds: 250)),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  Future<void> pumpDetail(WidgetTester tester, AppServices services) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final SettingsStore store = await SettingsStore.load();
    late TrailerPlayer trailer;
    await tester.runAsync(() async {
      trailer = TrailerPlayer();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: DetailScreen(
          anime: demonSlayer,
          store: store,
          services: services,
          player: trailer,
        ),
      ),
    );
    await tester.pump();
  }

  group('fetchSeasons failure signal (2.4)', () {
    test('returns null when every hop is rate-limited', () async {
      final AniListService anilist = mockAnilist(failAll: () => true);
      expect(await anilist.fetchSeasons(101922), isNull);
    });

    test('retries a dropped hop and returns the full chain', () async {
      final AniListService anilist = mockAnilist(failFirst: 1);
      final List<SeasonInfo>? seasons = await anilist.fetchSeasons(101922);
      expect(seasons, isNotNull);
      expect(seasons!.map((SeasonInfo s) => s.id).toList(), <int>[
        101922,
        142329,
        145139,
        166240,
      ]);
      expect(seasons.map((SeasonInfo s) => s.episodes).toList(), <int>[
        26,
        11,
        11,
        8,
      ]);
    });

    test(
      'returns an empty list (not null) for a single-season title',
      () async {
        final AniListService anilist = AniListService(
          client: MockClient((http.Request req) async {
            return http.Response(
              jsonEncode(<String, dynamic>{
                'data': <String, dynamic>{
                  'Media': <String, dynamic>{
                    'id': 1,
                    'title': <String, dynamic>{'romaji': 'Solo'},
                    'format': 'TV',
                    'episodes': 12,
                    'seasonYear': 2024,
                    'relations': <String, dynamic>{'edges': <Object>[]},
                  },
                },
              }),
              200,
            );
          }),
        );
        expect(await anilist.fetchSeasons(1), isEmpty);
      },
    );
  });

  group('catalogue (2.4)', () {
    test('Demon Slayer entry is S1: anilistId 101922, 26 episodes', () {
      final Anime entry = mockCatalogue().firstWhere(
        (Anime a) => a.id == 'demon-slayer',
      );
      expect(entry.anilistId, 101922);
      expect(entry.episodeCount, 26);
    });
  });

  testWidgets('Demon Slayer shows 4 season pills and S1 episodes, '
      'not the flat 001-063 list', (WidgetTester tester) async {
    await pumpDetail(tester, servicesFor(mockAnilist()));
    await waitFor(tester, () => find.text('Season 1').evaluate().isNotEmpty);
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Season 2'), findsOneWidget);
    expect(find.text('Season 3'), findsOneWidget);
    expect(find.text('Season 4'), findsOneWidget);
    // The chain rebuilt the merged 63-episode list to S1's 26.
    expect(find.text('001-026'), findsOneWidget);
    expect(find.text('001-063'), findsNothing);
    expect(find.text('63'), findsNothing);
  });

  testWidgets('tapping Season 2 loads S2 episodes, not the flat list', (
    WidgetTester tester,
  ) async {
    await pumpDetail(tester, servicesFor(mockAnilist()));
    await waitFor(tester, () => find.text('Season 1').evaluate().isNotEmpty);
    await tester.tap(find.text('Season 2'));
    // S2 has 11 episodes — under the 24-episode grid threshold, so
    // it renders as episode CARDS ('EP 11'), not a grid with a
    // '001-011' range box. The range box only exists in grid mode.
    await waitFor(tester, () => find.text('EP 11').evaluate().isNotEmpty);
    // Season swap crossfades episodes (0.2.39): let the outgoing
    // S1 grid finish fading before asserting it is gone.
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('EP 11'), findsOneWidget);
    expect(find.text('Episode 11'), findsOneWidget);
    expect(find.text('001-026'), findsNothing);
    expect(find.text('Episode 26'), findsNothing);
  });

  testWidgets('rate limit shows the retry row; Retry loads the pills '
      'once AniList recovers', (WidgetTester tester) async {
    bool failing = true;
    await pumpDetail(tester, servicesFor(mockAnilist(failAll: () => failing)));
    await waitFor(
      tester,
      () => find.textContaining('Seasons failed to load').evaluate().isNotEmpty,
    );
    expect(find.textContaining('Seasons failed to load'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Season 1'), findsNothing);
    // Retry while still rate-limited: the loading row shows briefly,
    // then the retry row comes back.
    await tester.tap(find.text('Retry'));
    await waitFor(
      tester,
      () => find.textContaining('Seasons failed to load').evaluate().isNotEmpty,
    );
    expect(find.textContaining('Seasons failed to load'), findsOneWidget);
    // The rate limit clears; Retry now loads the chain.
    failing = false;
    await tester.tap(find.text('Retry'));
    await waitFor(tester, () => find.text('Season 1').evaluate().isNotEmpty);
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Season 4'), findsOneWidget);
    expect(find.textContaining('Seasons failed to load'), findsNothing);
  });

  testWidgets('a single dropped hop is retried and the pills still '
      'appear', (WidgetTester tester) async {
    await pumpDetail(tester, servicesFor(mockAnilist(failFirst: 1)));
    await waitFor(tester, () => find.text('Season 1').evaluate().isNotEmpty);
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Season 4'), findsOneWidget);
    expect(find.textContaining('Seasons failed to load'), findsNothing);
  });
}
