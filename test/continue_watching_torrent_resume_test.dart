import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/player/trailer_player.dart';
import 'package:anibee/screens/detail_screen.dart';
import 'package:anibee/screens/full_player_screen.dart';
import 'package:anibee/services/airing_notifications.dart';
import 'package:anibee/services/airing_service.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/services/app_services.dart';
import 'package:anibee/services/debrid_service.dart';
import 'package:anibee/services/download_service.dart';
import 'package:anibee/services/miruro_resolver.dart';
import 'package:anibee/services/oauth_service.dart';
import 'package:anibee/services/torrent_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.40: Continue Watching remembers the source — a CW tap
/// resumes through the SAME source as the last play.
///
/// The torrent half is covered WITHOUT a widget test: pushing
/// FullPlayerScreen with a real stream from Detail's autoPlay
/// hangs flutter_test in this env — initState's unawaited
/// expandToFull/applyHwdec calls race player.open() on media_kit's
/// command path (documented in player_double_tap_test.dart; the
/// skip-times harness deliberately never pumps the player with a
/// stream for the same reason). Seven probe runs all hung the same
/// way. The routing decision itself is covered by the unit tests
/// in continue_watching_test.dart (recordWatch persists torrent
/// source + identity, torrentResult() rebuilds it, ResolvedStream
/// .isTorrent drives the recorded source) and by the phone test
/// (torrent episode → stop halfway → CW tap → plays via torrent).
///
/// This file keeps the online half as a widget test: a CW entry
/// with no torrent identity routes through the normal online
/// resolve (which fails here on the mocked HTTP client, proving
/// the torrent path was NOT taken and no player opened).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    MediaKit.ensureInitialized();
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

  const Anime frieren = Anime(
    id: 'anilist-154587',
    title: 'Frieren',
    rating: 4.8,
    year: 2023,
    episodeCount: 28,
    genres: <String>['Fantasy'],
    synopsis: 'An elf mage journeys on.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    anilistId: 154587,
  );

  late Directory tmp;
  late TorrentService torrents;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('cw_online_resume_test');
    torrents = TorrentService(baseDirOverride: tmp);
    addTearDown(() async {
      torrents.dispose();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
  });

  testWidgets('CW tap on an online entry resolves online (no torrent)',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final AniListService anilist = AniListService(
      client: MockClient((http.Request req) async {
        return http.Response('{"data":{}}', 200);
      }),
    );
    late TrailerPlayer trailer;
    await tester.runAsync(() async {
      trailer = TrailerPlayer();
    });
    final SettingsStore store = await SettingsStore.load();
    await store.recordWatch(
      anime: frieren,
      episode: 2,
      positionSeconds: 500,
      durationSeconds: 1400,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DetailScreen(
          anime: frieren,
          store: store,
          services: AppServices(
            anilist: anilist,
            miruro: MiruroResolver(
              anilist: anilist,
              client: MockClient((http.Request req) async {
                return http.Response('not found', 404);
              }),
            ),
            debrid: DebridService(),
            oauth: OAuthService(),
            downloads: DownloadService(),
            airing: AiringService(anilist: anilist),
            airingNotifications: AiringNotifications(),
            torrents: torrents,
          ),
          player: trailer,
          autoPlay: true,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 9));
    await tester.pump();
    await tester.pump();

    // No torrent identity: the online resolve ran and failed
    // (mocked HTTP client) — no player opened.
    expect(find.byType(FullPlayerScreen), findsNothing);
    expect(find.text("Couldn't load episode"), findsOneWidget);
  });
}
