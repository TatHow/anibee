import 'package:anibee/models.dart';
import 'package:anibee/screens/sources_screen.dart';
import 'package:anibee/services/source_manager.dart';
import 'package:anibee/settings_store.dart';
import 'package:anibee/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2.5.0: the Sources screen shows health, suggestions, the
/// recommended list and lets the user add / edit sources.
void main() {
  late SettingsStore store;
  late SourceManager manager;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    store = await SettingsStore.load();
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    manager = SourceManager.forTest(
      prefs,
      MockClient((http.Request r) async {
        if (r.url.host == 'anikage.cc') return http.Response('', 502);
        return http.Response('ok', 200);
      }),
    );
    manager.setFeedForTest(SourcesFeed.fromJson(<String, dynamic>{
      'version': 2,
      'recommended': <dynamic>[
        <String, dynamic>{
          'id': 'lzi',
          'name': '量子资源',
          'kind': 'maccms',
          'baseUrl': 'https://cj.example.com/api.php/provide/vod/',
          'language': 'Chinese',
          'tags': <String>['Chinese subs'],
        },
      ],
    }));
  });

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(Colors.green),
        darkTheme: AppTheme.dark(Colors.green),
        themeMode: ThemeMode.dark,
        home: SourcesScreen(store: store, sources: manager),
      ),
    );
    // initState kicks off a feed refresh + health check.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();
  }

  testWidgets('dead source gets a suggestion; recommended can be added', (
    WidgetTester tester,
  ) async {
    await pump(tester);
    expect(find.text('AniKage looks dead'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Disable'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(
      store.sources.firstWhere((ProviderSource s) => s.name == 'AniKage').enabled,
      isFalse,
    );

    final Finder add = find.widgetWithText(FilledButton, 'Add');
    await tester.scrollUntilVisible(add, 300);
    await tester.ensureVisible(add);
    await tester.pumpAndSettle();
    await tester.tap(add);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(manager.customByName('量子资源'), isNotNull);
    expect(store.sources.any((ProviderSource s) => s.name == '量子资源'), isTrue);
  });

  testWidgets('Add source sheet and built-in editor open', (
    WidgetTester tester,
  ) async {
    await pump(tester);
    await tester.scrollUntilVisible(find.text('Add source'), 300);
    await tester.tap(find.text('Add source'));
    await tester.pumpAndSettle();
    expect(find.text('Engine'), findsOneWidget);
    expect(find.text('API address'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.text('Give the source a name.'), findsOneWidget);
    Navigator.of(tester.element(find.text('Engine'))).pop();
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.text('AniSuge'), -300);
    await tester.tap(find.text('AniSuge'));
    await tester.pumpAndSettle();
    expect(find.text('Custom address'), findsOneWidget);
    expect(find.textContaining('https://anisuge.tv'), findsWidgets);
  });
}
