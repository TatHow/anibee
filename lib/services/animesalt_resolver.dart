import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import '../models.dart';
import 'anilist_service.dart';
import 'miruro_resolver.dart';

/// AnimeSalt (animesalt.cx) — real on-device resolver (0.2.32,
/// search fixed 0.2.34).
///
/// Hindi/Tamil/Telugu-dubbed anime + movies (WordPress +
/// Torofilm theme, same family as WatchAnimeWorld). The
/// TojiX AnimeSalt v4 plugin is the reference implementation
/// (phone-confirmed) — this is a Dart port of its chain.
///
/// SEARCH (0.2.34 — the S1-only + wrong-title fix): the site
/// lists each show ONCE under its plain title, all seasons
/// on one `/series/<slug>/` page; the season is picked via
/// admin-ajax, never via search. A season-suffixed AniList
/// title ("Tokyo Ghoul √A", "My Hero Academia 2", "Boku no
/// Hero Academia 2nd Season") therefore matches NOTHING on
/// the site — S2+ could never play — and the native-title
/// query once returned the unrelated Attack on Titan page,
/// which the old `hits.first` fallback trusted blindly, so
/// Tokyo Ghoul played Attack on Titan. The search now tries
/// each title's base variants for season 2+ (text before
/// ':', text before '√', season/part/cour suffix removed,
/// trailing bare number removed) and accepts a hit ONLY on
/// an exact normalized title match — never contains, never
/// first. A title that matches nothing fails honestly.
///
/// Server 2 (Plyr/Abyss) is PER-EPISODE on the site: most
/// episodes carry it, but e.g. every Tokyo Ghoul S1/S2
/// episode page (live 2026-12-03) has only Server 1, so
/// those resolve honestly to "no Hindi audio — try another
/// server" instead of playing the wrong show. Tokyo Ghoul
/// S3 DOES carry Server 2.
///
/// Chain (verified live from the VM, 2026-12-02):
///   `GET /?s={query}` (server-rendered) -> `article.post`
///   with `a.lnk-blk[href]` + `h2.entry-title` -> series
///   `/series/<slug>/` or movie `/movies/<slug>/`
///   -> series page: `data-post="{id}"` + `data-season="N"`
///   list; the episodes for the wanted season come from
///   `POST /wp-admin/admin-ajax.php` (form
///   `action=action_select_season&season={N}&post={id}`,
///   Referer = series URL) -> `article.episodes` with
///   `/episode/<slug>-<season>x<ep>/` links
///   -> episode/movie page: Server 2 iframe
///   `#options-1 iframe[data-src]` =
///   `/wp-content/themes/torofilm/public/plyr/player.php
///   ?data={b64 JSON}` — the data param is URL-encoded, so
///   URL-decode FIRST (with the "+" -> "%2B" guard) then
///   base64-decode -> `[{"language":"Hindi","link":
///   "https://player.abyssplayer.com/{id}"}, ...]`
///   -> the abyssplayer link: fetch the JWPlayer page, find
///   the long base64 blob whose decode contains `"media"`,
///   `POST https://enc-dec.app/api/dec-abyss` with
///   `{"text":"<full blob>"}` -> direct .mp4 URLs per quality
///   (360p/720p/1080p). Sending just the URL or just the
///   "media" string returns HTTP 500 — the FULL blob is what
///   works.
///
/// AUDIO RULE (user order, 2026-12-02): Sub = original
/// language, Dub = Hindi language. The Plyr blob lists one
/// entry per audio language; the resolver picks the entry
/// whose language is "Japanese" for Sub and "Hindi" for Dub.
/// Verified live on Demon Slayer 1x1 (Hindi / English /
/// Japanese) and Jujutsu Kaisen 1x1 (Hindi / Tamil / Telugu /
/// English / Japanese) — both carry Japanese AND Hindi, and
/// the abyssplayer page titles confirm the audio:
/// `…-jpn.mp4` for the Japanese link, `…-hin.mp4` for the
/// Hindi link. If the wanted language is absent, resolve
/// FAILS honestly — it never silently plays another
/// language.
///
/// Server 1 (FirePlayer/VPlayer embed, #options-0) is NOT
/// used: its audio language is labelled nowhere on the page
/// and its signed HLS master 403s from this VM, so its
/// language cannot be verified — using it for Sub or Dub
/// would be a guess. The dec-abyss .mp4 URLs are IP-bound
/// too (they 403 from this VM — same as the plugin's note),
/// so the phone is the proof for actual playback; the VM
/// proves the decode returns real .mp4 URLs.
///
/// No subtitle tracks: the abyssplayer page carries no
/// .vtt/.srt/caption tracks (verified live), so Sub plays
/// Japanese audio with no subtitles from this source — same
/// as the phone-confirmed plugin, which returns video only.
class AnimeSaltResolver {
  AnimeSaltResolver({
    http.Client? client,
    AniListService? anilist,
  })  : _client = client ?? http.Client(),
        _anilist = anilist ?? AniListService();

