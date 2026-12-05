import 'dart:convert';

import 'package:anibee/screens/search_screen.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.25: recent searches on the Search screen. Only searches
/// the user actually SUBMITTED count — not keystrokes. The store
/// unit tests cover add / dedupe / cap / persist / remove /
/// clear. 2.4: the recents SECTION is gone from the UI (suggestions
/// only while typing) — the widget tests now assert the section
/// never appears, and that submitting still records the term.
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

  group('store', () {
    test('add puts the term first, most recent first', () async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await store.addRecentSearch('Naruto');
      await store.addRecentSearch('Bleach');
      expect(store.recentSearches, <String>['Bleach', 'Naruto']);
    });

    test('re-searching moves the term to the top (case-insensitive)',
        () async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await store.addRecentSearch('Naruto');
      await store.addRecentSearch('Bleach');
      await store.addRecentSearch('naruto');
      expect(store.recentSearches, <String>['naruto', 'Bleach']);
    });

    test('trims and ignores terms under 2 characters', () async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await store.addRecentSearch('  Naruto  ');
      await store.addRecentSearch('x');
      await store.addRecentSearch('  ');
      expect(store.recentSearches, <String>['Naruto']);
    });

    test('caps at 10, dropping the oldest', () async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      for (int i = 1; i <= 12; i++) {
        await store.addRecentSearch('Title $i');
      }
      expect(store.recentSearches.length, 10);
      expect(store.recentSearches.first, 'Title 12');
      expect(store.recentSearches.last, 'Title 3');
      expect(store.recentSearches, isNot(contains('Title 1')));
      expect(store.recentSearches, isNot(contains('Title 2')));
    });

    test('remove drops one term, clear empties the list', () async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await store.addRecentSearch('Naruto');
      await store.addRecentSearch('Bleach');
      await store.removeRecentSearch('Naruto');
      expect(store.recentSearches, <String>['Bleach']);
      await store.clearRecentSearches();
      expect(store.recentSearches, isEmpty);
    });

    test('persists across restarts', () async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await store.addRecentSearch('Naruto');
      await store.addRecentSearch('Bleach');
      final SettingsStore reopened = await SettingsStore.load();
      expect(reopened.recentSearches, <String>['Bleach', 'Naruto']);
      await reopened.clearRecentSearches();
    });
  });

  group('Search screen section', () {
    MockClient emptyAnilist() {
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
        return http.Response.bytes(
          utf8.encode(jsonEncode(<String, dynamic>{
            'data': <String, dynamic>{
              'Page': <String, dynamic>{'media': <dynamic>[]},
            },
          })),
          200,
        );
      });
    }

    Future<SettingsStore> seededStore() async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await store.addRecentSearch('Naruto');
      await store.addRecentSearch('Bleach');
      return store;
    }

    Future<void> pumpSearchWith(
      WidgetTester tester,
      SettingsStore store,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SearchScreen(
              onOpenAnime: (_) {},
              anilist: AniListService(client: emptyAnilist()),
              store: store,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('2.4: no recents section even with saved terms',
        (tester) async {
      final SettingsStore store = await seededStore();
      await pumpSearchWith(tester, store);
      expect(find.text('Recent searches'), findsNothing);
      expect(find.text('Clear all'), findsNothing);
      // The terms are still recorded in the store — just never
      // shown on the search home state any more.
      expect(store.recentSearches, <String>['Bleach', 'Naruto']);
    });

    testWidgets('no section when there is no history', (tester) async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await pumpSearchWith(tester, store);
      expect(find.text('Recent searches'), findsNothing);
    });

    testWidgets('submitting a search records it', (tester) async {
      final SettingsStore store = await SettingsStore.load();
      await store.clearRecentSearches();
      await pumpSearchWith(tester, store);
      // Keyboard Search key = submit (not a keystroke).
      await tester.enterText(find.byType(TextField), 'Naruto');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(store.recentSearches, contains('Naruto'));
    });
  });
}
