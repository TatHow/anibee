import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/player/trailer_player.dart';
import 'package:anibee/screens/full_player_screen.dart';
import 'package:anibee/services/miruro_resolver.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'player_skip_times_harness.dart';

/// 0.2.33 regression test (phone-proven bug, 2026-12-03):
///
/// My Hero Academia S1 EP1 on AnimeSalt, user tapped Dub in the
/// player's Sources panel while the Sub (Japanese) stream was
/// playing — and the Japanese audio kept playing. Root cause:
/// `_applyServerPick` early-returned when server + debrid matched,
/// without comparing the Sub/Dub variant, so a same-server Sub ->
/// Dub switch never re-resolved. The Audio panel then still showed
/// the single Japanese track (Auto / Track / Off).
///
/// The test drives the real flow: open the Sources panel, tap the
/// Dub pill, tap the AnimeSalt card, and asserts the player
/// re-resolves (onResolveEpisode called) with the Dub variant
/// (onServerChanged called with AnimeSalt/Dub). On the old code
/// neither callback fires.
void main() {
  testWidgets('same-server Sub -> Dub re-resolves in the player',
      (WidgetTester tester) async {
    configureSkipTestBindings();
    // Landscape viewport: the compact Sources panel is ~42% of the
    // screen width, and at the default 800x600 it overflows its
    // status rows (test-env only — the phone is wider).
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final SettingsStore store = await SettingsStore.load();
    await store.setPreferredServer('AnimeSalt');
    expect(
      store.sources.any(
        (ProviderSource s) => s.name == 'AnimeSalt' && s.enabled,
      ),
      isTrue,
    );

    final String clip =
        File('test/fixtures/skip_test_5s_noaudio.mp4').absolute.path;
    final ResolvedStream subStream = ResolvedStream(
      url: 'file://$clip',
      label: 'AnimeSalt Japanese 1080p',
      source: 'AnimeSalt',
    );
    final ResolvedStream dubStream = ResolvedStream(
      url: 'file://$clip',
      label: 'AnimeSalt Hindi 1080p',
      source: 'AnimeSalt',
    );

    final List<({String server, String subDub, String? debrid})>
        serverChanged = <({String server, String subDub, String? debrid})>[];
    final List<Episode> resolveCalls = <Episode>[];
    late TrailerPlayer trailer;
    await tester.runAsync(() async {
      trailer = TrailerPlayer();
    });
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pump();
    final List<Episode> episodes = mockEpisodes(mha);
    await tester.pumpWidget(
      MaterialApp(
        home: FullPlayerScreen(
          trailer: trailer,
          store: store,
          anime: mha,
          episodes: episodes,
          initialEpisode: episodes.first,
          stream: subStream,
          subDub: 'Sub',
          onServerChanged:
              (String server, String subDub, String? debrid) async {
            serverChanged.add(
              (server: server, subDub: subDub, debrid: debrid),
            );
          },
          onResolveEpisode: (Episode episode) async {
            resolveCalls.add(episode);
            return dubStream;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pump();

    // Open the Sources panel (server button, bottom row).
    await tester.tap(find.byTooltip('Server'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Server for this episode'), findsOneWidget);

    // Switch the filter to Dub, then tap the AnimeSalt card.
    await tester.tap(find.text('Dub'));
    await tester.pump();
    await tester.tap(find.text('AnimeSalt'));
    // Let _applyServerPick run: onServerChanged + onResolveEpisode
    // fire before the (slow, real-mpv) _loadStream.
    for (var i = 0; i < 10 && resolveCalls.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pump();
    }
    expect(
      serverChanged,
      <({String server, String subDub, String? debrid})>[
        (server: 'AnimeSalt', subDub: 'Dub', debrid: null),
      ],
    );
    expect(resolveCalls, <Episode>[episodes.first]);

    // Teardown: drop the screen, flush timers, dispose the player.
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pump(const Duration(seconds: 6));
    trailer.dispose();
  });
}