  final http.Client _client;
  final AniListService _anilist;

  static const String defaultBase = 'https://animesalt.cx';

  /// Site address. Defaults to [defaultBase]; the Sources screen can
  /// point it at a new domain (manual override or a recommended
  /// mirror) while the app runs — no rebuild needed.
  String get baseUrl => _base;
  set baseUrl(String? value) {
    final String v = (value ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    _base = v.isEmpty ? defaultBase : v;
  }

  String _base = defaultBase;
  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  String? lastError;

  /// Resolve a playable stream for [anime] episode [episodeNumber].
  /// [subDub] is 'Sub' (Japanese audio) or 'Dub' (Hindi audio).
  /// Returns null when nothing resolved.
  Future<ResolvedStream?> resolve({
    required Anime anime,
    required int episodeNumber,
    required String subDub,
  }) async {
    lastError = null;
    try {
      final bool wantsDub = subDub == 'Dub';
      // The language the user asked for, by the site's own
      // Plyr label. Never substituted — see the class doc.
      final String wantLanguage = wantsDub ? 'Hindi' : 'Japanese';
      final String? pageUrl = await _pageUrl(anime, episodeNumber);
      if (pageUrl == null) {
        lastError = 'Could not find "${anime.title}" on AnimeSalt.';
        return null;
      }
      final ResolvedStream? stream = await _resolveFromPage(
        pageUrl: pageUrl,
        wantLanguage: wantLanguage,
        subDub: subDub,
      );
      if (stream != null) return stream;
      // lastError is set by _resolveFromPage when it knows why.
      lastError ??= 'AnimeSalt could not play episode $episodeNumber.';
      return null;
    } catch (e) {
      lastError ??= 'AnimeSalt failed: $e';
      return null;
    }
  }

  // ------------------------------------------------------------ pages

  /// The episode page (series) or movie page for this title +
  /// episode. Movies resolve straight from their own page;
  /// series go through the season's episode list.
  Future<String?> _pageUrl(Anime anime, int episodeNumber) async {
    final String? seriesUrl = await _searchSeriesUrl(anime);
    if (seriesUrl == null) return null;
    if (seriesUrl.contains('/movies/')) return seriesUrl;
    if (!seriesUrl.contains('/series/')) return null;
    final int season = _seasonNumber(anime);
    return _episodeUrl(seriesUrl, season, episodeNumber);
  }

  /// Search variants for a title on this site (0.2.34).
  ///
  /// animesalt.cx lists each show ONCE under its plain title —
  /// every season lives on the same `/series/<slug>/` page and
  /// the season is picked via admin-ajax. A season-suffixed
  /// AniList title ("Tokyo Ghoul √A", "My Hero Academia 2",
  /// "Boku no Hero Academia 2nd Season") therefore matches
  /// NOTHING on the site: S2+ could never play (0.2.34 phone
  /// report), and the native-title query once returned the
  /// unrelated Attack on Titan page, which the old
  /// `hits.first` fallback trusted blindly — Tokyo Ghoul
  /// played Attack on Titan.
  ///
  /// For season 1 the title is used as-is (today's proven
  /// behaviour). For season 2+, each title also yields base
  /// variants — the text before the first ':', the text
  /// before '√', the title with a season/part/cour suffix
  /// removed, and the title with a trailing bare number
  /// removed — tried after the full title. The site search
  /// is strict (a suffixed query returns zero hits), so the
  /// plain base title is what finds the series page; the
  /// season itself travels via admin-ajax, never the search.
  /// Pure — unit-tested.
  static List<String> baseTitleVariants(String title, int season) {
    final List<String> out = <String>[];
    void add(String v) {
      final String t = _stripParens(v).trim();
      if (t.isNotEmpty && !out.contains(t)) out.add(t);
    }

    add(title);
    if (season <= 1) return out;
    // "Demon Slayer: Kimetsu no Yaiba Entertainment District Arc"
    // -> "Demon Slayer"; "Tokyo Ghoul: Root A" -> "Tokyo Ghoul".
    final int colon = title.indexOf(':');
    if (colon > 0) add(title.substring(0, colon));
    // "Tokyo Ghoul √A" -> "Tokyo Ghoul" (also the no-space
    // native form "トーキョーグール√A").
    final int root = title.indexOf('√');
    if (root > 0) add(title.substring(0, root));
    // "Boku no Hero Academia 2nd Season" -> "Boku no Hero
    // Academia"; "Attack on Titan Season 2" -> "Attack on Titan";
    // "X Part 2" / "X Cour 1" likewise.
    add(
      title.replaceAll(
        RegExp(
          r'\s+(?:season\s*\d+|\d+(?:st|nd|rd|th)\s+season|part\s*\d+|cour\s*\d+)$',
          caseSensitive: false,
        ),
        '',
      ),
    );
    // "My Hero Academia 2" -> "My Hero Academia".
    add(title.replaceAll(RegExp(r'\s+\d+$'), ''));
    return out;
  }

  /// Season number for [anime]: the selected season's chain
  /// position (0.2.30) first, then a "Season N" / "Part N"
  /// parse of the title, else 1.
  static int _seasonNumber(Anime anime) {
    final int? chain = anime.seasonNumber;
    if (chain != null && chain > 0) return chain;
    final RegExpMatch? m = RegExp(
      r'(?:season|saison|part|cour)\s*(\d+)',
      caseSensitive: false,
    ).firstMatch(anime.title);
    if (m != null) return int.parse(m.group(1)!);
    return 1;
  }

  /// The episode URL for [season] x [episodeNumber] on a series
  /// page: the season's episodes come from admin-ajax (the
  /// series page HTML only reliably carries one season). Falls
  /// back to the series page HTML itself when ajax fails.
  Future<String?> _episodeUrl(
    String seriesUrl,
    int season,
    int episodeNumber,
  ) async {
    String? seriesHtml;
    try {
      final http.Response resp = await _client
          .get(Uri.parse(seriesUrl), headers: _pageHeaders('$_base/'))
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode == 200) seriesHtml = resp.body;
    } catch (_) {
      seriesHtml = null;
    }
    if (seriesHtml == null) return null;
    final AnimeSaltSeriesMeta meta = parseSeriesMeta(seriesHtml);
    if (meta.postId != null) {
      final List<AnimeSaltEpisode> eps = await _seasonEpisodes(
        seriesUrl: seriesUrl,
        postId: meta.postId!,
        season: season,
      );
      for (final AnimeSaltEpisode ep in eps) {
        // Match the season AND the episode: the ajax list is
        // per-season, but a stale/wrong-season response must
        // never hand back another season's episode (same
        // episode number, wrong season).
        if (ep.season == season && ep.episode == episodeNumber) {
          return ep.url;
        }
      }
      // The ajax list came back but has no such episode —
      // fall through to the page HTML before giving up.
    }
    for (final AnimeSaltEpisode ep in parseEpisodeBlocks(seriesHtml, base: _base)) {
      if (ep.season == season && ep.episode == episodeNumber) {
        return ep.url;
      }
    }
    return null;
  }

