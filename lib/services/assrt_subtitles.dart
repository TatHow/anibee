import 'dart:convert';

import 'package:http/http.dart' as http;

import '../player/chinese_subtitles.dart';
import 'miruro_resolver.dart' show SubtitleInfo;

/// Chinese subtitles from assrt.net (射手网, 2.4.12).
///
/// The streaming sources (megaplay / animegg / anikoto) carry
/// English and a few other languages but never Chinese (user,
/// 2026-12-08: "One Piece episode 1, I see only English"). Assrt is
/// the largest Chinese subtitle library with a public API
/// (https://assrt.net/api/doc): free for personal use with a
/// per-user token (register → user panel), 20 requests/minute.
///
/// Flow, used only when the preference is Chinese and the stream has
/// no Chinese track:
/// 1. `/v1/sub/search?q=<title>` for up to [maxQueries] title
///    variants (Chinese synonyms first — assrt indexes the Chinese
///    name — then English / Romaji).
/// 2. Rank hits: Chinese language flags, episode number in the
///    release name (`E01`, `- 01`, `第01集`, `[01]`), the wanted
///    script.
/// 3. `/v1/sub/detail?id=…` on the best few hits; pick the
///    `.ass`/`.ssa`/`.srt` file for this episode (packs list one
///    file per episode; per-file URLs avoid unpacking archives).
///
/// Download URLs are per-request and expire, so nothing is cached.
/// Best-effort: any failure returns null.
class AssrtSubtitles {
  AssrtSubtitles({required this.token, http.Client? client})
    : _client = client ?? http.Client();

  final String token;
  final http.Client _client;

  static const String _base = 'https://api.assrt.net/v1';
  static const int maxQueries = 3;
  static const int maxDetails = 4;
  static const Duration _timeout = Duration(seconds: 10);

  /// Find a Chinese subtitle file for [episode] of the show known by
  /// [titles]. [season] (> 1) prefers `S02E01`-style names.
  Future<SubtitleInfo?> findChinese({
    required List<String> titles,
    required int episode,
    required ChineseScript script,
    int? season,
  }) async {
    if (token.trim().isEmpty) return null;
    final List<AssrtHit> hits = <AssrtHit>[];
    final Set<int> seen = <int>{};
    for (final String q in assrtQueries(titles).take(maxQueries)) {
      final List<AssrtHit>? found = await _search(q);
      if (found == null) return null; // bad token / quota — stop
      for (final AssrtHit h in found) {
        if (seen.add(h.id)) hits.add(h);
      }
      // Enough episode-matching Chinese hits — skip further queries.
      if (hits
              .where((AssrtHit h) => h.isChinese && h.matchesEpisode(episode))
              .length >=
          2) {
        break;
      }
    }
    final List<AssrtHit> ranked = rankAssrtHits(
      hits,
      episode: episode,
      script: script,
      season: season,
    );
    for (final AssrtHit hit in ranked.take(maxDetails)) {
      final List<AssrtFile>? files = await _detail(hit.id);
      if (files == null) continue;
      final AssrtFile? file = pickAssrtFile(
        files,
        episode: episode,
        script: script,
        // A hit whose own name already names this episode is a
        // single-episode upload: any subtitle file in it is ours.
        hitMatchesEpisode: hit.matchesEpisode(episode),
      );
      if (file == null) continue;
      final ChineseScript got =
          chineseScriptOf(file.name, null) ??
          hit.script ??
          ChineseScript.unspecified;
      return SubtitleInfo(label: assrtLabel(got), url: file.url);
    }
    return null;
  }

  Future<Map<String, dynamic>?> _get(String path, Map<String, String> q) async {
    try {
      final http.Response res = await _client
          .get(
            Uri.parse('$_base$path').replace(queryParameters: q),
            headers: <String, String>{
              'Authorization': 'Bearer ${token.trim()}',
            },
          )
          .timeout(_timeout);
      if (res.statusCode != 200) return null;
      final dynamic body = jsonDecode(utf8.decode(res.bodyBytes));
      if (body is! Map<String, dynamic>) return null;
      if ((body['status'] as num?)?.toInt() != 0) return null;
      return body;
    } catch (_) {
      return null;
    }
  }

  Future<List<AssrtHit>?> _search(String q) async {
    final Map<String, dynamic>? body = await _get(
      '/sub/search',
      <String, String>{'q': q, 'cnt': '15'},
    );
    if (body == null) return null;
    final dynamic subs = (body['sub'] as Map<String, dynamic>?)?['subs'];
    if (subs is! List) return <AssrtHit>[];
    return <AssrtHit>[
      for (final dynamic s in subs)
        if (s is Map<String, dynamic>) ?AssrtHit.fromJson(s),
    ];
  }

