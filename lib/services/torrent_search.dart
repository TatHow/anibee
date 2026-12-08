import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import 'assrt_subtitles.dart' show nameMatchesEpisode;
import 'torrent_matching.dart';

/// One torrent result, from Nyaa.si or AnimeTosho (0.2.36).
///
/// A result is only ever shown when it matched the requested episode
/// (or movie) — the search layer filters, the UI never re-filters.
/// [torrentUrl] is the .torrent file (Nyaa `<link>` / AnimeTosho
/// `dllink`); [magnet] is always present as a fallback. AnimeTosho
/// results may be magnet-only when no `dllink` is on the row.
class TorrentResult {
  const TorrentResult({
    required this.source,
    required this.title,
    required this.infoHash,
    required this.magnet,
    this.torrentUrl,
    required this.seeders,
    required this.leechers,
    required this.downloads,
    required this.sizeBytes,
    this.pubDate,
    this.trusted = false,
    this.isBatch = false,
    this.seedersKnown = true,
  });

  /// 'Nyaa', 'AnimeTosho', 'AniDex' or 'DMHY'.
  final String source;

  /// Release title as published.
  final String title;

  /// Lowercase hex info hash (base32 magnets are converted).
  final String infoHash;

  /// Full magnet URI (with trackers when the source gave them).
  final String magnet;

  /// Direct .torrent file URL, or null (magnet-only).
  final String? torrentUrl;

  final int seeders;
  final int leechers;
  final int downloads;

  /// Total size in bytes (0 when the source didn't report one).
  final int sizeBytes;

  final DateTime? pubDate;

  /// Nyaa trusted uploader (final tie-break only — never a filter).
  final bool trusted;

  /// True when this is a batch/pack release (episode range or list).
  final bool isBatch;

  /// False when the source reports no swarm counts (DMHY RSS,
  /// 2.4.12): [seeders] is then 0 but the torrent is not known dead,
  /// so it is never hidden as a 0-seeder.
  final bool seedersKnown;

  TorrentQuality get quality => parseQuality(title);

  TorrentFlags get flags => parseFlags(title);

  /// "4K" / "1080p" / ... badge text.
  String get qualityBadge => qualityLabel(quality);

  String get sizeLabel => formatSize(sizeBytes);
}

/// What a torrent search returned: matched results (already sorted)
/// plus honest per-source failure notes. Empty results with a note
/// means "that source is down / gave nothing" — never a fake stream.
class TorrentSearchOutcome {
  const TorrentSearchOutcome({
    required this.results,
    required this.errors,
    this.allSourcesFailed = false,
  });

  final List<TorrentResult> results;

  /// e.g. "Nyaa: no response", "AnimeTosho: page not found".
  final List<String> errors;

  /// True when every source failed — the sheet shows the
  /// "couldn't reach" message instead of "no torrent for this
  /// episode". Two sources down out of three is NOT all-down:
  /// the third may have answered with zero matches, which is a
  /// genuine no-match, not an outage (0.2.41).
  final bool allSourcesFailed;

  bool get isEmpty => results.isEmpty;
}

/// P2P torrent search — Nyaa.si (primary) + AnimeTosho (secondary) +
/// AniDex (third, 0.2.41). No debrid anywhere: these are raw torrents
/// for the in-app engine.
///
/// 0.2.41 ("kavi kavi torrent find nahi kar rha"): AnimeTosho mostly
/// mirrors Nyaa, so when Nyaa is down or returns nothing, both
/// sources fail together — the sheet went silently empty. AniDex
/// (anidex.info, fansub groups cross-post there) is an independent
/// index with its own JSON API, so one source down no longer means
/// no results. All three sources are queried in parallel and each
/// failure is recorded, never thrown — a dead source just contributes
/// nothing while the others still show.
///
/// Verified live 2026-12-04:
/// - Nyaa RSS: `GET https://nyaa.si/?page=rss&q=…&c=1_2&f=0`,
///   no auth, no Cloudflare block, up to 75 items/page. Per item:
///   title, `<link>` = .torrent URL, `<guid>` = view page, pubDate,
///   `nyaa:seeders` / `nyaa:leechers` / `nyaa:downloads` /
///   `nyaa:infoHash` / `nyaa:category` / `nyaa:size` ("1.4 GiB") /
///   `nyaa:trusted`. RSS ignores sort params — sorting is client-side.
/// - AnimeTosho: the storage/feed server shut down (Sept 2026) —
///   /download, /api/search, /rss, /feed are all dead. Only the HTML
///   search page works: `https://animetosho.org/search?q=…`, rows
///   (`div.home_list_entry`) carry a magnet link, a `dllink`
///   .torrent URL (usually the Nyaa file), an exact byte size in the
///   size div's title attribute, and `Seeders: N / Leechers: M` in a
///   span title. Magnet-only when no dllink is present.
/// - AniDex: `GET https://anidex.info/api/?q=…` returns a JSON
///   array, one object per torrent: `filename`, `filesize` (bytes),
///   `seeders` / `leechers` / `completed`, `magnet`, `info_hash`,
///   `created` ("YYYY-MM-DD HH:MM:SS"). Could NOT be probed live
///   from the VM (anidex.info returns an empty reply there — the
///   VM's egress blocks it; Nyaa answers fine from the same VM),
///   so the parser is deliberately tolerant (field fallbacks,
///   int-or-string numbers, array-or-map envelope) and any AniDex
///   failure is reported as an error line, never a crash. The
///   phone is the authority on whether AniDex answers.
class TorrentSearchService {
  TorrentSearchService({http.Client? client})
    : _client = client ?? http.Client();

  final http.Client _client;

  static const String _ua = 'AniBee/0.2.37';

