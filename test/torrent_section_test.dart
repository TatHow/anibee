import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/services/torrent_search.dart';
import 'package:anibee/services/torrent_service.dart';
import 'package:anibee/widgets/torrent_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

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
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TorrentSection(
              anime: frieren,
              initialEpisode: 7,
              search: search,
              torrents: torrents,
              onPlayTorrent: (TorrentResult r, int? ep) async {
                tapped?.add(r);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('rows show source, title, quality, seeders and size',
      (WidgetTester tester) async {
    await pumpSection(tester, search: searchWith(episodeXml));

    // Episode boxes (0.2.38): EP 1..EP n grid on the tab; torrent
    // rows live in the popup, not below the boxes.
    expect(find.text('EPISODES'), findsOneWidget);
    expect(find.text('EP 1'), findsOneWidget);
    expect(find.text('EP 7'), findsOneWidget);
    expect(find.text('[Erai-raws] Frieren - 07 [2160p]'), findsNothing);
    await tester.tap(find.text('EP 7'));
    await tester.pumpAndSettle();
    expect(find.text('EP 7 · Torrent links'), findsOneWidget);
    // 4K first (12 seeders) above 1080p (42 seeders).
    expect(find.text('4K'), findsOneWidget);
    expect(find.text('1080p'), findsOneWidget);
    expect(
      find.text('[Erai-raws] Frieren - 07 [2160p]'),
      findsOneWidget,
    );
    expect(find.text('Nyaa · 12 seeders · 3.1 GiB'), findsOneWidget);
    expect(find.text('Nyaa · 42 seeders · 1.4 GiB'), findsOneWidget);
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

    await tester.tap(find.text('EP 7'));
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
    await tester.tap(find.text('EP 7'));
    await tester.pumpAndSettle();

    expect(find.text('720p'), findsNothing);
    await tester.tap(find.text('Show dead torrents (0 seeders)'));
    await tester.pumpAndSettle();
    expect(find.text('720p'), findsOneWidget);
    expect(find.text('Nyaa · 0 seeders · 800 MiB'), findsOneWidget);
  });

  testWidgets('tapping EP 8 box opens popup with honest empty state',
      (WidgetTester tester) async {
    await pumpSection(tester, search: searchWith(episodeXml));

    await tester.tap(find.text('EP 8'));
    await tester.pumpAndSettle();
    expect(find.text('EP 8 · Torrent links'), findsOneWidget);
    // EP 8 has no releases in the canned feed.
    expect(find.text('EP 8 ke liye torrent nahi mila.'), findsOneWidget);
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
    await tester.tap(find.text('EP 7'));
    await tester.pumpAndSettle();

    // Both sources failed — the honest both-down message, not a
    // fake "no torrents" line, plus the per-source reasons.
    expect(
      find.text(
        'Couldn\'t reach Nyaa or AnimeTosho — check your connection and retry.',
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
              onPlayTorrent: (TorrentResult r, int? ep) async {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('TORRENTS'), findsOneWidget);
    expect(find.text('EPISODES'), findsNothing);
    expect(find.textContaining('EP '), findsNothing);
    await tester.tap(find.text('Find torrent links'));
    await tester.pumpAndSettle();
    expect(find.text('Torrent links'), findsOneWidget);
    expect(find.text('4K'), findsOneWidget);
    expect(find.text('Nyaa · 120 seeders · 15.2 GiB'), findsOneWidget);
  });
}
