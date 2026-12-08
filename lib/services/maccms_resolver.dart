import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models.dart';
import 'anilist_service.dart';
import 'miruro_resolver.dart';
import 'source_manager.dart';

/// MacCMS (苹果CMS v10) resource-API resolver (2.5.0).
///
/// Most Chinese anime streaming / resource sites run MacCMS and
/// expose the same JSON API at `…/api.php/provide/vod/`:
///   `?ac=detail&wd=<keyword>` -> `{list: [{vod_id, vod_name,
///   type_name, vod_remarks, vod_play_from, vod_play_url}, …]}`
/// `vod_play_from` names the play groups (`a$$$b`), and
/// `vod_play_url` holds them in the same order, each a `#`-joined
/// list of `label$url` (`第01集$https://…/index.m3u8#第02集$…`).
/// The m3u8 links play directly; anime there is almost always
/// 中字 (Chinese subtitles burned in), which is why this engine is
/// the way to add Chinese-subtitled sources.
///
/// Titles on these sites are Chinese, so the search terms come
/// from Bangumi (bgm.tv, `name_cn`) first, then any Chinese AniList
/// synonym, then the Japanese native title (kanji often match),
/// then English/romaji as a last resort.
class MacCmsResolver {
  MacCmsResolver({
    required this.name,
    required this.apiBase,
    this.preferFrom,
    http.Client? client,
    AniListService? anilist,
    ChineseTitleLookup? titles,
  })  : _client = client ?? http.Client(),
        _anilist = anilist ?? AniListService(client: client),
        _titles = titles ?? ChineseTitleLookup(client: client);

  /// Display name of the source (the custom source's name).
  final String name;

  /// `https://site/api.php/provide/vod/` (query string allowed).
  final String apiBase;

  /// Preferred play-group (`vod_play_from`) name, e.g. `lzm3u8`.
  final String? preferFrom;

  final http.Client _client;
  final AniListService _anilist;
  final ChineseTitleLookup _titles;

  String? lastError;

  static const String _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
      'Mobile/15E148 Safari/604.1';