  /// Trackers baked into magnets we build ourselves (0.2.37). A
  /// magnet without trackers can only find peers via DHT — when
  /// the .torrent fetch fails and the magnet is the fallback, it
  /// must carry the same HTTP trackers the engine announces to
  /// (Nyaa's own + verified public HTTP trackers; see
  /// TorrentService.extraHttpTrackers).
  static const List<String> magnetTrackers = <String>[
    'http://nyaa.tracker.wf:7777/announce',
    'http://tracker.opentrackr.org:1337/announce',
    'http://open.tracker.cl:1337/announce',
    'http://tracker.dler.org:6969/announce',
    'https://tracker.zhuqiy.com:443/announce',
    'udp://open.stealth.si:80/announce',
    'udp://tracker.opentrackr.org:1337/announce',
    'udp://exodus.desync.com:6969/announce',
    'udp://tracker.torrent.eu.org:451/announce',
    // 0.2.41 speed tuning: more public trackers so the engine
    // announces to (and finds peers via) more swarms. Best-effort
    // additions from the widely-used public tracker lists — a dead
    // tracker just fails its announce quietly, it never blocks the
    // others. (UDP trackers cannot be probed from the VM — its
    // sandbox blocks UDP sockets — so these are list-verified, not
    // live-verified; the phone is the authority.)
    'udp://tracker.qu.ax:6969/announce',
    'udp://tracker.bittor.pw:1337/announce',
    'udp://tracker.leechers-paradise.org:6969/announce',
    'udp://tracker.foreverpirates.co:3637/announce',
    'udp://tracker.0x7c0.com:6969/announce',
  ];

  static String _trackerParams() =>
      magnetTrackers.map((String t) => '&tr=${Uri.encodeComponent(t)}').join();

  /// Search both sources for one episode of a series. [titles] is
  /// tried in order (English first, then Romaji) — the first title
  /// with matches wins; later titles are only tried when earlier
  /// ones return nothing. [season] disambiguates SxxEyy titles.
  /// 0-seeder results are hidden unless [includeDead] is true.
  ///
  /// 2.4.4 (wrong-anime bug): results must pass ALL of strict
  /// title match ([matchesAnimeTitle] against every variant),
  /// season-marker check, and episode match. Before, only the
  /// episode number was checked, so any anime's S01E01 answered a
  /// DAN DA DAN EP 1 search and the seeder sort promoted it.
  /// Queries are quoted-phrase first (Nyaa + AnimeTosho both
  /// support it — verified live 2026-12-06: `"DAN DA DAN" S01E12`
  /// returns only DAN DA DAN, unquoted returns Danchi/Dandivine/
  /// Dark Moon junk that also crowds the 75-item RSS page), with
  /// an unquoted fallback round that stays strict-filtered (for
  /// sources where quotes may not work, e.g. AniDex).
  Future<TorrentSearchOutcome> searchEpisode({
    required List<String> titles,
    required int episode,
    int? season,
    bool includeDead = false,
  }) async {
    final List<String> errors = <String>[];
    bool allDown = true;

    List<TorrentResult> filterStrict(List<TorrentResult> raw) {
      final List<TorrentResult> matched = raw
          .where(
            (TorrentResult r) =>
                matchesAnimeTitle(r.title, titles) &&
                episodeReleaseAllows(r.title, titles) &&
                seasonMarkerAllows(r.title, season, titleVariants: titles) &&
                matchEpisode(r.title, episode, season: season).matched,
          )
          .toList();
      // Batch flag: recompute per result (the matcher knows).
      return matched
          .map(
            (TorrentResult r) => r.copyWith(
              isBatch: matchEpisode(r.title, episode, season: season).isBatch,
            ),
          )
          .toList();
    }

    // Quoted-phrase round over BASE title variants, all merged
    // in parallel (2.4.4 coverage fix): AniList's full English
    // title ("JUJUTSU KAISEN Season 3: The Culling Game Part 1")
    // matches NOTHING on Nyaa — releases are named "Jujutsu
    // Kaisen S03E01" (verified live 2026-12-06: full-title query
    // 0 results, base query many). Bases strip the colon
    // subtitle and season/part suffix; season-name variants
    // ("Season 3" / "3rd Season") cover the other naming style.
    // All pools merge before the strict filter, so a popular
    // recent episode shows its many correct torrents.
    final List<String> bases = baseTitlesForQuery(titles);
    final TorrentSearchOutcome quoted = await _searchQueries(
      _episodeQueries(bases, episode, season),
      errors: errors,
    );
    allDown = allDown && quoted.allSourcesFailed;
    List<TorrentResult> kept = sortResults(
      filterStrict(quoted.results),
      includeDead,
    );
    if (kept.isNotEmpty) {
      return TorrentSearchOutcome(
        results: kept,
        errors: _dedupe(errors),
        allSourcesFailed: allDown,
      );
    }
    // Unquoted fallback (legacy query form), same strict filter —
    // never a wrong anime, just a wider net for phrase-mismatch
    // releases and quote-unfriendly sources.
    final TorrentSearchOutcome unquoted = await _searchQueries(<String>[
      for (final String b in bases.take(3)) '$b $episode',
    ], errors: errors);
    allDown = allDown && unquoted.allSourcesFailed;
    kept = sortResults(filterStrict(unquoted.results), includeDead);
    return TorrentSearchOutcome(
      results: kept,
      errors: _dedupe(errors),
      allSourcesFailed: allDown,
    );
  }

