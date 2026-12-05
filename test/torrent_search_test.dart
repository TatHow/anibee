import 'dart:io';

import 'package:anibee/services/torrent_matching.dart';
import 'package:anibee/services/torrent_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 0.2.36: Nyaa RSS + AnimeTosho HTML parsing and search flow.
/// Fixtures are trimmed from real live responses (2026-12-04).
void main() {
  late String nyaaXml;
  late String toshoHtml;

  setUpAll(() async {
    nyaaXml = await File('test/fixtures/nyaa_jjk_rss.xml').readAsString();
    toshoHtml = await File('test/fixtures/animetosho_jjk_search.html')
        .readAsString();
  });

  TorrentResult result({
    required String title,
    required int seeders,
    TorrentQuality? quality,
    int downloads = 0,
    String source = 'Nyaa',
    bool isBatch = false,
    bool trusted = false,
    DateTime? pubDate,
  }) {
    return TorrentResult(
      source: source,
      title: title,
      infoHash: 'aa${title.hashCode.abs()}',
      magnet: 'magnet:?xt=urn:btih:aa${title.hashCode.abs()}',
      seeders: seeders,
      leechers: 0,
      downloads: downloads,
      sizeBytes: 1000000,
      pubDate: pubDate,
      trusted: trusted,
      isBatch: isBatch,
    );
  }

  group('parseNyaaRss (live fixture)', () {
    test('parses the three live items with full fields', () {
      final List<TorrentResult> results = TorrentSearchService.parseNyaaRss(
        nyaaXml,
      );
      expect(results.length, 3);
      final TorrentResult first = results.first;
      expect(first.source, 'Nyaa');
      expect(
        first.title,
        '[SonicMaster] Jujutsu Kaisen Season 3 (BD 1080p HEVC) '
        '[Multi-Audio] [Multi-Sub]',
      );
      expect(first.seeders, 27);
      expect(first.leechers, 6);
      expect(first.downloads, 179);
      expect(first.infoHash, '5bf638def5443d4d828298ee9ef17c04b6da9f65');
      expect(first.torrentUrl, 'https://nyaa.si/download/2192222.torrent');
      // 0.2.37: built magnets carry HTTP trackers (magnet fallback
      // must find peers even when DHT/UDP is filtered).
      expect(first.magnet, contains('&tr='));
      expect(
        Uri.decodeComponent(first.magnet),
        contains('http://nyaa.tracker.wf:7777/announce'),
      );
      expect(
        Uri.decodeComponent(first.magnet),
        contains('http://tracker.opentrackr.org:1337/announce'),
      );
      expect(first.sizeBytes, 79134772429); // 73.7 GiB
      expect(first.trusted, isFalse);
      expect(first.pubDate, isNotNull);
    });

    test('seeders from the fixture', () {
      final List<TorrentResult> results = TorrentSearchService.parseNyaaRss(
        nyaaXml,
      );
      expect(results.map((TorrentResult r) => r.seeders).toList(), <int>[
        27,
        52,
        38,
      ]);
    });

    test('empty feed parses to empty', () {
      expect(
        TorrentSearchService.parseNyaaRss('<rss><channel></channel></rss>'),
        isEmpty,
      );
    });
  });

  group('parseAnimeToshoHtml (live fixture)', () {
    test('parses rows with magnet, dllink, size and seeders', () {
      final List<TorrentResult> results =
          TorrentSearchService.parseAnimeToshoHtml(toshoHtml);
      expect(results, isNotEmpty);
      final TorrentResult first = results.first;
      expect(first.source, 'AnimeTosho');
      expect(
        first.title,
        '[Almighty] Jujutsu Kaisen S3 Vol.1 [BD 1920x1080 x264 FLAC]'
        '[Multiple subs]',
      );
      expect(first.seeders, 1344);
      expect(first.leechers, 84);
      expect(first.sizeBytes, 8917822210);
      expect(first.torrentUrl, 'https://nyaa.si/download/2106471.torrent');
      expect(first.magnet, startsWith('magnet:?xt=urn:btih:'));
      // Base32 magnet hash converted to hex.
      expect(first.infoHash, '86031980da54ffc01c0113437d975adf332c657e');
      expect(first.pubDate, isNotNull);
    });

    test('empty page parses to empty', () {
      expect(
        TorrentSearchService.parseAnimeToshoHtml('<html></html>'),
        isEmpty,
      );
    });
  });

  group('search flow (MockClient)', () {
    late TorrentSearchService service;

    setUp(() {
      service = TorrentSearchService(
        client: MockClient((http.Request req) async {
          if (req.url.host == 'nyaa.si') {
            return http.Response.bytes(
              nyaaXml.codeUnits,
              200,
              headers: <String, String>{'content-type': 'application/rss+xml'},
            );
          }
          if (req.url.host == 'animetosho.org') {
            return http.Response.bytes(
              toshoHtml.codeUnits,
              200,
              headers: <String, String>{'content-type': 'text/html'},
            );
          }
          return http.Response('not found', 404);
        }),
      );
    });

    test('episode search matches single-episode titles only', () async {
      // The live JJK fixture has only season packs (no episode
      // number), so EP 1 finds nothing there — but the search must
      // not return the packs as EP 1.
      final TorrentSearchOutcome outcome = await service.searchEpisode(
        titles: <String>['Jujutsu Kaisen'],
        episode: 1,
      );
      expect(outcome.results, isEmpty);
    });

    test('episode search finds a single-episode release', () async {
      const String singleXml = '''
<rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel>
<item><title>[Judas] Jujutsu Kaisen - 1158 [1080p]</title>
<link>https://nyaa.si/download/1.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>40</nyaa:seeders><nyaa:leechers>2</nyaa:leechers>
<nyaa:downloads>500</nyaa:downloads>
<nyaa:infoHash>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</nyaa:infoHash>
<nyaa:size>1.4 GiB</nyaa:size><nyaa:trusted>Yes</nyaa:trusted></item>
<item><title>[Judas] Jujutsu Kaisen - 1159 [1080p]</title>
<link>https://nyaa.si/download/2.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>99</nyaa:seeders><nyaa:leechers>2</nyaa:leechers>
<nyaa:downloads>900</nyaa:downloads>
<nyaa:infoHash>bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</nyaa:infoHash>
<nyaa:size>1.4 GiB</nyaa:size><nyaa:trusted>No</nyaa:trusted></item>
</channel></rss>''';
      final TorrentSearchService s = TorrentSearchService(
        client: MockClient((http.Request req) async {
          if (req.url.host == 'nyaa.si') {
            return http.Response(singleXml, 200);
          }
          return http.Response('not found', 404);
        }),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['Jujutsu Kaisen'],
        episode: 1158,
      );
      expect(outcome.results.length, 1);
      expect(outcome.results.first.seeders, 40);
      expect(outcome.results.first.quality, TorrentQuality.q1080);
      // AnimeTosho 404 is reported honestly, not hidden.
      expect(outcome.errors, contains('AnimeTosho: HTTP 404'));
    });

    test('movie search matches by title, excludes episode releases', () async {
      const String movieXml = '''
<rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel>
<item><title>[G] Your Name (2016) [2160p] [BluRay]</title>
<link>https://nyaa.si/download/3.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>120</nyaa:seeders><nyaa:leechers>5</nyaa:leechers>
<nyaa:downloads>5000</nyaa:downloads>
<nyaa:infoHash>cccccccccccccccccccccccccccccccccccccccc</nyaa:infoHash>
<nyaa:size>15.2 GiB</nyaa:size><nyaa:trusted>Yes</nyaa:trusted></item>
<item><title>[G] Your Name (2016) [1080p]</title>
<link>https://nyaa.si/download/4.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>300</nyaa:seeders><nyaa:leechers>5</nyaa:leechers>
<nyaa:downloads>9000</nyaa:downloads>
<nyaa:infoHash>dddddddddddddddddddddddddddddddddddddddd</nyaa:infoHash>
<nyaa:size>2.1 GiB</nyaa:size><nyaa:trusted>No</nyaa:trusted></item>
<item><title>[G] Your Name - 01 [1080p]</title>
<link>https://nyaa.si/download/5.torrent</link>
<pubDate>Mon, 30 Nov 2026 17:25:50 -0000</pubDate>
<nyaa:seeders>999</nyaa:seeders><nyaa:leechers>5</nyaa:leechers>
<nyaa:downloads>9999</nyaa:downloads>
<nyaa:infoHash>eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee</nyaa:infoHash>
<nyaa:size>1.4 GiB</nyaa:size><nyaa:trusted>No</nyaa:trusted></item>
</channel></rss>''';
      final TorrentSearchService s = TorrentSearchService(
        client: MockClient((http.Request req) async {
          if (req.url.host == 'nyaa.si') {
            return http.Response(movieXml, 200);
          }
          return http.Response('not found', 404);
        }),
      );
      final TorrentSearchOutcome outcome = await s.searchMovie(
        titles: <String>['Your Name.', 'Kimi no Na wa'],
        year: 2016,
      );
      // 4K first even with fewer seeders; the "- 01" release (999
      // seeders) must NOT appear for a movie.
      expect(outcome.results.length, 2);
      expect(outcome.results.first.quality, TorrentQuality.q2160);
      expect(outcome.results.first.seeders, 120);
      expect(outcome.results.last.seeders, 300);
    });

    test('all sources down reports errors, returns empty', () async {
      final TorrentSearchService s = TorrentSearchService(
        client: MockClient((http.Request req) async {
          throw const SocketException('no network');
        }),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['Frieren'],
        episode: 7,
      );
      expect(outcome.results, isEmpty);
      expect(outcome.errors.length, 3);
    });
  });

  group('sort order (real TorrentSearchService.sortResults)', () {
    test('quality first, then batch, then seeders', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] T - 01 [1080p]', seeders: 500),
          result(title: '[G] T - 01 [2160p]', seeders: 5),
          result(title: '[G] T (01-12) [2160p]', seeders: 900, isBatch: true),
          result(title: '[G] T - 01 [720p]', seeders: 999),
          // Distinct release group so it has its own info hash
          // (identical titles dedup to one entry by design).
          result(title: '[H] T - 01 [1080p]', seeders: 10, isBatch: true),
        ],
        false,
      );
      expect(sorted[0].title, contains('2160p'));
      expect(sorted[0].isBatch, isFalse);
      expect(sorted[1].isBatch, isTrue);
      expect(sorted[1].title, contains('2160p'));
      expect(sorted[2].title, contains('1080p'));
      expect(sorted[2].seeders, 500);
      expect(sorted[3].title, contains('1080p'));
      expect(sorted[4].title, contains('720p'));
    });

    test('0-seeders hidden by default, shown with the toggle', () async {
      const String xml = '''
<rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel>
<item><title>[G] Frieren - 07 [1080p]</title>
<link>https://nyaa.si/download/6.torrent</link>
<nyaa:seeders>0</nyaa:seeders><nyaa:leechers>0</nyaa:leechers>
<nyaa:downloads>3</nyaa:downloads>
<nyaa:infoHash>ffffffffffffffffffffffffffffffffffffffff</nyaa:infoHash>
<nyaa:size>1.4 GiB</nyaa:size></item>
</channel></rss>''';
      TorrentSearchService s = TorrentSearchService(
        client: MockClient((http.Request req) async {
          if (req.url.host == 'nyaa.si') return http.Response(xml, 200);
          return http.Response('not found', 404);
        }),
      );
      final TorrentSearchOutcome hidden = await s.searchEpisode(
        titles: <String>['Frieren'],
        episode: 7,
      );
      expect(hidden.results, isEmpty);
      final TorrentSearchOutcome shown = await s.searchEpisode(
        titles: <String>['Frieren'],
        episode: 7,
        includeDead: true,
      );
      expect(shown.results.length, 1);
    });

    test('same torrent on both sources dedups to the Nyaa entry', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(
            title: '[G] T - 01 [1080p]',
            seeders: 10,
            source: 'AnimeTosho',
          ),
          result(
            title: '[G] T - 01 [1080p]',
            seeders: 10,
            source: 'Nyaa',
            downloads: 50,
          ),
        ],
        false,
      );
      // Same infoHash (same title -> same helper hash): one entry,
      // the Nyaa one (it carries downloads).
      expect(sorted.length, 1);
      expect(sorted.first.source, 'Nyaa');
      expect(sorted.first.downloads, 50);
    });

    test('raw ranks below subtitled, subtitle-only last', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] T - 01 [RAW] [1080p]', seeders: 100),
          result(title: '[G] T - 01 Sub Only', seeders: 100),
          result(title: '[G] T - 01 [Eng Sub] [1080p]', seeders: 100),
          result(title: '[G] T - 01 [1080p]', seeders: 100),
        ],
        false,
      );
      expect(sorted[0].title, contains('Eng Sub'));
      expect(sorted[1].title, '[G] T - 01 [1080p]');
      expect(sorted[2].title, contains('RAW'));
      expect(sorted[3].title, contains('Sub Only'));
    });
  });

  group('parseAniDexJson (0.2.41)', () {
    const String anidexJson = '''
[
  {"filename": "[Erai-raws] Frieren - 07 [1080p]", "filesize": 1476395008,
   "seeders": 42, "leechers": 3, "completed": 800,
   "magnet": "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=x",
   "info_hash": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
   "created": "2026-11-30 17:25:50"},
  {"filename": "[Erai-raws] Frieren - 07 [2160p]", "filesize": "3333333333",
   "seeders": "12", "leechers": "1", "completed": "200",
   "magnet": "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb&dn=x",
   "info_hash": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
   "created": "2026-11-30 17:25:50"},
  {"filename": "[G] No Hash Release", "filesize": 100,
   "seeders": 5, "leechers": 0, "completed": 1}
]''';

    test('parses rows with seeders, size, hash and magnet', () {
      final List<TorrentResult> results =
          TorrentSearchService.parseAniDexJson(anidexJson);
      expect(results.length, 2);
      final TorrentResult first = results.first;
      expect(first.source, 'AniDex');
      expect(first.title, '[Erai-raws] Frieren - 07 [1080p]');
      expect(first.seeders, 42);
      expect(first.leechers, 3);
      expect(first.downloads, 800);
      expect(first.sizeBytes, 1476395008);
      expect(
        first.infoHash,
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      expect(first.magnet, contains('&tr='));
      expect(first.pubDate, isNotNull);
      // Numbers as strings parse too.
      expect(results[1].seeders, 12);
      expect(results[1].sizeBytes, 3333333333);
    });

    test('row with no hash and no magnet is skipped', () {
      final List<TorrentResult> results =
          TorrentSearchService.parseAniDexJson(anidexJson);
      expect(
        results.where(
          (TorrentResult r) => r.title.contains('No Hash'),
        ),
        isEmpty,
      );
    });

    test('bad json and wrong envelope parse to empty', () {
      expect(TorrentSearchService.parseAniDexJson('not json'), isEmpty);
      expect(
        TorrentSearchService.parseAniDexJson('{"error": "nope"}'),
        isEmpty,
      );
      expect(TorrentSearchService.parseAniDexJson('[]'), isEmpty);
    });
  });

  group('0.2.41 resilience: one source down, others still answer', () {
    const String anidexJson = '''
[
  {"filename": "[Erai-raws] Frieren - 07 [1080p]", "filesize": 1476395008,
   "seeders": 42, "leechers": 3, "completed": 800,
   "magnet": "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=x",
   "info_hash": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
   "created": "2026-11-30 17:25:50"}
]''';

    test('Nyaa down + AnimeTosho 404 still returns AniDex results',
        () async {
      final TorrentSearchService s = TorrentSearchService(
        client: MockClient((http.Request req) async {
          if (req.url.host == 'nyaa.si') {
            throw const SocketException('no network');
          }
          if (req.url.host == 'animetosho.org') {
            return http.Response('not found', 404);
          }
          if (req.url.host == 'anidex.info') {
            return http.Response(anidexJson, 200);
          }
          return http.Response('not found', 404);
        }),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['Frieren'],
        episode: 7,
      );
      expect(outcome.results.length, 1);
      expect(outcome.results.first.source, 'AniDex');
      expect(outcome.results.first.seeders, 42);
      expect(outcome.errors, contains('Nyaa: no response'));
      expect(outcome.errors, contains('AnimeTosho: HTTP 404'));
    });
  });

  group('0.2.41 seeder-health sort band', () {
    test('thinly-seeded 4K sorts below well-seeded 1080p', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] T - 01 [2160p]', seeders: 2),
          result(title: '[G] T - 01 [1080p]', seeders: 300),
          result(title: '[H] T - 01 [1080p]', seeders: 5),
        ],
        false,
      );
      expect(sorted[0].seeders, 300);
      expect(sorted[0].quality, TorrentQuality.q1080);
      expect(sorted[1].seeders, 5);
      // The 2-seeder 4K is last despite the higher quality.
      expect(sorted[2].title, contains('2160p'));
      expect(sorted[2].seeders, 2);
    });

    test('healthy 4K still beats healthy 1080p', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] T - 01 [1080p]', seeders: 500),
          result(title: '[G] T - 01 [2160p]', seeders: 3),
        ],
        false,
      );
      expect(sorted[0].title, contains('2160p'));
      expect(sorted[1].title, contains('1080p'));
    });

    test('same torrent on AniDex + Nyaa dedups to the Nyaa entry', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(
            title: '[G] T - 01 [1080p]',
            seeders: 10,
            source: 'AniDex',
          ),
          result(
            title: '[G] T - 01 [1080p]',
            seeders: 10,
            source: 'Nyaa',
            downloads: 50,
          ),
        ],
        false,
      );
      expect(sorted.length, 1);
      expect(sorted.first.source, 'Nyaa');
      expect(sorted.first.downloads, 50);
    });
  });

  group('2.4.2 torrent next-episode auto-pick', () {
    test('picks the highest-seeder result at the same quality', () {
      final List<TorrentResult> picks =
          TorrentSearchService.autoPickCandidates(<TorrentResult>[
            result(title: '[A] Show - 02 [1080p]', seeders: 12),
            result(title: '[B] Show - 02 [1080p]', seeders: 340),
            result(title: '[C] Show - 02 [1080p]', seeders: 45),
          ]);
      expect(picks.first.title, contains('[B]'));
      expect(picks.first.seeders, 340);
      // Fallback candidates follow in seeder order.
      expect(picks[1].seeders, 45);
      expect(picks[2].seeders, 12);
    });

    test('2160p first within healthy seeders, thin 4K below healthy', () {
      final List<TorrentResult> picks =
          TorrentSearchService.autoPickCandidates(<TorrentResult>[
            result(title: '[A] Show - 02 [1080p]', seeders: 900),
            result(title: '[B] Show - 02 [2160p]', seeders: 20),
            result(title: '[C] Show - 02 [2160p]', seeders: 2),
          ]);
      expect(picks.first.title, contains('[B]'));
      expect(picks.last.title, contains('[C]'));
    });

    test('0-seeder results never auto-pick; empty stays empty', () {
      expect(
        TorrentSearchService.autoPickCandidates(<TorrentResult>[
          result(title: '[A] Show - 02 [1080p]', seeders: 0),
        ]),
        isEmpty,
      );
      expect(
        TorrentSearchService.autoPickCandidates(const <TorrentResult>[]),
        isEmpty,
      );
    });

    test('candidates are capped for the fallback chain', () {
      final List<TorrentResult> picks =
          TorrentSearchService.autoPickCandidates(<TorrentResult>[
            for (int i = 0; i < 6; i++)
              result(title: '[G$i] Show - 02 [1080p]', seeders: 100 - i),
          ]);
      expect(picks.length, 3);
      expect(picks.first.seeders, 100);
    });
  });
}