  Future<ResolvedStream?> resolve({
    required Anime anime,
    required int episodeNumber,
    required String subDub,
  }) async {
    lastError = null;
    try {
      final List<String> queries = await _queries(anime);
      if (queries.isEmpty) {
        lastError = '$name: no title to search for.';
        return null;
      }
      final bool wantDub = subDub == 'Dub';
      MacCmsVod? best;
      int bestScore = 0;
      // 2.5.2: every vod seen in the search answers — their play
      // URLs reveal which CDN hosts the source serves from today.
      final List<MacCmsVod> seen = <MacCmsVod>[];
      for (final String q in queries) {
        final List<MacCmsVod> vods = await _search(q);
        seen.addAll(vods);
        for (final MacCmsVod v in vods) {
          final int s = scoreMatch(v, q, wantDub: wantDub);
          if (s > bestScore) {
            best = v;
            bestScore = s;
          }
        }
        if (bestScore >= 100) break;
      }
      if (best == null || bestScore < 50) {
        lastError = '$name has no match for "${anime.title}" '
            '(searched: ${queries.take(3).join(' / ')}).';
        return null;
      }
      MacCmsVod vod = best;
      if (vod.playUrl.isEmpty && vod.id.isNotEmpty) {
        vod = await _detail(vod.id) ?? vod;
      }
      final List<MacCmsPlayGroup> groups = parsePlayGroups(
        vod.playFrom,
        vod.playUrl,
      );
      final MacCmsPlayGroup? group = pickGroup(groups, preferFrom: preferFrom);
      if (group == null) {
        lastError = '$name: "${vod.name}" has no playable m3u8/mp4 links.';
        return null;
      }
      final MacCmsEpisode? ep = pickEpisode(
        group.episodes,
        episodeNumber,
        isMovie: anime.isMovie,
      );
      if (ep == null) {
        lastError = '$name: "${vod.name}" has no episode $episodeNumber '
            '(${group.episodes.length} listed).';
        return null;
      }
      final String langTag = _isDubName(vod.name) ? '国语' : '中字';
      // 2.5.2 (Frieren EP1 on 量子资源, phone report: mpv "Failed to
      // open https://v.cdnlz14.com/20230930/…/index.m3u8"): older
      // entries keep links on CDN hosts the source has since moved
      // off. Check each candidate from the phone before handing it
      // to the player: this episode in every direct play group,
      // then the same path on the hosts the source's newer entries
      // use. The first that answers with a playlist plays.
      final List<({String url, String label})> candidates =
          <({String url, String label})>[
        (url: ep.url, label: group.from),
        for (final MacCmsPlayGroup g in groups)
          if (g != group && g.isDirect)
            if (pickEpisode(g.episodes, episodeNumber, isMovie: anime.isMovie)
                case final MacCmsEpisode alt)
              (url: alt.url, label: g.from),
      ];
      final Set<String> hosts = currentHosts(seen);
      for (final ({String url, String label}) c in candidates.toList()) {
        for (final String h in hosts) {
          final String? moved = swapHost(c.url, h);
          if (moved != null) candidates.add((url: moved, label: '${c.label} $h'));
        }
      }
      final List<String> tried = <String>[];
      final Set<String> done = <String>{};
      // 2.5.4 (phone report, US 5G: 非凡's vip.ffzy-plays.com and
      // super.ffzy-online6.com both HTTP 403): a 403 can be hotlink
      // protection rather than a region block, so a refused link is
      // retried with the Referers the source's own web player sends
      // (the vod's share page, then the CDN's own origin) and with
      // the player's default agent. The first header set that gets
      // a playlist is the one the player uses.
      final String? sharePage = _sharePageFor(groups, episodeNumber,
          isMovie: anime.isMovie);
      for (final ({String url, String label}) c in candidates) {
        if (!done.add(c.url)) continue;
        if (done.length > 8) break;
        String? why;
        for (final Map<String, String> h
            in headerVariants(c.url, sharePage: sharePage)) {
          why = await _probe(c.url, h);
          if (why == null) {
            return ResolvedStream(
              url: c.url,
              label: '$name ${vod.name} ${ep.label} $langTag',
              source: name,
              headers: h,
            );
          }
          if (why != 'HTTP 403') break;
        }
        tried.add('${Uri.tryParse(c.url)?.host ?? c.url}: $why');
      }
      final bool allGone =
          tried.isNotEmpty && tried.every((String t) => t.endsWith('HTTP 404'));
      final bool allRefused =
          tried.isNotEmpty && tried.every((String t) => t.endsWith('HTTP 403'));
      lastError = allGone
          ? '$name lists "${vod.name}" ${ep.label}, but the video file '
              'has been removed from its hosts (HTTP 404). Try another '
              'source.'
          : allRefused
              ? '$name found "${vod.name}" ${ep.label}, but its video '
                  'hosts refuse your connection (HTTP 403: '
                  '${tried.map((String t) => t.split(':').first).take(3).join(', ')}). '
                  'This library likely blocks your region; a VPN to Asia '
                  'or another source may work.'
              : '$name found "${vod.name}" ${ep.label}, but its video '
                  'host did not answer from your network '
                  '(${tried.take(3).join('; ')}).';
      return null;
    } catch (e) {
      lastError ??= '$name failed: $e';
      return null;
    }
  }