  /// Base titles for search queries: each variant with the colon
  /// subtitle cut and any trailing Season/Part/Cour/year suffix
  /// stripped ("JUJUTSU KAISEN Season 3: The Culling Game Part 1"
  /// -> "JUJUTSU KAISEN"; "DAN DA DAN Season 2" -> "DAN DA DAN";
  /// "Hunter x Hunter (2011)" -> "Hunter x Hunter"). Deduped
  /// case-insensitively, order preserved, capped at 4. The full
  /// variants still drive the strict title filter — bases only
  /// widen what the sources are ASKED for.
  static List<String> baseTitlesForQuery(List<String> titles) {
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    for (final String raw in titles) {
      String t = raw.replaceAll('"', '').trim();
      final int colon = t.indexOf(':');
      if (colon > 0) t = t.substring(0, colon).trim();
      t = t
          .replaceAll(
            RegExp(r'\s+(season|part|cour)\s*\d+$', caseSensitive: false),
            '',
          )
          .replaceAll(
            RegExp(r'\s+\d+(st|nd|rd|th)\s+season$', caseSensitive: false),
            '',
          )
          .replaceAll(RegExp(r'\s*\(\d{4}\)$'), '')
          .trim();
      if (t.isEmpty) continue;
      if (seen.add(t.toLowerCase())) out.add(t);
      if (out.length >= 4) break;
    }
    return out;
  }

  static String _ordinal(int n) => switch (n) {
    1 => '1st',
    2 => '2nd',
    3 => '3rd',
    _ => '${n}th',
  };

  /// Quoted-phrase queries for one episode across [bases]:
  /// exact base + SxxEyy and exact base + episode number per
  /// base (the "- 01" SubsPlease form only answers the second,
  /// S01E01 releases crowd the first), plus season-name forms
  /// for the first base when season > 1. Capped at 8 queries.
  static List<String> _episodeQueries(
    List<String> bases,
    int episode,
    int? season,
  ) {
    String pad(int n) => n.toString().padLeft(2, '0');
    final List<String> queries = <String>[];
    for (final String base in bases.take(3)) {
      if (season != null) {
        queries.add('"$base" S${pad(season)}E${pad(episode)}');
      }
      queries.add('"$base" $episode');
    }
    if (season != null && season > 1 && bases.isNotEmpty) {
      queries.add('"${bases.first} Season $season" $episode');
      queries.add('"${bases.first} ${_ordinal(season)} Season" $episode');
    }
    return queries.take(8).toList();
  }

  /// Run several query strings against all sources in parallel
  /// and merge the raw results. allSourcesFailed only when every
  /// query round failed on every source.
  Future<TorrentSearchOutcome> _searchQueries(
    List<String> queries, {
    required List<String> errors,
  }) async {
    if (queries.isEmpty) {
      return const TorrentSearchOutcome(
        results: <TorrentResult>[],
        errors: <String>[],
        allSourcesFailed: false,
      );
    }
    final List<TorrentSearchOutcome> outcomes = await Future.wait(
      queries.map((String q) => _searchAll(q, errors: errors)),
    );
    final List<TorrentResult> all = <TorrentResult>[];
    bool allDown = true;
    for (final TorrentSearchOutcome o in outcomes) {
      all.addAll(o.results);
      allDown = allDown && o.allSourcesFailed;
    }
    return TorrentSearchOutcome(
      results: all,
      errors: errors,
      allSourcesFailed: allDown,
    );
  }

  /// Search both sources for a movie, by title only (no episode
  /// number). [titles] = English + Romaji variants; [year] is a soft
  /// signal (see [matchesMovie]). 0-seeder results are hidden unless
  /// [includeDead] is true. Quoted-phrase query first (2.4.4, same
  /// anti-junk reason as searchEpisode), unquoted fallback after —
  /// both rounds strict-filtered by [matchesMovie].
  Future<TorrentSearchOutcome> searchMovie({
    required List<String> titles,
    int? year,
    bool includeDead = false,
  }) async {
    final List<String> errors = <String>[];
    bool allDown = true;
    // FULL movie titles only (2.4.5): base/franchise queries
    // ("My Hero Academia") flooded the Two Heroes page with
    // season packs and other movies. The subtitle is part of
    // the movie's identity and part of every query.
    // 2.4.7: all 6 variants (the 6th was dropped), plus derived
    // query spellings releases actually use — colon dropped,
    // generic movie words dropped ("Gekijouban Hibike!
    // Euphonium: Chikai no Finale" -> "Hibike! Euphonium Chikai
    // no Finale"). Derived queries still carry the subtitle;
    // matchesMovie re-checks every result regardless.
    final List<String> baseTitles = titles
        .map((String t) => t.replaceAll('"', '').trim())
        .where((String t) => t.isNotEmpty)
        .toSet()
        .take(6)
        .toList();
    final List<String> queryTitles = <String>[...baseTitles];
    for (final String t in baseTitles) {
      final String derived = t
          .replaceAll(':', ' ')
          .replaceAll(
            RegExp(
              r'\b(the\s+movie|the\s+film|movie|film|gekijouban|gekijoban)\b',
              caseSensitive: false,
            ),
            ' ',
          )
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (derived.isNotEmpty &&
          derived.toLowerCase() != t.toLowerCase() &&
          !queryTitles.any(
            (String q) => q.toLowerCase() == derived.toLowerCase(),
          )) {
        queryTitles.add(derived);
      }
      if (queryTitles.length >= 10) break;
    }
    // Quoted round first; when it keeps only a handful, ALSO run
    // the unquoted round and merge (2.4.7: a quoted round keeping
    // 1-3 results used to block the wider round entirely — One
    // Piece Film Strong World showed 2, Bleach Hell Verse 3,
    // while unquoted finds the rest). sortResults dedupes by
    // info hash, so merging is safe.
    final List<TorrentResult> matched = <TorrentResult>[];
    for (final bool quoted in <bool>[true, false]) {
      final TorrentSearchOutcome outcome = await _searchQueries(<String>[
        for (final String t in queryTitles) quoted ? '"$t"' : t,
      ], errors: errors);
      allDown = allDown && outcome.allSourcesFailed;
      matched.addAll(
        outcome.results.where(
          (TorrentResult r) => matchesMovie(r.title, titles, year: year),
        ),
      );
      final List<TorrentResult> kept = sortResults(
        matched,
        includeDead,
        isMovie: true,
      );
      if (kept.length >= 10) {
        return TorrentSearchOutcome(
          results: kept,
          errors: _dedupe(errors),
          allSourcesFailed: allDown,
        );
      }
      if (!quoted) {
        return TorrentSearchOutcome(
          results: kept,
          errors: _dedupe(errors),
          allSourcesFailed: allDown,
        );
      }
    }
    return TorrentSearchOutcome(
      results: const <TorrentResult>[],
      errors: _dedupe(errors),
      allSourcesFailed: allDown,
    );
  }

