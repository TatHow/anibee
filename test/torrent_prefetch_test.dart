import 'dart:convert';
import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/services/torrent_matching.dart';
import 'package:anibee/services/torrent_search.dart';
import 'package:anibee/services/torrent_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2.4.5: next-episode torrent prefetch + MHA seasons/torrent
/// correctness (movie subtitle matching, giant-pack auto-pick
/// ban, season-chain cache/resume).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _RealHttpOverrides();

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (MethodCall call) async => null,
        );
  });

  late Directory tmp;
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('torrent_prefetch_test');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
  });

  TorrentResult resultFor(String hash, {String title = 'JJK S03E02'}) =>
      TorrentResult(
        source: 'Nyaa',
        title: title,
        infoHash: hash,
        magnet: 'magnet:?xt=urn:btih:$hash',
        seeders: 50,
        leechers: 1,
        downloads: 10,
        sizeBytes: 20000000,
      );

  group('next-episode prefetch (fake engine)', () {
    late FakeEngine engine;
    late TorrentService service;

    Map<String, dynamic> readyStatus() => <String, dynamic>{
      'fraction': 0.6,
      'downloadedBytes': 12000000,
      'totalBytes': 20000000,
      'speedBps': 5000000,
      'peersConnected': 20,
      'peersFound': 30,
      'seedersConnected': 18,
      'complete': false,
      'paused': false,
      'headBytes': 12000000,
      'hasMetadata': true,
    };

    setUp(() async {
      engine = await FakeEngine.start();
      engine.status = readyStatus();
      service = TorrentService(
        baseDirOverride: tmp,
        engineStarter: (_) async => engine.port,
      );
      addTearDown(() async {
        service.dispose();
        await engine.close();
      });
    });

    test(
      'prefetch downloads beside playback; Next promotes instantly',
      () async {
        final TorrentSession ep1 = await service.startStreaming(
          resultFor('ep111111', title: 'JJK S03E01'),
          animeId: 'jjk',
          anilistId: 999,
          episodeNumber: 1,
          seasonNumber: 3,
        );
        expect(service.activeSession.value, same(ep1));

        final TorrentSession? prefetch = await service.startPrefetch(
          resultFor('ep222222'),
          animeId: 'jjk',
          anilistId: 999,
          episodeNumber: 2,
          seasonNumber: 3,
        );
        expect(prefetch, isNotNull);
        expect(service.prefetchSession.value, same(prefetch));
        // Foreground untouched while prefetching.
        expect(service.activeSession.value, same(ep1));
        expect(
          service.prefetchMatches(
            animeId: 'jjk',
            anilistId: 999,
            episodeNumber: 2,
            seasonNumber: 3,
          ),
          isTrue,
        );
        expect(
          service.prefetchMatches(
            animeId: 'jjk',
            anilistId: 999,
            episodeNumber: 3,
            seasonNumber: 3,
          ),
          isFalse,
        );

        final TorrentSession? promoted = await service.playPrefetched(
          animeId: 'jjk',
          anilistId: 999,
          episodeNumber: 2,
          seasonNumber: 3,
        );
        expect(promoted, same(prefetch));
        expect(service.activeSession.value, same(prefetch));
        expect(service.prefetchSession.value, isNull);
        // EP1 removed on promotion. 2.4.9: EP2 prefetch lived
        // in RAM only — no storage dir was ever created.
        expect(engine.bodies['POST /torrents/ep111111/remove'], isNotNull);
        expect(
          engine.bodies['POST /torrents/ep111111/remove']!['deleteFiles'],
          isTrue,
        );
        expect(
          await Directory('${tmp.path}/downloads/torrents/ep222222').exists(),
          isFalse,
        );
      },
    );

    test('stale prefetch dropped, nothing on storage (2.4.9)', () async {
      await service.startStreaming(
        resultFor('ep111111', title: 'JJK S03E01'),
        animeId: 'jjk',
        episodeNumber: 1,
        seasonNumber: 3,
      );
      await service.startPrefetch(
        resultFor('ep222222'),
        animeId: 'jjk',
        episodeNumber: 2,
        seasonNumber: 3,
      );
      final Directory dir = Directory(
        '${tmp.path}/downloads/torrents/ep222222',
      );
      // RAM-only prefetch: no dir before or after the drop.
      expect(await dir.exists(), isFalse);
      await service.dropPrefetch();
      expect(service.prefetchSession.value, isNull);
      expect(await dir.exists(), isFalse);
      expect(
        engine.bodies['POST /torrents/ep222222/remove']!['deleteFiles'],
        isTrue,
      );
    });

    test(
      'purge (app close) deletes prefetched files, keeps downloads',
      () async {
        final SettingsStore store = await SettingsStore.load();
        service.attachStore(store);
        await service.startStreaming(
          resultFor('ep111111', title: 'JJK S03E01'),
          animeId: 'jjk',
          episodeNumber: 1,
          seasonNumber: 3,
        );
        await service.startPrefetch(
          resultFor('ep222222'),
          animeId: 'jjk',
          episodeNumber: 2,
          seasonNumber: 3,
        );
        // Explicit download dir must survive the purge.
        final Directory keep = Directory(
          '${tmp.path}/downloads/torrents/keep3333',
        );
        await keep.create(recursive: true);
        await File('${keep.path}/movie.mkv')
            .writeAsBytes(List<int>.filled(10, 0));
        await store.setDownloadRecord(
          TorrentService.storeKeyFor('keep3333'),
          <String, dynamic>{'kind': 'torrent', 'infoHash': 'keep3333'},
        );
        await service.purgeStreamCache(store);
        expect(service.prefetchSession.value, isNull);
        expect(
          await Directory('${tmp.path}/downloads/torrents/ep222222').exists(),
          isFalse,
        );
        expect(await keep.exists(), isTrue);
      },
    );

    test('starting another torrent drops the prefetch', () async {
      await service.startStreaming(
        resultFor('ep111111', title: 'JJK S03E01'),
        animeId: 'jjk',
        episodeNumber: 1,
        seasonNumber: 3,
      );
      await service.startPrefetch(
        resultFor('ep222222'),
        animeId: 'jjk',
        episodeNumber: 2,
        seasonNumber: 3,
      );
      await service.startStreaming(
        resultFor('other444', title: 'Other S01E01'),
        animeId: 'other',
        episodeNumber: 1,
        seasonNumber: 1,
      );
      expect(service.prefetchSession.value, isNull);
      expect(
        await Directory('${tmp.path}/downloads/torrents/ep222222').exists(),
        isFalse,
      );
    });
  });

  group('movie matching (Two Heroes, 2.4.5)', () {
    const List<String> titles = <String>[
      'My Hero Academia: Two Heroes',
      'Boku no Hero Academia: Futari no Hero',
      'My Hero Academia', // franchise-only synonym must not widen
    ];

    test('only Two Heroes torrents match', () {
      expect(
        matchesMovie(
          '[Erai-raws] My Hero Academia - Two Heroes [1080p]',
          titles,
        ),
        isTrue,
      );
      expect(
        matchesMovie(
          'Boku no Hero Academia the Movie: Futari no Hero 1080p',
          titles,
        ),
        isTrue,
      );
      // The exact wrong list from the phone screenshot.
      for (final String wrong in <String>[
        '[12GaugeShotgun] My Hero Academia Season 8 (BD Remux 1080p)',
        'My Hero Academia S02 1080p NF WEB-DL MULTi',
        '[Anime Time] My Hero Academia (Boku No Hero Academia) '
            'Movie 04 - You\'re Next',
        '[Judas] Boku no Hero Academia Illegals '
            '(My Hero Academia Vigilantes)',
        '[fig] My Hero Academia S06 V2 (BluRay Remux 1080p)',
        '[EMBER] Boku no Hero Academia: Memories (2024) (Speacial)',
      ]) {
        expect(matchesMovie(wrong, titles), isFalse, reason: wrong);
      }
    });

    test('auto-pick: correct movie first by seeders, giant packs never', () {
      TorrentResult r(String title, int seeders, int gib) => TorrentResult(
        source: 'Nyaa',
        title: title,
        infoHash: title.hashCode.toRadixString(16),
        magnet: 'magnet:?xt=urn:btih:x',
        seeders: seeders,
        leechers: 0,
        downloads: 0,
        sizeBytes: gib * 1024 * 1024 * 1024,
      );
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        <TorrentResult>[
          r('My Hero Academia Season 8 BD Remux 1080p', 132, 74),
          r('My Hero Academia Movie 04 - You\'re Next 1080p', 90, 3),
          r('My Hero Academia Two Heroes 1080p', 40, 2),
          r('My Hero Academia Two Heroes 2160p', 80, 9),
        ],
        titles: titles,
        isMovie: true,
      );
      expect(picks.length, 2);
      expect(picks.first.title, contains('2160p')); // highest seeders
      expect(picks.every((TorrentResult p) => p.title.contains('Two')), isTrue);
    });

    test('episode auto-pick excludes movie/special/giant pack', () {
      TorrentResult r(String title, int seeders, int gib) => TorrentResult(
        source: 'Nyaa',
        title: title,
        infoHash: title.hashCode.toRadixString(16),
        magnet: 'magnet:?xt=urn:btih:x',
        seeders: seeders,
        leechers: 0,
        downloads: 0,
        sizeBytes: gib * 1024 * 1024 * 1024,
      );
      final List<TorrentResult> picks = TorrentSearchService.autoPickCandidates(
        <TorrentResult>[
          r('My Hero Academia S01E01 1080p', 5, 1),
          r('My Hero Academia Movie 04 S01E01 1080p', 90, 3),
          r('My Hero Academia Vigilantes S01E01 1080p', 69, 6),
          r('My Hero Academia S01E01 BD Remux 1080p', 55, 165),
        ],
        titles: const <String>['My Hero Academia'],
      );
      expect(picks.length, 1);
      expect(picks.single.seeders, 5);
    });

    test('series with many episodes is never a movie', () {
      const Anime mha = Anime(
        id: 'mha',
        title: 'My Hero Academia',
        rating: 4.3,
        year: 2016,
        episodeCount: 138,
        genres: <String>[],
        synopsis: '',
        gradient: <Color>[Color(0xFF000000)],
        isMovie: true, // a source claimed MOVIE — guard overrides
      );
      expect(mha.isMovie, isFalse);
    });
  });

  group('season chain cache/resume (MHA, 2.4.5)', () {
    // MHA-like chain: S1 -> S2 -> S3.
    const Map<int, ({int? prequel, int? sequel})> chain =
        <int, ({int? prequel, int? sequel})>{
          21459: (prequel: null, sequel: 21856),
          21856: (prequel: 21459, sequel: 33486),
          33486: (prequel: 21856, sequel: null),
        };

    AniListService mock({required bool Function() fail, List<int>? calls}) {
      return AniListService(
        seasonRetryDelays: const <Duration>[Duration.zero],
        client: MockClient((http.Request req) async {
          if (fail()) return http.Response('rate limited', 429);
          final Map<String, dynamic> body =
              jsonDecode(req.body) as Map<String, dynamic>;
          final String q = body['query'] as String;
          final int id = int.parse(
            RegExp(r'Media\(id:(\d+)').firstMatch(q)!.group(1)!,
          );
          calls?.add(id);
          final ({int? prequel, int? sequel}) node = chain[id]!;
          Map<String, dynamic> edge(String type, int? nid) => <String, dynamic>{
            'relationType': type,
            'node': <String, dynamic>{
              'id': nid,
              'title': <String, dynamic>{'romaji': 'MHA'},
              'format': 'TV',
              'episodes': 13,
              'seasonYear': 2016,
            },
          };
          return http.Response(
            jsonEncode(<String, dynamic>{
              'data': <String, dynamic>{
                'Media': <String, dynamic>{
                  'id': id,
                  'title': <String, dynamic>{'romaji': 'MHA'},
                  'format': 'TV',
                  'episodes': 13,
                  'seasonYear': 2016,
                  'relations': <String, dynamic>{
                    'edges': <Map<String, dynamic>>[
                      if (node.prequel != null) edge('PREQUEL', node.prequel),
                      if (node.sequel != null) edge('SEQUEL', node.sequel),
                    ],
                  },
                },
              },
            }),
            200,
          );
        }),
      );
    }

    test('chain cached: second fetch makes no requests', () async {
      final List<int> calls = <int>[];
      final AniListService svc = mock(fail: () => false, calls: calls);
      final List<SeasonInfo>? first = await svc.fetchSeasons(21459);
      expect(first!.map((SeasonInfo s) => s.id), <int>[21459, 21856, 33486]);
      final int afterFirst = calls.length;
      final List<SeasonInfo>? second = await svc.fetchSeasons(21856);
      expect(second!.length, 3);
      expect(calls.length, afterFirst);
    });

    test('partial walk resumes from node cache on retry', () async {
      final Set<int> failingIds = <int>{21856, 33486};
      final List<int> calls = <int>[];
      final AniListService svc = AniListService(
        seasonRetryDelays: const <Duration>[],
        client: MockClient((http.Request req) async {
          final Map<String, dynamic> body =
              jsonDecode(req.body) as Map<String, dynamic>;
          final int id = int.parse(
            RegExp(r'Media\(id:(\d+)')
                .firstMatch(body['query'] as String)!
                .group(1)!,
          );
          calls.add(id);
          if (failingIds.contains(id)) {
            return http.Response('rate limited', 429);
          }
          final ({int? prequel, int? sequel}) node = chain[id]!;
          Map<String, dynamic> edge(String type, int? nid) => <String, dynamic>{
            'relationType': type,
            'node': <String, dynamic>{
              'id': nid,
              'title': <String, dynamic>{'romaji': 'MHA'},
              'format': 'TV',
              'episodes': 13,
              'seasonYear': 2016,
            },
          };
          return http.Response(
            jsonEncode(<String, dynamic>{
              'data': <String, dynamic>{
                'Media': <String, dynamic>{
                  'id': id,
                  'title': <String, dynamic>{'romaji': 'MHA'},
                  'format': 'TV',
                  'episodes': 13,
                  'seasonYear': 2016,
                  'relations': <String, dynamic>{
                    'edges': <Map<String, dynamic>>[
                      if (node.prequel != null) edge('PREQUEL', node.prequel),
                      if (node.sequel != null) edge('SEQUEL', node.sequel),
                    ],
                  },
                },
              },
            }),
            200,
          );
        }),
      );
      // First walk dies at S2 (rate limited).
      expect(await svc.fetchSeasons(21459), isNull);
      expect(calls.where((int id) => id == 21459).length, 1);
      // Retry with a healthy network completes the chain and
      // never re-requests the cached S1 node.
      failingIds.clear();
      final List<SeasonInfo>? seasons = await svc.fetchSeasons(21459);
      expect(seasons!.map((SeasonInfo s) => s.id), <int>[21459, 21856, 33486]);
      expect(calls.where((int id) => id == 21459).length, 1);
    });
  });
}