  /// Null when [url] answers with an HLS playlist (or a video
  /// file), else a short reason ("HTTP 404", "no answer").
  Future<String?> _probe(String url, Map<String, String> headers) async {
    try {
      final http.Request req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(headers)
        ..headers['Range'] = 'bytes=0-4095';
      final http.StreamedResponse resp =
          await _client.send(req).timeout(const Duration(seconds: 6));
      final List<int> head = <int>[];
      await for (final List<int> chunk
          in resp.stream.timeout(const Duration(seconds: 6))) {
        head.addAll(chunk);
        if (head.length >= 512) break;
      }
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        return 'HTTP ${resp.statusCode}';
      }
      final String text = utf8.decode(head, allowMalformed: true).trimLeft();
      if (url.toLowerCase().split('?').first.endsWith('.mp4')) return null;
      if (text.startsWith('#EXTM3U')) return null;
      return 'not a playlist';
    } on TimeoutException {
      return 'timed out';
    } catch (e) {
      final String m = '$e';
      return m.length > 60 ? m.substring(0, 60) : m;
    }
  }

  /// The share-page (web player) URL for [episodeNumber] from the
  /// vod's non-direct play group, if it has one.
  static String? _sharePageFor(
    List<MacCmsPlayGroup> groups,
    int episodeNumber, {
    bool isMovie = false,
  }) {
    for (final MacCmsPlayGroup g in groups) {
      if (g.isDirect) continue;
      final MacCmsEpisode? e =
          pickEpisode(g.episodes, episodeNumber, isMovie: isMovie);
      if (e != null) return e.url;
    }
    return null;
  }

  /// Header sets to try on a link, in order: Safari agent; with the
  /// share page as Referer; with the CDN origin as Referer (+Origin);
  /// the player's own default agent. Pure, unit-tested.
  static List<Map<String, String>> headerVariants(
    String url, {
    String? sharePage,
  }) {
    final Uri? u = Uri.tryParse(url);
    final String origin =
        u == null || u.host.isEmpty ? '' : '${u.scheme}://${u.host}';
    return <Map<String, String>>[
      <String, String>{'User-Agent': _ua},
      if (sharePage != null && sharePage.isNotEmpty)
        <String, String>{'User-Agent': _ua, 'Referer': sharePage},
      if (origin.isNotEmpty)
        <String, String>{
          'User-Agent': _ua,
          'Referer': '$origin/',
          'Origin': origin,
        },
      <String, String>{'User-Agent': 'Lavf/61.7.100'},
    ];
  }

  /// Hosts of the direct m3u8 links in [vods], newest upload first
  /// (MacCMS CDN paths start with the upload date, /20260628/…).
  /// Pure, unit-tested.
  static Set<String> currentHosts(List<MacCmsVod> vods) {
    final Map<String, String> newest = <String, String>{};
    final RegExp link = RegExp(r'https?://([^/\s#$]+)/(\d{8})/[^#$\s]*\.m3u8');
    for (final MacCmsVod v in vods) {
      for (final RegExpMatch m in link.allMatches(v.playUrl)) {
        final String host = m.group(1)!.toLowerCase();
        final String date = m.group(2)!;
        if ((newest[host] ?? '').compareTo(date) < 0) newest[host] = date;
      }
    }
    final List<String> sorted = newest.keys.toList()
      ..sort((String a, String b) => newest[b]!.compareTo(newest[a]!));
    return sorted.take(4).toSet();
  }

  /// [url] with its host replaced by [host]; null when unchanged or
  /// not a URL. Pure.
  static String? swapHost(String url, String host) {
    final Uri? u = Uri.tryParse(url);
    if (u == null || u.host.isEmpty || u.host.toLowerCase() == host) {
      return null;
    }
    return u.replace(host: host).toString();
  }

  // ------------------------------------------------------------ search

  Future<List<String>> _queries(Anime anime) async {
    final List<String> out = <String>[];
    void add(String? s) {
      final String t = (s ?? '').trim();
      if (t.isNotEmpty && !out.contains(t)) out.add(t);
    }

    List<String> identityTitles = <String>[];
    try {
      final int? id = anime.anilistId ??
          (await _anilist.resolveIdDetailed(anime.title)).id;
      if (id != null) {
        identityTitles =
            (await _anilist.mediaIdentity(id))?.titles ?? <String>[];
      }
    } catch (_) {
      identityTitles = <String>[];
    }
    // romaji, english, native — native is last when present.
    final String? native = identityTitles
        .where(ChineseTitleLookup.hasHan)
        .firstOrNull;
    final String? cn = await _titles.chineseTitle(
      native: native,
      fallback: anime.romajiTitle ?? anime.title,
    );
    add(cn);
    // A Bangumi title with a season suffix: also try the bare name
    // (some sites list seasons as one entry).
    if (cn != null) add(stripSeason(cn));
    for (final String s in anime.synonyms) {
      if (ChineseTitleLookup.isLikelyChinese(s)) add(s);
    }
    add(native);
    add(anime.title);
    for (final String t in identityTitles) {
      add(t);
    }
    return out;
  }

  Future<List<MacCmsVod>> _search(String keyword) async {
    final String url = MacCmsUrls.withQuery(apiBase, <String, String>{
      'ac': 'detail',
      'wd': keyword,
    });
    final http.Response resp = await _client
        .get(Uri.parse(url), headers: <String, String>{'User-Agent': _ua})
        .timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      lastError = '$name search returned HTTP ${resp.statusCode}.';
      return <MacCmsVod>[];
    }
    return parseList(utf8.decode(resp.bodyBytes, allowMalformed: true));
  }

  Future<MacCmsVod?> _detail(String id) async {
    final String url = MacCmsUrls.withQuery(apiBase, <String, String>{
      'ac': 'detail',
      'ids': id,
    });
    final http.Response resp = await _client
        .get(Uri.parse(url), headers: <String, String>{'User-Agent': _ua})
        .timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) return null;
    final List<MacCmsVod> list =
        parseList(utf8.decode(resp.bodyBytes, allowMalformed: true));
    return list.isEmpty ? null : list.first;
  }

  // ------------------------------------------------------------ parsing

  /// Parse a MacCMS `{list: [...]}` response. Pure, unit-tested.
  static List<MacCmsVod> parseList(String body) {
    try {
      final dynamic j = jsonDecode(body);
      if (j is! Map) return <MacCmsVod>[];
      final dynamic list = j['list'];
      if (list is! List) return <MacCmsVod>[];
      return list
          .whereType<Map<dynamic, dynamic>>()
          .map((Map<dynamic, dynamic> m) => MacCmsVod(
                id: '${m['vod_id'] ?? ''}',
                name: '${m['vod_name'] ?? ''}'.trim(),
                typeName: '${m['type_name'] ?? ''}',
                remarks: '${m['vod_remarks'] ?? ''}',
                lang: '${m['vod_lang'] ?? ''}',
                playFrom: '${m['vod_play_from'] ?? ''}',
                playUrl: '${m['vod_play_url'] ?? ''}',
              ))
          .where((MacCmsVod v) => v.name.isNotEmpty)
          .toList();
    } catch (_) {
      return <MacCmsVod>[];
    }
  }

  /// Split `vod_play_from` / `vod_play_url` into groups. Pure.
  static List<MacCmsPlayGroup> parsePlayGroups(String from, String urls) {
    final List<String> names = from.split(r'$$$');
    final List<String> blocks = urls.split(r'$$$');
    final List<MacCmsPlayGroup> out = <MacCmsPlayGroup>[];
    for (int i = 0; i < blocks.length; i++) {
      final List<MacCmsEpisode> eps = <MacCmsEpisode>[];
      for (final String raw in blocks[i].split('#')) {
        final String item = raw.trim();
        if (item.isEmpty) continue;
        final int cut = item.indexOf(r'$');
        final String label = cut >= 0 ? item.substring(0, cut).trim() : '';
        final String url = (cut >= 0 ? item.substring(cut + 1) : item).trim();
        if (!url.startsWith('http')) continue;
        eps.add(MacCmsEpisode(label: label, url: url));
      }
      if (eps.isEmpty) continue;
      out.add(MacCmsPlayGroup(
        from: i < names.length ? names[i].trim() : 'group$i',
        episodes: eps,
      ));
    }
    return out;
  }

  /// The group to play from: [preferFrom] when present, else the
  /// first group whose links are direct m3u8/mp4 (share-page
  /// groups such as `xxyun` link to HTML players that cannot play).
  static MacCmsPlayGroup? pickGroup(
    List<MacCmsPlayGroup> groups, {
    String? preferFrom,
  }) {
    if (groups.isEmpty) return null;
    if (preferFrom != null && preferFrom.isNotEmpty) {
      for (final MacCmsPlayGroup g in groups) {
        if (g.from.toLowerCase() == preferFrom.toLowerCase() && g.isDirect) {
          return g;
        }
      }
    }
    for (final MacCmsPlayGroup g in groups) {
      if (g.isDirect) return g;
    }
    return null;
  }

  /// Episode [number] from a group. Labels are 第01集 / 01 / EP01 /
  /// 第1话 / 第01集上; fall back to list position when labels carry
  /// no numbers. Movies (or single-entry lists) play the only entry.
  static MacCmsEpisode? pickEpisode(
    List<MacCmsEpisode> eps,
    int number, {
    bool isMovie = false,
  }) {
    if (eps.isEmpty) return null;
    if (eps.length == 1 && (isMovie || number == 1)) return eps.first;
    for (final MacCmsEpisode e in eps) {
      if (e.number == number) return e;
    }
    final bool anyNumbered = eps.any((MacCmsEpisode e) => e.number != null);
    if (!anyNumbered && number >= 1 && number <= eps.length) {
      return eps[number - 1];
    }
    return null;
  }

  /// How well [v] matches the searched [query] (0..~140).
  static int scoreMatch(MacCmsVod v, String query, {bool wantDub = false}) {
    final String a = normalize(v.name);
    final String b = normalize(query);
    if (a.isEmpty || b.isEmpty) return 0;
    int score;
    if (a == b) {
      score = 100;
    } else if (normalize(stripSeason(v.name)) == normalize(stripSeason(query)) &&
        seasonOf(v.name) == seasonOf(query)) {
      score = 95;
    } else if (b.length >= 2 && (a.startsWith(b) || b.startsWith(a))) {
      score = 70;
    } else if (b.length >= 3 && (a.contains(b) || b.contains(a))) {
      score = 55;
    } else {
      return 0;
    }
    if (seasonOf(v.name) != seasonOf(query)) score -= 40;
    final String type = v.typeName;
    if (type.contains('动漫') || type.contains('动画') || type.contains('番')) {
      score += 10;
    } else if (type.contains('剧') && !type.contains('动')) {
      score -= 20;
    }
    final bool dubName = _isDubName(v.name) ||
        v.lang.contains('国语') ||
        v.lang.contains('粤语');
    if (wantDub && dubName) score += 30;
    if (!wantDub && dubName) score -= 30;
    if (v.remarks.contains('预告')) score -= 50;
    // Resource APIs list "[电影解说]" commentary/recap videos under
    // the same title (type 电影解说); they are not the anime.
    if (type.contains('解说') || v.name.contains('解说')) score -= 80;
    return score;
  }

  static bool _isDubName(String s) =>
      s.contains('国语') || s.contains('粤语') || s.contains('普通话');

  /// Lower-case, drop spaces/punctuation and dub/sub tags.
  static String normalize(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[（(][^）)]*[）)]'), '')
      .replaceAll(RegExp(r'国语版?|粤语版?|日语版?|中字|普通话'), '')
      .replaceAll(
        RegExp(r'[\s·・:：!！?？,，.。~～\-_—《》「」『』【】\[\]"“”' "'" r']'),
        '',
      );

  static const Map<String, int> _cnDigits = <String, int>{
    '一': 1, '二': 2, '三': 3, '四': 4, '五': 5,
    '六': 6, '七': 7, '八': 8, '九': 9, '十': 10,
  };

  /// Season number in a Chinese/English title (第二季, 第2季,
  /// Season 2, S2); 1 when none.
  static int seasonOf(String s) {
    final RegExpMatch? m =
        RegExp(r'第\s*([0-9一二三四五六七八九十]+)\s*[季期部]').firstMatch(s);
    if (m != null) {
      final String g = m.group(1)!;
      final int? n = int.tryParse(g);
      if (n != null) return n;
      if (g.length == 2 && g.startsWith('十')) return 10 + (_cnDigits[g[1]] ?? 0);
      return _cnDigits[g] ?? 1;
    }
    final RegExpMatch? e =
        RegExp(r'(?:season\s*|\bs)(\d{1,2})\b', caseSensitive: false)
            .firstMatch(s);
    if (e != null) return int.parse(e.group(1)!);
    return 1;
  }

  static String stripSeason(String s) => s
      .replaceAll(RegExp(r'第\s*[0-9一二三四五六七八九十]+\s*[季期部]'), '')
      .replaceAll(RegExp(r'season\s*\d+', caseSensitive: false), '')
      .trim();
}