  /// Drop duplicate per-source errors (the title-variant fallback
  /// re-queries a failing source; the same message twice must not
  /// look like two sources down).
  static List<String> _dedupe(List<String> errors) => errors.toSet().toList();

  /// Query all three sources with one query string and merge the
  /// raw (unmatched) results. Sources run in parallel and each
  /// failure is recorded, never thrown — one dead source must not
  /// take down the other two (0.2.41: Nyaa + AnimeTosho failing
  /// together was the "kavi kavi torrent find nahi kar rha" case).
  Future<TorrentSearchOutcome> _searchAll(
    String query, {
    required List<String> errors,
  }) async {
    // Each source records at most one error, so one error per
    // source means all three are down. [errors] is shared across
    // title variants by the callers — count only the errors this
    // call added, or a later variant inherits the first one's
    // failures.
    final int errorsBefore = errors.length;
    final List<List<TorrentResult>> parts = await Future.wait(
      <Future<List<TorrentResult>>>[
        searchNyaaRaw(query, errors),
        searchAnimeToshoRaw(query, errors),
        searchAniDexRaw(query, errors),
      ],
    );
    final List<TorrentResult> all = <TorrentResult>[];
    for (final List<TorrentResult> part in parts) {
      all.addAll(part);
    }
    return TorrentSearchOutcome(
      results: all,
      errors: errors,
      allSourcesFailed: errors.length - errorsBefore >= 3,
    );
  }

  /// Mandarin / Cantonese dub search for one episode (2.4.12, user:
  /// "add searching for mandarin and Cantonese dubs").
  ///
  /// Chinese dubs live in different places than the English-
  /// translated releases the normal search covers:
  /// - Nyaa, ALL anime categories (`c=1_0`) — Chinese releases sit
  ///   in Non-English-translated (`1_3`) and Raw (`1_4`);
  /// - DMHY (share.dmhy.org, 動漫花園) — the main Chinese anime
  ///   tracker, RSS search with a magnet per item; it reports no
  ///   seeders, so its rows say "seeders unknown" and are never
  ///   hidden as dead.
  /// Queries pair each title (Chinese synonyms first) with the dub
  /// keywords (国语 / 國語 / Mandarin, 粤语 / 粵語 / Cantonese).
  /// Results must name the dub, match the title (Latin or Chinese,
  /// [matchesAnimeTitleCjk]) and the episode ([matchEpisode], or
  /// Chinese numbering like `第01集` / `[01]`).
  Future<TorrentSearchOutcome> searchChineseDub({
    required List<String> titles,
    required int episode,
    required ChineseDub dub,
    int? season,
    bool includeDead = false,
  }) async {
    final List<String> errors = <String>[];
    final List<String> han = <String>[
      for (final String t in titles)
        if (RegExp(r'[\u4e00-\u9fff]').hasMatch(t)) t,
    ];
    final List<String> bases = <String>[
      ...han.take(2),
      ...baseTitlesForQuery(titles).take(2),
    ];
    final List<String> keywords = chineseDubKeywords(dub);
    final List<String> queries = <String>[
      for (final String b in bases)
        for (final String k in keywords.take(2)) '$b $k',
    ];
    if (queries.isEmpty) {
      return const TorrentSearchOutcome(
        results: <TorrentResult>[],
        errors: <String>[],
      );
    }
    int failures = 0;
    final List<List<TorrentResult>> parts = await Future.wait(
      <Future<List<TorrentResult>>>[
        for (final String q in queries) ...<Future<List<TorrentResult>>>[
          searchNyaaRaw(q, errors, category: '1_0'),
          searchDmhyRaw(q, errors),
        ],
      ],
    );
    failures = errors.length;
    final List<TorrentResult> matched = <TorrentResult>[];
    for (final List<TorrentResult> part in parts) {
      for (final TorrentResult r in part) {
        if (!hasChineseDub(r.title, dub)) continue;
        if (!matchesAnimeTitleCjk(r.title, titles)) continue;
        if (!seasonMarkerAllows(r.title, season, titleVariants: titles)) {
          continue;
        }
        final EpisodeMatch m = matchEpisode(r.title, episode, season: season);
        if (!m.matched && !nameMatchesEpisode(r.title, episode)) continue;
        matched.add(r.copyWith(isBatch: m.isBatch));
      }
    }
    return TorrentSearchOutcome(
      results: sortResults(matched, includeDead),
      errors: _dedupe(errors),
      allSourcesFailed: failures >= queries.length * 2,
    );
  }

