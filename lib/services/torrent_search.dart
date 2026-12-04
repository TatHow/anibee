import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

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
  });

  /// 'Nyaa' or 'AnimeTosho'.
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
  const TorrentSearchOutcome({required this.results, required this.errors});

  final List<TorrentResult> results;

  /// e.g. "Nyaa: no response", "AnimeTosho: page not found".
  final List<String> errors;

  bool get isEmpty => results.isEmpty;
}

/// P2P torrent search — Nyaa.si (primary) + AnimeTosho (secondary).
/// No debrid anywhere: these are raw torrents for the in-app engine.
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
  ];

  static String _trackerParams() =>
      magnetTrackers.map((String t) => '&tr=${Uri.encodeComponent(t)}').join();

  /// Search both sources for one episode of a series. [titles] is
  /// tried in order (English first, then Romaji) — the first title
  /// with matches wins; later titles are only tried when earlier
  /// ones return nothing. [season] disambiguates SxxEyy titles.
  /// 0-seeder results are hidden unless [includeDead] is true.
  Future<TorrentSearchOutcome> searchEpisode({
    required List<String> titles,
    required int episode,
    int? season,
    bool includeDead = false,
  }) async {
    final List<String> errors = <String>[];
    for (final String title in titles) {
      final String query = '$title $episode';
      final TorrentSearchOutcome outcome = await _searchBoth(
        query,
        errors: errors,
      );
      final List<TorrentResult> matched = outcome.results
          .where(
            (TorrentResult r) =>
                matchEpisode(r.title, episode, season: season).matched,
          )
          .toList();
      // Batch flag: recompute per result (the matcher knows).
      final List<TorrentResult> flagged = matched
          .map(
            (TorrentResult r) => r.copyWith(
              isBatch: matchEpisode(r.title, episode, season: season).isBatch,
            ),
          )
          .toList();
      final List<TorrentResult> kept = sortResults(flagged, includeDead);
      if (kept.isNotEmpty) {
        return TorrentSearchOutcome(results: kept, errors: _dedupe(errors));
      }
    }
    return TorrentSearchOutcome(
      results: const <TorrentResult>[],
      errors: _dedupe(errors),
    );
  }

  /// Search both sources for a movie, by title only (no episode
  /// number). [titles] = English + Romaji variants; [year] is a soft
  /// signal (see [matchesMovie]). 0-seeder results are hidden unless
  /// [includeDead] is true.
  Future<TorrentSearchOutcome> searchMovie({
    required List<String> titles,
    int? year,
    bool includeDead = false,
  }) async {
    final List<String> errors = <String>[];
    for (final String title in titles) {
      final TorrentSearchOutcome outcome = await _searchBoth(
        title,
        errors: errors,
      );
      final List<TorrentResult> matched = outcome.results
          .where((TorrentResult r) => matchesMovie(r.title, titles, year: year))
          .toList();
      final List<TorrentResult> kept = sortResults(matched, includeDead);
      if (kept.isNotEmpty) {
        return TorrentSearchOutcome(results: kept, errors: _dedupe(errors));
      }
    }
    return TorrentSearchOutcome(
      results: const <TorrentResult>[],
      errors: _dedupe(errors),
    );
  }

  /// Drop duplicate per-source errors (the title-variant fallback
  /// re-queries a failing source; the same message twice must not
  /// look like two sources down).
  static List<String> _dedupe(List<String> errors) => errors.toSet().toList();

  /// Query both sources with one query string and merge the raw
  /// (unmatched) results. Source failures are recorded, never thrown.
  Future<TorrentSearchOutcome> _searchBoth(
    String query, {
    required List<String> errors,
  }) async {
    final List<TorrentResult> all = <TorrentResult>[];
    final List<TorrentResult> nyaa = await searchNyaaRaw(query, errors);
    all.addAll(nyaa);
    final List<TorrentResult> tosho = await searchAnimeToshoRaw(query, errors);
    all.addAll(tosho);
    return TorrentSearchOutcome(results: all, errors: errors);
  }

  /// Raw Nyaa RSS search (no episode/movie filtering). Empty on any
  /// failure, with the reason appended to [errors].
  Future<List<TorrentResult>> searchNyaaRaw(
    String query,
    List<String> errors,
  ) async {
    final String q = Uri.encodeComponent(query);
    final Uri uri = Uri.parse('https://nyaa.si/?page=rss&q=$q&c=1_2&f=0');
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

  /// Dedup by info hash (Nyaa wins over AnimeTosho for the same
  /// torrent — it carries downloads + trusted), drop 0-seeders unless
  /// [includeDead], then sort: quality 2160p first, single releases
  /// above batches, subtitled above raw, subtitle-only last, then
  /// seeders desc, downloads desc, newer first, trusted last.
  /// Public so the sort order is unit-testable (see
  /// torrent_search_test.dart).
  static List<TorrentResult> sortResults(
    List<TorrentResult> results,
    bool includeDead,
  ) {
    final Map<String, TorrentResult> byHash = <String, TorrentResult>{};
    for (final TorrentResult r in results) {
      final TorrentResult? existing = byHash[r.infoHash];
      if (existing == null ||
          (existing.source == 'AnimeTosho' && r.source == 'Nyaa')) {
        byHash[r.infoHash] = r;
      }
    }
    final List<TorrentResult> kept = byHash.values
        .where((TorrentResult r) => includeDead || r.seeders > 0)
        .toList();
    kept.sort((TorrentResult a, TorrentResult b) {
      int c = qualityRank(a.quality).compareTo(qualityRank(b.quality));
      if (c != 0) return c;
      c = (a.isBatch ? 1 : 0).compareTo(b.isBatch ? 1 : 0);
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
    );
  }
}