class MacCmsVod {
  const MacCmsVod({
    required this.id,
    required this.name,
    this.typeName = '',
    this.remarks = '',
    this.lang = '',
    this.playFrom = '',
    this.playUrl = '',
  });

  final String id;
  final String name;
  final String typeName;
  final String remarks;
  final String lang;
  final String playFrom;
  final String playUrl;
}

class MacCmsPlayGroup {
  const MacCmsPlayGroup({required this.from, required this.episodes});

  final String from;
  final List<MacCmsEpisode> episodes;

  /// Direct media links (playable by the player), not share pages.
  bool get isDirect {
    final int direct = episodes.where((MacCmsEpisode e) {
      final String u = e.url.toLowerCase().split('?').first;
      return u.endsWith('.m3u8') || u.endsWith('.mp4');
    }).length;
    return direct * 2 >= episodes.length && direct > 0;
  }
}

class MacCmsEpisode {
  const MacCmsEpisode({required this.label, required this.url});

  final String label;
  final String url;

  /// Episode number parsed from the label, null when it has none.
  int? get number {
    final RegExpMatch? m = RegExp(r'(\d{1,4})').firstMatch(label);
    return m == null ? null : int.tryParse(m.group(1)!);
  }
}

/// Chinese title lookup via Bangumi (bgm.tv) — the community anime
/// database every Chinese site's names follow. Cached in memory.
class ChineseTitleLookup {
  ChineseTitleLookup({http.Client? client})
      : _client = client ?? http.Client();