  /// Raw DMHY RSS search (2.4.12). Empty on any failure, with the
  /// reason appended to [errors].
  Future<List<TorrentResult>> searchDmhyRaw(
    String query,
    List<String> errors,
  ) async {
    final Uri uri = Uri.parse('https://share.dmhy.org/topics/rss/rss.xml')
        .replace(queryParameters: <String, String>{'keyword': query});
    try {
      final http.Response resp = await _client
          .get(uri, headers: <String, String>{'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        errors.add('DMHY: HTTP ${resp.statusCode}');
        return <TorrentResult>[];
      }
      return parseDmhyRss(utf8.decode(resp.bodyBytes));
    } catch (e) {
      developer.log('DMHY search failed: $e', name: 'torrent_search');
      errors.add('DMHY: no response');
      return <TorrentResult>[];
    }
  }

  /// Parse a DMHY RSS feed: title (CDATA), link, pubDate and the
  /// magnet in `<enclosure url="magnet:…">`. No size or swarm
  /// counts in the feed. Pure — unit-tested.
  static List<TorrentResult> parseDmhyRss(String xml) {
    final List<TorrentResult> out = <TorrentResult>[];
    final RegExp itemRe = RegExp(r'<item>(.*?)</item>', dotAll: true);
    final RegExp magnetRe = RegExp(r'magnet:\?[^"<\s]+');
    final RegExp btihRe = RegExp(
      r'urn:btih:([0-9a-zA-Z]{32,40})',
      caseSensitive: false,
    );
    for (final RegExpMatch item in itemRe.allMatches(xml)) {
      final String body = item.group(1)!;
      final String? title = _tag(body, 'title');
      final RegExpMatch? mag = magnetRe.firstMatch(body);
      if (title == null || mag == null) continue;
      final String magnet = _unescape(mag.group(0)!);
      final RegExpMatch? h = btihRe.firstMatch(magnet);
      if (h == null) continue;
      final String cleanTitle = _unescape(title);
      final String hash = infoHashToHex(h.group(1)!);
      final String? pub = _tag(body, 'pubDate');
      out.add(
        TorrentResult(
          source: 'DMHY',
          title: cleanTitle,
          infoHash: hash,
          magnet: magnet.contains('&tr=')
              ? magnet
              : '$magnet${_trackerParams()}',
          seeders: 0,
          leechers: 0,
          downloads: 0,
          sizeBytes: 0,
          pubDate: pub == null ? null : _parsePubDate(pub),
          seedersKnown: false,
        ),
      );
    }
    return out;
  }

  /// Raw Nyaa RSS search (no episode/movie filtering). Empty on any
  /// failure, with the reason appended to [errors]. [category] is
  /// Nyaa's `c=` filter: English-translated anime (`1_2`) by
  /// default; the Chinese-dub search uses all anime (`1_0`).
  Future<List<TorrentResult>> searchNyaaRaw(
    String query,
    List<String> errors, {
    String category = '1_2',
  }) async {
    final String q = Uri.encodeComponent(query);
    final Uri uri = Uri.parse('https://nyaa.si/?page=rss&q=$q&c=$category&f=0');
    try {
      final http.Response resp = await _client
          .get(uri, headers: <String, String>{'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        errors.add('Nyaa: HTTP ${resp.statusCode}');
        return <TorrentResult>[];
      }
      return parseNyaaRss(utf8.decode(resp.bodyBytes));
    } catch (e) {
      // Plain language for the UI; raw error to logs only.
      developer.log('Nyaa search failed: $e', name: 'torrent_search');
      errors.add('Nyaa: no response');
      return <TorrentResult>[];
    }
  }

  /// Parse a Nyaa RSS feed into results. Pure — unit-tested.
  static List<TorrentResult> parseNyaaRss(String xml) {
    final List<TorrentResult> out = <TorrentResult>[];
    final RegExp itemRe = RegExp(r'<item>(.*?)</item>', dotAll: true);
    for (final RegExpMatch item in itemRe.allMatches(xml)) {
      final String body = item.group(1)!;
      final String? title = _tag(body, 'title');
      final String? hash = _tag(body, 'nyaa:infoHash');
      if (title == null || hash == null || hash.isEmpty) continue;
      final String cleanTitle = _unescape(title);
      final int seeders = int.tryParse(_tag(body, 'nyaa:seeders') ?? '') ?? 0;
      final int leechers = int.tryParse(_tag(body, 'nyaa:leechers') ?? '') ?? 0;
      final int downloads =
          int.tryParse(_tag(body, 'nyaa:downloads') ?? '') ?? 0;
      final String? link = _tag(body, 'link');
      DateTime? pubDate;
      final String? pub = _tag(body, 'pubDate');
      if (pub != null) pubDate = _parsePubDate(pub);
      out.add(
        TorrentResult(
          source: 'Nyaa',
          title: cleanTitle,
          infoHash: infoHashToHex(hash),
          magnet:
              'magnet:?xt=urn:btih:${hash.toLowerCase()}'
              '&dn=${Uri.encodeComponent(cleanTitle)}${_trackerParams()}',
          torrentUrl: link != null && link.isNotEmpty ? link : null,
          seeders: seeders,
          leechers: leechers,
          downloads: downloads,
          sizeBytes: parseSizeBytes(_tag(body, 'nyaa:size') ?? ''),
          pubDate: pubDate,
          trusted: (_tag(body, 'nyaa:trusted') ?? '') == 'Yes',
        ),
      );
    }
    return out;
  }

  /// Raw AnimeTosho HTML search (no episode/movie filtering).
  /// Empty on any failure, with the reason appended to [errors].
  Future<List<TorrentResult>> searchAnimeToshoRaw(
    String query,
    List<String> errors,
  ) async {
    final String q = Uri.encodeComponent(query);
    final Uri uri = Uri.parse('https://animetosho.org/search?q=$q');
    try {
      final http.Response resp = await _client
          .get(uri, headers: <String, String>{'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        errors.add('AnimeTosho: HTTP ${resp.statusCode}');
        return <TorrentResult>[];
      }
      return parseAnimeToshoHtml(utf8.decode(resp.bodyBytes));
    } catch (e) {
      // Plain language for the UI; raw error to logs only.
      developer.log('AnimeTosho search failed: $e', name: 'torrent_search');
      errors.add('AnimeTosho: no response');
      return <TorrentResult>[];
    }
  }

  /// Raw AniDex JSON search (no episode/movie filtering).
  /// Empty on any failure, with the reason appended to [errors].
  /// AniDex could not be probed live from the VM (empty reply),
  /// so a failure here is expected there — the phone decides.
  Future<List<TorrentResult>> searchAniDexRaw(
    String query,
    List<String> errors,
  ) async {
    final String q = Uri.encodeComponent(query);
    final Uri uri = Uri.parse('https://anidex.info/api/?q=$q');
    try {
      final http.Response resp = await _client
          .get(uri, headers: <String, String>{'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        errors.add('AniDex: HTTP ${resp.statusCode}');
        return <TorrentResult>[];
      }
      return parseAniDexJson(utf8.decode(resp.bodyBytes));
    } catch (e) {
      developer.log('AniDex search failed: $e', name: 'torrent_search');
      errors.add('AniDex: no response');
      return <TorrentResult>[];
    }
  }

  /// Parse an AniDex API response into results. Pure — unit-tested.
  /// The API returns a JSON array, one object per torrent; the
  /// parser is deliberately tolerant because the response shape
  /// could not be verified live from the VM: the envelope may be a
  /// bare array or a map holding one (`results` / `torrents` /
  /// `data`), numbers may arrive as strings, and `filename` may
  /// be called `title`. A row with no usable info hash (and no
  /// magnet to derive one from) is skipped — without a hash the
  /// engine cannot start it.
  static List<TorrentResult> parseAniDexJson(String json) {
    final List<TorrentResult> out = <TorrentResult>[];
    dynamic decoded;
    try {
      decoded = jsonDecode(json);
    } catch (_) {
      return out;
    }
    List<dynamic>? items;
    if (decoded is List<dynamic>) {
      items = decoded;
    } else if (decoded is Map<String, dynamic>) {
      for (final String key in <String>['results', 'torrents', 'data']) {
        final dynamic v = decoded[key];
        if (v is List<dynamic>) {
          items = v;
          break;
        }
      }
    }
    if (items == null) return out;
    for (final dynamic raw in items) {
      if (raw is! Map<String, dynamic>) continue;
      final String title =
          (raw['filename'] as String? ??
                  raw['title'] as String? ??
                  raw['name'] as String?)
              ?.trim() ??
          '';
      if (title.isEmpty) continue;
      String? hash = (raw['info_hash'] as String?)?.trim();
      String? magnet = (raw['magnet'] as String?)?.trim();
      if (hash != null && hash.isNotEmpty) {
        hash = infoHashToHex(hash);
      } else if (magnet != null && magnet.isNotEmpty) {
        final RegExpMatch? m = RegExp(r'xt=urn:btih:([A-Za-z0-9]+)')
            .firstMatch(magnet);
        if (m != null) hash = infoHashToHex(m.group(1)!);
      }
      if (hash == null || hash.isEmpty) continue;
      magnet ??= 'magnet:?xt=urn:btih:$hash${_trackerParams()}';
      // A source magnet without trackers can only find peers via
      // DHT — same rule as Nyaa's built magnets (0.2.37): append
      // our HTTP trackers so the fallback still announces.
      if (!magnet.contains('tr=')) magnet += _trackerParams();
      final int seeders = _asInt(raw['seeders']);
      final int leechers = _asInt(raw['leechers']);
      final int downloads = _asInt(raw['completed']);
      final int sizeBytes = _asInt(raw['filesize']);
      DateTime? pubDate;
      final String? created = raw['created'] as String?;
      if (created != null && created.isNotEmpty) {
        pubDate = DateTime.tryParse(created.replaceFirst(' ', 'T'));
      }
      out.add(
        TorrentResult(
          source: 'AniDex',
          title: title,
          infoHash: hash,
          magnet: magnet,
          torrentUrl: null,
          seeders: seeders,
          leechers: leechers,
          downloads: downloads,
          sizeBytes: sizeBytes,
          pubDate: pubDate,
        ),
      );
    }
    return out;
  }

  /// AniDex numbers may arrive as JSON numbers or numeric strings.
  static int _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim()) ?? 0;
    return 0;
  }

  /// Parse an AnimeTosho search page into results. Pure — unit-tested.
  /// Rows are `div.home_list_entry`: title in `div.link a`, exact
  /// byte size in `div.size[title]`, .torrent URL in `a.dllink`,
  /// magnet in the `a[href^=magnet:]`, seeders/leechers in the
  /// `span[title^="Seeders:"]`.
  static List<TorrentResult> parseAnimeToshoHtml(String html) {
    final List<TorrentResult> out = <TorrentResult>[];
    final Document doc = html_parser.parse(html);
    for (final Element entry in doc.querySelectorAll('div.home_list_entry')) {
      final Element? linkEl = entry.querySelector('div.link a');
      final String title = linkEl?.text.trim() ?? '';
      if (title.isEmpty) continue;
      final Element? magnetEl = entry.querySelector('a[href^="magnet:"]');
      final String? magnetRaw = magnetEl?.attributes['href'];
      final Element? dllink = entry.querySelector('a.dllink');
      final String? torrentUrl = dllink?.attributes['href'];
      String? hash;
      String? magnet;
      if (magnetRaw != null && magnetRaw.isNotEmpty) {
        magnet = _unescape(magnetRaw);
        final RegExpMatch? m = RegExp(r'xt=urn:btih:([A-Za-z0-9]+)')
            .firstMatch(magnet);
        if (m != null) hash = infoHashToHex(m.group(1)!);
      }
      // No magnet and no .torrent link = nothing to download with.
      if (hash == null && torrentUrl == null) continue;
      // A .torrent URL alone still identifies the torrent (the Nyaa
      // id is in the URL); the hash comes from the file itself at
      // start time. Use the URL's id as a stand-in key.
      hash ??= _hashFromTorrentUrl(torrentUrl!);
      magnet ??= 'magnet:?xt=urn:btih:$hash${_trackerParams()}';
      int seeders = 0;
      int leechers = 0;
      final Element? seedSpan = entry.querySelector('span[title^="Seeders:"]');
      final String? seedTitle = seedSpan?.attributes['title'];
      if (seedTitle != null) {
        final RegExpMatch? m = RegExp(
          r'Seeders:\s*(\d+)\s*/\s*Leechers:\s*(\d+)',
        ).firstMatch(seedTitle);
        if (m != null) {
          seeders = int.tryParse(m.group(1)!) ?? 0;
          leechers = int.tryParse(m.group(2)!) ?? 0;
        }
      }
      int sizeBytes = 0;
      final Element? sizeEl = entry.querySelector('div.size');
      final String? sizeTitle = sizeEl?.attributes['title'];
      if (sizeTitle != null) {
        final RegExpMatch? m = RegExp(r'([\d,]+)\s*bytes')
            .firstMatch(sizeTitle);
        if (m != null) {
          sizeBytes = int.tryParse(m.group(1)!.replaceAll(',', '')) ?? 0;
        }
      }
      if (sizeBytes == 0) {
        sizeBytes = parseSizeBytes(sizeEl?.text.trim() ?? '');
      }
      DateTime? pubDate;
      final Element? dateEl = entry.querySelector('div.date');
      final String? dateTitle = dateEl?.attributes['title'];
      if (dateTitle != null) {
        final RegExpMatch? m = RegExp(
          r'(\d{2})/(\d{2})/(\d{4}) (\d{2}):(\d{2})',
        ).firstMatch(dateTitle);
        if (m != null) {
          pubDate = DateTime.utc(
            int.parse(m.group(3)!),
            int.parse(m.group(2)!),
            int.parse(m.group(1)!),
            int.parse(m.group(4)!),
            int.parse(m.group(5)!),
          );
        }
      }
      out.add(
        TorrentResult(
          source: 'AnimeTosho',
          title: title,
          infoHash: hash,
          magnet: magnet,
          torrentUrl: torrentUrl,
          seeders: seeders,
          leechers: leechers,
          downloads: 0,
          sizeBytes: sizeBytes,
          pubDate: pubDate,
        ),
      );
    }
    return out;
  }

  /// Stand-in hash for a .torrent URL with no magnet: the Nyaa view
  /// id (`https://nyaa.si/download/2106471.torrent` -> `nyaa-2106471`).
  /// The real info hash is read from the .torrent file at start time;
  /// this key only dedups / names the download dir meanwhile.
  static String _hashFromTorrentUrl(String url) {
    final RegExpMatch? m = RegExp(r'/(\d+)\.torrent$').firstMatch(url);
    if (m != null) return 'nyaa-${m.group(1)!}';
    return 'url-${url.hashCode.abs()}';
  }

  /// Seeder-health band for sorting: 0 = healthy (3+ seeders),
  /// 1 = thin (1–2 seeders). 0-seeder rows are already dropped
  /// unless [includeDead] is set. 3 is a heuristic, not a
  /// guarantee — a 2-seeder seedbox can still be fast — but a
  /// 1-seeder swarm is the classic "many peers, no speed" trap.
  static int _seederBand(int seeders) => seeders >= 3 ? 0 : 1;

  /// Dedup by info hash (Nyaa wins over AnimeTosho/AniDex for the
  /// same torrent — it carries downloads + trusted), drop
  /// 0-seeders unless [includeDead], then sort.
  ///
  /// EPISODES (user rule 2026-12-06: "same anime ka episode dikhao
  /// chahe kam hi seeders kyu na ho" — correctness beats seeders):
  ///   1. single-episode releases above batch/pack releases,
  ///      always — a pack is fallback only, however many seeders
  ///      it has (SPY x FAMILY EP 1 was all batches, auto-pick
  ///      streamed a 24 GiB pack);
  ///   2. seeder health (0.2.41): 1–2 seeders sorts below 3+
  ///      seeders within the same class — "22 peers lekin 2,8kb"
  ///      was a leecher swarm with almost nobody uploading;
  ///   3. quality 1080p first (2160p froze playback, 2.4.4),
  ///      subtitled above raw, subtitle-only
  ///      last, then seeders desc, downloads desc, newer first,
  ///      trusted last.
  ///
  /// MOVIES (user rule 2026-12-06: "movie pe sabse jyada seeder"):
  /// single releases above packs, then SEEDERS DESC first — the
  /// top-seeded movie torrent wins — then quality and the rest.
  /// Public so the sort order is unit-testable (see
  /// torrent_search_test.dart).
  static List<TorrentResult> sortResults(
    List<TorrentResult> results,
    bool includeDead, {
    bool isMovie = false,
  }) {
    final Map<String, TorrentResult> byHash = <String, TorrentResult>{};
    for (final TorrentResult r in results) {
      final TorrentResult? existing = byHash[r.infoHash];
      if (existing == null ||
          (existing.source != 'Nyaa' && r.source == 'Nyaa')) {
        byHash[r.infoHash] = r;
      }
    }
    final List<TorrentResult> kept = byHash.values
        .where(
          (TorrentResult r) => includeDead || r.seeders > 0 || !r.seedersKnown,
        )
        .toList();
    kept.sort((TorrentResult a, TorrentResult b) {
      // 2.4.5 size sanity: giant packs (74 GiB / 165 GiB season
      // remuxes) sink below everything sane, however seeded.
      int c = (a.sizeBytes > giantPackBytes ? 1 : 0).compareTo(
        b.sizeBytes > giantPackBytes ? 1 : 0,
      );
      if (c != 0) return c;
      c = (a.isBatch ? 1 : 0).compareTo(b.isBatch ? 1 : 0);
      if (c != 0) return c;
      if (isMovie) {
        c = b.seeders.compareTo(a.seeders);
        if (c != 0) return c;
      } else {
        c = _seederBand(a.seeders).compareTo(_seederBand(b.seeders));
        if (c != 0) return c;
      }
      c = (isMovie ? qualityRank(a.quality) : _episodeQualityRank(a.quality))
          .compareTo(
            isMovie ? qualityRank(b.quality) : _episodeQualityRank(b.quality),
          );
      if (c != 0) return c;
      c = a.flags.subRank.compareTo(b.flags.subRank);
      if (c != 0) return c;
      c = b.seeders.compareTo(a.seeders);
      if (c != 0) return c;
      c = b.downloads.compareTo(a.downloads);
      if (c != 0) return c;
      final DateTime ad = a.pubDate ?? DateTime.fromMillisecondsSinceEpoch(0);
      final DateTime bd = b.pubDate ?? DateTime.fromMillisecondsSinceEpoch(0);
      c = bd.compareTo(ad);
      if (c != 0) return c;
      return (b.trusted ? 1 : 0).compareTo(a.trusted ? 1 : 0);
    });
    return kept;
  }

  /// Episode quality preference (2.4.4 freeze fix): 1080p above
  /// 2160p. A 2160p HEVC episode froze at 2-3s on the phone
  /// (audio kept playing, video stuck — decode/bitrate load);
  /// episodes must play SMOOTHLY first. 2160p still shows, just
  /// below 1080p. Movies keep 2160p-first via [qualityRank]
  /// (after the seeders rule).
  static int _episodeQualityRank(TorrentQuality quality) => switch (quality) {
    TorrentQuality.q1080 => 0,
    TorrentQuality.q2160 => 1,
    TorrentQuality.q720 => 2,
    TorrentQuality.q480 => 3,
    TorrentQuality.unknown => 4,
  };

  /// Candidates for torrent next-episode autoplay (2.4.2): the
  /// top-seeded result first — highest seeders within the existing
  /// sort (healthy-seeder band first, then 2160p-first quality,
  /// then seeders desc; 0-seeder rows never auto-pick). Up to [max]
  /// are returned so the caller can fall through to the next
  /// candidate when the top one fails to start, instead of getting
  /// stuck. Re-sorts defensively: callers may hand in raw results.
  ///
  /// 2.4.4: when [titles] is given, only strict title matches are
  /// candidates — auto-pick must never play a wrong anime, even if
  /// a caller hands in unfiltered results. No match = empty list =
  /// the player shows "No torrent found" instead. Episodes:
  /// single-episode candidates before batches (correctness beats
  /// seeders). Movies ([isMovie]): highest seeders first.
  /// Above this a torrent is a giant pack, never an auto-pick
  /// (2.4.5: 74.4 GiB / 165 GiB MHA season remuxes topped the
  /// list by seeders). Manual list still shows them, ranked last.
  static const int giantPackBytes = 20 * 1024 * 1024 * 1024;

  /// Auto-pick size caps: an episode is never 8+ GiB, a movie
  /// never 20+ GiB in any sane release.
  static const int autoPickEpisodeMaxBytes = 8 * 1024 * 1024 * 1024;
  static const int autoPickMovieMaxBytes = giantPackBytes;

  static List<TorrentResult> autoPickCandidates(
    List<TorrentResult> results, {
    int max = 3,
    List<String>? titles,
    bool isMovie = false,
  }) {
    final int sizeCap = isMovie
        ? autoPickMovieMaxBytes
        : autoPickEpisodeMaxBytes;
    final List<TorrentResult> pool = results.where((TorrentResult r) {
      if (r.sizeBytes > sizeCap) return false; // never auto-pick giant packs
      if (titles == null) return true;
      // Movies: full-title match incl. subtitle (Two Heroes must
      // not auto-pick Movie 04 / season packs). Episodes: strict
      // title + no movie/special/spin-off markers.
      return isMovie
          ? matchesMovie(r.title, titles)
          : matchesAnimeTitle(r.title, titles) &&
                episodeReleaseAllows(r.title, titles);
    }).toList();
    return sortResults(pool, false, isMovie: isMovie).take(max).toList();
  }

  /// Parse an RSS pubDate ("Mon, 30 Nov 2026 17:25:50 -0000").
  /// HttpDate only accepts GMT; Nyaa sends -0000, so fall back to a
  /// manual parse (treated as UTC — pubDate is only a sort key).
  static DateTime? _parsePubDate(String raw) {
    try {
      return HttpDate.parse(raw);
    } catch (_) {}
    const List<String> months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final RegExpMatch? m = RegExp(
      r'(\d{1,2}) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) '
      r'(\d{4}) (\d{2}):(\d{2}):(\d{2})',
    ).firstMatch(raw);
    if (m == null) return null;
    final int month = months.indexOf(m.group(2)!) + 1;
    if (month == 0) return null;
    try {
      return DateTime.utc(
        int.parse(m.group(3)!),
        month,
        int.parse(m.group(1)!),
        int.parse(m.group(4)!),
        int.parse(m.group(5)!),
        int.parse(m.group(6)!),
      );
    } catch (_) {
      return null;
    }
  }

  static String? _tag(String xml, String name) {
    final RegExpMatch? m = RegExp(
      '<$name>(.*?)</$name>',
      dotAll: true,
    ).firstMatch(xml);
    if (m == null) return null;
    // Strip CDATA wrappers (replaceAll does NOT substitute $1 — the
    // group reference is literal there, so use replaceAllMapped).
    return m
        .group(1)!
        .replaceAllMapped(
          RegExp(r'<!\[CDATA\[(.*?)\]\]>'),
          (Match c) => c.group(1) ?? '',
        );
  }

  static String _unescape(String s) {
    return s
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#039;', "'")
        // 2.4.7: Nyaa also emits &#39; / &apos; ("Kiki&#39;s
        // Delivery Service") — left literal, the token stream
        // carried a junk "39" token inside the title.
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .trim();
  }
}

extension on TorrentResult {
  TorrentResult copyWith({bool? isBatch}) {
    return TorrentResult(
      source: source,
      title: title,
      infoHash: infoHash,
      magnet: magnet,
      torrentUrl: torrentUrl,
      seeders: seeders,
      leechers: leechers,
      downloads: downloads,
      sizeBytes: sizeBytes,
      pubDate: pubDate,
      trusted: trusted,
      isBatch: isBatch ?? this.isBatch,
      seedersKnown: seedersKnown,
    );
  }
}