  Future<List<AssrtFile>?> _detail(int id) async {
    final Map<String, dynamic>? body = await _get(
      '/sub/detail',
      <String, String>{'id': '$id'},
    );
    if (body == null) return null;
    final dynamic subs = (body['sub'] as Map<String, dynamic>?)?['subs'];
    if (subs is! List || subs.isEmpty) return null;
    final dynamic sub = subs.first;
    if (sub is! Map<String, dynamic>) return null;
    final List<AssrtFile> files = <AssrtFile>[];
    final dynamic list = sub['filelist'];
    if (list is List) {
      for (final dynamic f in list) {
        if (f is! Map<String, dynamic>) continue;
        final String? name = f['f'] as String?;
        final String? url = f['url'] as String?;
        if (name != null && url != null) files.add(AssrtFile(name, url));
      }
    }
    // A single-file upload has no filelist: the archive URL IS the
    // subtitle file when its name is a subtitle.
    if (files.isEmpty) {
      final String? name = sub['filename'] as String?;
      final String? url = sub['url'] as String?;
      if (name != null && url != null) files.add(AssrtFile(name, url));
    }
    return files;
  }
}

/// One `/sub/search` result.
class AssrtHit {
  const AssrtHit({
    required this.id,
    required this.name,
    required this.chs,
    required this.cht,
    required this.dual,
    required this.desc,
  });

  final int id;

  /// videoname + native_name, for episode / title matching.
  final String name;
  final bool chs;
  final bool cht;

  /// 双语 (Chinese + another language in one file).
  final bool dual;

  /// The language description ("简", "繁", "简英", "双语" …).
  final String desc;

  static AssrtHit? fromJson(Map<String, dynamic> j) {
    final int? id = (j['id'] as num?)?.toInt();
    if (id == null) return null;
    final Map<String, dynamic> lang =
        (j['lang'] as Map<String, dynamic>?) ?? <String, dynamic>{};
    final Map<String, dynamic> list =
        (lang['langlist'] as Map<String, dynamic>?) ?? <String, dynamic>{};
    bool flag(String k) => list[k] == true;
    return AssrtHit(
      id: id,
      name: '${j['videoname'] ?? ''} ${j['native_name'] ?? ''}'.trim(),
      chs: flag('langchs'),
      cht: flag('langcht'),
      dual: flag('langdou'),
      desc: (lang['desc'] as String?) ?? '',
    );
  }

  bool get isChinese =>
      chs || cht || dual || chineseScriptOf(desc, null) != null;

  ChineseScript? get script {
    if (chs && !cht) return ChineseScript.simplified;
    if (cht && !chs) return ChineseScript.traditional;
    if (chs && cht) return null;
    return chineseScriptOf(desc, null);
  }

  bool matchesEpisode(int episode) => nameMatchesEpisode(name, episode);
}

/// One subtitle file inside an assrt upload.
class AssrtFile {
  const AssrtFile(this.name, this.url);
  final String name;
  final String url;

  bool get isSubtitle {
    final String n = name.toLowerCase();
    return n.endsWith('.ass') || n.endsWith('.ssa') || n.endsWith('.srt');
  }
}

/// Track label for an assrt subtitle — must read as Chinese to
/// [chineseScriptOf] so the panel and the picker recognise it.
String assrtLabel(ChineseScript script) => switch (script) {
  ChineseScript.simplified => 'Chinese (Simplified) · assrt',
  ChineseScript.traditional => 'Chinese (Traditional) · assrt',
  ChineseScript.unspecified => 'Chinese · assrt',
};

final RegExp _han = RegExp(r'[一-鿿]');

/// Search strings, best first: titles with Chinese characters (the
/// Chinese name assrt indexes), then the rest; deduped, ≥ 3 chars
/// (the API minimum).
List<String> assrtQueries(List<String> titles) {
  final List<String> han = <String>[];
  final List<String> other = <String>[];
  final Set<String> seen = <String>{};
  for (final String raw in titles) {
    final String t = raw.trim();
    if (t.runes.length < 3 || !seen.add(t.toLowerCase())) continue;
    (_han.hasMatch(t) ? han : other).add(t);
  }
  return <String>[...han, ...other];
}

