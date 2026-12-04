/// Pure title / episode / quality matching for P2P torrent results
/// (0.2.36). No I/O, no dependencies — unit-tested.
///
/// Release titles come in forms like:
///   `[Judas] Jujutsu Kaisen - 1158 [1080p]`
///   `[Erai-raws] One Piece - 1162 [1080p][Multiple Subtitle]`
///   `[SubsPlease] Frieren - 07 [1080p]`
///   `[SonicMaster] Jujutsu Kaisen Season 3 (BD 1080p HEVC)`
///   `[Anime Time] Jujutsu Kaisen (Season 1,2,3 & Movie) [BD] [Batch]`
/// Normalization strips the release-group bracket prefix, turns
/// `.`/`_` into spaces, collapses whitespace and lowercases, so all
/// matching works on one canonical form.
library;

/// Quality tiers, best first. Display label: 2160p shows as "4K".
enum TorrentQuality { q2160, q1080, q720, q480, unknown }

/// Display label for a quality tier ("4K" for 2160p).
String qualityLabel(TorrentQuality quality) => switch (quality) {
  TorrentQuality.q2160 => '4K',
  TorrentQuality.q1080 => '1080p',
  TorrentQuality.q720 => '720p',
  TorrentQuality.q480 => '480p',
  TorrentQuality.unknown => 'Unknown',
};

/// Sort rank for a quality tier (lower = better).
int qualityRank(TorrentQuality quality) => switch (quality) {
  TorrentQuality.q2160 => 0,
  TorrentQuality.q1080 => 1,
  TorrentQuality.q720 => 2,
  TorrentQuality.q480 => 3,
  TorrentQuality.unknown => 4,
};

/// Parse the quality from a release title. Case-insensitive, first
/// match wins: 2160p / 4K / UHD -> 2160p, then 1080p, 720p, 480p.
TorrentQuality parseQuality(String title) {
  final String t = title.toLowerCase();
  if (t.contains('2160p') || t.contains(' 4k') || t.contains('[4k') ||
      t.contains('(4k') || t.contains('uhd')) {
    return TorrentQuality.q2160;
  }
  if (t.contains('1080p')) return TorrentQuality.q1080;
  if (t.contains('720p')) return TorrentQuality.q720;
  if (t.contains('480p')) return TorrentQuality.q480;
  return TorrentQuality.unknown;
}

/// Normalize a release title for matching: strip the leading
/// release-group bracket (`[Judas] ...`), replace `.`/`_` with
/// spaces, collapse whitespace, lowercase, strip a trailing CRC
/// bracket (`[A1B2C3D4]`).
String normalizeTitle(String raw) {
  String s = raw.trim();
  // Leading release-group bracket: "[Group] Title ..." -> "Title ...".
  // Only the FIRST bracket counts (a title may legitimately contain
  // brackets later, e.g. "[BD 1080p]").
  final RegExpMatch? group = RegExp(r'^\[[^\]]+\]\s*').firstMatch(s);
  if (group != null) s = s.substring(group.end);
  s = s.replaceAll(RegExp(r'[._]'), ' ');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
  // Trailing CRC bracket: "... [a1b2c3d4]" (8 hex chars).
  s = s.replaceAll(RegExp(r'\s*\[[0-9a-f]{8}\]$'), '');
  return s;
}

/// Result of matching a release title against one episode number.
class EpisodeMatch {
  const EpisodeMatch({required this.matched, required this.isBatch});

  /// True when this release contains the episode.
  final bool matched;

  /// True when the match came from a batch/pack (a range like
  /// `(48-59)` or an episode list) rather than a single-episode
  /// release. Batches rank below single releases.
  final bool isBatch;
}