class FakeEngine {
  FakeEngine._(this._server);

  final HttpServer _server;
  final List<String> calls = <String>[];
  final Map<String, Map<String, dynamic>> bodies =
      <String, Map<String, dynamic>>{};
  Map<String, dynamic> status = <String, dynamic>{};

  int get port => _server.port;

  static Future<FakeEngine> start() async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final FakeEngine engine = FakeEngine._(server);
    server.listen(engine._handle);
    return engine;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final String key = '${req.method} ${req.uri.path}';
    calls.add(key);
    final String bodyText = await utf8.decoder.bind(req).join();
    if (bodyText.isNotEmpty) {
      try {
        bodies[key] = Map<String, dynamic>.from(jsonDecode(bodyText) as Map);
      } catch (_) {}
    }
    req.response.headers.contentType = ContentType.json;
    if (key == 'POST /torrents') {
      final String magnet = bodies[key]?['magnet'] as String? ?? '';
      final String hash = magnet.split('btih:').last;
      req.response.write(
        jsonEncode(<String, dynamic>{
          'infoHash': hash,
          'name': 'episode',
          'fileName': 'episode.mkv',
          'fileSize': 20000000,
          'files': <Map<String, dynamic>>[
            <String, dynamic>{'path': 'episode.mkv', 'length': 20000000},
          ],
        }),
      );
    } else if (req.uri.path.endsWith('/status')) {
      req.response.write(jsonEncode(status));
    } else {
      req.response.write(jsonEncode(<String, dynamic>{'ok': true}));
    }
    await req.response.close();
  }
}

class _RealHttpOverrides extends HttpOverrides {}
