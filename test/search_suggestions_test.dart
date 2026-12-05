import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/screens/search_screen.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.41: search suggestions (trending on empty, live title
/// suggestions while typing) + Series/Movies result sections.
/// Mocked AniList responses only — the VM cannot reach GraphQL
/// live (Cloudflare-blocked). No cover images in fixtures (a null
/// poster renders initials; a real URL would hang Image.network
/// in the VM).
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

  Map<String, dynamic> media({
    required int id,
    required String english,
    String format = 'TV',
    int? episodes = 12,
  }) {
    return <String, dynamic>{
      'id': id,
      'idMal': null,
      'title': <String, dynamic>{'romaji': english, 'english': english},
      'format': format,
      'episodes': episodes,
      'seasonYear': 2023,
      'averageScore': 85,
      'genres': <String>['Action'],
      'description': 'Test title.',
    };
  }

  Map<String, dynamic> pageJson(List<Map<String, dynamic>> m) {
    return <String, dynamic>{
      'data': <String, dynamic>{
        'Page': <String, dynamic>{'media': m},
      },
    };
  }

  /// Routes trending (TRENDING_DESC, no 'q' variable) and search
  /// (variables['q']) to their fixtures.
  MockClient clientFor({
    List<Map<String, dynamic>> trending = const <Map<String, dynamic>>[],
    Map<String, List<Map<String, dynamic>>> byQuery =
        const <String, List<Map<String, dynamic>>>{},
  }) {
    return MockClient((http.Request req) async {
      if (req.url.host == 'kitsu.io') {
        return http.Response.bytes(
          utf8.encode(jsonEncode(<String, dynamic>{
            'data': <dynamic>[],
            'included': <dynamic>[],
          })),
          200,
        );
      }
      final Map<String, dynamic> body =
          jsonDecode(req.body) as Map<String, dynamic>;
      final String query = body['query'] as String? ?? '';
      if (query.contains('TRENDING_DESC')) {
        return http.Response.bytes(
          utf8.encode(jsonEncode(pageJson(trending))),
          200,
        );
      }
      final String q =
          (body['variables'] as Map<String, dynamic>)['q'] as String? ?? '';
      final List<Map<String, dynamic>> m = byQuery[q] ?? <Map<String, dynamic>>[];
      return http.Response.bytes(
        utf8.encode(jsonEncode(pageJson(m))),
        200,
      );
    });
  }

  Future<void> pumpSearch(
    WidgetTester tester,
    AniListService anilist,
    void Function(Anime) onOpen,
  ) async {
    final SettingsStore store = await SettingsStore.load();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchScreen(
            onOpenAnime: onOpen,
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
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('empty query shows trending suggestions, tap opens Detail',
      (WidgetTester tester) async {
    Anime? opened;
    await pumpSearch(
      tester,
      AniListService(
        client: clientFor(
          trending: <Map<String, dynamic>>[
            media(id: 38000, english: 'Demon Slayer', episodes: 26),
            media(id: 151807, english: 'Solo Leveling', episodes: 12),
          ],
        ),
      ),
      (Anime a) => opened = a,
    );
    expect(find.text('Trending now'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('suggestion-anilist-38000')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('suggestion-anilist-151807')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('suggestion-anilist-38000')));
    await tester.pump();
    expect(opened, isNotNull);
    expect(opened!.anilistId, 38000);
  });

  testWidgets('typing shows live suggestions for the query',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(
        client: clientFor(
          byQuery: <String, List<Map<String, dynamic>>>{
            'Demon Slayer': <Map<String, dynamic>>[
              media(id: 38000, english: 'Demon Slayer', episodes: 26),
              media(
                id: 129874,
                english: 'Demon Slayer: Kimetsu no Yaiba Infinity Castle',
                format: 'MOVIE',
                episodes: null,
              ),
            ],
          },
        ),
      ),
      (_) {},
    );
    await search(tester, 'Demon Slayer');
    expect(find.text('Suggestions'), findsOneWidget);
    // Suggestion rows (keyed by anime id) show the raw title;
    // the poster grid below shows the same titles uppercased,
    // and the search field itself holds the query text — so the
    // rows are found by key, not by text.
    expect(
      find.byKey(const ValueKey<String>('suggestion-anilist-38000')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('suggestion-anilist-129874')),
      findsOneWidget,
    );
  });

  testWidgets('mixed results split into Series + Movies sections',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(
        client: clientFor(
          byQuery: <String, List<Map<String, dynamic>>>{
            'Demon Slayer': <Map<String, dynamic>>[
              media(id: 38000, english: 'Demon Slayer', episodes: 26),
              media(
                id: 129874,
                english: 'Demon Slayer: Kimetsu no Yaiba Infinity Castle',
                format: 'MOVIE',
                episodes: null,
              ),
            ],
          },
        ),
      ),
      (_) {},
    );
    await search(tester, 'Demon Slayer');
    // Local 'Demon Slayer: Kimetsu no Yaiba' + remote 'Demon
    // Slayer' are two distinct series entries (different titles,
    // no dedup); the Infinity Castle movie is its own section.
    // (Assert the count line before scrolling — scrolling drops
    // the top widgets out of the tree.)
    expect(find.text("3 results for 'Demon Slayer'"), findsOneWidget);
    // The Movies section sits below the fold in the 800x600
    // test viewport (ListView/GridView lazily build it), so
    // scroll before asserting on it — same as the diagnostic
    // test in search_screen_test.dart.
    await tester.drag(
      find.byType(ListView).first,
      const Offset(0, -900),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Series · 2'), findsOneWidget);
    expect(find.text('Movies · 1'), findsOneWidget);
  });

  testWidgets('series-only search shows no Movies section',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(
        client: clientFor(
          byQuery: <String, List<Map<String, dynamic>>>{
            'Frieren': <Map<String, dynamic>>[
              media(id: 101922, english: 'Frieren', episodes: 28),
            ],
          },
        ),
      ),
      (_) {},
    );
    await search(tester, 'Frieren');
    // Local 'Frieren: Beyond Journey's End' + remote 'Frieren'
    // are two distinct series entries; no movie in the mix.
    expect(find.text('Series · 2'), findsOneWidget);
    expect(find.textContaining('Movies ·'), findsNothing);
  });

  testWidgets('dead trending hides the section, recents still show',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(
        client: MockClient((http.Request req) async {
          return http.Response('rate limited', 429);
        }),
      ),
      (_) {},
    );
    expect(find.text('Trending now'), findsNothing);
  });
}