/// Match a (normalized or raw) release title against [episode].
/// Patterns, in priority order:
///   1. `S23E07` / `S01E1162` (season must match [season] when both
///      are known — a bare title search can never tell S2 from S1).
///   2. `- 1158` / `- E1159` / `EP1159` / `E1160`.
///   3. ` - 01 ` — the classic `[Group] Title - 01 [1080p]` form.
///   4. Ranges `(48-59)` and episode lists `(Episodes 3,4,5,12)` —
///      a match, flagged as a batch.
/// A title with an episode pattern that does NOT contain [episode]
/// never matches (so EP 5 never stands in for EP 6).
EpisodeMatch matchEpisode(String rawTitle, int episode, {int? season}) {
  final String t = normalizeTitle(rawTitle);

  // 1. SxxEyy.
  final RegExpMatch? se = RegExp(
    r's(\d+)e(\d+)',
  ).firstMatch(t);
  if (se != null) {
    final int s = int.parse(se.group(1)!);
    final int e = int.parse(se.group(2)!);
    if (season != null && s != season) {
      return const EpisodeMatch(matched: false, isBatch: false);
    }
    return EpisodeMatch(matched: e == episode, isBatch: false);
  }

  // 2. EP/E + number ("ep1159", "e1160", "ep 12", "episode 12").
  final RegExpMatch? ep = RegExp(
    r'(?:^|[\s\-(])e(?:p|pisode)?\s?(\d{1,4})(?=$|[\s\]\)\-.])',
  ).firstMatch(t);
  if (ep != null) {
    return EpisodeMatch(
      matched: int.parse(ep.group(1)!) == episode,
      isBatch: false,
    );
  }

  // 4 (before 3 — a range/list in parens must win over a stray
  // "- 01" inside the same title, e.g. "(Episodes 3,4,5,12)").
  // Episode lists nest parens ("(Episodes 3,4,5 (Fixed),12)"), so
  // the list is collected with a depth-aware scan, not a regex
  // over the first paren group.
  final List<int>? epList = _episodeList(t);
  if (epList != null) {
    return EpisodeMatch(matched: epList.contains(episode), isBatch: true);
  }
  final RegExpMatch? paren = RegExp(r'\(([^)]*)\)').firstMatch(t);
  if (paren != null) {
    final String inner = paren.group(1)!;
    // Range "(48-59)".
    final RegExpMatch? range = RegExp(
      r'(\d{1,4})\s*-\s*(\d{1,4})',
    ).firstMatch(inner);
    if (range != null) {
      final int lo = int.parse(range.group(1)!);
      final int hi = int.parse(range.group(2)!);
      if (lo <= hi) {
        return EpisodeMatch(
          matched: episode >= lo && episode <= hi,
          isBatch: true,
        );
      }
    }
  }

  // 3. "- NN" / "- NN [" — the classic single-episode form.
  final RegExpMatch? dash = RegExp(
    r'-\s*(\d{1,4})(?=$|[\s\]\)])',
  ).firstMatch(t);
  if (dash != null) {
    return EpisodeMatch(
      matched: int.parse(dash.group(1)!) == episode,
      isBatch: false,
    );
  }

  return const EpisodeMatch(matched: false, isBatch: false);
}

/// Collect the episode numbers of a parenthesised "(Episodes
/// 3,4,5,12)" list, tracking paren depth so a nested "(Fixed)"
/// inside the list does not cut it short. Null when the title has
/// no such list.
List<int>? _episodeList(String normalizedTitle) {
  final int at = normalizedTitle.indexOf('(episode');
  if (at < 0) return null;
  int depth = 0;
  final StringBuffer digits = StringBuffer();
  final List<int> nums = <int>[];
  void flush() {
    if (digits.isEmpty) return;
    nums.add(int.parse(digits.toString()));
    digits.clear();
  }

  for (int i = at; i < normalizedTitle.length; i++) {
    final String c = normalizedTitle[i];
    if (c == '(') {
      depth++;
    } else if (c == ')') {
      depth--;
      flush();
      if (depth == 0) break;
    } else if (depth > 0 && RegExp(r'\d').hasMatch(c)) {
      digits.write(c);
    } else if (depth > 0) {
      flush();
    }
  }
  if (nums.isEmpty) return null;
  return nums;
}

/// True when [normalizedTitle] contains any episode pattern at all
/// (SxxEyy, EPnn, "- NN", a parenthesised range/list). Used by movie
/// matching: a movie release must not look like an episode release.
bool hasEpisodePattern(String normalizedTitle) {
  final String t = normalizedTitle;
  if (RegExp(r's\d+e\d+').hasMatch(t)) return true;
  if (RegExp(
    r'(?:^|[\s\-(])e(?:p|pisode)?\s?\d{1,4}(?=$|[\s\]\)\-.])',
  ).hasMatch(t)) {
    return true;
  }
  if (RegExp(r'\(\d{1,4}\s*-\s*\d{1,4}\)').hasMatch(t)) return true;
  if (RegExp(r'\(episodes?[^)]*\d').hasMatch(t)) return true;
  if (RegExp(r'-\s*\d{1,4}(?=$|[\s\]\)])').hasMatch(t)) return true;
  return false;
}

/// Match a release title against a movie. The normalized title must
/// contain one of the [titleVariants] (English and Romaji from AniBee
/// metadata — e.g. `Kimi no Na wa` and `Your Name`) as a whole-phrase
/// match, and must NOT contain an episode pattern. [year] is a soft
/// signal only: releases carry it inconsistently, so it never filters.
/// Size is never a filter for movies.
bool matchesMovie(
  String rawTitle,
  List<String> titleVariants, {
  int? year,
}) {
  final String t = normalizeTitle(rawTitle);
  bool titleHit = false;
  for (final String variant in titleVariants) {
    final String v = normalizeTitle(variant);
    if (v.isEmpty) continue;
    // Whole-phrase containment with word boundaries on both ends
    // ("your name" must not match "your name is...").
    if (RegExp(
      '(^|[^a-z0-9])${RegExp.escape(v)}([^a-z0-9]|\$)',
    ).hasMatch(t)) {
      titleHit = true;
      break;
    }
  }
  if (!titleHit) return false;
  if (hasEpisodePattern(t)) return false;
  return true;
}

