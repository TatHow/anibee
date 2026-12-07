import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/services/anilist_service.dart' show SeasonInfo;
import 'package:anibee/services/torrent_search.dart';
import 'package:anibee/services/torrent_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:anibee/theme.dart';
import 'package:anibee/widgets/torrent_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.36: the Torrents section — rows show source + title +
/// quality badge + seeders + size; empty state is honest; the dead
/// toggle reveals 0-seeder results; tapping a row calls through to
/// the Detail play handler.
/// TorrentService with partialFor stubbed to "nothing downloaded".
/// Keeps real filesystem I/O out of the widget test (real async I/O
/// never completes in the fake-async zone); partialFor itself is
/// covered by torrent_service_test.dart.
class _FakeTorrents extends TorrentService {
  _FakeTorrents() : super(baseDirOverride: Directory.systemTemp);

  @override
  Future<TorrentPartial?> partialFor(String infoHash) async => null;
}

void main() {
  // 0.2.41: TorrentSection takes a SettingsStore (live % row).
  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall methodCall) async => null,
    );
  });

  const Anime frieren = Anime(
    id: 'frieren',
    title: 'Frieren',
    rating: 4.5,
    year: 2023,
    episodeCount: 28,
    genres: <String>['Adventure'],
    synopsis: 'An elf mage outlives her party.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    romajiTitle: 'Sousou no Frieren',
  );

  const String episodeXml = '''
<rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel>
<item><title>[Erai-raws] Frieren - 07 [1080p][Multiple Subtitle]</title>
<link>https://nyaa.si/download/10.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>42</nyaa:seeders><nyaa:leechers>3</nyaa:leechers>
<nyaa:downloads>800</nyaa:downloads>
<nyaa:infoHash>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</nyaa:infoHash>
<nyaa:size>1.4 GiB</nyaa:size><nyaa:trusted>Yes</nyaa:trusted></item>
<item><title>[Erai-raws] Frieren - 07 [2160p]</title>
<link>https://nyaa.si/download/11.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>12</nyaa:seeders><nyaa:leechers>1</nyaa:leechers>
<nyaa:downloads>200</nyaa:downloads>
<nyaa:infoHash>bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</nyaa:infoHash>
<nyaa:size>3.1 GiB</nyaa:size><nyaa:trusted>No</nyaa:trusted></item>
<item><title>[Erai-raws] Frieren - 07 [720p]</title>
<link>https://nyaa.si/download/12.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>0</nyaa:seeders><nyaa:leechers>0</nyaa:leechers>
<nyaa:downloads>5</nyaa:downloads>
<nyaa:infoHash>cccccccccccccccccccccccccccccccccccccccc</nyaa:infoHash>
<nyaa:size>800 MiB</nyaa:size><nyaa:trusted>No</nyaa:trusted></item>
</channel></rss>''';

  late TorrentService torrents;

  setUp(() {
    // A fake TorrentService: partialFor is stubbed to null (no real
    // filesystem I/O — real async I/O never completes in the
    // fake-async widget-test zone, and partialFor itself is covered
    // by torrent_service_test.dart). The section still exercises
    // its search + rows + toggle + stepper through this fake.
    torrents = _FakeTorrents();
  });

  tearDown(() {
    torrents.dispose();
  });

  TorrentSearchService searchWith(String xml) {
    return TorrentSearchService(
      client: MockClient((http.Request req) async {
        if (req.url.host == 'nyaa.si') return http.Response(xml, 200);
        return http.Response('not found', 404);
      }),
    );
  }

  Future<void> pumpSection(
    WidgetTester tester, {
    required TorrentSearchService search,
    List<TorrentResult>? tapped,
    Anime anime = frieren,
    int initialEpisode = 7,
    List<SeasonInfo> seasons = const <SeasonInfo>[],
    bool selectingSeason = false,
    Future<void> Function(SeasonInfo season)? onSelectSeason,
    SettingsStore? store,
    bool settle = true,
  }) async {
    final SettingsStore effectiveStore = store ?? await SettingsStore.load();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TorrentSection(
              anime: anime,
              initialEpisode: initialEpisode,
              search: search,
              torrents: torrents,
              store: effectiveStore,
              onPlayTorrent: (TorrentResult r, int? ep) async {
                tapped?.add(r);
              },
              seasons: seasons,
              selectingSeason: selectingSeason,
              onSelectSeason: onSelectSeason,
            ),
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      // The selecting-season spinner animates forever, so
      // pumpAndSettle would time out.
      await tester.pump();
      await tester.pump();
    }
  }

  testWidgets('rows show source, title, quality, seeders and size',
      (WidgetTester tester) async {
    await pumpSection(tester, search: searchWith(episodeXml));

    // Episode boxes: plain-number grid on the tab (0.2.39,
    // mirroring Online — no more 'EP n' cell labels, no hint
    // line); torrent rows live in the popup, not below the boxes.
    // Frieren has 28 episodes (> 24 = long, like Online), so the
    // range box + Find number row shows; no seasons were passed,
    // so no SEASON pills.
    expect(find.text('EPISODES'), findsOneWidget);
    expect(find.text('28 Episodes'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('7'), findsOneWidget);
    expect(find.text('EP 7'), findsNothing);
    expect(
      find.text('Episode pe tap karo — torrent links popup mein dikhenge'),
      findsNothing,
    );
    expect(find.text('001-028'), findsOneWidget);
    expect(find.text('Find number'), findsOneWidget);
    expect(find.text('SEASON'), findsNothing);
    expect(find.text('[Erai-raws] Frieren - 07 [2160p]'), findsNothing);
    await tester.tap(find.text('7'));
    await tester.pumpAndSettle();
    expect(find.text('EP 7 · Torrent links'), findsOneWidget);
    // 4K first (12 seeders) above 1080p (42 seeders) — both
    // healthy (3+ seeders), so quality still decides (0.2.41).
    expect(find.text('4K'), findsOneWidget);
    expect(find.text('1080p'), findsOneWidget);
    expect(
      find.text('[Erai-raws] Frieren - 07 [2160p]'),
      findsOneWidget,
    );
    // 0.2.41: rows show leechers next to seeders.
    expect(find.text('Nyaa · 12 seeders in swarm · 1 leechers · 3.1 GiB'), findsOneWidget);
    expect(find.text('Nyaa · 42 seeders in swarm · 3 leechers · 1.4 GiB'), findsOneWidget);
    // 0-seeder 720p hidden by default.
    expect(find.text('720p'), findsNothing);
    expect(find.text('P2P · no debrid'), findsOneWidget);
  });

  testWidgets('tapping a row calls onPlayTorrent', (WidgetTester tester) async {
    final List<TorrentResult> tapped = <TorrentResult>[];
    await pumpSection(
      tester,
      search: searchWith(episodeXml),
      tapped: tapped,
    );

    await tester.tap(find.text('7'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('[Erai-raws] Frieren - 07 [2160p]'));
    await tester.pumpAndSettle();
    // Choosing closes the popup.
    expect(find.text('EP 7 · Torrent links'), findsNothing);
    expect(tapped.length, 1);
    expect(tapped.first.qualityBadge, '4K');
    expect(tapped.first.seeders, 12);
  });

  testWidgets('dead toggle reveals 0-seeder results', (WidgetTester tester) async {
    await pumpSection(tester, search: searchWith(episodeXml));
    await tester.tap(find.text('7'));
    await tester.pumpAndSettle();

    expect(find.text('720p'), findsNothing);
    await tester.tap(find.text('Show dead torrents (0 seeders)'));
    await tester.pumpAndSettle();
    expect(find.text('720p'), findsOneWidget);
    expect(find.text('Nyaa · 0 seeders in swarm · 0 leechers · 800 MiB'), findsOneWidget);
  });

  testWidgets('tapping episode 8 box opens popup with honest empty state',
      (WidgetTester tester) async {
    await pumpSection(tester, search: searchWith(episodeXml));

    await tester.tap(find.text('8'));
    await tester.pumpAndSettle();
    expect(find.text('EP 8 · Torrent links'), findsOneWidget);
    // EP 8 has no releases in the canned feed.
    expect(find.text('No torrent found for EP 8.'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Close'), findsOneWidget);
  });

  testWidgets('no results shows an honest message + retry',
      (WidgetTester tester) async {
    final TorrentSearchService search = TorrentSearchService(
      client: MockClient((http.Request req) async {
        return http.Response('not found', 404);
      }),
    );
    await pumpSection(tester, search: search);
    await tester.tap(find.text('7'));
    await tester.pumpAndSettle();

    // All three sources failed — the honest all-down message, not
    // a fake "no torrents" line, plus the per-source reasons.
    expect(
      find.text(
        'Couldn\'t reach Nyaa, AnimeTosho or AniDex — check your connection and retry.',
      ),
      findsOneWidget,
    );
    expect(find.text('Retry'), findsOneWidget);
    expect(find.textContaining('Nyaa: HTTP 404'), findsOneWidget);
    expect(find.textContaining('AnimeTosho: HTTP 404'), findsOneWidget);
  });

  testWidgets('movie anime searches by title with no episode boxes',
      (WidgetTester tester) async {
    const Anime movie = Anime(
      id: 'your-name',
      title: 'Your Name.',
      rating: 4.25,
      year: 2016,
      episodeCount: 1,
      genres: <String>['Drama'],
      synopsis: 'Body swap.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
      isMovie: true,
      romajiTitle: 'Kimi no Na wa',
    );
    const String movieXml = '''
<rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel>
<item><title>[G] Your Name (2016) [2160p]</title>
<link>https://nyaa.si/download/20.torrent</link>
<nyaa:seeders>120</nyaa:seeders><nyaa:leechers>5</nyaa:leechers>
<nyaa:downloads>5000</nyaa:downloads>
<nyaa:infoHash>dddddddddddddddddddddddddddddddddddddddd</nyaa:infoHash>
<nyaa:size>15.2 GiB</nyaa:size></item>
</channel></rss>''';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TorrentSection(
              anime: movie,
              initialEpisode: 1,
              search: searchWith(movieXml),
              torrents: torrents,
              store: await SettingsStore.load(),
              onPlayTorrent: (TorrentResult r, int? ep) async {},
              // Even with a season chain handed in, a movie shows
              // no season pills and no episode controls (0.2.39).
              seasons: const <SeasonInfo>[
                SeasonInfo(id: 1, title: 'S1', format: 'MOVIE', episodes: 1),
                SeasonInfo(id: 2, title: 'S2', format: 'MOVIE', episodes: 1),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('TORRENTS'), findsOneWidget);
    expect(find.text('EPISODES'), findsNothing);
    expect(find.textContaining('EP '), findsNothing);
    expect(find.text('SEASON'), findsNothing);
    expect(find.text('Season 1'), findsNothing);
    expect(find.text('Find number'), findsNothing);
    await tester.tap(find.text('Find torrent links'));
    await tester.pumpAndSettle();
    expect(find.text('Torrent links'), findsOneWidget);
    expect(find.text('4K'), findsOneWidget);
    expect(find.text('Nyaa · 120 seeders in swarm · 5 leechers · 15.2 GiB'), findsOneWidget);
  });

  /// 0.2.39: Torrent tab mirrors Online — SEASON pills above
  /// EPISODES, same rule as Online (only when seasons.length > 1),
  /// tap reports the season to Detail, selecting shows the
  /// spinner beside the label.
  testWidgets('season pills render and tap calls onSelectSeason',
      (WidgetTester tester) async {
    const List<SeasonInfo> seasons = <SeasonInfo>[
      SeasonInfo(id: 101, title: 'Frieren', format: 'TV', episodes: 28),
      SeasonInfo(id: 102, title: 'Frieren S2', format: 'TV', episodes: 12),
      SeasonInfo(id: 103, title: 'Frieren S3', format: 'TV', episodes: 12),
    ];
    const Anime season2 = Anime(
      id: 'anilist-102',
      title: 'Frieren',
      rating: 4.5,
      year: 2026,
      episodeCount: 28,
      genres: <String>['Adventure'],
      synopsis: 'Season two.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
      anilistId: 102,
      seasonNumber: 2,
    );

    // A single season: no pills (same rule as Online).
    await pumpSection(
      tester,
      search: searchWith(episodeXml),
      anime: season2,
      seasons: seasons.sublist(0, 1),
    );
    expect(find.text('SEASON'), findsNothing);
    expect(find.text('Season 1'), findsNothing);

    SeasonInfo? picked;
    await pumpSection(
      tester,
      search: searchWith(episodeXml),
      anime: season2,
      seasons: seasons,
      selectingSeason: true,
      onSelectSeason: (SeasonInfo s) async => picked = s,
      settle: false,
    );
    expect(find.text('SEASON'), findsOneWidget);
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Season 2'), findsOneWidget);
    expect(find.text('Season 3'), findsOneWidget);
    // Selecting spinner beside the SEASON label.
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    // Season 2 is the current entry: accent-filled pill with
    // onAccent text (the orange-accent contrast fix must hold).
    final BuildContext context = tester.element(find.text('Season 2'));
    final Color accent = Theme.of(context).colorScheme.primary;
    final Text season2Text = tester.widget<Text>(find.text('Season 2'));
    expect(season2Text.style?.color, AppTheme.onAccent(accent));
    final Container season2Pill = tester.widget<Container>(
      find.ancestor(of: find.text('Season 2'), matching: find.byType(Container)),
    );
    expect((season2Pill.decoration as BoxDecoration).color, accent);

    await tester.tap(find.text('Season 3'));
    await tester.pump();
    expect(picked?.id, 103);
  });

  /// 0.2.39: long anime (> 24) gets Online's grid-controls row
  /// minus Sub/Dub — range box + Find number. Find jumps the
  /// range and selects the episode (Online `_findEpisode`
  /// semantics: invalid input is a no-op, and it never opens the
  /// popup by itself).
  testWidgets('Find number jumps range and selects; invalid is a no-op',
      (WidgetTester tester) async {
    const Anime longAnime = Anime(
      id: 'long-anime',
      title: 'Long Anime',
      rating: 4.0,
      year: 2020,
      episodeCount: 250,
      genres: <String>['Action'],
      synopsis: 'Very long.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    );
    await pumpSection(
      tester,
      search: searchWith(episodeXml),
      anime: longAnime,
      initialEpisode: 1,
    );

    expect(find.text('250 Episodes'), findsOneWidget);
    expect(find.text('001-100'), findsOneWidget);
    expect(find.text('Find number'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('150'), findsNothing);

    await tester.enterText(find.byType(TextField), '150');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    // Range jumped, episode 150 now visible + selected
    // (accent-filled, onAccent text), popup NOT opened. Cell
    // finders are scoped to the grid: the Find field itself also
    // shows the typed '150'.
    final Finder cell150 = find.descendant(
      of: find.byType(GridView),
      matching: find.text('150'),
    );
    expect(find.text('101-200'), findsOneWidget);
    expect(cell150, findsOneWidget);
    expect(find.textContaining('Torrent links'), findsNothing);
    final BuildContext context = tester.element(cell150);
    final Color accent = Theme.of(context).colorScheme.primary;
    final Container cell = tester.widget<Container>(
      find.ancestor(of: cell150, matching: find.byType(Container)),
    );
    expect((cell.decoration as BoxDecoration).color, accent);
    final Text cellText = tester.widget<Text>(cell150);
    expect(cellText.style?.color, AppTheme.onAccent(accent));

    // Invalid numbers change nothing.
    await tester.enterText(find.byType(TextField), '999');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('101-200'), findsOneWidget);
    expect(cell150, findsOneWidget);

    await tester.enterText(find.byType(TextField), '0');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('101-200'), findsOneWidget);
    expect(cell150, findsOneWidget);
  });

  /// 0.2.39: with multiple ranges the range box opens the same
  /// premium picker sheet as Online; picking a range pages the
  /// grid. Short anime (<= 24, Online shows cards there) gets no
  /// controls row — just the plain-number grid.
  testWidgets('range box opens picker sheet; short anime has no controls',
      (WidgetTester tester) async {
    const Anime longAnime = Anime(
      id: 'long-anime',
      title: 'Long Anime',
      rating: 4.0,
      year: 2020,
      episodeCount: 250,
      genres: <String>['Action'],
      synopsis: 'Very long.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    );
    await pumpSection(
      tester,
      search: searchWith(episodeXml),
      anime: longAnime,
      initialEpisode: 1,
    );

    await tester.tap(find.text('001-100'));
    await tester.pumpAndSettle();
    expect(find.text('Episode range'), findsOneWidget);
    expect(find.text('101-200'), findsOneWidget);
    expect(find.text('201-250'), findsOneWidget);

    await tester.tap(find.text('201-250'));
    await tester.pumpAndSettle();
    expect(find.text('Episode range'), findsNothing);
    expect(find.text('201-250'), findsOneWidget);
    expect(find.text('250'), findsOneWidget);
    expect(find.text('1'), findsNothing);

    const Anime shortAnime = Anime(
      id: 'short-anime',
      title: 'Short Anime',
      rating: 4.0,
      year: 2020,
      episodeCount: 12,
      genres: <String>['Action'],
      synopsis: 'Short.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    );
    await pumpSection(
      tester,
      search: searchWith(episodeXml),
      anime: shortAnime,
      initialEpisode: 1,
    );
    expect(find.text('12 Episodes'), findsOneWidget);
    expect(find.text('Find number'), findsNothing);
    expect(find.text('001-012'), findsNothing);
    expect(find.text('12'), findsOneWidget);
  });

  /// 0.2.40: the active-session card is scoped to this anime (+
  /// episode/season for series) — a Black Clover S02E09 download
  /// must not appear on the Your Name. page (user screenshot).
  group('session card scoping', () {
    const Anime blackClover = Anime(
      id: 'anilist-999',
      title: 'Black Clover',
      rating: 4.5,
      year: 2017,
      episodeCount: 12,
      genres: <String>['Action'],
      synopsis: 'Asta.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
      anilistId: 999,
      seasonNumber: 2,
    );

    TorrentSession sessionFor({int episode = 9, int? season = 2}) {
      return TorrentSession(
        result: const TorrentResult(
          source: 'Nyaa',
          title: '[Test] Black Clover S02E09 1080p',
          infoHash: 'dddddddddddddddddddddddddddddddddddddddd',
          magnet:
              'magnet:?xt=urn:btih:dddddddddddddddddddddddddddddddddddddddd',
          seeders: 152,
          leechers: 3,
          downloads: 100,
          sizeBytes: 553 * 1024 * 1024,
        ),
        dirPath: '/tmp',
        fileName: 'ep09.mkv',
        fileSize: 553 * 1024 * 1024,
        animeId: 'anilist-999',
        anilistId: 999,
        episodeNumber: episode,
        seasonNumber: season,
      );
    }

    testWidgets('card hidden on a different anime',
        (WidgetTester tester) async {
      torrents.activeSession.value = sessionFor();
      await pumpSection(
        tester,
        search: searchWith(episodeXml),
        anime: frieren,
        initialEpisode: 7,
      );
      expect(find.textContaining('Black Clover'), findsNothing);
    });

    testWidgets('card hidden for a different episode of the same anime',
        (WidgetTester tester) async {
      torrents.activeSession.value = sessionFor(episode: 9);
      await pumpSection(
        tester,
        search: searchWith(episodeXml),
        anime: blackClover,
        initialEpisode: 10,
      );
      expect(find.textContaining('Black Clover'), findsNothing);
    });

    testWidgets('card shows for the same anime + episode + season',
        (WidgetTester tester) async {
      torrents.activeSession.value = sessionFor(episode: 9);
      await pumpSection(
        tester,
        search: searchWith(episodeXml),
        anime: blackClover,
        initialEpisode: 9,
      );
      expect(find.textContaining('Black Clover'), findsOneWidget);
    });
  });

  group('0.2.41 live download % above Find torrent links', () {
    const Anime silentVoice = Anime(
      id: 'a-silent-voice',
      title: 'A Silent Voice',
      rating: 4.4,
      year: 2016,
      episodeCount: 1,
      genres: <String>['Drama'],
      synopsis: 'A boy seeks redemption.',
      gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
      isMovie: true,
    );

    testWidgets('movie: active download shows % above Find torrent links',
        (WidgetTester tester) async {
      final SettingsStore store = await SettingsStore.load();
      await store.setDownloadStatus('a-silent-voice:1', 'downloading');
      await store.setDownloadProgress('a-silent-voice:1', 0.42);
      addTearDown(() async {
        await store.removeDownload('a-silent-voice:1');
      });
      await pumpSection(
        tester,
        search: searchWith(episodeXml),
        anime: silentVoice,
        initialEpisode: 1,
        store: store,
      );
      expect(find.text('Find torrent links'), findsOneWidget);
      expect(find.text('Downloading'), findsOneWidget);
      expect(find.text('42%'), findsOneWidget);
      // The % row sits above the entry.
      final double pctTop = tester.getTopLeft(find.text('42%')).dy;
      final double entryTop =
          tester.getTopLeft(find.text('Find torrent links')).dy;
      expect(pctTop, lessThan(entryTop));
    });

    testWidgets('series: active episode download shows EP + %',
        (WidgetTester tester) async {
      final SettingsStore store = await SettingsStore.load();
      await store.setDownloadStatus('frieren:7', 'downloading');
      await store.setDownloadProgress('frieren:7', 0.42);
      addTearDown(() async {
        await store.removeDownload('frieren:7');
      });
      await pumpSection(
        tester,
        search: searchWith(episodeXml),
        anime: frieren,
        initialEpisode: 7,
        store: store,
      );
      expect(find.text('Downloading — EP 7'), findsOneWidget);
      expect(find.text('42%'), findsOneWidget);
    });

    testWidgets('nothing downloading: no % row at all',
        (WidgetTester tester) async {
      await pumpSection(
        tester,
        search: searchWith(episodeXml),
        anime: silentVoice,
        initialEpisode: 1,
      );
      expect(find.text('Find torrent links'), findsOneWidget);
      expect(find.text('Downloading'), findsNothing);
      expect(find.textContaining('%'), findsNothing);
    });
  });
}
