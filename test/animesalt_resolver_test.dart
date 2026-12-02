import 'dart:convert';
import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/services/anilist_service.dart';
import 'package:anibee/services/animesalt_resolver.dart';
import 'package:anibee/services/miruro_resolver.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 0.2.32: AnimeSalt (animesalt.cx). The parsers are tested
/// against the REAL recorded responses (Demon Slayer + Jujutsu
/// Kaisen, 2026-12-02, in test/fixtures/animesalt_*), and the
/// full resolve runs end-to-end against a MockClient that plays
/// those recordings back.
///
/// Live facts the tests encode:
/// - Search is GET /?s={query} (server-rendered); results are
///   `article.post` with `a.lnk-blk[href]` + `h2.entry-title`.
/// - The series page carries `data-post="63"` + `data-season`
///   1-4; the season's episodes come from POST
///   /wp-admin/admin-ajax.php
///   (action=action_select_season&season={N}&post={id}).
/// - The episode page carries Server 2 in `#options-1
///   iframe[data-src]` = player.php?data=<URL-encoded b64
///   JSON> — the raw param ends in "%3D%3D" (URL-decode
///   FIRST, then base64-decode).
/// - DS 1x1 Plyr languages: Hindi / English / Japanese.
///   JJK 1x1: Hindi / Tamil / Telugu / English / Japanese.
///   Sub = Japanese, Dub = Hindi (user rule) — the
///   abyssplayer page titles confirm the audio
///   (`…-jpn.mp4` / `…-hin.mp4`).
/// - The abyssplayer page's long base64 blob (decode
///   contains "media") POSTs as {"text":"{blob}"} to
///   enc-dec.app/api/dec-abyss -> 200 with .mp4 URLs per
///   quality (360p/720p/1080p, sssrr.org). The URLs are
///   IP-bound (403 from the VM) — the mock proves the
///   decode, the phone is the proof for playback.
/// - Server 1 (FirePlayer/ravok HLS) is NOT used: its audio
///   language is labelled nowhere and its signed master
///   403s from the VM, so its language cannot be verified.
/// - No subtitle tracks on the abyssplayer page — Sub plays
///   Japanese audio with no subtitles from this source.
/// - 0.2.34 SEARCH FIX (phone report 2026-12-03: only S1
///   played; Tokyo Ghoul played Attack on Titan): the site
///   lists each show once under its plain title, so a
///   season-suffixed AniList title matches nothing, and the
///   native-title query returns the unrelated Attack on
///   Titan page. The search now tries base-title variants
///   for season 2+ (see baseTitleVariants) and accepts a hit
///   ONLY on an exact normalized title match — never
///   contains, never hits.first. Server 2 is per-episode:
///   every Tokyo Ghoul S1/S2 episode page has only Server 1
///   (live 2026-12-03), so those fail honestly with "no
///   Hindi audio" instead of playing the wrong show; TG S3
///   DOES carry Server 2.
void main() {
  String fixture(String name) =>
      File('test/fixtures/$name').readAsStringSync();

  const Anime ds = Anime(
    id: 'anilist-21',
    title: 'Demon Slayer',
    rating: 4.5,
    year: 2019,
    episodeCount: 26,
    genres: <String>['Action'],
    synopsis: 'Test anime.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
    anilistId: 21,
  );

  String anilistIdentityJson(String romaji, String english) =>
      jsonEncode(<String, Object>{
        'data': <String, Object>{
          'Media': <String, Object>{
            'title': <String, Object>{
              'romaji': romaji,
              'english': english,
              'native': 'テスト',
            },
            'seasonYear': 2020,
            'format': 'TV',
            'episodes': 24,
            'status': 'FINISHED',
          },
        },
      });

  group('parsers (recorded live responses)', () {
    test('search results: Demon Slayer', () {
      final List<AnimeSaltHit> hits = AnimeSaltResolver.parseSearchResults(
        fixture('animesalt_search_ds.html'),
      );
      expect(hits, isNotEmpty);
      // The search returns the Infinity Castle movie first —
      // the series hit is found by URL, not position.
      final AnimeSaltHit series = hits.firstWhere(
        (AnimeSaltHit h) => h.href.contains('/series/demon-slayer/'),
      );
      expect(series.title, 'Demon Slayer');
      expect(series.href, 'https://animesalt.cx/series/demon-slayer/');
      // The search also returns the Infinity Castle movie.
      expect(
        hits.map((AnimeSaltHit h) => h.href).toList(),
        contains(
          'https://animesalt.cx/movies/demon-slayer-kimetsu-no-yaiba-infinity-castle/',
        ),
      );
    });

    test('series meta: Demon Slayer post id + seasons', () {
      final AnimeSaltSeriesMeta meta = AnimeSaltResolver.parseSeriesMeta(
        fixture('animesalt_series_ds.html'),
      );
      expect(meta.postId, '63');
      expect(meta.seasons, <int>[1, 2, 3, 4]);
    });

    test('episode blocks: series page carries S1 (+ one S4)', () {
      final List<AnimeSaltEpisode> eps =
          AnimeSaltResolver.parseEpisodeBlocks(
        fixture('animesalt_series_ds.html'),
      );
      expect(eps.where((AnimeSaltEpisode e) => e.season == 1).length, 26);
      expect(
        eps.firstWhere((AnimeSaltEpisode e) => e.episode == 1).url,
        'https://animesalt.cx/episode/demon-slayer-1x1/',
      );
      expect(
        eps.firstWhere((AnimeSaltEpisode e) => e.episode == 1).name,
        isNotEmpty,
      );
    });

    test('episode blocks: ajax season 2', () {
      final List<AnimeSaltEpisode> eps =
          AnimeSaltResolver.parseEpisodeBlocks(
        fixture('animesalt_ajax_ds_s2.html'),
      );
      expect(eps, isNotEmpty);
      expect(eps.every((AnimeSaltEpisode e) => e.season == 2), isTrue);
      expect(
        eps.firstWhere((AnimeSaltEpisode e) => e.episode == 1).name,
        'Flame Hashira Kyojuro Rengoku',
      );
    });

    test('Plyr data: DS 1x1 carries Hindi / English / Japanese', () {
      final List<AnimeSaltLangLink> langs =
          AnimeSaltResolver.parsePlayerLinks(
        fixture('animesalt_ep_ds_1x1.html'),
      );
      expect(
        langs.map((AnimeSaltLangLink l) => l.language).toList(),
        <String>['Hindi', 'English', 'Japanese'],
      );
      expect(
        langs.firstWhere((AnimeSaltLangLink l) => l.language == 'Japanese').link,
        'https://player.abyssplayer.com/VBvpSHPm2M',
      );
      expect(
        langs.firstWhere((AnimeSaltLangLink l) => l.language == 'Hindi').link,
        'https://player.abyssplayer.com/B3-HmP8oJ',
      );
    });

    test('Plyr data: JJK 1x1 carries five languages', () {
      final List<AnimeSaltLangLink> langs =
          AnimeSaltResolver.parsePlayerLinks(
        fixture('animesalt_ep_jjk_1x1.html'),
      );
      expect(
        langs.map((AnimeSaltLangLink l) => l.language).toList(),
        <String>['Hindi', 'Tamil', 'Telugu', 'English', 'Japanese'],
      );
    });

    test('decodePlayerData: URL-encoded base64 with %3D%3D padding', () {
      // The raw param ends in "%3D%3D" — a plain base64
      // decode of the raw string fails ("% " is illegal in
      // base64); URL-decode first.
      const String raw =
          'W3sibGFuZ3VhZ2UiOiJIaW5kaSIsImxpbmsiOiJodHRwczpcL1wvcGxheWVyLmFieXNzcGxheWVyLmNvbVwvQjMtSG1QOG9KIn0seyJsYW5ndWFnZSI6IkVuZ2xpc2giLCJsaW5rIjoiaHR0cHM6XC9cL3BsYXllci5hYnlzc3BsYXllci5jb21cL0VmZkhFeTNaQiJ9LHsibGFuZ3VhZ2UiOiJKYXBhbmVzZSIsImxpbmsiOiJodHRwczpcL1wvcGxheWVyLmFieXNzcGxheWVyLmNvbVwvVkJ2cFNIUG0yTSJ9XQ%3D%3D';
      final List<AnimeSaltLangLink> langs =
          AnimeSaltResolver.decodePlayerData(raw);
      expect(
        langs.map((AnimeSaltLangLink l) => l.language).toList(),
        <String>['Hindi', 'English', 'Japanese'],
      );
    });

    test('abyss blob: recorded JP page yields a "media" blob', () {
      final String? blob = AnimeSaltResolver.extractAbyssBlob(
        fixture('animesalt_abyss_jp.html'),
      );
      expect(blob, isNotNull);
      expect(blob!.length, greaterThan(200));
      final String decoded = utf8.decode(
        base64.decode(blob),
        allowMalformed: true,
      );
      expect(decoded, contains('"media"'));
    });
  });

  group('base title variants (0.2.34)', () {
    test('season 1 uses the title as-is — no stripping', () {
      expect(
        AnimeSaltResolver.baseTitleVariants('Jujutsu Kaisen 0', 1),
        <String>['Jujutsu Kaisen 0'],
      );
      expect(
        AnimeSaltResolver.baseTitleVariants('Tokyo Ghoul', 1),
        <String>['Tokyo Ghoul'],
      );
    });

    test('Tokyo Ghoul √A -> Tokyo Ghoul', () {
      final List<String> v =
          AnimeSaltResolver.baseTitleVariants('Tokyo Ghoul √A', 2);
      expect(v.first, 'Tokyo Ghoul √A');
      expect(v, contains('Tokyo Ghoul'));
    });

    test('Tokyo Ghoul: Root A -> Tokyo Ghoul', () {
      expect(
        AnimeSaltResolver.baseTitleVariants('Tokyo Ghoul: Root A', 2),
        contains('Tokyo Ghoul'),
      );
    });

    test('My Hero Academia 2 -> My Hero Academia', () {
      expect(
        AnimeSaltResolver.baseTitleVariants('My Hero Academia 2', 2),
        contains('My Hero Academia'),
      );
    });

    test('Boku no Hero Academia 2nd Season -> Boku no Hero Academia', () {
      expect(
        AnimeSaltResolver.baseTitleVariants(
          'Boku no Hero Academia 2nd Season',
          2,
        ),
        contains('Boku no Hero Academia'),
      );
    });

    test('Demon Slayer arc title -> Demon Slayer', () {
      expect(
        AnimeSaltResolver.baseTitleVariants(
          'Demon Slayer: Kimetsu no Yaiba Entertainment District Arc',
          2,
        ),
        contains('Demon Slayer'),
      );
    });

    test('Attack on Titan Season 2 -> Attack on Titan', () {
      expect(
        AnimeSaltResolver.baseTitleVariants('Attack on Titan Season 2', 2),
        contains('Attack on Titan'),
      );
    });
  });

  group('full resolve (MockClient plays the recordings back)', () {
    MockClient recordedClient() {
      return MockClient((http.Request req) async {
        final String url = req.url.toString();
        if (url.contains('graphql.anilist.co')) {
          // mediaIdentity posts the AniList id.
          final String body = req.body;
          final String identity = body.contains('113415')
              ? anilistIdentityJson('Jujutsu Kaisen', 'JUJUTSU KAISEN')
              : anilistIdentityJson('Demon Slayer', 'Demon Slayer');
          return http.Response(identity, 200);
        }
        if (url.contains('animesalt.cx/?s=')) {
          return http.Response.bytes(
            utf8.encode(fixture('animesalt_search_ds.html')),
            200,
          );
        }
        if (url.contains('/wp-admin/admin-ajax.php')) {
          // Season-aware: the mock answers the posted season
          // with that season's real list (S1 vs S2 fixtures).
          final String body = req.body;
          final String fixtureName = body.contains('season=2')
              ? 'animesalt_ajax_ds_s2.html'
              : 'animesalt_ajax_ds_s1.html';
          return http.Response.bytes(
            utf8.encode(fixture(fixtureName)),
            200,
          );
        }
        if (url.contains('/series/demon-slayer/')) {
          return http.Response.bytes(
            utf8.encode(fixture('animesalt_series_ds.html')),
            200,
          );
        }
        if (url.contains('/episode/demon-slayer-')) {
          // Any DS episode page — the 1x1 recording stands
          // in for the page shape (the Plyr blob is what the
          // resolve reads; the episode number is in the URL).
          return http.Response.bytes(
            utf8.encode(fixture('animesalt_ep_ds_1x1.html')),
            200,
          );
        }
        if (url.contains('player.abyssplayer.com/VBvpSHPm2M')) {
          return http.Response.bytes(
            utf8.encode(fixture('animesalt_abyss_jp.html')),
            200,
          );
        }
        if (url.contains('player.abyssplayer.com/B3-HmP8oJ')) {
          // The Hindi page is the same shape (JWPlayer page
          // with a "media" blob); the JP recording proves the
          // extractor, the language pick is what differs.
          return http.Response.bytes(
            utf8.encode(fixture('animesalt_abyss_jp.html')),
            200,
          );
        }
        if (url.contains('enc-dec.app/api/dec-abyss')) {
          return http.Response.bytes(
            utf8.encode(fixture('animesalt_decabyss_jp.json')),
            200,
          );
        }
        return http.Response('not found: $url', 404);
      });
    }

    test('DS S1 EP1 Sub resolves to the Japanese 1080p .mp4', () async {
      final AnimeSaltResolver resolver = AnimeSaltResolver(
        client: recordedClient(),
      );
      final ResolvedStream? stream = await resolver.resolve(
        anime: ds,
        episodeNumber: 1,
        subDub: 'Sub',
      );
      expect(stream, isNotNull);
      expect(stream!.source, 'AnimeSalt');
      expect(stream.url, contains('sssrr.org/sora/'));
      // dec-abyss URLs carry the token path, no .mp4 extension.
      expect(stream.label, contains('Japanese'));
      expect(stream.label, contains('1080p'));
      expect(stream.subtitles, isEmpty,
          reason: 'no subtitle tracks on the abyssplayer page');
      expect(
        stream.variants.map((StreamVariant v) => v.qualityLabel).toList(),
        contains('720p'),
      );
    });

    test('DS S1 EP1 Dub resolves via the Hindi link', () async {
      final AnimeSaltResolver resolver = AnimeSaltResolver(
        client: recordedClient(),
      );
      final ResolvedStream? stream = await resolver.resolve(
        anime: ds,
        episodeNumber: 1,
        subDub: 'Dub',
      );
      expect(stream, isNotNull);
      expect(stream!.source, 'AnimeSalt');
      expect(stream.label, contains('Hindi'));
      expect(stream.url, contains('sssrr.org/sora/'));
    });

    test('DS S2 EP1 resolves through admin-ajax season 2', () async {
      final AnimeSaltResolver resolver = AnimeSaltResolver(
        client: recordedClient(),
      );
      // The mock's ajax response is the S2 list; the resolver
      // must ask for season 2 (chain position) and pick 2x1.
      final ResolvedStream? stream = await resolver.resolve(
        anime: ds.copyWith(seasonNumber: 2),
        episodeNumber: 1,
        subDub: 'Sub',
      );
      expect(stream, isNotNull);
      expect(stream!.source, 'AnimeSalt');
    });

    test(
      'Tokyo Ghoul S2 EP1 Dub resolves to Tokyo Ghoul 2x1, never Attack on Titan (0.2.34)',
      () async {
        // Live site behaviour (2026-12-03, curl-verified):
        // every season-suffixed query for Tokyo Ghoul √A
        // returns ZERO hits, and the native-title query
        // returns the unrelated Attack on Titan page. The
        // old code trusted `hits.first` and played AOT.
        // The fix: search the base title and accept only an
        // exact title match.
        final List<String> requested = <String>[];
        String searchPage(String title, String href) =>
            '<article class="post"><h2 class="entry-title">$title</h2>'
            '<a class="lnk-blk" href="$href"></a></article>';
        const String emptyPage = '<html><body></body></html>';
        final MockClient client = MockClient((http.Request req) async {
          final String url = req.url.toString();
          requested.add(url);
          if (url.contains('graphql.anilist.co')) {
            // Response.bytes: the native title is non-ASCII
            // and http.Response(String) is Latin-1 only.
            return http.Response.bytes(
              utf8.encode(
                jsonEncode(<String, Object>{
                  'data': <String, Object>{
                    'Media': <String, Object>{
                      'title': <String, Object>{
                        'romaji': 'Tokyo Ghoul √A',
                        'english': 'Tokyo Ghoul: Root A',
                        'native': '東京喰種トーキョーグール√A',
                      },
                      'seasonYear': 2015,
                      'format': 'TV',
                      'episodes': 12,
                      'status': 'FINISHED',
                    },
                  },
                }),
              ),
              200,
            );
          }
          if (url.contains('animesalt.cx/?s=')) {
            final String q = req.url.queryParameters['s'] ?? '';
            String body;
            switch (q) {
              case 'Tokyo Ghoul':
                body = searchPage(
                  'Tokyo Ghoul',
                  'https://animesalt.cx/series/tokyo-ghoul/',
                );
              case '東京喰種トーキョーグール√A':
                body = searchPage(
                  'Attack on Titan',
                  'https://animesalt.cx/series/attack-on-titan/',
                );
              default:
                body = emptyPage;
            }
            return http.Response.bytes(utf8.encode(body), 200);
          }
          if (url.contains('/series/tokyo-ghoul/')) {
            return http.Response.bytes(
              utf8.encode(
                '<div data-post="1813" data-season="1" '
                'data-season="2" data-season="3"></div>',
              ),
              200,
            );
          }
          if (url.contains('/wp-admin/admin-ajax.php')) {
            final StringBuffer sb = StringBuffer();
            if (req.body.contains('season=2')) {
              for (int ep = 1; ep <= 12; ep++) {
                sb.write(
                  '<article class="episodes">'
                  '<h2 class="entry-title">2x$ep</h2>'
                  '<a href="https://animesalt.cx/episode/tokyo-ghoul-2x$ep/">'
                  'x</a></article>',
                );
              }
            }
            return http.Response.bytes(utf8.encode(sb.toString()), 200);
          }
          if (url.contains('/episode/tokyo-ghoul-2x1/')) {
            return http.Response.bytes(
              utf8.encode(fixture('animesalt_ep_ds_1x1.html')),
              200,
            );
          }
          if (url.contains('player.abyssplayer.com/')) {
            return http.Response.bytes(
              utf8.encode(fixture('animesalt_abyss_jp.html')),
              200,
            );
          }
          if (url.contains('enc-dec.app/api/dec-abyss')) {
            return http.Response.bytes(
              utf8.encode(fixture('animesalt_decabyss_jp.json')),
              200,
            );
          }
          return http.Response('not found: $url', 404);
        });
        final AnimeSaltResolver resolver = AnimeSaltResolver(
          client: client,
          anilist: AniListService(client: client),
        );
        const Anime tgS2 = Anime(
          id: 'tg-s2',
          anilistId: 20975,
          title: 'Tokyo Ghoul √A',
          rating: 0,
          year: 2015,
          episodeCount: 12,
          genres: <String>[],
          synopsis: '',
          gradient: <Color>[Color(0xFF000000), Color(0xFF000000)],
          seasonNumber: 2,
        );
        final ResolvedStream? stream = await resolver.resolve(
          anime: tgS2,
          episodeNumber: 1,
          subDub: 'Dub',
        );
        expect(stream, isNotNull);
        expect(stream!.source, 'AnimeSalt');
        expect(stream.label, contains('Hindi'));
        expect(stream.url, contains('sssrr.org/sora/'));
        // The episode page fetched must be Tokyo Ghoul 2x1 —
        // and the poison Attack on Titan hit must never be
        // fetched at all.
        expect(
          requested.any(
            (String u) => u.contains('/episode/tokyo-ghoul-2x1/'),
          ),
          isTrue,
        );
        expect(
          requested.any((String u) => u.contains('attack-on-titan')),
          isFalse,
        );
      },
    );

    test(
      'search returning only an unrelated hit fails honestly, never plays it (0.2.34)',
      () async {
        final MockClient client = MockClient((http.Request req) async {
          final String url = req.url.toString();
          if (url.contains('graphql.anilist.co')) {
            // Response.bytes: anilistIdentityJson carries a
            // non-ASCII native title and http.Response(String)
            // is Latin-1 only.
            return http.Response.bytes(
              utf8.encode(anilistIdentityJson('No Such Anime', 'No Such Anime')),
              200,
            );
          }
          if (url.contains('animesalt.cx/?s=')) {
            // Every query returns the same unrelated hit —
            // the old `hits.first` fallback would have
            // played it.
            return http.Response.bytes(
              utf8.encode(
                '<article class="post">'
                '<h2 class="entry-title">Attack on Titan</h2>'
                '<a class="lnk-blk" href="https://animesalt.cx/series/attack-on-titan/"></a>'
                '</article>',
              ),
              200,
            );
          }
          return http.Response('not found', 404);
        });
        final AnimeSaltResolver resolver = AnimeSaltResolver(
          client: client,
          anilist: AniListService(client: client),
        );
        const Anime unknown = Anime(
          id: 'x',
          title: 'No Such Anime Xyz',
          rating: 0,
          year: 2020,
          episodeCount: 12,
          genres: <String>[],
          synopsis: '',
          gradient: <Color>[Color(0xFF000000), Color(0xFF000000)],
        );
        final ResolvedStream? stream = await resolver.resolve(
          anime: unknown,
          episodeNumber: 1,
          subDub: 'Sub',
        );
        expect(stream, isNull);
        expect(resolver.lastError, contains('Could not find'));
      },
    );

    test('missing language fails honestly, never substitutes', () async {
      final AnimeSaltResolver resolver = AnimeSaltResolver(
        client: MockClient((http.Request req) async {
          final String url = req.url.toString();
          if (url.contains('graphql.anilist.co')) {
            return http.Response(
              anilistIdentityJson('Demon Slayer', 'Demon Slayer'),
              200,
            );
          }
          if (url.contains('animesalt.cx/?s=')) {
            return http.Response.bytes(
              utf8.encode(fixture('animesalt_search_ds.html')),
              200,
            );
          }
          if (url.contains('/series/demon-slayer/')) {
            return http.Response.bytes(
              utf8.encode(fixture('animesalt_series_ds.html')),
              200,
            );
          }
          if (url.contains('/episode/demon-slayer-1x1/')) {
            // Same page, but strip the Japanese entry from the
            // Plyr blob so Sub has nothing to play: decode the
            // data param, drop Japanese, re-encode it back
            // into the page.
            final String html = fixture('animesalt_ep_ds_1x1.html');
            final RegExp dataRe = RegExp(
              r'player\.php\?data=([^"&]+)',
            );
            final RegExpMatch? m = dataRe.firstMatch(html);
            if (m == null) {
              return http.Response.bytes(utf8.encode(html), 200);
            }
            final List<dynamic> langs = jsonDecode(
              utf8.decode(
                base64.decode(
                  Uri.decodeComponent(m.group(1)!.replaceAll('+', '%2B')),
                ),
              ),
            ) as List<dynamic>;
            langs.removeWhere(
              (dynamic e) =>
                  (e as Map<String, dynamic>)['language'] == 'Japanese',
            );
            final String rebuilt = Uri.encodeComponent(
              base64.encode(utf8.encode(jsonEncode(langs))),
            );
            return http.Response.bytes(
              utf8.encode(html.replaceFirst(m.group(1)!, rebuilt)),
              200,
            );
          }
          return http.Response('not found: $url', 404);
        }),
      );
      final ResolvedStream? stream = await resolver.resolve(
        anime: ds,
        episodeNumber: 1,
        subDub: 'Sub',
      );
      expect(stream, isNull);
      expect(resolver.lastError, contains('Japanese'));
    });

    test('unknown title fails honestly', () async {
      final AnimeSaltResolver resolver = AnimeSaltResolver(
        client: MockClient((http.Request req) async {
          if (req.url.toString().contains('graphql.anilist.co')) {
            return http.Response(
              anilistIdentityJson('No Such Anime', 'No Such Anime'),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      const Anime unknown = Anime(
        id: 'x',
        title: 'No Such Anime Xyz',
        rating: 0,
        year: 2020,
        episodeCount: 12,
        genres: <String>[],
        synopsis: '',
        gradient: <Color>[Color(0xFF000000), Color(0xFF000000)],
      );
      final ResolvedStream? stream = await resolver.resolve(
        anime: unknown,
        episodeNumber: 1,
        subDub: 'Sub',
      );
      expect(stream, isNull);
      expect(resolver.lastError, contains('Could not find'));
    });
  });
}