/// Subtitle/audio flags parsed from a release title. Shown as badges
/// and used for ranking (subtitled above raw, subtitle-only last).
class TorrentFlags {
  const TorrentFlags({
    this.dualAudio = false,
    this.multiSubs = false,
    this.engSub = false,
    this.engDub = false,
    this.raw = false,
    this.subtitleOnly = false,
  });

  final bool dualAudio;
  final bool multiSubs;
  final bool engSub;
  final bool engDub;
  final bool raw;

  /// Subtitle file only (no video) — never the default pick.
  final bool subtitleOnly;

  /// Rank inside one quality tier (lower = better): subtitled
  /// releases first, plain releases next, raw below those,
  /// subtitle-only last.
  int get subRank {
    if (subtitleOnly) return 3;
    if (raw) return 2;
    if (dualAudio || multiSubs || engSub || engDub) return 0;
    return 1;
  }

  /// Short badge labels for the result row.
  List<String> get badges {
    final List<String> out = <String>[];
    if (dualAudio) out.add('Dual-Audio');
    if (multiSubs) out.add('Multi-Subs');
    if (engSub) out.add('Eng Sub');
    if (engDub) out.add('English Dub');
    if (raw) out.add('RAW / no subs');
    if (subtitleOnly) out.add('Subtitles only');
    return out;
  }
}

/// Parse subtitle/audio flags from a release title.
TorrentFlags parseFlags(String title) {
  final String t = ' ${normalizeTitle(title)} ';
  final bool raw = RegExp(r'\braw\b').hasMatch(t);
  final bool subtitleOnly =
      t.contains('sub only') ||
      t.contains('subtitle only') ||
      t.contains('softsub only') ||
      (t.contains('subtitle') && !t.contains('1080p') && !t.contains('720p'));
  return TorrentFlags(
    dualAudio: t.contains('dual audio') || t.contains('dual-audio'),
    multiSubs:
        t.contains('multi-sub') ||
        t.contains('multiple subs') ||
        t.contains('multi subs'),
    engSub: t.contains('eng sub') || t.contains('english sub'),
    engDub:
        t.contains('english dub') ||
        t.contains('eng dub') ||
        t.contains('dubbed'),
    raw: raw,
    subtitleOnly: subtitleOnly && !raw,
  );
}

/// Parse a human size string ("1.4 GiB", "735 MiB", "8.305 GB",
/// "8917822210") to bytes. Returns 0 when unparseable.
int parseSizeBytes(String raw) {
  final String s = raw.trim();
  if (s.isEmpty) return 0;
  final int? plain = int.tryParse(s);
  if (plain != null) return plain;
  final RegExpMatch? m = RegExp(
    r'^([\d.,]+)\s*([kmgt]?i?b)$',
    caseSensitive: false,
  ).firstMatch(s);
  if (m == null) return 0;
  final double value =
      double.tryParse(m.group(1)!.replaceAll(',', '')) ?? 0;
  final String unit = m.group(2)!.toLowerCase();
  final int mult = switch (unit) {
    'b' => 1,
    'kb' || 'kib' => 1024,
    'mb' || 'mib' => 1024 * 1024,
    'gb' || 'gib' => 1024 * 1024 * 1024,
    'tb' || 'tib' => 1024 * 1024 * 1024 * 1024,
    _ => 1,
  };
  return (value * mult).round();
}

/// Human size for a result row ("1.4 GiB", "735 MiB").
String formatSize(int bytes) {
  if (bytes <= 0) return '—';
  const List<String> units = <String>['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  double v = bytes.toDouble();
  int u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v.toStringAsFixed(v >= 100 || u == 0 ? 0 : 1)} ${units[u]}';
}

/// Convert a base32 info hash (AnimeTosho magnets) to lowercase hex.
/// Returns the input unchanged when it is already hex.
String infoHashToHex(String hash) {
  final String h = hash.trim().toLowerCase();
  if (RegExp(r'^[0-9a-f]{40}$').hasMatch(h)) return h;
  if (!RegExp(r'^[a-z2-7]{32}$').hasMatch(h)) return h;
  const String alphabet = 'abcdefghijklmnopqrstuvwxyz234567';
  int buffer = 0;
  int bitsLeft = 0;
  final List<int> bytes = <int>[];
  for (int i = 0; i < h.length; i++) {
    final int value = alphabet.indexOf(h[i]);
    if (value < 0) return h;
    buffer = (buffer << 5) | value;
    bitsLeft += 5;
    if (bitsLeft >= 8) {
      bitsLeft -= 8;
      bytes.add((buffer >> bitsLeft) & 0xFF);
    }
  }
  return bytes
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}
