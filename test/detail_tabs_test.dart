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

/// 0.2.37: Detail two-tab layout (design approved by the user) —
/// "Online Streaming" (sources/seasons/episodes) | "Torrent
/// Stream" (Nyaa/AnimeTosho rows), side by side below the
/// synopsis, Online selected by default.
///
/// Harness copied from detail_synopsis_expand_test.dart.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  const Anime anime = Anime(
    id: 'frieren',
    title: 'Frieren',
    rating: 4.8,
    year: 2023,
    episodeCount: 28,
    genres: <String>['Fantasy'],
    synopsis: 'An elf mage journeys on.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    anilistId: 154587,
  );

  Future<void> pumpDetail(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final SettingsStore store = await SettingsStore.load();
    final AniListService anilist = AniListService(
      client: MockClient((http.Request req) async {
        return http.Response('{"data":{}}', 200);
      }),
    );
    late TrailerPlayer trailer;
    await tester.runAsync(() async {
      trailer = TrailerPlayer();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: DetailScreen(
          anime: anime,
          store: store,
          services: AppServices(
            anilist: anilist,
            miruro: MiruroResolver(anilist: anilist),
            debrid: DebridService(),
            oauth: OAuthService(),
            downloads: DownloadService(),
            airing: AiringService(anilist: anilist),
            airingNotifications: AiringNotifications(),
          ),
          player: trailer,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  testWidgets('both tabs show, Online Streaming content by default', (
    WidgetTester tester,
  ) async {
    await pumpDetail(tester);

    await tester.ensureVisible(find.text('Online Streaming'));
    await tester.pump();
    expect(find.text('Online Streaming'), findsOneWidget);
    expect(find.text('Torrent Stream'), findsOneWidget);
    // Online content: SUB/DUB pill + Connected; no torrent section.
    expect(find.text('SUB'), findsOneWidget);
    expect(find.text('EP 1'), findsNothing); // plain numbers since 0.2.39
  });

  testWidgets('Torrent Stream tab swaps in the torrent section', (
    WidgetTester tester,
  ) async {
    await pumpDetail(tester);

    await tester.ensureVisible(find.text('Torrent Stream'));
    await tester.pump();
    await tester.tap(find.text('Torrent Stream'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Torrent section mounted (plain-number episode boxes,
    // 0.2.39 mirroring Online; 28 episodes = long, so the range
    // box + Find number row shows too), online content gone.
    expect(find.text('1'), findsOneWidget);
    expect(find.text('EP 1'), findsNothing);
    expect(find.text('001-028'), findsOneWidget);
    expect(find.text('Find number'), findsOneWidget);
    expect(find.text('SUB'), findsNothing);

    // Back to Online Streaming.
    await tester.ensureVisible(find.text('Online Streaming'));
    await tester.pump();
    await tester.tap(find.text('Online Streaming'));
    await tester.pump();
    expect(find.text('SUB'), findsOneWidget);
    expect(find.text('EP 1'), findsNothing);
  });
}