/// True when [name] names episode [episode]: `E01`, `EP01`,
/// `Episode 1`, `第01集/话/話`, ` - 01`, `[01]`, `.01.`, `#01`.
/// Never matches resolutions (1080p), codecs (x264), years or audio
/// channels (5.1). Pure — unit-tested.
bool nameMatchesEpisode(String name, int episode) {
  final String n = name.toLowerCase();
  final String ep = '0*$episode';
  final List<RegExp> patterns = <RegExp>[
    // S01E01 / E01 / EP01 / Ep.01 / Episode 01
    RegExp('(?:^|[^a-z])(?:e|ep|ep\\.|episode)\\s*$ep(?![0-9])'),
    // 第01集 / 第1话 / 第1話
    RegExp('第\\s*$ep\\s*[集话話]'),
    // [01] / (01) / 【01】
    RegExp('[\\[(【]\\s*$ep\\s*(?:v\\d)?\\s*[\\])】]'),
    // " - 01", " 01 ", ".01." — bare numbers between separators,
    // not part of a version, decimal or resolution.
    RegExp(
      '(?:^|[\\s_\\-#]|(?<![0-9])[.])$ep(?:v\\d)?'
      '(?=\$|[\\s_\\-.\\[\\]()【】])(?![.][0-9])',
    ),
  ];
  return patterns.any((RegExp p) => p.hasMatch(n));
}

/// Order search hits for an episode: Chinese only; episode match
/// first, then the wanted script, then the other Chinese hits (packs
/// whose file list may still hold the episode). Pure — unit-tested.
List<AssrtHit> rankAssrtHits(
  List<AssrtHit> hits, {
  required int episode,
  required ChineseScript script,
  int? season,
}) {
  int score(AssrtHit h) {
    int s = 0;
    if (h.matchesEpisode(episode)) s += 100;
    if (season != null && season > 1) {
      final String sn = season.toString().padLeft(2, '0');
      if (RegExp('s$sn|season\\s*$season|第$season季')
          .hasMatch(h.name.toLowerCase())) {
        s += 40;
      }
    }
    final ChineseScript? got = h.script;
    if (got == script) {
      s += 20;
    } else if (got == null || got == ChineseScript.unspecified) {
      s += 10;
    }
    return s;
  }

  final List<AssrtHit> chinese = hits
      .where((AssrtHit h) => h.isChinese)
      .toList();
  // Stable sort: assrt's own relevance order breaks ties.
  final List<(int, int, AssrtHit)> keyed =
      <(int, int, AssrtHit)>[
        for (int i = 0; i < chinese.length; i++)
          (score(chinese[i]), i, chinese[i]),
      ]..sort(((int, int, AssrtHit) a, (int, int, AssrtHit) b) {
        final int c = b.$1.compareTo(a.$1);
        return c != 0 ? c : a.$2.compareTo(b.$2);
      });
  return <AssrtHit>[for (final (int, int, AssrtHit) k in keyed) k.$3];
}

/// Pick the subtitle file for [episode] from an upload's files.
/// Single-episode uploads ([hitMatchesEpisode]) take any subtitle
/// file; packs need the episode number in the file name. Among
/// candidates the wanted script wins, then .ass over .srt. Pure —
/// unit-tested.
AssrtFile? pickAssrtFile(
  List<AssrtFile> files, {
  required int episode,
  required ChineseScript script,
  required bool hitMatchesEpisode,
}) {
  final List<AssrtFile> subs = files
      .where((AssrtFile f) => f.isSubtitle)
      .toList();
  if (subs.isEmpty) return null;
  List<AssrtFile> candidates = subs
      .where((AssrtFile f) => nameMatchesEpisode(_stem(f.name), episode))
      .toList();
  if (candidates.isEmpty) {
    if (!hitMatchesEpisode) return null;
    candidates = subs;
  }
  int score(AssrtFile f) {
    int s = 0;
    final ChineseScript? got = chineseScriptOf(_stem(f.name), null);
    if (got == script) {
      s += 20;
    } else if (got == null || got == ChineseScript.unspecified) {
      s += 10;
    }
    final String n = f.name.toLowerCase();
    if (n.endsWith('.ass') || n.endsWith('.ssa')) s += 1;
    return s;
  }

  AssrtFile best = candidates.first;
  int bestScore = score(best);
  for (final AssrtFile f in candidates.skip(1)) {
    final int s = score(f);
    if (s > bestScore) {
      best = f;
      bestScore = s;
    }
  }
  return best;
}

/// File name without folders or extension; fansub names often carry
/// the script as a second extension (`ep01.chs.ass` → `ep01.chs`).
String _stem(String name) {
  final String base = name.split(RegExp(r'[/\\]')).last;
  final int dot = base.lastIndexOf('.');
  return dot > 0 ? base.substring(0, dot) : base;
}