  /// Episodes of one season via the theme's admin-ajax
  /// endpoint. Pure HTML in, parsed episode blocks out.
  Future<List<AnimeSaltEpisode>> _seasonEpisodes({
    required String seriesUrl,
    required String postId,
    required int season,
  }) async {
    try {
      final http.Response resp = await _client
          .post(
            Uri.parse('$_base/wp-admin/admin-ajax.php'),
            headers: <String, String>{
              'User-Agent': _ua,
              'X-Requested-With': 'XMLHttpRequest',
              'Referer': seriesUrl,
            },
            body: <String, String>{
              'action': 'action_select_season',
              'season': season.toString(),
              'post': postId,
            },
          )
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) return <AnimeSaltEpisode>[];
      return parseEpisodeBlocks(resp.body, base: _base);
    } catch (_) {
      return <AnimeSaltEpisode>[];
    }
  }

  // ------------------------------------------------------------ search

  /// Search each title variant (AniList romaji / english /
  /// native, then the catalogue title) and return the
  /// best-matching series/movie URL.
  Future<String?> _searchSeriesUrl(Anime anime) async {
    final int season = _seasonNumber(anime);
    final List<String> queries = <String>[];
    try {
      final int? anilistId =
          anime.anilistId ??
          (await _anilist.resolveIdDetailed(anime.title)).id;
      final AnilistIdentity? identity = anilistId == null
          ? null
          : await _anilist.mediaIdentity(anilistId);
      for (final String t in <String>[
        ...?identity?.titles,
        anime.title,
      ]) {
        if (t.trim().isNotEmpty && !queries.contains(t)) queries.add(t);
      }
    } catch (_) {
      if (queries.isEmpty) queries.add(anime.title);
    }
    for (final String q in queries) {
      final String? url = await _searchOnce(q, season);
      if (url != null) return url;
    }
    return null;
  }

  /// One search attempt (0.2.34): tries the title's base
  /// variants in order and accepts a hit ONLY when the
  /// site's title equals the queried variant (normalized).
  /// No contains-match, no `hits.first` fallback — the site
  /// search returns unrelated hits for season-suffixed and
  /// native titles (Tokyo Ghoul √A's native query returned
  /// Attack on Titan), and trusting one plays the wrong
  /// show. A title that matches nothing returns null, so
  /// the caller falls through to the next query instead.
  Future<String?> _searchOnce(String query, int season) async {
    try {
      for (final String variant in baseTitleVariants(query, season)) {
        final http.Response resp = await _client
            .get(
              Uri.parse(
                '$_base/?s=${Uri.encodeQueryComponent(variant.trim())}',
              ),
              headers: _pageHeaders(null),
            )
            .timeout(const Duration(seconds: 12));
        if (resp.statusCode != 200) continue;
        final List<AnimeSaltHit> hits = parseSearchResults(resp.body, base: _base);
        final String normVariant = normalizeTitle(_stripParens(variant));
        for (final AnimeSaltHit hit in hits) {
          if (normalizeTitle(_stripParens(hit.title)) == normVariant) {
            return hit.href;
          }
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Parse a `/?s=` (or archive) results page. Pure —
  /// unit-tested against the recorded response. Torofilm
  /// listing: `article.post` with `h2.entry-title` and the
  /// detail link `a.lnk-blk[href]`; the URL decides the type
  /// (`/series/` vs `/movies/`).
  static List<AnimeSaltHit> parseSearchResults(
    String html, {
    String base = defaultBase,
  }) {
    final dom.Document doc = html_parser.parse(html);
    final List<AnimeSaltHit> out = <AnimeSaltHit>[];
    final Set<String> seen = <String>{};
    for (final dom.Element article in doc.querySelectorAll('article.post')) {
      final dom.Element? link = article.querySelector('a.lnk-blk[href]') ??
          article.querySelector('a[href*="/series/"]') ??
          article.querySelector('a[href*="/movies/"]');
      if (link == null) continue;
      final String href = link.attributes['href']?.trim() ?? '';
      if (href.isEmpty || href.contains('/page/')) continue;
      final String url = _fixUrl(href, base);
      if (!seen.add(url)) continue;
      final String title =
          article.querySelector('h2.entry-title')?.text.trim() ?? '';
      if (title.isEmpty) continue;
      out.add(AnimeSaltHit(title: _cleanTitle(title), href: url));
    }
    return out;
  }

  static String _stripParens(String s) =>
      s.replaceAll(RegExp(r'\s*\([^)]*\)'), '').trim();

  static String _cleanTitle(String raw) =>
      raw.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _fixUrl(String url, String base) {
    if (url.startsWith('http')) return url;
    if (url.startsWith('//')) return 'https:$url';
    if (url.startsWith('/')) return '$base$url';
    return '$base/$url';
  }

  // ------------------------------------------------------------ series

  /// The series page's post id + season list, from
  /// `data-post="N"` and `data-season="N"`. Pure —
  /// unit-tested against the recorded page.
  static AnimeSaltSeriesMeta parseSeriesMeta(String html) {
    final RegExpMatch? post =
        RegExp(r'data-post="(\d+)"').firstMatch(html);
    final List<int> seasons = RegExp(r'data-season="(\d+)"')
        .allMatches(html)
        .map((RegExpMatch m) => int.parse(m.group(1)!))
        .toSet()
        .toList()
      ..sort();
    return AnimeSaltSeriesMeta(
      postId: post?.group(1),
      seasons: seasons,
    );
  }

  /// Episode rows: `article.episodes` (or any `article.post`)
  /// with an `/episode/<slug>-<season>x<ep>/` link. Pure —
  /// unit-tested against the recorded series + ajax pages.
  static List<AnimeSaltEpisode> parseEpisodeBlocks(
    String html, {
    String base = defaultBase,
  }) {
    final dom.Document doc = html_parser.parse(html);
    final List<AnimeSaltEpisode> out = <AnimeSaltEpisode>[];
    final Set<String> seen = <String>{};
    for (final dom.Element article
        in doc.querySelectorAll('article.episodes, article.post')) {
      final dom.Element? link =
          article.querySelector('a[href*="/episode/"]');
      if (link == null) continue;
      final String href = link.attributes['href']?.trim() ?? '';
      if (href.isEmpty) continue;
      final String url = _fixUrl(href, base);
      if (!seen.add(url)) continue;
      final RegExpMatch? m =
          RegExp(r'/episode/[a-z0-9-]+-(\d+)x(\d+)/?$').firstMatch(url);
      if (m == null) continue;
      final int season = int.tryParse(m.group(1)!) ?? 1;
      final int ep = int.tryParse(m.group(2)!) ?? 0;
      if (ep == 0) continue;
      final String name =
          article.querySelector('h2.entry-title')?.text.trim() ?? '';
      out.add(
        AnimeSaltEpisode(
          url: url,
          season: season,
          episode: ep,
          name: name.isEmpty ? 'Episode $ep' : _cleanTitle(name),
        ),
      );
    }
    return out;
  }

  // ------------------------------------------------------------ stream

  /// Resolve the episode/movie page to a stream in
  /// [wantLanguage] ('Japanese' for Sub, 'Hindi' for Dub).
  /// Server 2 (Plyr/abyss) only — Server 1's language is
  /// unverifiable (see the class doc).
  Future<ResolvedStream?> _resolveFromPage({
    required String pageUrl,
    required String wantLanguage,
    required String subDub,
  }) async {
    final http.Response resp;
    try {
      resp = await _client
          .get(Uri.parse(pageUrl), headers: _pageHeaders(pageUrl))
          .timeout(const Duration(seconds: 12));
    } catch (_) {
      lastError = 'AnimeSalt could not open the episode page.';
      return null;
    }
    if (resp.statusCode != 200) {
      lastError = 'AnimeSalt could not open the episode page.';
      return null;
    }
    final List<AnimeSaltLangLink> langs = parsePlayerLinks(resp.body);
    final AnimeSaltLangLink? wanted = langs.firstWhereOrNull(
      (AnimeSaltLangLink l) =>
          l.language.toLowerCase() == wantLanguage.toLowerCase(),
    );
    if (wanted == null) {
      final String have = langs.isEmpty
          ? 'no languages'
          : langs.map((AnimeSaltLangLink l) => l.language).join(', ');
      lastError = 'AnimeSalt has no $wantLanguage audio for this '
          'episode (it carries: $have) — try another server.';
      return null;
    }
    if (wanted.link.startsWith('http')) {
      final String? direct = _directMediaUrl(wanted.link);
      if (direct != null) {
        return ResolvedStream(
          url: direct,
          label: 'AnimeSalt $wantLanguage 1080p',
          source: 'AnimeSalt',
          headers: <String, String>{
            'User-Agent': _ua,
            'Referer': pageUrl,
          },
        );
      }
      if (wanted.link.contains('abyssplayer.com')) {
        return _resolveAbyss(
          abyssUrl: wanted.link,
          language: wantLanguage,
          subDub: subDub,
        );
      }
    }
    lastError = 'AnimeSalt could not play this episode.';
    return null;
  }

  /// The Plyr language links from an episode/movie page.
  /// Pure — unit-tested against the recorded pages. The
  /// `data` param of the player.php iframe is URL-encoded
  /// base64 JSON: `[{"language":"Hindi","link":"…"}, …]`.
  static List<AnimeSaltLangLink> parsePlayerLinks(String html) {
    final dom.Document doc = html_parser.parse(html);
    final dom.Element? iframe = doc.querySelector(
          '#options-1 iframe[data-src]',
        ) ??
        doc.querySelector('iframe[data-src*="player.php"]') ??
        doc.querySelector('iframe[src*="player.php"]');
    final String? dataSrc = iframe?.attributes['data-src'] ??
        iframe?.attributes['src'];
    if (dataSrc == null || dataSrc.isEmpty) return <AnimeSaltLangLink>[];
    final String b64 = dataSrc.split('data=').last.split('&').first;
    if (b64.isEmpty) return <AnimeSaltLangLink>[];
    return decodePlayerData(b64);
  }

  /// Decode a Plyr `data` param: URL-decode FIRST (the "+"
  /// guard keeps a literal "+" in the base64 from becoming a
  /// space — URLDecoder treats "+" as a space in form
  /// encoding), then base64-decode the JSON. Pure —
  /// unit-tested (the raw param ends in "%3D%3D").
  static List<AnimeSaltLangLink> decodePlayerData(String b64) {
    try {
      final String json = utf8.decode(
        base64.decode(
          Uri.decodeComponent(b64.replaceAll('+', '%2B')),
        ),
      );
      final List<dynamic> list = jsonDecode(json) as List<dynamic>;
      final List<AnimeSaltLangLink> out = <AnimeSaltLangLink>[];
      for (final dynamic item in list) {
        if (item is! Map<String, dynamic>) continue;
        final String language =
            (item['language'] as String?)?.trim() ?? '';
        final String link = (item['link'] as String?)?.trim() ?? '';
        if (language.isEmpty || link.isEmpty) continue;
        out.add(AnimeSaltLangLink(language: language, link: link));
      }
      return out;
    } catch (_) {
      return <AnimeSaltLangLink>[];
    }
  }

  static String? _directMediaUrl(String url) {
    final String path = url.split('#').first.split('?').first;
    final String lower = path.toLowerCase();
    if (lower.endsWith('.m3u8') ||
        lower.endsWith('.mp4') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.mov')) {
      return url;
    }
    return null;
  }

  /// Resolve one abyssplayer link through the enc-dec.app
  /// dec-abyss API into direct .mp4 URLs per quality. The
  /// JWPlayer page carries one long base64 blob (JSON with
  /// slug, md5_id, user_id and an encrypted "media" field) —
  /// the FULL blob is POSTed as `{"text":"{blob}"}`. Sending
  /// just the URL or just the "media" string returns HTTP 500.
  Future<ResolvedStream?> _resolveAbyss({
    required String abyssUrl,
    required String language,
    required String subDub,
  }) async {
    try {
      final http.Response pageResp = await _client
          .get(Uri.parse(abyssUrl), headers: _pageHeaders(null))
          .timeout(const Duration(seconds: 15));
      if (pageResp.statusCode != 200) return null;
      final String? blob = extractAbyssBlob(pageResp.body);
      if (blob == null) return null;
      final http.Response res = await _client
          .post(
            Uri.parse('https://enc-dec.app/api/dec-abyss'),
            headers: <String, String>{
              'Content-Type': 'application/json',
              'User-Agent': _ua,
            },
            body: jsonEncode(<String, String>{'text': blob}),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return null;
      final Map<String, dynamic> json =
          jsonDecode(res.body) as Map<String, dynamic>;
      final Map<String, dynamic>? result =
          json['result'] as Map<String, dynamic>?;
      final List<dynamic>? sources =
          result?['sources'] as List<dynamic>?;
      if (sources == null || sources.isEmpty) return null;
      final List<AbyssSource> parsed = <AbyssSource>[];
      final Set<String> seenUrls = <String>{};
      for (final dynamic s in sources) {
        if (s is! Map<String, dynamic>) continue;
        final String url = (s['url'] as String?)?.trim() ?? '';
        if (url.isEmpty || !seenUrls.add(url)) continue;
        parsed.add(
          AbyssSource(
            url: url,
            quality: (s['type'] as String?)?.trim() ?? '',
          ),
        );
      }
      if (parsed.isEmpty) return null;
      parsed.sort(
        (AbyssSource a, AbyssSource b) =>
            _qualityRank(b.quality).compareTo(_qualityRank(a.quality)),
      );
      final AbyssSource best = parsed.first;
      return ResolvedStream(
        url: best.url,
        label: 'AnimeSalt $language ${best.quality.isEmpty ? '1080p' : best.quality}',
        source: 'AnimeSalt',
        // The decoded .mp4 URLs are IP-bound — the player
        // fetches from the same IP that decoded them (the
        // phone), with the abyssplayer page as Referer.
        headers: <String, String>{
          'User-Agent': _ua,
          'Referer': abyssUrl,
        },
        variants: parsed
            .skip(1)
            .map(
              (AbyssSource s) => StreamVariant(
                url: s.url,
                qualityLabel:
                    s.quality.isEmpty ? 'Unknown' : s.quality,
              ),
            )
            .toList(),
      );
    } catch (_) {
      return null;
    }
  }

  /// The long base64 blob on a JWPlayer page whose decode
  /// contains `"media"`. Pure — unit-tested against the
  /// recorded abyssplayer page.
  static String? extractAbyssBlob(String html) {
    final RegExp re = RegExp(r'''["'][A-Za-z0-9+/=]{200,}["']''');
    for (final RegExpMatch m in re.allMatches(html)) {
      final String candidate = m.group(0)!.replaceAll('"', '').replaceAll("'", '');
      try {
        final String decoded = utf8.decode(
          base64.decode(candidate),
          allowMalformed: true,
        );
        if (decoded.contains('"media"')) return candidate;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  static int _qualityRank(String quality) {
    final RegExpMatch? m = RegExp(r'(\d+)').firstMatch(quality);
    return m == null ? 0 : int.tryParse(m.group(1)!) ?? 0;
  }

  Map<String, String> _pageHeaders(String? referer) {
    final Map<String, String> headers = <String, String>{
      'User-Agent': _ua,
      'Accept':
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    };
    if (referer != null) headers['Referer'] = referer;
    return headers;
  }
}

extension _FirstWhereOrNull<T> on List<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final T item in this) {
      if (test(item)) return item;
    }
    return null;
  }
}

class AnimeSaltHit {
  const AnimeSaltHit({required this.title, required this.href});

  final String title;
  final String href;
}

class AnimeSaltSeriesMeta {
  const AnimeSaltSeriesMeta({this.postId, this.seasons = const <int>[]});

  final String? postId;
  final List<int> seasons;
}

class AnimeSaltEpisode {
  const AnimeSaltEpisode({
    required this.url,
    required this.season,
    required this.episode,
    required this.name,
  });

  final String url;
  final int season;
  final int episode;
  final String name;
}

class AnimeSaltLangLink {
  const AnimeSaltLangLink({required this.language, required this.link});

  final String language;
  final String link;
}

class AbyssSource {
  const AbyssSource({required this.url, required this.quality});

  final String url;

  /// e.g. "1080p" / "720p" / "480p".
  final String quality;
}
