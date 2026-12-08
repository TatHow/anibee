import 'dart:convert';

import 'package:anibee/models.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/services/json_api_resolver.dart';
import 'package:anibee/services/maccms_resolver.dart';
import 'package:anibee/services/source_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _feedJson = '''
{
  "version": 3,
  "builtins": {
    "AniSuge": {"mirrors": ["anisuge.xyz", "https://anisuge.tv/"]},
    "AniPM": {"mirrors": [], "note": "Shut down."}
  },
  "recommended": [
    {"id": "lzi", "name": "量子资源", "kind": "maccms",
     "baseUrl": "https://cj.example.com/api.php/provide/vod/",
     "language": "Chinese", "tags": ["Chinese subs"]},
    {"id": "bad", "name": "", "kind": "maccms", "baseUrl": "x"}
  ],
  "retired": ["AniKage"]
}
''';

const String _vodJson = '''
{"code":1,"list":[
 {"vod_id":11,"vod_name":"咒术回战 第二季","type_name":"日韩动漫",
  "vod_remarks":"更新至23集",
  "vod_play_from":"lzyun\$\$\$lzm3u8",
  "vod_play_url":"第01集\$https://v.example.com/share/a#第02集\$https://v.example.com/share/b\$\$\$第01集\$https://v.example.com/20230701/1/index.m3u8#第02集\$https://v.example.com/20230708/2/index.m3u8"},
 {"vod_id":12,"vod_name":"咒术回战 第二季 国语版","type_name":"日韩动漫",
  "vod_play_from":"lzm3u8",
  "vod_play_url":"第01集\$https://v.example.com/dub/1/index.m3u8"},
 {"vod_id":13,"vod_name":"咒术回战","type_name":"日韩动漫",
  "vod_play_from":"lzm3u8",
  "vod_play_url":"第01集\$https://v.example.com/s1/1/index.m3u8"}
]}
''';

Anime _anime({int? anilistId = 145064, int? season = 2}) => Anime(
      id: 'jjk2',
      title: 'Jujutsu Kaisen Season 2',
      rating: 4.5,
      year: 2023,
      episodeCount: 23,
      genres: const <String>[],
      synopsis: '',
      gradient: const <Color>[Colors.black, Colors.black],
      anilistId: anilistId,
      seasonNumber: season,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SourcesFeed', () {
    test('parses builtins, recommended, retired; drops invalid entries', () {
      final SourcesFeed f =
          SourcesFeed.fromJson(jsonDecode(_feedJson) as Map<String, dynamic>);
      expect(f.version, 3);
      expect(f.builtins['AniSuge']!.mirrors,
          <String>['https://anisuge.xyz', 'https://anisuge.tv']);
      expect(f.recommended.map((CustomSourceDef d) => d.name), <String>['量子资源']);
      expect(f.recommended.single.kind, SourceKind.maccms);
      expect(f.retired, <String>['AniKage']);
    });

    test('bundled feed asset parses and is valid', () async {
      final String raw = await rootBundle.loadString('assets/sources_feed.json');
      final SourcesFeed f =
          SourcesFeed.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      expect(f.recommended, isNotEmpty);
      for (final CustomSourceDef d in f.recommended) {
        expect(d.validate(), isNull, reason: d.name);
      }
      for (final String name in f.builtins.keys) {
        expect(kBuiltInSources.containsKey(name), isTrue, reason: name);
      }
    });
  });

  group('SourceManager', () {
    late SharedPreferences prefs;
    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      prefs = await SharedPreferences.getInstance();
    });

    SourceManager make([http.Client? client]) => SourceManager.forTest(
          prefs,
          client ?? MockClient((_) async => http.Response('', 200)),
        );

    test('effective address: manual > feed > default', () async {
      final SourceManager m = make();
      expect(m.effectiveBase('AniSuge'), 'https://anisuge.tv');
      expect(m.baseOrigin('AniSuge'), 'default');
      m.setFeedForTest(
        SourcesFeed.fromJson(jsonDecode(_feedJson) as Map<String, dynamic>),
      );
      expect(m.effectiveBase('AniSuge'), 'https://anisuge.xyz');
      expect(m.baseOrigin('AniSuge'), 'feed');
      await m.setAutoApplyMirrors(false);
      expect(m.effectiveBase('AniSuge'), 'https://anisuge.tv');
      await m.setOverride('AniSuge', 'anisuge.new/');
      expect(m.effectiveBase('AniSuge'), 'https://anisuge.new');
      expect(m.baseOrigin('AniSuge'), 'manual');
      // Persisted.
      expect(make().effectiveBase('AniSuge'), 'https://anisuge.new');
      await m.setOverride('AniSuge', '');
      expect(m.effectiveBase('AniSuge'), 'https://anisuge.tv');
    });

    test('custom sources: validation, name clashes, persistence', () async {
      final SourceManager m = make();
      const CustomSourceDef def = CustomSourceDef(
        id: 'a',
        name: 'MySite',
        kind: SourceKind.maccms,
        baseUrl: 'https://x.example/api.php/provide/vod/',
        language: 'Chinese',
      );
      expect(await m.upsertCustom(def), isNull);
      expect(
        await m.upsertCustom(def.copyWith(id: 'b')),
        contains('already exists'),
      );
      expect(
        await m.upsertCustom(def.copyWith(id: 'c', name: 'Miruro')),
        contains('built-in'),
      );
      expect(
        await m.upsertCustom(def.copyWith(id: 'd', name: 'X', baseUrl: '')),
        isNotNull,
      );
      final SourceManager again = make();
      expect(again.customByName('MySite')?.kind, SourceKind.maccms);
      expect(again.customByName('MySite')?.language, 'Chinese');
      await again.removeCustom('a');
      expect(make().customSources, isEmpty);
    });

    test('json source needs a template with {episode}', () {
      const CustomSourceDef d = CustomSourceDef(
        id: 'j',
        name: 'Api',
        kind: SourceKind.jsonApi,
        baseUrl: '',
        options: <String, String>{'urlTemplate': 'https://api.example/x/{anilistId}'},
      );
      expect(d.validate(), contains('{episode}'));
    });

    test('probe: online, Cloudflare, moved domain, down', () async {
      final SourceManager m = make(MockClient((http.Request r) async {
        switch (r.url.host) {
          case 'ok.example':
            return http.Response('<html></html>', 200);
          case 'cf.example':
            return http.Response('Just a moment...', 403,
                headers: <String, String>{'cf-ray': '1'});
          case 'old.example':
            return http.Response('', 301,
                headers: <String, String>{'location': 'https://new.example/'});
          case 'new.example':
            return http.Response('hi', 200);
          default:
            return http.Response('bad gateway', 502);
        }
      }));
      expect((await m.probe(Uri.parse('https://ok.example/'))).state,
          HealthState.online);
      expect((await m.probe(Uri.parse('https://cf.example/'))).state,
          HealthState.protected);
      final ProbeResult moved = await m.probe(Uri.parse('https://old.example/'));
      expect(moved.state, HealthState.online);
      expect(moved.movedTo, 'https://new.example');
      expect((await m.probe(Uri.parse('https://dead.example/'))).state,
          HealthState.down);
      expect(
        (await m.probe(Uri.parse('https://ok.example/'), expectJson: true)).state,
        HealthState.down,
      );
    });

    test('notices: moved, retired, preferred keeps failing', () async {
      final SourceManager m = make(MockClient((http.Request r) async {
        if (r.url.host == 'anisuge.tv') {
          return http.Response('', 302,
              headers: <String, String>{'location': 'https://anisuge.io/home'});
        }
        return http.Response('ok', 200);
      }));
      m.setFeedForTest(SourcesFeed.fromJson(<String, dynamic>{
        'retired': <String>['AniKage'],
      }));
      await m.checkOne('AniSuge');
      for (int i = 0; i < 3; i++) {
        await m.recordResolve('Miruro', ok: false, error: 'nope');
      }
      await m.recordResolve('AniKoto', ok: true);
      final List<SourceNotice> n = m.notices(
        sourceNames: <String>['Miruro', 'AniKoto', 'AniSuge', 'AniKage'],
        enabled: <String>{'Miruro', 'AniKoto', 'AniSuge', 'AniKage'},
        preferred: 'Miruro',
      );
      final Map<NoticeKind, SourceNotice> byKind = <NoticeKind, SourceNotice>{
        for (final SourceNotice x in n) x.kind: x,
      };
      expect(byKind[NoticeKind.moved]!.value, 'https://anisuge.io');
      expect(byKind[NoticeKind.retired]!.source, 'AniKage');
      expect(byKind[NoticeKind.prefer]!.source, 'AniKoto');
      // Dismissed notices stay gone.
      await m.dismiss(byKind[NoticeKind.moved]!.id);
      expect(
        m
            .notices(
              sourceNames: <String>['AniSuge'],
              enabled: <String>{'AniSuge'},
              preferred: 'AniSuge',
            )
            .where((SourceNotice x) => x.kind == NoticeKind.moved),
        isEmpty,
      );
      // A success resets the streak.
      await m.recordResolve('Miruro', ok: true);
      expect(m.healthOf('Miruro').failStreak, 0);
    });

    test('down source with an online feed mirror suggests switching', () async {
      final SourceManager m = make(MockClient((http.Request r) async {
        if (r.url.host == 'anime-sama.to') return http.Response('', 521);
        return http.Response('ok', 200);
      }));
      m.setFeedForTest(SourcesFeed.fromJson(<String, dynamic>{
        'builtins': <String, dynamic>{
          'Anime-Sama': <String, dynamic>{
            'mirrors': <String>['https://anime-sama.to', 'https://anime-sama.si'],
          },
        },
      }));
      await m.checkAll(<String>['Anime-Sama']);
      expect(m.healthOf('Anime-Sama').state, HealthState.down);
      expect(m.healthOf('Anime-Sama').workingMirror, 'https://anime-sama.si');
      final SourceNotice n = m
          .notices(
            sourceNames: <String>['Anime-Sama'],
            enabled: <String>{'Anime-Sama'},
            preferred: 'Miruro',
          )
          .single;
      expect(n.kind, NoticeKind.mirror);
      expect(n.value, 'https://anime-sama.si');
    });

    test('recommendations exclude sources already added', () async {
      final SourceManager m = make();
      m.setFeedForTest(
        SourcesFeed.fromJson(jsonDecode(_feedJson) as Map<String, dynamic>),
      );
      expect(m.pendingRecommendations, hasLength(1));
      expect(m.unseenRecommendationCount, 1);
      await m.upsertCustom(m.pendingRecommendations.single);
      expect(m.pendingRecommendations, isEmpty);
    });

    test('feed refresh: remote copy replaces bundled and is cached', () async {
      final SourceManager m = make(MockClient((http.Request r) async {
        return http.Response.bytes(utf8.encode(_feedJson), 200);
      }));
      await m.refreshFeed(force: true);
      expect(m.feedOrigin, 'remote');
      expect(m.feed.version, 3);
      final SourceManager again = make();
      expect(again.feedOrigin, 'cached');
      expect(again.feed.version, 3);
    });
  });

  group('MacCMS parsing', () {
    test('parseList + play groups prefer direct m3u8 over share pages', () {
      final List<MacCmsVod> vods = MacCmsResolver.parseList(_vodJson);
      expect(vods, hasLength(3));
      final List<MacCmsPlayGroup> groups =
          MacCmsResolver.parsePlayGroups(vods[0].playFrom, vods[0].playUrl);
      expect(groups.map((MacCmsPlayGroup g) => g.from), <String>['lzyun', 'lzm3u8']);
      final MacCmsPlayGroup g = MacCmsResolver.pickGroup(groups)!;
      expect(g.from, 'lzm3u8');
      final MacCmsEpisode ep = MacCmsResolver.pickEpisode(g.episodes, 2)!;
      expect(ep.url, 'https://v.example.com/20230708/2/index.m3u8');
      expect(MacCmsResolver.pickEpisode(g.episodes, 9), isNull);
    });

    test('episode labels without numbers fall back to position', () {
      const List<MacCmsEpisode> eps = <MacCmsEpisode>[
        MacCmsEpisode(label: '上', url: 'https://a/1.m3u8'),
        MacCmsEpisode(label: '下', url: 'https://a/2.m3u8'),
      ];
      expect(MacCmsResolver.pickEpisode(eps, 2)!.url, 'https://a/2.m3u8');
      const List<MacCmsEpisode> movie = <MacCmsEpisode>[
        MacCmsEpisode(label: 'HD中字', url: 'https://a/m.m3u8'),
      ];
      expect(MacCmsResolver.pickEpisode(movie, 1, isMovie: true)!.url,
          'https://a/m.m3u8');
    });

    test('season parsing and matching', () {
      expect(MacCmsResolver.seasonOf('咒术回战 第二季'), 2);
      expect(MacCmsResolver.seasonOf('间谍过家家 第3季'), 3);
      expect(MacCmsResolver.seasonOf('进击的巨人 第十二季'), 12);
      expect(MacCmsResolver.seasonOf('Spy x Family Season 2'), 2);
      expect(MacCmsResolver.seasonOf('咒术回战'), 1);
      final List<MacCmsVod> vods = MacCmsResolver.parseList(_vodJson);
      final int s2 = MacCmsResolver.scoreMatch(vods[0], '咒术回战 第二季');
      final int dub = MacCmsResolver.scoreMatch(vods[1], '咒术回战 第二季');
      final int s1 = MacCmsResolver.scoreMatch(vods[2], '咒术回战 第二季');
      expect(s2, greaterThan(dub));
      expect(s2, greaterThan(s1));
      // Dub requests prefer the 国语 entry.
      expect(
        MacCmsResolver.scoreMatch(vods[1], '咒术回战 第二季', wantDub: true),
        greaterThan(MacCmsResolver.scoreMatch(vods[0], '咒术回战 第二季', wantDub: true)),
      );
    });

    test('commentary ([电影解说]) entries lose to the anime', () {
      const MacCmsVod recap = MacCmsVod(
        id: '1',
        name: '鬼灭之刃：浅草篇[电影解说]',
        typeName: '电影解说',
      );
      const MacCmsVod anime = MacCmsVod(
        id: '2',
        name: '鬼灭之刃 剧场版 无限城篇',
        typeName: '日韩动漫',
      );
      expect(MacCmsResolver.scoreMatch(recap, '鬼灭之刃'), lessThan(50));
      expect(
        MacCmsResolver.scoreMatch(anime, '鬼灭之刃'),
        greaterThan(MacCmsResolver.scoreMatch(recap, '鬼灭之刃')),
      );
      const MacCmsVod exactRecap = MacCmsVod(
        id: '3',
        name: '葬送的芙莉莲[电影解说]',
        typeName: '电影解说',
      );
      const MacCmsVod exact = MacCmsVod(
        id: '4',
        name: '葬送的芙莉莲',
        typeName: '日韩动漫',
      );
      expect(
        MacCmsResolver.scoreMatch(exact, '葬送的芙莉莲'),
        greaterThan(MacCmsResolver.scoreMatch(exactRecap, '葬送的芙莉莲')),
      );
    });

    test('current CDN hosts come from the newest uploads', () {
      const List<MacCmsVod> vods = <MacCmsVod>[
        MacCmsVod(
          id: '1',
          name: 'old',
          playUrl: '第01集\$https://v.cdnlz14.com/20230930/1_a/index.m3u8',
        ),
        MacCmsVod(
          id: '2',
          name: 'new',
          playUrl: 'HD中字\$https://v.lz15uu.com/share/abc\$\$\$'
              'HD中字\$https://v.lz15uu.com/20260628/2_b/index.m3u8',
        ),
        MacCmsVod(
          id: '3',
          name: 'mid',
          playUrl: '第01集\$https://v.lzcdn31.com/20251229/3_c/index.m3u8#'
              '第02集\$https://v.lzcdn31.com/20251229/3_d/index.m3u8',
        ),
      ];
      expect(MacCmsResolver.currentHosts(vods).toList(),
          <String>['v.lz15uu.com', 'v.lzcdn31.com', 'v.cdnlz14.com']);
      expect(
        MacCmsResolver.swapHost(
            'https://v.cdnlz14.com/20230930/1_a/index.m3u8', 'v.lz15uu.com'),
        'https://v.lz15uu.com/20230930/1_a/index.m3u8',
      );
      expect(
        MacCmsResolver.swapHost(
            'https://v.lz15uu.com/x/index.m3u8', 'v.lz15uu.com'),
        isNull,
      );
    });

    test('Bangumi name_cn pick', () {
      const String body = '{"results":2,"list":['
          '{"id":1,"name":"呪術廻戦 懐玉・玉折","name_cn":"咒术回战 怀玉·玉折"},'
          '{"id":2,"name":"呪術廻戦 第2期","name_cn":"咒术回战 第二季"}]}';
      expect(ChineseTitleLookup.pickChineseName(body, '呪術廻戦 第2期'),
          '咒术回战 第二季');
      expect(ChineseTitleLookup.pickChineseName(body, 'nothing'),
          '咒术回战 怀玉·玉折');
      expect(ChineseTitleLookup.isLikelyChinese('咒术回战'), isTrue);
      expect(ChineseTitleLookup.isLikelyChinese('呪術廻戦 じゅじゅつ'), isFalse);
    });
  });

  group('MacCMS resolve (mock network)', () {
    test('Bangumi title -> MacCMS search -> m3u8 for the episode', () async {
      final List<String> calls = <String>[];
      final MockClient client = MockClient((http.Request r) async {
        calls.add(r.url.toString());
        if (r.url.host == 'graphql.anilist.co') {
          return http.Response(
            jsonEncode(<String, dynamic>{
              'data': <String, dynamic>{
                'Media': <String, dynamic>{
                  'title': <String, dynamic>{
                    'romaji': 'Jujutsu Kaisen 2nd Season',
                    'english': 'JUJUTSU KAISEN Season 2',
                    'native': '呪術廻戦 第2期',
                  },
                  'seasonYear': 2023,
                  'format': 'TV',
                  'episodes': 23,
                },
              },
            }),
            200,
          );
        }
        if (r.url.host == 'api.bgm.tv') {
          return http.Response.bytes(
            utf8.encode('{"list":[{"name":"呪術廻戦 第2期","name_cn":"咒术回战 第二季"}]}'),
            200,
          );
        }
        if (r.url.host == 'cj.example.com') {
          expect(r.url.queryParameters['ac'], 'detail');
          return http.Response.bytes(utf8.encode(_vodJson), 200);
        }
        if (r.url.host == 'v.example.com') {
          return http.Response('#EXTM3U\n#EXT-X-VERSION:3\n', 200);
        }
        return http.Response('', 404);
      });
      final MacCmsResolver resolver = MacCmsResolver(
        name: '量子资源',
        apiBase: 'https://cj.example.com/api.php/provide/vod/',
        client: client,
        anilist: AniListService(client: client),
      );
      final dynamic stream = await resolver.resolve(
        anime: _anime(),
        episodeNumber: 2,
        subDub: 'Sub',
      );
      expect(resolver.lastError, isNull);
      expect(stream, isNotNull);
      expect(stream.url, 'https://v.example.com/20230708/2/index.m3u8');
      expect(stream.source, '量子资源');
      expect(stream.label, contains('中字'));
      final String search = calls.firstWhere((String c) => c.contains('cj.example.com'));
      expect(Uri.parse(search).queryParameters['wd'], '咒术回战 第二季');
    });

    test('dead CDN host falls back to the host newer entries use',
        () async {
      const String json = '''
{"code":1,"list":[
 {"vod_id":21,"vod_name":"咒术回战 第二季","type_name":"日韩动漫",
  "vod_play_from":"lzm3u8",
  "vod_play_url":"第01集\$https://v.old.example/20230701/1/index.m3u8#第02集\$https://v.old.example/20230708/2/index.m3u8"},
 {"vod_id":22,"vod_name":"另一部动画","type_name":"日韩动漫",
  "vod_play_from":"lzm3u8",
  "vod_play_url":"第01集\$https://v.new.example/20261201/9/index.m3u8"}
]}
''';
      final List<String> probed = <String>[];
      final MockClient client = MockClient((http.Request r) async {
        if (r.url.host == 'graphql.anilist.co') {
          return http.Response('{}', 200);
        }
        if (r.url.host == 'api.bgm.tv') {
          return http.Response.bytes(
            utf8.encode('{"list":[{"name":"呪術廻戦 第2期","name_cn":"咒术回战 第二季"}]}'),
            200,
          );
        }
        if (r.url.host == 'cj.example.com') {
          return http.Response.bytes(utf8.encode(json), 200);
        }
        probed.add(r.url.toString());
        if (r.url.host == 'v.new.example') {
          return http.Response('#EXTM3U\n', 200);
        }
        return http.Response('', 404);
      });
      final MacCmsResolver resolver = MacCmsResolver(
        name: '量子资源',
        apiBase: 'https://cj.example.com/api.php/provide/vod/',
        client: client,
        anilist: AniListService(client: client),
      );
      final dynamic stream = await resolver.resolve(
        anime: _anime(),
        episodeNumber: 2,
        subDub: 'Sub',
      );
      expect(resolver.lastError, isNull);
      expect(stream.url, 'https://v.new.example/20230708/2/index.m3u8');
      expect(probed.first, 'https://v.old.example/20230708/2/index.m3u8');
    });

    test('a 403 link is retried with the share page as Referer', () async {
      final MockClient client = MockClient((http.Request r) async {
        if (r.url.host == 'api.bgm.tv') {
          return http.Response.bytes(
            utf8.encode('{"list":[{"name":"呪術廻戦 第2期","name_cn":"咒术回战 第二季"}]}'),
            200,
          );
        }
        if (r.url.host == 'cj.example.com') {
          return http.Response.bytes(utf8.encode(_vodJson), 200);
        }
        if (r.url.host == 'v.example.com' &&
            r.headers['Referer'] == 'https://v.example.com/share/b') {
          return http.Response('#EXTM3U\n', 200);
        }
        return http.Response('', 403);
      });
      final MacCmsResolver resolver = MacCmsResolver(
        name: '非凡资源',
        apiBase: 'https://cj.example.com/api.php/provide/vod/',
        client: client,
        anilist: AniListService(client: client),
      );
      final dynamic stream = await resolver.resolve(
        anime: _anime(),
        episodeNumber: 2,
        subDub: 'Sub',
      );
      expect(resolver.lastError, isNull);
      expect(stream.headers['Referer'], 'https://v.example.com/share/b');
    });

    test('every link refused says region block', () async {
      final MockClient client = MockClient((http.Request r) async {
        if (r.url.host == 'api.bgm.tv') {
          return http.Response.bytes(
            utf8.encode('{"list":[{"name":"呪術廻戦 第2期","name_cn":"咒术回战 第二季"}]}'),
            200,
          );
        }
        if (r.url.host == 'cj.example.com') {
          return http.Response.bytes(utf8.encode(_vodJson), 200);
        }
        return http.Response('', 403);
      });
      final MacCmsResolver resolver = MacCmsResolver(
        name: '非凡资源',
        apiBase: 'https://cj.example.com/api.php/provide/vod/',
        client: client,
        anilist: AniListService(client: client),
      );
      expect(
        await resolver.resolve(anime: _anime(), episodeNumber: 2, subDub: 'Sub'),
        isNull,
      );
      expect(resolver.lastError, contains('blocks your region'));
    });

    test('every host dead gives a clear error', () async {
      final MockClient client = MockClient((http.Request r) async {
        if (r.url.host == 'api.bgm.tv') {
          return http.Response.bytes(
            utf8.encode('{"list":[{"name":"呪術廻戦 第2期","name_cn":"咒术回战 第二季"}]}'),
            200,
          );
        }
        if (r.url.host == 'cj.example.com') {
          return http.Response.bytes(utf8.encode(_vodJson), 200);
        }
        return http.Response('', 404);
      });
      final MacCmsResolver resolver = MacCmsResolver(
        name: '量子资源',
        apiBase: 'https://cj.example.com/api.php/provide/vod/',
        client: client,
        anilist: AniListService(client: client),
      );
      final dynamic stream = await resolver.resolve(
        anime: _anime(),
        episodeNumber: 2,
        subDub: 'Sub',
      );
      expect(stream, isNull);
      expect(resolver.lastError, contains('removed from its hosts'));
    });

    test('no match gives an honest error', () async {
      final MockClient client = MockClient((http.Request r) async {
        if (r.url.host == 'cj.example.com') {
          return http.Response('{"list":[]}', 200);
        }
        return http.Response('', 500);
      });
      final MacCmsResolver resolver = MacCmsResolver(
        name: 'X',
        apiBase: 'https://cj.example.com/api.php/provide/vod/',
        client: client,
        anilist: AniListService(client: client),
      );
      expect(
        await resolver.resolve(anime: _anime(anilistId: null), episodeNumber: 1, subDub: 'Sub'),
        isNull,
      );
      expect(resolver.lastError, contains('no match'));
    });
  });

  group('JSON API source', () {
    test('template + dot paths + subtitles', () async {
      final MockClient client = MockClient((http.Request r) async {
        expect(r.url.toString(), 'https://api.example/watch/145064/3?type=dub');
        return http.Response(
          jsonEncode(<String, dynamic>{
            'sources': <dynamic>[
              <String, dynamic>{'url': 'https://cdn.example/master.m3u8'},
            ],
            'tracks': <dynamic>[
              <String, dynamic>{'file': 'https://cdn.example/zh.vtt', 'label': 'Chinese'},
              'https://cdn.example/en.vtt',
            ],
          }),
          200,
        );
      });
      final JsonApiResolver r = JsonApiResolver(
        name: 'MyApi',
        urlTemplate: 'https://api.example/watch/{anilistId}/{episode}?type={type}',
        streamPath: 'sources.0.url',
        subtitlesPath: 'tracks',
        client: client,
      );
      final dynamic s = await r.resolve(anime: _anime(), episodeNumber: 3, subDub: 'Dub');
      expect(s.url, 'https://cdn.example/master.m3u8');
      expect(s.subtitles.length, 2);
      expect(s.subtitles.first.label, 'Chinese');
    });
  });
}
