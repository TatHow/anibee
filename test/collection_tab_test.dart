import 'package:anibee/models.dart';
import 'package:anibee/screens/collection_screen.dart';
import 'package:anibee/settings_store.dart';
import 'package:anibee/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 2.4.7 Collection blank-grey regression (user video 2026-12-06:
// tapping Collection showed a uniform grey screen, no content).
// The tab now uses a fixed header + Expanded lazy GridView
// (was ListView + shrinkWrap grid building every card at once).
// This pins: header/tabs/grid render with a large synced list
// inside an IndexedStack, sub-tab switches work, and a store
// notify storm (download ticks) throws nothing.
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

  testWidgets('collection indexedstack switches', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SettingsStore store = await SettingsStore.load();
    for (int i = 0; i < 600; i++) {
      final Anime a = Anime(
        id: 'anilist-${2000 + i}',
        title: 'Synced Title $i',
        rating: 4.3,
        year: 2021,
        episodeCount: 24,
        genres: const <String>['Action'],
        synopsis: 'Test.',
        gradient: const <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
        anilistId: 2000 + i,
        currentEpisode: i % 12,
        minutesLeft: 9,
        posterUrl: 'https://s4.anilist.co/x$i.jpg',
      );
      await store.setListStatus(
        a,
        i % 3 == 0 ? 'watching' : (i % 3 == 1 ? 'finished' : 'plan'),
      );
    }
    int tab = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(Colors.white),
        home: StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) {
            return Scaffold(
              body: Stack(
                children: <Widget>[
                  IndexedStack(
                    index: tab,
                    children: <Widget>[
                      const Center(child: Text('Home')),
                      const Center(child: Text('Search')),
                      CollectionScreen(
                        store: store,
                        onOpenAnime: (_) {},
                        onBrowse: () {},
                      ),
                    ],
                  ),
                  Positioned(
                    bottom: 20,
                    left: 0,
                    right: 0,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        TextButton(
                          onPressed: () => setState(() => tab = 0),
                          child: const Text('GoHome'),
                        ),
                        TextButton(
                          onPressed: () => setState(() => tab = 2),
                          child: const Text('GoCollection'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('GoCollection'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(find.text('Collection'), findsOneWidget);
    // Switch sub-tabs.
    await tester.tap(find.textContaining('Finished ('));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    await tester.tap(find.textContaining('To Be Watched ('));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    // Notify storm (download ticks).
    for (int i = 0; i < 20; i++) {
      store.notifyListeners();
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.takeException(), isNull);
    expect(find.text('Collection'), findsOneWidget);
  });
}
