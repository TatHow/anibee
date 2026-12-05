import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/screens/search_screen.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.41: live title suggestions while typing + Series/Movies
/// result sections. 2.4: an empty query shows NO suggestions block
/// at all — no "Trending now", no recent searches; suggestions
/// appear only once the user starts typing.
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

  /// Routes AniList search (variables['q']) to its fixture; the
  /// Kitsu fallback gets an empty payload.
  MockClient clientFor({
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

  testWidgets('2.4: empty query shows no suggestions block at all',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(client: clientFor()),
      (_) {},
    );
    // No "Trending now", no "Suggestions", no suggestion rows —
    // the empty state is just the field + filters + catalogue
    // grid. Suggestions appear only once the user types.
    expect(find.text('Trending now'), findsNothing);
    expect(find.text('SUGGESTIONS'), findsNothing);
    expect(find.text('Recent searches'), findsNothing);
    expect(find.byType(InkWell), findsWidgets); // genre chips etc.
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
    // Compact suggestions box (2.4 design): SUGGESTIONS header +
    // "Top 3" — with only 2 results there is no expand footer.
    expect(find.text('SUGGESTIONS'), findsOneWidget);
    expect(find.text('Top 3'), findsOneWidget);
    expect(find.textContaining('aur suggestions'), findsNothing);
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
    // The count line is a Text.rich now — textContaining matches
    // RichText too.
    expect(
      find.textContaining("3 results for 'Demon Slayer'"),
      findsOneWidget,
    );
    // The Movies section sits below the fold in the 800x600
    // test viewport (ListView lazily builds it), so scroll
    // before asserting on it — same as the diagnostic test in
    // search_screen_test.dart.
    await tester.drag(
      find.byType(ListView).first,
      const Offset(0, -900),
    );
    await tester.pump();
    await tester.pump();
    // Netflix-style headers (2.4 design): uppercase label + a
    // green count pill (keyed so the count itself is asserted).
    expect(find.text('SERIES'), findsOneWidget);
    expect(find.text('MOVIES'), findsOneWidget);
    expect(
      (tester.widget(
                find.byKey(const ValueKey<String>('section-count-Series')),
              )
              as Text)
          .data,
      '2',
    );
    expect(
      (tester.widget(
                find.byKey(const ValueKey<String>('section-count-Movies')),
              )
              as Text)
          .data,
      '1',
    );
    // The movie card carries the green MOVIE badge.
    expect(find.text('MOVIE'), findsOneWidget);
  });

  testWidgets('more than 3 results shows Top 3 + expand footer',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(
        client: clientFor(
          byQuery: <String, List<Map<String, dynamic>>>{
            'Naruto': <Map<String, dynamic>>[
              for (int i = 1; i <= 6; i++)
                media(id: 1000 + i, english: 'Naruto Test $i', episodes: 12),
            ],
          },
        ),
      ),
      (_) {},
    );
    await search(tester, 'Naruto');
    // Local 'Naruto' + 6 remote = 7 results: the box shows the
    // Top 3 only, with a "+4 aur" footer.
    expect(find.text('Top 3'), findsOneWidget);
    expect(
      find.text('+4 aur suggestions — dekhne ke liye tap karo'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('suggestion-anilist-1001')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('suggestion-anilist-1004')),
      findsNothing,
    );
    await tester.tap(
      find.text('+4 aur suggestions — dekhne ke liye tap karo'),
    );
    await tester.pump();
    // Expanded: every suggestion row is shown — scroll a little
    // so the late rows are built (ListView is lazy).
    await tester.drag(
      find.byType(ListView).first,
      const Offset(0, -300),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('All'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('suggestion-anilist-1004')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('suggestion-anilist-1006')),
      findsOneWidget,
    );
    expect(find.text('↑ Kam dikhao'), findsOneWidget);
  });

  testWidgets('long section shows a +N more card, tap expands it',
      (WidgetTester tester) async {
    await pumpSearch(
      tester,
      AniListService(
        client: clientFor(
          byQuery: <String, List<Map<String, dynamic>>>{
            'Naruto': <Map<String, dynamic>>[
              for (int i = 1; i <= 6; i++)
                media(id: 1000 + i, english: 'Naruto Test $i', episodes: 12),
            ],
          },
        ),
      ),
      (_) {},
    );
    await search(tester, 'Naruto');
    await tester.drag(
      find.byType(ListView).first,
      const Offset(0, -900),
    );
    await tester.pump();
    await tester.pump();
    // 7 series: first 4 cards + a "+3 aur series" tail card.
    expect(find.text('SERIES'), findsOneWidget);
    expect(find.text('+3'), findsOneWidget);
    expect(find.text('aur series'), findsOneWidget);
    expect(find.text('Naruto Test 6'), findsNothing);
    await tester.tap(find.text('+3'));
    await tester.pump();
    await tester.pump();
    // Expanded: the tail card is gone, every card is shown.
    expect(find.text('aur series'), findsNothing);
    expect(find.text('Naruto Test 6'), findsOneWidget);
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
    expect(find.text('SERIES'), findsOneWidget);
    expect(
      (tester.widget(
                find.byKey(const ValueKey<String>('section-count-Series')),
              )
              as Text)
          .data,
      '2',
    );
    expect(find.text('MOVIES'), findsNothing);
    expect(find.text('MOVIE'), findsNothing);
  });

  testWidgets('2.4: empty query shows no suggestions even when AniList is dead',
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
    expect(find.text('SUGGESTIONS'), findsNothing);
    expect(find.text('Recent searches'), findsNothing);
  });
}
