import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/screens/search_screen.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/services/kitsu_search.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One Kitsu fixture entry: the fields [KitsuSearch] reads, plus
/// the AniList id its `included` mapping carries.
typedef KitsuFixtureEntry = ({
  String kitsuId,
  String title,
  String showType,
  int anilistId,
  int? episodes,
  String startDate,
});

/// 2.4: movies in franchise searches.
///
/// ROOT CAUSE (user's screenshot: "11 from Kitsu (AniList failed:
/// rate limited)"): on the phone AniList was rate-limited, so the
/// search came from the Kitsu fallback — and [KitsuSearch] never
/// set [Anime.isMovie] (it defaults to false), so every fallback
/// movie (Jujutsu Kaisen 0, the MHA movies) was grouped under
/// Series. The AniList path was already correct (MOVIE → isMovie),
/// and the bundled `mockMovies()` list never set the flag either.
/// Live Kitsu probe (VM, 2026-12-05): "My Hero Academia" returns
/// the 3 movies with showType=movie + real anilist ids; "Jujutsu
/// Kaisen" returns Jujutsu Kaisen 0 (showType=movie, anilist
/// 131573). AniList itself is Cloudflare-blocked from the VM, so
/// these tests mock it (429 → Kitsu fallback) and mock Kitsu with
/// the real shapes/ids from the live probe.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async => null,
    );
  });

  /// One Kitsu fixture entry: the fields [KitsuSearch] reads,
  /// plus the AniList id its `included` mapping carries.

  Map<String, dynamic> kitsuFixture(List<KitsuFixtureEntry> entries) {
    return <String, dynamic>{
      'data': <dynamic>[
        for (final KitsuFixtureEntry e in entries)
          <String, dynamic>{
            'id': e.kitsuId,
            'type': 'anime',
            'attributes': <String, dynamic>{
              'canonicalTitle': e.title,
              'averageRating': '80.00',
              'episodeCount': e.episodes,
              'startDate': e.startDate,
              'showType': e.showType,
              'synopsis': 'Test title.',
            },
            'relationships': <String, dynamic>{
              'mappings': <String, dynamic>{
                'data': <dynamic>[
                  <String, dynamic>{
                    'id': 'm-${e.kitsuId}',
                    'type': 'mappings',
                  },
                ],
              },
            },
          },
      ],
      'included': <dynamic>[
        for (final KitsuFixtureEntry e in entries)
          <String, dynamic>{
            'id': 'm-${e.kitsuId}',
            'type': 'mappings',
            'attributes': <String, dynamic>{
              'externalSite': 'anilist/anime',
              'externalId': e.anilistId.toString(),
            },
          },
      ],
    };
  }

  /// Kitsu fixture for one query. Titles / showTypes / AniList
  /// ids match the live Kitsu probe (VM, 2026-12-05).
  Map<String, dynamic> kitsuFixtureFor(String query) {
    if (query == 'My Hero Academia') {
      return kitsuFixture(<KitsuFixtureEntry>[
        (
          kitsuId: 'k-mha-tv',
          title: 'Boku no Hero Academia',
          showType: 'TV',
          anilistId: 21459,
          episodes: 13,
          startDate: '2016-04-03',
        ),
        (
          kitsuId: 'k-mha-two-heroes',
          title: 'Boku no Hero Academia the Movie: Futari no Hero',
          showType: 'movie',
          anilistId: 100723,
          episodes: null,
          startDate: '2018-08-03',
        ),
        (
          kitsuId: 'k-mha-whm',
          title: "Boku no Hero Academia the Movie: World Heroes' Mission",
          showType: 'movie',
          anilistId: 126659,
          episodes: null,
          startDate: '2021-08-06',
        ),
        (
          kitsuId: 'k-mha-heroes-rising',
          title: 'Boku no Hero Academia the Movie 2: Heroes:Rising',
          showType: 'movie',
          anilistId: 108553,
          episodes: null,
          startDate: '2019-12-20',
        ),
      ]);
    }
    if (query == 'Jujutsu Kaisen') {
      return kitsuFixture(<KitsuFixtureEntry>[
        (
          kitsuId: 'k-jjk-tv',
          title: 'Jujutsu Kaisen',
          showType: 'TV',
          anilistId: 113415,
          episodes: 24,
          startDate: '2020-10-03',
        ),
        (
          kitsuId: 'k-jjk-0',
          title: 'Jujutsu Kaisen 0',
          showType: 'movie',
          anilistId: 131573,
          episodes: null,
          startDate: '2021-12-24',
        ),
        (
          kitsuId: 'k-jjk-s2',
          title: 'Jujutsu Kaisen Season 2',
          showType: 'TV',
          anilistId: 145064,
          episodes: 23,
          startDate: '2023-07-06',
        ),
        (
          kitsuId: 'k-jjk-shimetsu',
          title: 'Jujutsu Kaisen: Shimetsu Kaiyū Zenpen',
          showType: 'TV',
          anilistId: 172463,
          episodes: 1,
          startDate: '2025-11-07',
        ),
        (
          kitsuId: 'k-jjk-kaigyoku',
          title: 'Jujutsu Kaisen: Kaigyoku/Gyokusetsu',
          showType: 'movie',
          anilistId: 192809,
          episodes: null,
          startDate: '2025-05-30',
        ),
      ]);
    }
    return kitsuFixture(<KitsuFixtureEntry>[]);
  }

  /// AniList always 429 (the phone's rate-limited state) so the
  /// search takes the Kitsu fallback; Kitsu answers from the
  /// live-shape fixtures above, UTF-8 bytes with NO charset
  /// header — exactly what the real APIs send.
  MockClient rateLimitedAnilistClient() {
    return MockClient((http.Request req) async {
      if (req.url.host == 'kitsu.io') {
        final String q =
            req.url.queryParameters['filter[text]'] ?? '';
        return http.Response.bytes(
          utf8.encode(jsonEncode(kitsuFixtureFor(q))),
          200,
        );
      }
      return http.Response('rate limited', 429);
    });
  }

  Future<void> pumpSearch(
    WidgetTester tester,
    AniListService anilist,
  ) async {
    final SettingsStore store = await SettingsStore.load();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchScreen(
            onOpenAnime: (_) {},
            anilist: anilist,
            store: store,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> search(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(TextField), query);
    // Debounce 400 ms + AniList retry 300 ms + Kitsu call.
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();
  }

  Future<void> scrollToSections(WidgetTester tester) async {
    await tester.drag(
      find.byType(ListView).first,
      const Offset(0, -900),
    );
    await tester.pump();
    await tester.pump();
  }

  group('Kitsu fallback maps showType to isMovie', () {
    test('movie entries are movies, TV entries are not', () {
      final parsed = KitsuSearch.parseSearchResults(
        kitsuFixtureFor('My Hero Academia'),
      );
      expect(parsed.results.length, 4);
      final Map<String, Anime> byTitle = <String, Anime>{
        for (final Anime a in parsed.results) a.title: a,
      };
      expect(
        byTitle['Boku no Hero Academia the Movie: Futari no Hero']!
            .isMovie,
        isTrue,
      );
      expect(
        byTitle["Boku no Hero Academia the Movie: World Heroes' Mission"]!
            .isMovie,
        isTrue,
      );
      expect(
        byTitle['Boku no Hero Academia the Movie 2: Heroes:Rising']!
            .isMovie,
        isTrue,
      );
      expect(byTitle['Boku no Hero Academia']!.isMovie, isFalse);
    });

    test('Jujutsu Kaisen 0 is a movie, the series is not', () {
      final parsed = KitsuSearch.parseSearchResults(
        kitsuFixtureFor('Jujutsu Kaisen'),
      );
      final Map<String, Anime> byTitle = <String, Anime>{
        for (final Anime a in parsed.results) a.title: a,
      };
      expect(byTitle['Jujutsu Kaisen 0']!.isMovie, isTrue);
      expect(byTitle['Jujutsu Kaisen 0']!.anilistId, 131573);
      expect(byTitle['Jujutsu Kaisen']!.isMovie, isFalse);
      expect(byTitle['Jujutsu Kaisen Season 2']!.isMovie, isFalse);
      expect(
        byTitle['Jujutsu Kaisen: Kaigyoku/Gyokusetsu']!.isMovie,
        isTrue,
      );
    });
  });

  group('UTF-8 titles decode correctly (2.4 mojibake fix)', () {
    test('Kitsu search keeps ū in Shimetsu Kaiyū Zenpen', () async {
      final result = await KitsuSearch.search(
        'Jujutsu Kaisen',
        client: rateLimitedAnilistClient(),
      );
      expect(result.failed, isFalse);
      final Anime shimetsu = result.results.firstWhere(
        (Anime a) => a.anilistId == 172463,
      );
      // Pre-fix this came back "Shimetsu KaiyÅ« Zenpen" (UTF-8
      // bytes decoded as latin1 — `resp.body` with no charset).
      expect(shimetsu.title, 'Jujutsu Kaisen: Shimetsu Kaiyū Zenpen');
    });

    test('AniList search keeps ū in the romaji title', () async {
      final AniListService svc = AniListService(
        client: MockClient((http.Request req) async {
          if (req.url.host == 'kitsu.io') {
            return http.Response.bytes(
              utf8.encode(jsonEncode(<String, dynamic>{
                'data': <dynamic>[],
                'included': <dynamic>[],
              })),
              200,
            );
          }
          // UTF-8 bytes, no charset header — the real AniList
          // response shape.
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(<String, dynamic>{
                'data': <String, dynamic>{
                  'Page': <String, dynamic>{
                    'media': <dynamic>[
                      <String, dynamic>{
                        'id': 172463,
                        'idMal': null,
                        'title': <String, dynamic>{
                          'romaji':
                              'Jujutsu Kaisen: Shimetsu Kaiyū Zenpen',
                          'english': null,
                        },
                        'format': 'TV',
                        'episodes': 1,
                        'seasonYear': 2025,
                        'averageScore': 80,
                        'genres': <String>['Action'],
                        'description': 'Test.',
                      },
                    ],
                  },
                },
              }),
            ),
            200,
          );
        }),
      );
      final List<Anime> results = await svc.searchAnime('Jujutsu Kaisen');
      expect(results.length, 1);
      expect(
        results.first.title,
        'Jujutsu Kaisen: Shimetsu Kaiyū Zenpen',
      );
    });
  });

  group('bundled movie catalogue', () {
    test('every mockMovies() entry is flagged isMovie', () {
      final List<Anime> movies = mockMovies();
      expect(movies, isNotEmpty);
      for (final Anime m in movies) {
        expect(m.isMovie, isTrue, reason: m.title);
      }
    });
  });

  String sectionCount(WidgetTester tester, String title) {
    return (tester.widget(
              find.byKey(ValueKey<String>('section-count-$title')),
            )
            as Text)
        .data!;
  }

  group('search screen sections (AniList rate-limited → Kitsu)', () {
    testWidgets('My Hero Academia shows the movies under Movies',
        (WidgetTester tester) async {
      await pumpSearch(
        tester,
        AniListService(client: rateLimitedAnilistClient()),
      );
      await search(tester, 'My Hero Academia');
      await scrollToSections(tester);
      // Local series (1) + Kitsu TV (1); the 3 Kitsu movies.
      expect(find.text('SERIES'), findsOneWidget);
      expect(find.text('MOVIES'), findsOneWidget);
      expect(sectionCount(tester, 'Series'), '2');
      expect(sectionCount(tester, 'Movies'), '3');
      // The 3 movie cards carry the green MOVIE badge.
      expect(find.text('MOVIE'), findsNWidgets(3));
    });

    testWidgets('Jujutsu Kaisen 0 shows under Movies, not TV',
        (WidgetTester tester) async {
      await pumpSearch(
        tester,
        AniListService(client: rateLimitedAnilistClient()),
      );
      await search(tester, 'Jujutsu Kaisen');
      // Shimetsu is the 4th suggestion — past the Top 3 — so
      // expand the box first, then its ū title renders
      // correctly (UTF-8, not "KaiyÅ«").
      await tester.tap(
        find.text('+2 aur suggestions — dekhne ke liye tap karo'),
      );
      await tester.pump();
      expect(
        find.text('Jujutsu Kaisen: Shimetsu Kaiyū Zenpen'),
        findsOneWidget,
      );
      await scrollToSections(tester);
      // 3 TV (series, S2, Shimetsu) + 2 movies (JJK 0, Kaigyoku).
      // Before the fix JJK 0 was counted as TV: Series · 4,
      // Movies · 1.
      expect(find.text('SERIES'), findsOneWidget);
      expect(find.text('MOVIES'), findsOneWidget);
      expect(sectionCount(tester, 'Series'), '3');
      expect(sectionCount(tester, 'Movies'), '2');
      expect(find.text('MOVIE'), findsNWidgets(2));
    });
  });
}
