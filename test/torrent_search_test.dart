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
      // Highest seeders first for movies (2.4.4 user rule: "movie
      // pe sabse jyada seeder"); the "- 01" release (999 seeders)
      // must NOT appear for a movie.
      expect(outcome.results.length, 2);
      expect(outcome.results.first.seeders, 300);
      expect(outcome.results.first.quality, TorrentQuality.q1080);
      expect(outcome.results.last.seeders, 120);
      expect(outcome.results.last.quality, TorrentQuality.q2160);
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
    test('episodes: singles above batches, then quality, then seeders', () {
      // 2.4.4 user rule: correctness beats seeders — a batch is
      // fallback only, however many seeders it has.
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
      // All singles first (1080p, 2160p, 720p — episodes prefer
      // 1080p for smooth playback, 2.4.4 freeze fix), then
      // batches (same quality preference inside the class).
      expect(sorted[0].title, contains('1080p'));
      expect(sorted[0].seeders, 500);
      expect(sorted[0].isBatch, isFalse);
      expect(sorted[1].title, contains('2160p'));
      expect(sorted[1].isBatch, isFalse);
      expect(sorted[2].title, contains('720p'));
      expect(sorted[2].isBatch, isFalse);
      expect(sorted[3].isBatch, isTrue);
      expect(sorted[3].title, contains('1080p'));
      expect(sorted[4].isBatch, isTrue);
      expect(sorted[4].title, contains('2160p'));
    });

    test('movies: highest seeders first (2.4.4 user rule)', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] Movie [2160p]', seeders: 100),
          result(title: '[G] Movie [720p]', seeders: 900),
          result(title: '[G] Movie [1080p]', seeders: 300),
          result(
            title: '[H] Movie Trilogy [2160p]',
            seeders: 5000,
            isBatch: true,
          ),
        ],
        false,
        isMovie: true,
      );
      expect(sorted[0].seeders, 900);
      expect(sorted[1].seeders, 300);
      expect(sorted[2].seeders, 100);
      // A pack never tops a single movie release.
      expect(sorted[3].isBatch, isTrue);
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
      final List<TorrentResult> results = TorrentSearchService.parseAniDexJson(
        anidexJson,
      );
      expect(results.length, 2);
      final TorrentResult first = results.first;
      expect(first.source, 'AniDex');
      expect(first.title, '[Erai-raws] Frieren - 07 [1080p]');
      expect(first.seeders, 42);
      expect(first.leechers, 3);
      expect(first.downloads, 800);
      expect(first.sizeBytes, 1476395008);
      expect(first.infoHash, 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
      expect(first.magnet, contains('&tr='));
      expect(first.pubDate, isNotNull);
      // Numbers as strings parse too.
      expect(results[1].seeders, 12);
      expect(results[1].sizeBytes, 3333333333);
    });

    test('row with no hash and no magnet is skipped', () {
      final List<TorrentResult> results = TorrentSearchService.parseAniDexJson(
        anidexJson,
      );
      expect(
        results.where((TorrentResult r) => r.title.contains('No Hash')),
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

    test('Nyaa down + AnimeTosho 404 still returns AniDex results', () async {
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

    test('episodes prefer 1080p over 2160p (2.4.4 freeze fix)', () {
      // JJK S03E12 2160p froze at 2-3s on the phone (audio kept
      // playing) — episodes rank smooth 1080p first; 2160p is
      // still listed right below.
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] T - 01 [2160p]', seeders: 500),
          result(title: '[G] T - 01 [1080p]', seeders: 3),
        ],
        false,
      );
      expect(sorted[0].title, contains('1080p'));
      expect(sorted[1].title, contains('2160p'));
    });

    test('same torrent on AniDex + Nyaa dedups to the Nyaa entry', () {
      final List<TorrentResult> sorted = TorrentSearchService.sortResults(
        <TorrentResult>[
          result(title: '[G] T - 01 [1080p]', seeders: 10, source: 'AniDex'),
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
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        <TorrentResult>[
          result(title: '[A] Show - 02 [1080p]', seeders: 12),
          result(title: '[B] Show - 02 [1080p]', seeders: 340),
          result(title: '[C] Show - 02 [1080p]', seeders: 45),
        ],
      );
      expect(picks.first.title, contains('[B]'));
      expect(picks.first.seeders, 340);
      // Fallback candidates follow in seeder order.
      expect(picks[1].seeders, 45);
      expect(picks[2].seeders, 12);
    });

    test('1080p auto-picks first, thin 4K below healthy (2.4.4)', () {
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        <TorrentResult>[
          result(title: '[A] Show - 02 [1080p]', seeders: 900),
          result(title: '[B] Show - 02 [2160p]', seeders: 20),
          result(title: '[C] Show - 02 [2160p]', seeders: 2),
        ],
      );
      expect(picks.first.title, contains('[A]'));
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
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        <TorrentResult>[
          for (int i = 0; i < 6; i++)
            result(title: '[G$i] Show - 02 [1080p]', seeders: 100 - i),
        ],
      );
      expect(picks.length, 3);
      expect(picks.first.seeders, 100);
    });

    test('with titles, auto-pick never selects a wrong anime (2.4.4)', () {
      // DAN DA DAN EP 1 screenshot: the wrong anime had 41 seeders,
      // the right one 5 — auto-pick played the wrong anime.
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        <TorrentResult>[
          result(
            title:
                '[ToonsHub] Ingoku Danchi Deviants Apartment '
                'Complex S01E01 1080p',
            seeders: 41,
          ),
          result(
            title: '[ToonsHub] The Dangerous Convenience Store S01E01',
            seeders: 23,
          ),
          result(
            title: '[Yaichi_JK] [CR] DAN DA DAN S01E1 [1080p]',
            seeders: 5,
          ),
        ],
        titles: <String>['DAN DA DAN', 'Dandadan'],
      );
      expect(picks.length, 1);
      expect(picks.first.title, contains('DAN DA DAN'));
      expect(picks.first.seeders, 5);
      // No title match at all -> empty, never a wrong anime.
      expect(
        TorrentSearchService.autoPickCandidates(
          <TorrentResult>[
            result(title: '[ToonsHub] WANDANCE S01E12 1080p', seeders: 89),
          ],
          titles: <String>['DAN DA DAN', 'Dandadan'],
        ),
        isEmpty,
      );
    });
  });

  group('2.4.4 strict title matching (wrong-anime bug)', () {
    String nyaaXmlOf(List<(String, int)> items) {
      final StringBuffer b = StringBuffer(
        '<rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa">'
        '<channel>',
      );
      for (int i = 0; i < items.length; i++) {
        final String hash = i.toRadixString(16).padLeft(40, '0');
        b.write(
          '<item><title>${items[i].$1}</title>'
          '<link>https://nyaa.si/download/${1000 + i}.torrent</link>'
          '<nyaa:seeders>${items[i].$2}</nyaa:seeders>'
          '<nyaa:leechers>0</nyaa:leechers>'
          '<nyaa:downloads>10</nyaa:downloads>'
          '<nyaa:infoHash>$hash</nyaa:infoHash>'
          '<nyaa:size>1.0 GiB</nyaa:size></item>',
        );
      }
      b.write('</channel></rss>');
      return b.toString();
    }

    TorrentSearchService serviceServing(
      String xml, {
      List<String>? seenQueries,
    }) {
      return TorrentSearchService(
        client: MockClient((http.Request req) async {
          seenQueries?.add(req.url.queryParameters['q'] ?? '');
          if (req.url.host == 'nyaa.si') return http.Response(xml, 200);
          return http.Response('not found', 404);
        }),
      );
    }

    test('DAN DA DAN EP 1 keeps only DAN DA DAN torrents', () async {
      final List<String> queries = <String>[];
      final TorrentSearchService s = serviceServing(
        nyaaXmlOf(<(String, int)>[
          (
            '[ToonsHub] Ingoku Danchi Deviants Apartment Complex '
                'S01E01 1080p UNCENSORED',
            41,
          ),
          ('[ToonsHub] The Dangerous Convenience Store S01E01 1080p', 23),
          ('[Yaichi_JK] [CR] DAN DA DAN S01E1 [1080p] [Multi Audio]', 5),
          (
            '[DB] Boku no Kokoro no Yabai Yatsu | The Dangers in My '
                'Heart (Season 1-2) [1080p][Batch]',
            28,
          ),
        ]),
        seenQueries: queries,
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['DAN DA DAN', 'Dandadan'],
        episode: 1,
        season: 1,
      );
      expect(outcome.results.length, 1);
      expect(outcome.results.first.title, contains('DAN DA DAN'));
      expect(outcome.results.first.seeders, 5);
      // Quoted-phrase query went out (anti-junk on the source side).
      expect(queries, contains('"DAN DA DAN" S01E01'));
    });

    test('DAN DA DAN EP 12 with only wrong anime -> no torrent', () async {
      final TorrentSearchService s = serviceServing(
        nyaaXmlOf(<(String, int)>[
          ('The Gorilla Gods Go To Girl S01E12 1080p CR WEB-DL', 102),
          ('[ToonsHub] WANDANCE S01E12 1080p DSNP WEB-DL', 89),
          ('[Yameii] DARK MOON: THE BLOOD ALTAR - S01E12 v2', 53),
        ]),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['DAN DA DAN', 'Dandadan'],
        episode: 12,
        season: 1,
      );
      // "No torrent found" — never wrong anime.
      expect(outcome.results, isEmpty);
    });

    test('DAN DA DAN S2 EP 1: strict title + season match', () async {
      final TorrentSearchService s = serviceServing(
        nyaaXmlOf(<(String, int)>[
          (
            '[DB] Boku no Kokoro no Yabai Yatsu | The Dangers in My '
                'Heart (Season 1-2) [1080p][Batch]',
            28,
          ),
          ('[Judas] Sket Dance (Seasons 1-2 + OVA) [1080p][Batch]', 18),
          (
            '[ToonsHub] Ron Kamonohashis Forbidden Deductions '
                'S02E01 2160p',
            1,
          ),
          // Right anime, wrong season — must not answer S2 EP 1.
          ('[ToonsHub] DAN DA DAN S01E01 1080p CR WEB-DL', 500),
          ('[Erai-raws] Dan Da Dan Season 2 - 01 [1080p CR WEBRip]', 60),
          ('[EMBER] Dandadan S02E01 [1080p] [Dual Audio]', 45),
        ]),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['DAN DA DAN Season 2', 'Dandadan 2nd Season'],
        episode: 1,
        season: 2,
      );
      expect(
        outcome.results.map((TorrentResult r) => r.title).toList(),
        everyElement(anyOf(contains('Dan Da Dan'), contains('Dandadan'))),
      );
      expect(outcome.results.length, 2);
      expect(
        outcome.results.any((TorrentResult r) => r.title.contains('S01E01')),
        isFalse,
      );
    });

    test('base titles strip colon subtitle + season suffix', () {
      expect(
        TorrentSearchService.baseTitlesForQuery(<String>[
          'JUJUTSU KAISEN Season 3: The Culling Game Part 1',
          'Jujutsu Kaisen: Shimetsu Kaiyuu - Zenpen',
          'DAN DA DAN Season 2',
          'Hunter x Hunter (2011)',
        ]),
        <String>['JUJUTSU KAISEN', 'DAN DA DAN', 'Hunter x Hunter'],
      );
    });

    test('JJK S3 EP 1: many correct torrents via base query', () async {
      // User 2026-12-06: JJK S3 EP 1 showed almost no sources.
      // AniList full title matches nothing on Nyaa (verified
      // live); releases are "Jujutsu Kaisen S03E01" — the base
      // query must fetch them, strict filter keeps them all.
      final List<String> queries = <String>[];
      final TorrentSearchService s = serviceServing(
        nyaaXmlOf(<(String, int)>[
          ('[Subeteka] Jujutsu Kaisen - S03E01 [1080p WEB DUAL]', 300),
          ('JUJUTSU KAISEN S03E01 Execution 1080p CR WEB-DL', 250),
          ('[EMBER] Jujutsu Kaisen S03E01 [1080p] [Dual Audio]', 180),
          ('[Anime Time] Jujutsu Kaisen - S03E01 [1080p][HEVC]', 120),
          ('[Feibanyama] JUJUTSU KAISEN S03E12 [2160p]', 90),
          ('[ToonsHub] Jujutsu Kaisen S02E01 1080p', 400),
        ]),
        seenQueries: queries,
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>[
          'JUJUTSU KAISEN Season 3: The Culling Game Part 1',
          'Jujutsu Kaisen: Shimetsu Kaiyuu - Zenpen',
        ],
        episode: 1,
        season: 3,
      );
      expect(queries, contains('"JUJUTSU KAISEN" S03E01'));
      expect(outcome.results.length, 4);
      expect(
        outcome.results.map((TorrentResult r) => r.title).toList(),
        everyElement(contains('S03E01')),
      );
    });

    test('SPY x FAMILY EP 1: singles first, cour 2 rejected', () async {
      // Screenshot 2026-12-06: every result was a batch and
      // auto-pick streamed a 24 GiB pack; Cour 2 / Part 2 batches
      // were offered for a Season 1 EP 1 request.
      final TorrentSearchService s = serviceServing(
        nyaaXmlOf(<(String, int)>[
          (
            '[ABdex] Spy x Family S01E01-E12 | Part 1 (BD 1080p '
                'HEVC x265 10-bit Opus) [Dual-Audio]',
            38,
          ),
          (
            '[Erai-raws] Spy x Family Cour 2 - 01 ~ 13 '
                '[1080p][Multiple Subtitle]',
            117,
          ),
          (
            '[Erai-raws] Spy x Family Part 2 - 01 ~ 13 (v2) '
                '[1080p][BATCH][Multiple Subtitle]',
            21,
          ),
          ('[SweetSpot] Spy x Family (01-38) [BD HEVC 1080p AAC]', 13),
          ('[EMBER] Spy x Family S01E01 [1080p] [HEVC WEBRip]', 9),
          (
            '[ToonsHub] SPY x FAMILY - S01E01 (MULTi 2160p 4K x264 '
                'AAC) [Multi-Subs]',
            4,
          ),
        ]),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['SPY x FAMILY'],
        episode: 1,
        season: 1,
      );
      final List<String> titles = outcome.results
          .map((TorrentResult r) => r.title)
          .toList();
      // Cour 2 / Part 2 never offered for S1 EP 1.
      expect(titles.any((String t) => t.contains('Cour 2')), isFalse);
      expect(titles.any((String t) => t.contains('Part 2')), isFalse);
      // Singles first (1080p single, then 2160p single — episodes
      // prefer 1080p for smooth playback), batches after — even
      // though batches have more seeders.
      expect(outcome.results.length, 4);
      expect(outcome.results[0].isBatch, isFalse);
      expect(outcome.results[0].quality, TorrentQuality.q1080);
      expect(outcome.results[1].isBatch, isFalse);
      expect(outcome.results[2].isBatch, isTrue);
      expect(outcome.results[3].isBatch, isTrue);
      // Auto-pick takes the single episode, never the pack.
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        outcome.results,
        titles: <String>['SPY x FAMILY'],
      );
      expect(picks.first.isBatch, isFalse);
    });

    test('old anime: synonym variant finds the correct torrent', () async {
      final TorrentSearchService s = serviceServing(
        nyaaXmlOf(<(String, int)>[
          ('[Group] Samurai X - 01 [1080p][HEVC]', 3),
          ('[Group] Samurai Champloo - 01 [1080p]', 400),
          ('[Group] Rurouni Kenshin - 02 [1080p]', 50),
        ]),
      );
      final TorrentSearchOutcome outcome = await s.searchEpisode(
        titles: <String>['Rurouni Kenshin', 'Samurai X'],
        episode: 1,
        season: 1,
      );
      expect(outcome.results.length, 1);
      expect(outcome.results.first.title, contains('Samurai X'));
      expect(outcome.results.first.seeders, 3);
    });
  });
}
