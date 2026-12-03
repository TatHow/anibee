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

/// 0.2.35: the Detail synopsis is collapsed to ~3 lines by default
/// with a "More" tap to expand (and "Less" to collapse) — the full
/// text used to fill the whole screen. The toggle only appears
/// when the text actually overflows 3 lines.
///
/// Harness copied from detail_whole_page_scroll_test.dart.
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

  // The Your Name. synopsis from the user's screenshot — long
  // enough to fill the whole screen uncollapsed.
  const String longSynopsis =
      'Mitsuha Miyamizu, a high school girl, yearns to live the life of '
      'a boy in the bustling city of Tokyo — a dream that stands in stark '
      'contrast to her present life in the countryside. Meanwhile in the '
      'city, Taki Tachibana lives a busy life as a high school student '
      'while juggling his part-time job and hopes for a future in '
      'architecture. One day, Mitsuha awakens in a room that is not her '
      'own and suddenly finds herself living the dream life in Tokyo — but '
      'in Taki\'s body! Elsewhere, Taki finds himself living Mitsuha\'s life '
      'in the humble countryside. In pursuit of an answer to this strange '
      'phenomenon, they begin to search for one another. Kimi no Na wa. '
      'revolves around Mitsuha and Taki\'s actions, which begin to have a '
      'dramatic impact on each other\'s lives, weaving them into a fabric '
      'held together by fate and circumstance. (Source: MAL Rewrite)';

  const Anime longAnime = Anime(
    id: 'your-name',
    title: 'Your Name.',
    rating: 4.25,
    year: 2016,
    episodeCount: 1,
    genres: <String>['Drama'],
    synopsis: longSynopsis,
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    anilistId: 21508,
  );

  const Anime shortAnime = Anime(
    id: 'one-piece',
    title: 'One Piece',
    rating: 4.5,
    year: 1999,
    episodeCount: 1180,
    genres: <String>['Action'],
    synopsis: 'Pirates chase the legendary treasure.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
  );

  AniListService mockAnilist() {
    return AniListService(
      client: MockClient((http.Request req) async {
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

  Future<void> pumpDetail(WidgetTester tester, Anime anime) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final SettingsStore store = await SettingsStore.load();
    late TrailerPlayer trailer;
    await tester.runAsync(() async {
      trailer = TrailerPlayer();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: DetailScreen(
          anime: anime,
          store: store,
          services: servicesFor(mockAnilist()),
          player: trailer,
        ),
      ),
    );
    await tester.pump();
    // _loadDetails gets {"data":{}} (a failure) so the 0.2.13
    // search retry's 300 ms Timer must be pumped past.
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  int synopsisMaxLines(WidgetTester tester, String synopsis) {
    final Text text =
        tester.widget<Text>(find.text(synopsis, skipOffstage: false));
    return text.maxLines ?? -1;
  }

  testWidgets('long synopsis: collapsed to 3 lines with More by default',
      (WidgetTester tester) async {
    await pumpDetail(tester, longAnime);

    expect(find.text('SYNOPSIS'), findsOneWidget);
    expect(find.text('More'), findsOneWidget);
    expect(find.text('Less'), findsNothing);
    expect(synopsisMaxLines(tester, longSynopsis), 3);
  });

  testWidgets('long synopsis: More expands, Less collapses again',
      (WidgetTester tester) async {
    await pumpDetail(tester, longAnime);

    await tester.tap(find.text('More'));
    await tester.pump();
    expect(find.text('Less'), findsOneWidget);
    expect(find.text('More'), findsNothing);
    expect(synopsisMaxLines(tester, longSynopsis), -1);

    // After expanding, "Less" sits below the full text — off the
    // phone viewport — so scroll it into view before tapping.
    await tester.ensureVisible(find.text('Less'));
    await tester.pump();
    await tester.tap(find.text('Less'));
    await tester.pump();
    expect(find.text('More'), findsOneWidget);
    expect(find.text('Less'), findsNothing);
    expect(synopsisMaxLines(tester, longSynopsis), 3);
  });

  testWidgets('short synopsis: no More toggle at all',
      (WidgetTester tester) async {
    await pumpDetail(tester, shortAnime);

    expect(find.text('SYNOPSIS'), findsOneWidget);
    expect(find.text('More'), findsNothing);
    expect(find.text('Less'), findsNothing);
    // The text still carries maxLines 3 — it simply fits, so no
    // toggle is shown.
    expect(
      synopsisMaxLines(tester, 'Pirates chase the legendary treasure.'),
      3,
    );
  });
}