  final http.Client _client;
  final Map<String, String?> _cache = <String, String?>{};

  static bool hasHan(String s) => RegExp(r'[一-鿿]').hasMatch(s);
  static bool hasKana(String s) => RegExp(r'[぀-ヿ]').hasMatch(s);

  /// Han characters and no kana: probably Chinese, not Japanese.
  static bool isLikelyChinese(String s) => hasHan(s) && !hasKana(s);

  /// `name_cn` for the anime whose Japanese title is [native]
  /// (falls back to searching [fallback]). Null when Bangumi has
  /// nothing or cannot be reached.
  Future<String?> chineseTitle({String? native, String? fallback}) async {
    final String key = native ?? fallback ?? '';
    if (key.isEmpty) return null;
    if (_cache.containsKey(key)) return _cache[key];
    String? found;
    for (final String q in <String?>[native, fallback]
        .whereType<String>()
        .where((String s) => s.trim().isNotEmpty)) {
      found = await _search(q);
      if (found != null) break;
    }
    _cache[key] = found;
    return found;
  }

  Future<String?> _search(String q) async {
    try {
      final Uri uri = Uri.parse(
        'https://api.bgm.tv/search/subject/${Uri.encodeComponent(q)}'
        '?type=2&responseGroup=small&max_results=5',
      );
      final http.Response resp = await _client
          .get(uri, headers: <String, String>{'User-Agent': 'AniBee/2.5'})
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      return pickChineseName(
        utf8.decode(resp.bodyBytes, allowMalformed: true),
        q,
      );
    } catch (_) {
      return null;
    }
  }

  /// From a Bangumi search response, the `name_cn` of the entry
  /// whose `name` equals [query] (else the first with a name_cn).
  static String? pickChineseName(String body, String query) {
    try {
      final dynamic j = jsonDecode(body);
      if (j is! Map || j['list'] is! List) return null;
      final List<Map<dynamic, dynamic>> list =
          (j['list'] as List<dynamic>).whereType<Map<dynamic, dynamic>>().toList();
      String? first;
      for (final Map<dynamic, dynamic> m in list) {
        final String cn = '${m['name_cn'] ?? ''}'.trim();
        if (cn.isEmpty) continue;
        first ??= cn;
        if ('${m['name'] ?? ''}'.trim() == query.trim()) return cn;
      }
      return first;
    } catch (_) {
      return null;
    }
  }
}
