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
  if (t.contains('2160p') ||
      t.contains(' 4k') ||
      t.contains('[4k') ||
      t.contains('(4k') ||
      t.contains('uhd')) {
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
///   1. Ranges first — `S01E01-E12`, `S01E01~E12`, `- 01 ~ 13`,
///      `- 01-13`, `EP01-12`, `(48-59)`, `(Episodes 3,4,5,12)` —
///      a match inside the range, flagged as a batch. Ranges must
///      win over the single-episode patterns inside them, or a
///      pack reads as a single EP 1 release (SPY x FAMILY
///      screenshot 2026-12-06: every result was a batch, none
///      flagged, auto-pick streamed a 24 GiB pack).
///   2. `S23E07` / `S01E1162` (season must match [season] when both
///      are known — a bare title search can never tell S2 from S1).
///   3. `- 1158` / `- E1159` / `EP1159` / `E1160`, with old-format
///      version suffixes (`- 01v2`).
/// A title with an episode pattern that does NOT contain [episode]
/// never matches (so EP 5 never stands in for EP 6). A `[BATCH]`
/// tag flags any match as a batch.
EpisodeMatch matchEpisode(String rawTitle, int episode, {int? season}) {
  final String t = normalizeTitle(rawTitle);
  final bool batchTag = RegExp(r'\bbatch\b').hasMatch(t);

  EpisodeMatch range(int lo, int hi) =>
      EpisodeMatch(matched: episode >= lo && episode <= hi, isBatch: true);

  // 1a. SxxEyy-Ezz / SxxEyy~Ezz range.
  final RegExpMatch? seRange = RegExp(r's(\d+)e(\d+)\s*[-~]\s*e(\d+)')
      .firstMatch(t);
  if (seRange != null) {
    final int s = int.parse(seRange.group(1)!);
    if (season != null && s != season) {
      return const EpisodeMatch(matched: false, isBatch: true);
    }
    return range(int.parse(seRange.group(2)!), int.parse(seRange.group(3)!));
  }

  // 1b. "- 01 ~ 13" / "- 01-13" / "EP01-12" ranges. Every
  // candidate is checked with a 1-char-advance scan (allMatches
  // is non-overlapping): "Cour 2 - 01 ~ 13" first offers the
  // invalid "2 - 01", which overlaps the real "01 ~ 13" range.
  final RegExp rangeRe = RegExp(
    r'[\s\-(]e?(?:p|pisode)?\s?(\d{1,4})\s*(?:~|-)\s*(?:e(?:p)?)?(\d{1,4})(?=$|[\s\]\)])',
  );
  final String scan = ' $t';
  for (int i = 0; i < scan.length; i++) {
    final Match? m = rangeRe.matchAsPrefix(scan, i);
    if (m == null) continue;
    // Date fragment ("2025-01-05" -> "01-05"): a dash boundary
    // right after a digit is a date/codec fragment, not a range.
    if (scan[i] == '-' && i > 0 && RegExp(r'\d').hasMatch(scan[i - 1])) {
      continue;
    }
    final int lo = int.parse(m.group(1)!);
    final int hi = int.parse(m.group(2)!);
    // A range must ascend and stay episode-sized; "Season 2 - 01"
    // (2 -> 1) and codec fragments are not episode ranges.
    if (lo < hi && hi - lo <= 200 && lo <= 2000) {
      return range(lo, hi);
    }
  }

  // 1c. Episode lists nest parens ("(Episodes 3,4,5 (Fixed),12)"),
  // so the list is collected with a depth-aware scan, not a regex
  // over the first paren group.
  final List<int>? epList = _episodeList(t);
  if (epList != null) {
    return EpisodeMatch(matched: epList.contains(episode), isBatch: true);
  }
  final RegExpMatch? paren = RegExp(r'\(([^)]*)\)').firstMatch(t);
  if (paren != null) {
    final String inner = paren.group(1)!;
    // Range "(48-59)".
    final RegExpMatch? parenRange = RegExp(r'(\d{1,4})\s*-\s*(\d{1,4})')
        .firstMatch(inner);
    if (parenRange != null) {
      final int lo = int.parse(parenRange.group(1)!);
      final int hi = int.parse(parenRange.group(2)!);
      if (lo <= hi) return range(lo, hi);
    }
  }

  // 2. SxxEyy single (old-format v2 suffix allowed: S01E01v2).
  final RegExpMatch? se = RegExp(r's(\d+)e(\d+)').firstMatch(t);
  if (se != null) {
    final int s = int.parse(se.group(1)!);
    final int e = int.parse(se.group(2)!);
    if (season != null && s != season) {
      return EpisodeMatch(matched: false, isBatch: batchTag);
    }
    return EpisodeMatch(matched: e == episode, isBatch: batchTag);
  }

  // 3a. EP/E + number ("ep1159", "e1160", "ep 12", "episode 12",
  // "ep01v2").
  final RegExpMatch? ep = RegExp(
    r'(?:^|[\s\-(])e(?:p|pisode)?\s?(\d{1,4})(?:v\d+)?(?=$|[\s\]\)\-.])',
  ).firstMatch(t);
  if (ep != null) {
    return EpisodeMatch(
      matched: int.parse(ep.group(1)!) == episode,
      isBatch: batchTag,
    );
  }

  // 3b. "- NN" / "- NN [" / "- NNv2" — the classic form.
  final RegExpMatch? dash = RegExp(r'-\s*(\d{1,4})(?:v\d+)?(?=$|[\s\]\)])')
      .firstMatch(t);
  if (dash != null) {
    return EpisodeMatch(
      matched: int.parse(dash.group(1)!) == episode,
      isBatch: batchTag,
    );
  }

  return EpisodeMatch(matched: false, isBatch: batchTag);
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
  if (RegExp(r'(?:^|[\s\-(])e(?:p|pisode)?\s?\d{1,4}(?=$|[\s\]\)\-.])')
      .hasMatch(t)) {
    return true;
  }
  // Parenthesised range "(48-59)" is an episode pack — but a year
  // range "(2019-2020)" is just release metadata (2.4.7: it was
  // rejecting real movie releases).
  for (final RegExpMatch m in RegExp(
    r'\((\d{1,4})\s*-\s*(\d{1,4})\)',
  ).allMatches(t)) {
    if (int.parse(m.group(1)!) < 1900) return true;
  }
  if (RegExp(r'\(episodes?[^)]*\d').hasMatch(t)) return true;
  // "- NN" episode suffix — but "-2023)" (year range tail) is
  // metadata, never an episode number.
  for (final RegExpMatch m in RegExp(
    r'-\s*(\d{1,4})(?=$|[\s\]\)])',
  ).allMatches(t)) {
    if (int.parse(m.group(1)!) < 1900) return true;
  }
  return false;
}

/// Tokenize a title for strict matching: normalize (strip the
/// release-group bracket, dots/underscores to spaces, lowercase),
/// then split on every non-alphanumeric run. "DAN DA DAN" ->
/// [dan, da, dan]; "Ingoku Danchi" -> [ingoku, danchi] — whole
/// tokens only, so "dan" can never hide inside "danchi".
List<String> titleTokens(String raw) {
  final List<String> tokens = normalizeTitle(raw)
      .split(RegExp(r'[^a-z0-9]+'))
      .where((String t) => t.isNotEmpty)
      .toList();
  // Possessive merge (2.4.7): "Heaven's Feel" tokenizes to
  // [heaven, s, feel] while releases write "Heavens Feel" or
  // "Heaven`s Feel" — merge a lone trailing "s" into the token
  // before it so both spellings land on [heavens, feel]. Applied
  // to variants and releases alike, so it can only align them.
  final List<String> out = <String>[];
  for (final String t in tokens) {
    if (t == 's' && out.isNotEmpty) {
      out[out.length - 1] = '${out.last}s';
    } else {
      out.add(t);
    }
  }
  return out;
}

/// Strip a trailing season/part/year marker from variant tokens:
/// "dan da dan season 2" -> [dan, da, dan], "dandadan 2nd season"
/// -> [dandadan], "show part 2" -> [show], "hunter x hunter 2011"
/// -> [hunter, x, hunter] (AniList disambiguates remakes by year;
/// releases rarely carry it). AniList season entries carry the
/// marker in the title; releases name the same season five
/// different ways (S02E01, Season 2, 2nd Season, S2), so the
/// marker must not be part of the required title sequence — the
/// season itself is checked by [seasonMarkerAllows] + matchEpisode.
List<String> _stripSeasonSuffix(List<String> tokens) {
  final List<String> t = List<String>.of(tokens);
  bool isOrdinal(String s) => RegExp(r'^\d+(st|nd|rd|th)$').hasMatch(s);
  bool isNumber(String s) => RegExp(r'^\d+$').hasMatch(s);
  // Trailing year ("... 2011") — only when a real title remains.
  if (t.length >= 3 && RegExp(r'^(19|20)\d\d$').hasMatch(t.last)) {
    t.removeLast();
  }
  // "... season 2" / "... part 2" / "... cour 2" / bare "... season".
  if (t.length >= 3 &&
      isNumber(t.last) &&
      (t[t.length - 2] == 'season' ||
          t[t.length - 2] == 'part' ||
          t[t.length - 2] == 'cour')) {
    t.removeRange(t.length - 2, t.length);
  } else if (t.length >= 3 &&
      (t.last == 'season' || t.last == 'part' || t.last == 'cour') &&
      isOrdinal(t[t.length - 2])) {
    // "... 2nd season".
    t.removeRange(t.length - 2, t.length);
  } else if (t.length >= 2 && t.last == 'season') {
    t.removeLast();
  }
  return t;
}

/// Candidate token sequences for one title variant: the full title
/// (season suffix stripped), the part before a colon subtitle
/// ("Demon Slayer: Kimetsu no Yaiba" -> also [demon, slayer];
/// "Frieren: Beyond Journey's End" -> also [frieren]), and the
/// same without a leading "the". A candidate is only usable when
/// it is distinctive: 2+ tokens, or one alphabetic token of 3+
/// chars — a lone "86" or "k" would match half the index, and a
/// wrong-anime result is worse than "no torrent found".
List<List<String>> _titleCandidates(String variant) {
  final List<List<String>> out = <List<String>>[];
  void add(List<String> tokens) {
    final List<String> t = _stripSeasonSuffix(tokens);
    if (t.isEmpty) return;
    final bool distinctive =
        t.length >= 2 ||
        (t.single.length >= 3 && RegExp(r'[a-z]').hasMatch(t.single));
    if (!distinctive) return;
    if (out.any((List<String> c) => c.join(' ') == t.join(' '))) return;
    out.add(t);
    if (t.length >= 3 && t.first == 'the') add(t.sublist(1));
  }

  add(titleTokens(variant));
  final int colon = variant.indexOf(':');
  if (colon > 0) add(titleTokens(variant.substring(0, colon)));
  return out;
}

/// True when [needle] appears in [haystack] as a contiguous run of
/// whole tokens.
bool _containsTokenRun(List<String> haystack, List<String> needle) {
  if (needle.isEmpty || needle.length > haystack.length) return false;
  for (int i = 0; i + needle.length <= haystack.length; i++) {
    bool same = true;
    for (int j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        same = false;
        break;
      }
    }
    if (same) return true;
  }
  return false;
}

/// True when the candidate tokens joined without spaces equal some
/// contiguous run of release tokens joined the same way — the
/// one-word vs spaced spelling split: variant [dan, da, dan] vs
/// release token "dandadan", variant [dandadan] vs release tokens
/// [dan, da, dan], [jojo, s, bizarre] vs [jojos, bizarre]. The
/// joined form must be 6+ chars so short titles cannot collide
/// ("dandadan" never appears inside "ingoku danchi deviants":
/// no run of those tokens joins to it).
bool _joinedRunMatch(List<String> releaseTokens, List<String> candidate) {
  final String joined = candidate.join();
  if (joined.length < 6) return false;
  for (int i = 0; i < releaseTokens.length; i++) {
    final StringBuffer run = StringBuffer();
    for (int j = i; j < releaseTokens.length && j < i + 8; j++) {
      run.write(releaseTokens[j]);
      if (run.length == joined.length) {
        if (run.toString() == joined) return true;
        break;
      }
      if (run.length > joined.length) break;
    }
  }
  return false;
}

/// Strict anime-title match for a torrent release (2.4.4). The
/// release title must actually BE one of the [titleVariants]
/// (English + Romaji): the variant's tokens as a contiguous
/// whole-token run, or the joined one-word/spaced equivalent.
///
/// Why: the sources' own search is loose substring matching —
/// query "DAN DA DAN 1" returns "Ingoku Danchi...", "The
/// Dangerous Convenience Store", "WANDANCE", "DARK MOON" — and
/// episode matching alone let every S01E01/S01E12 of any anime
/// through, so the seeder sort promoted wrong anime above the
/// right one and auto-pick played it (user screenshots
/// 2026-12-06). Title first, episode second, always.
bool matchesAnimeTitle(String rawTitle, List<String> titleVariants) {
  final List<String> releaseTokens = titleTokens(rawTitle);
  if (releaseTokens.isEmpty) return false;
  for (final String variant in titleVariants) {
    for (final List<String> candidate in _titleCandidates(variant)) {
      if (_containsTokenRun(releaseTokens, candidate)) return true;
      if (_joinedRunMatch(releaseTokens, candidate)) return true;
    }
  }
  return false;
}

/// True when a release's explicit season markers allow [season].
/// Markers: SxxEyy, "Season 2", "2nd Season", standalone "S2"
/// token, and batch ranges/lists ("Seasons 1-2", "Season 1,2,3").
/// No marker at all ("[SubsPlease] Frieren - 07") allows any
/// season — bare-number releases carry no season signal. A marker
/// for a DIFFERENT season rejects: "Dan Da Dan Season 2 - 01"
/// must not answer a Season 1 EP 1 search (matchEpisode only
/// season-checks the SxxEyy form).
///
/// Cour/part markers ("Cour 2", "Part 2", "2nd Cour") reject a
/// Season 1 request (SPY x FAMILY screenshot 2026-12-06: Cour 2 /
/// Part 2 batches offered for S1 EP 1) unless a title variant
/// itself names that cour/part (the AniList "SPY x FAMILY Part 2"
/// entry). For season 2+ they never reject — a Part 2 release is
/// ambiguous between cour 2 of S1 and part 2 of S2, and the title
/// + episode checks already passed.
bool seasonMarkerAllows(
  String rawTitle,
  int? season, {
  List<String> titleVariants = const <String>[],
}) {
  if (season == null) return true;
  final String t = normalizeTitle(rawTitle);
  if (season == 1) {
    final Set<int> courParts = <int>{};
    for (final RegExpMatch m in RegExp(
      r'(?:cour|part)\s+(\d+)',
    ).allMatches(t)) {
      courParts.add(int.parse(m.group(1)!));
    }
    for (final RegExpMatch m in RegExp(
      r'(\d+)(?:st|nd|rd|th)\s+(?:cour|part)',
    ).allMatches(t)) {
      courParts.add(int.parse(m.group(1)!));
    }
    for (final int n in courParts) {
      if (n < 2) continue;
      final bool variantNamesIt = titleVariants.any((String v) {
        final String nv = normalizeTitle(v);
        return RegExp('(?:cour|part)\\s+$n\\b').hasMatch(nv) ||
            RegExp('\\b$n(?:st|nd|rd|th)\\s+(?:cour|part)').hasMatch(nv);
      });
      if (!variantNamesIt) return false;
    }
  }
  final Set<int> markers = <int>{};
  for (final RegExpMatch m in RegExp(r's(\d+)e\d+').allMatches(t)) {
    markers.add(int.parse(m.group(1)!));
  }
  // "season 2", "seasons 1-2", "season 1,2,3 & movie". The dash
  // range must be tight ("1-2"): "Season 2 - 01" has a spaced
  // dash — that 01 is the episode, never a season marker.
  for (final RegExpMatch m in RegExp(
    r'seasons?\s+(\d+)((?:\s*[-,&]\s*\d+)*)',
  ).allMatches(t)) {
    final int first = int.parse(m.group(1)!);
    final String rest = m.group(2) ?? '';
    final RegExpMatch? range = RegExp(r'^-(\d+)$').firstMatch(rest);
    if (range != null) {
      final int hi = int.parse(range.group(1)!);
      if (hi >= first && hi - first <= 20) {
        for (int s = first; s <= hi; s++) {
          markers.add(s);
        }
        continue;
      }
    }
    markers.add(first);
    // Comma/ampersand lists only ("1,2,3"); a spaced-dash tail
    // is the episode separator and contributes nothing.
    for (final String part in rest.split(RegExp(r'[,&]'))) {
      final int? n = int.tryParse(part.trim());
      if (n != null) markers.add(n);
    }
  }
  // "2nd season" / "3rd season".
  for (final RegExpMatch m in RegExp(
    r'(\d+)(?:st|nd|rd|th)\s+season',
  ).allMatches(t)) {
    markers.add(int.parse(m.group(1)!));
  }
  // Standalone "S2" / "S3" token ("DAN DA DAN S2 - BD").
  for (final String token in titleTokens(rawTitle)) {
    final RegExpMatch? m = RegExp(r'^s(\d{1,2})$').firstMatch(token);
    if (m != null) markers.add(int.parse(m.group(1)!));
  }
  return markers.isEmpty || markers.contains(season);
}

/// Match a release title against a movie (2.4.5 strict).
///
/// The FULL movie title including its subtitle must match:
/// "My Hero Academia: Two Heroes" requires [my hero academia
/// two heroes] — the pre-colon franchise candidate that
/// [matchesAnimeTitle] allows for series made the Two Heroes
/// page list Season 8/S02/S06 packs, Movie 04 You're Next,
/// Vigilantes and Memories (user screenshot 2026-12-06), zero
/// actual Two Heroes torrents. Variants that are a strict
/// prefix of another variant (franchise-only synonyms) are
/// dropped for the same reason. TV season packs, specials and
/// episode releases never match a movie. [year] stays a soft
/// signal only.
bool matchesMovie(String rawTitle, List<String> titleVariants, {int? year}) {
  final String normalized = normalizeTitle(rawTitle);
  if (hasEpisodePattern(normalized)) return false;
  // TV season packs / specials are never the movie.
  if (RegExp(r'\bseasons?\s+\d').hasMatch(normalized)) return false;
  if (RegExp(r'\b\d+(st|nd|rd|th)\s+season\b').hasMatch(normalized)) {
    return false;
  }
  final List<String> releaseTokens = titleTokens(rawTitle);
  if (releaseTokens.any((String t) => RegExp(r'^s\d{1,2}$').hasMatch(t))) {
    return false;
  }
  const Set<String> specialMarkers = <String>{
    'special',
    'speacial',
    'ova',
    'ona',
    'vigilantes',
    'illegals',
  };
  final Set<String> variantTokens = <String>{
    for (final String v in titleVariants) ...titleTokens(v),
  };
  for (final String marker in specialMarkers) {
    if (releaseTokens.contains(marker) && !variantTokens.contains(marker)) {
      return false;
    }
  }
  // Full-title candidates only (no pre-colon franchise cut),
  // dropping franchise-only prefix variants. 2.4.7: the FIRST
  // variant (AniList English, or Romaji when English is absent)
  // is never prefix-dropped — it is a complete movie title even
  // when another variant extends it ("Suzume" vs romaji "Suzume
  // no Tojimari", "Belle" vs synonym "Belle: Ryuu to Sobakasu no
  // Hime"); dropping it hid every English-only release. Later
  // variants that are a strict prefix of another candidate are
  // franchise-only synonyms ("My Hero Academia") and still drop.
  final List<List<String>> candidates = <List<String>>[];
  final List<int> candidateOrigin = <int>[];
  for (int i = 0; i < titleVariants.length; i++) {
    final List<String> t = _stripSeasonSuffix(titleTokens(titleVariants[i]));
    if (t.length < 2 &&
        !(t.length == 1 &&
            t.single.length >= 3 &&
            RegExp(r'[a-z]').hasMatch(t.single))) {
      continue;
    }
    if (!candidates.any((List<String> c) => c.join(' ') == t.join(' '))) {
      candidates.add(t);
      candidateOrigin.add(i);
    }
  }
  final List<List<String>> full = <List<String>>[
    for (int i = 0; i < candidates.length; i++)
      if (candidateOrigin[i] == 0 ||
          !candidates.any(
            (List<String> other) =>
                other.length > candidates[i].length &&
                other.sublist(0, candidates[i].length).join(' ') ==
                    candidates[i].join(' '),
          ))
        candidates[i],
  ];
  // 2.4.7 coverage: some movies showed NO torrent sources at all
  // (user report) because releases drop the generic movie words
  // AniList carries ("Gekijouban Hibike! Euphonium: Chikai no
  // Finale" is released as "Hibike Euphonium Chikai no Finale";
  // "Free! Road to the World: The Dream" as "Free Road to the
  // World - Yume"). Extra candidates keep the DISTINGUISHING
  // subtitle required — they only drop generic movie tokens, a
  // leading "the", or a short trailing colon segment when what
  // remains is already a full specific title (4+ tokens, so
  // "My Hero Academia: Two Heroes" can never shrink to the
  // franchise). See _movieExtraCandidates.
  final List<List<String>> all = <List<String>>[...full];
  for (int i = 0; i < titleVariants.length; i++) {
    for (final List<String> extra in _movieExtraCandidates(
      titleVariants[i],
      // Trailing-segment drop only from the primary (English)
      // title: a romaji head can be a 4-token franchise name
      // ("Boku no Hero Academia") that no length floor can tell
      // apart from a specific title, and it let Movie 04 You're
      // Next back onto the Two Heroes page.
      allowHeadDrop: i == 0,
    )) {
      if (!all.any((List<String> c) => c.join(' ') == extra.join(' '))) {
        all.add(extra);
      }
    }
  }
  for (final List<String> candidate in all) {
    if (_movieCandidateMatches(releaseTokens, candidate)) return true;
  }
  return false;
}

/// Generic movie words releases freely drop. "the" only goes with
/// "the movie" / "the film" — it is part of real subtitles
/// ("Road to the World") and must survive there.
List<String> _stripMovieTokens(List<String> tokens) {
  const Set<String> generic = <String>{
    'movie',
    'film',
    'gekijouban',
    'gekijoban',
  };
  final List<String> out = <String>[];
  for (int i = 0; i < tokens.length; i++) {
    final String t = tokens[i];
    if (generic.contains(t)) continue;
    if (t == 'the' &&
        i + 1 < tokens.length &&
        generic.contains(tokens[i + 1])) {
      continue;
    }
    out.add(t);
  }
  return out;
}

/// Extra movie candidates for one variant (2.4.7, see
/// [matchesMovie]). Every candidate still contains the movie's
/// distinguishing subtitle; none is a bare franchise name.
List<List<String>> _movieExtraCandidates(
  String variant, {
  required bool allowHeadDrop,
}) {
  final List<List<String>> out = <List<String>>[];
  void add(List<String> tokens) {
    final List<String> t = _stripSeasonSuffix(tokens);
    if (t.length < 2) return;
    if (out.any((List<String> c) => c.join(' ') == t.join(' '))) return;
    out.add(t);
  }

  final List<String> full = _stripSeasonSuffix(titleTokens(variant));
  final List<String> segments = variant
      .split(':')
      .map((String s) => s.trim())
      .where((String s) => s.isNotEmpty)
      .toList();
  final List<String> firstSegment = segments.isEmpty
      ? const <String>[]
      : titleTokens(segments.first);

  // Movie-token-stripped full title — only when a subtitle
  // survives the strip (what remains is more than the franchise
  // segment): "Sword Art Online the Movie: Ordinal Scale" ->
  // [sword art online ordinal scale]; "Cardcaptor Sakura: The
  // Movie" -> [cardcaptor sakura] is franchise-only, rejected.
  final List<String> stripped = _stripMovieTokens(full);
  if (stripped.length >= 2 &&
      stripped.join(' ') != full.join(' ') &&
      stripped.length > firstSegment.length) {
    add(stripped);
  }
  // Leading "the" dropped in releases ("The End of Evangelion"
  // released as "End of Evangelion").
  if (full.length >= 3 && full.first == 'the') {
    add(full.sublist(1));
  }
  if (segments.length >= 2) {
    final List<String> lastSegment = titleTokens(segments.last);
    // Base + final subtitle, middle segments dropped:
    // "Sound! Euphonium the Movie: Our Promise: A Brand New Day"
    // -> [sound euphonium a brand new day].
    if (segments.length >= 3) {
      add(<String>[
        ..._stripMovieTokens(firstSegment),
        ..._stripMovieTokens(lastSegment),
      ]);
    }
    // Trailing segment dropped when what remains is already a
    // specific 4+ token title: "Free! Road to the World: The
    // Dream" -> [free road to the world]. The 4-token floor is
    // what keeps "My Hero Academia: Two Heroes" (3-token
    // franchise remainder) and "Detective Conan: The Crimson
    // Love Letter" (2) from ever shrinking to the franchise.
    final List<String> head = titleTokens(
      segments.sublist(0, segments.length - 1).join(':'),
    );
    // The floor applies AFTER movie-token stripping: "Sword Art
    // Online the Movie: Ordinal Scale" head strips to the
    // 3-token franchise and must not qualify.
    final List<String> headStripped = _stripMovieTokens(head);
    if (allowHeadDrop && headStripped.length >= 4 && lastSegment.length <= 4) {
      add(headStripped);
    }
    // Final subtitle alone when it is specific (3+ tokens):
    // "Free! Movie 3: Road to the World - Yume" ->
    // [road to the world yume]. "Two Heroes" (2) never qualifies.
    final List<String> lastStripped = _stripMovieTokens(lastSegment);
    if (lastStripped.length >= 3) add(lastStripped);
  }
  return out;
}

/// True when [candidate] matches [releaseTokens] (contiguous run,
/// joined spelling, or subsequence-in-window) AND the match is
/// not immediately followed by a sequel number — "Cardcaptor
/// Sakura the Movie 2: The Sealed Card" is not "Cardcaptor
/// Sakura: The Movie", "Ne Zha 2" is not "Ne Zha", "BanG Dream!
/// Film Live 2nd Stage" is not "Film Live" (all three were
/// topping their movie pages, live-probed 2026-12-06). A year
/// after the title is metadata, never a sequel number.
bool _movieCandidateMatches(
  List<String> releaseTokens,
  List<String> candidate,
) {
  bool sequelAfter(int endIndex) {
    if (endIndex >= releaseTokens.length) return false;
    final String next = releaseTokens[endIndex];
    final RegExpMatch? ordinal = RegExp(r'^(\d+)(st|nd|rd|th)$')
        .firstMatch(next);
    if (ordinal != null) return int.parse(ordinal.group(1)!) >= 2;
    if (!RegExp(r'^\d+$').hasMatch(next)) return false;
    final int n = int.parse(next);
    return n >= 2 && n < 1900;
  }

  // Contiguous run.
  for (int i = 0; i + candidate.length <= releaseTokens.length; i++) {
    bool same = true;
    for (int j = 0; j < candidate.length; j++) {
      if (releaseTokens[i + j] != candidate[j]) {
        same = false;
        break;
      }
    }
    if (same && !sequelAfter(i + candidate.length)) return true;
  }
  // Joined one-word/spaced spelling.
  final String joined = candidate.join();
  if (joined.length >= 6) {
    for (int i = 0; i < releaseTokens.length; i++) {
      final StringBuffer run = StringBuffer();
      for (int j = i; j < releaseTokens.length && j < i + 8; j++) {
        run.write(releaseTokens[j]);
        if (run.length == joined.length) {
          if (run.toString() == joined && !sequelAfter(j + 1)) return true;
          break;
        }
        if (run.length > joined.length) break;
      }
    }
  }
  // Subsequence within a window (release inserts "Movie 1",
  // "the Movie", a year, etc. between title tokens).
  for (int start = 0; start < releaseTokens.length; start++) {
    if (releaseTokens[start] != candidate.first) continue;
    int matched = 1;
    int i = start + 1;
    while (matched < candidate.length && i < releaseTokens.length) {
      if (releaseTokens[i] == candidate[matched]) matched++;
      i++;
    }
    if (matched == candidate.length &&
        i - start <= candidate.length + 3 &&
        !sequelAfter(i)) {
      return true;
    }
  }
  return false;
}

/// True when a release may answer a TV EPISODE search: movies,
/// specials and spin-off markers must not appear in an
/// episode's list (2.4.5 — MHA torrent list showed Movie 04,
/// Vigilantes/Illegals and the Memories special). A marker the
/// title variants themselves carry is allowed.
bool episodeReleaseAllows(String rawTitle, List<String> titleVariants) {
  final List<String> releaseTokens = titleTokens(rawTitle);
  final Set<String> variantTokens = <String>{
    for (final String v in titleVariants) ...titleTokens(v),
  };
  const Set<String> markers = <String>{
    'movie',
    'special',
    'speacial',
    'ova',
    'ona',
    'vigilantes',
    'illegals',
  };
  for (final String marker in markers) {
    if (releaseTokens.contains(marker) && !variantTokens.contains(marker)) {
      return false;
    }
  }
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
    this.mandarinDub = false,
    this.cantoneseDub = false,
    this.raw = false,
    this.subtitleOnly = false,
  });

  final bool dualAudio;
  final bool multiSubs;
  final bool engSub;
  final bool engDub;

  /// 2.4.12: Chinese dubs — 国语/國語/普通话/国配/台配 (Mandarin),
  /// 粤语/粵語/粤配/港配 (Cantonese).
  final bool mandarinDub;
  final bool cantoneseDub;
  final bool raw;

  /// Subtitle file only (no video) — never the default pick.
  final bool subtitleOnly;

  /// Rank inside one quality tier (lower = better): subtitled
  /// releases first, plain releases next, raw below those,
  /// subtitle-only last.
  int get subRank {
    if (subtitleOnly) return 3;
    if (raw) return 2;
    if (dualAudio ||
        multiSubs ||
        engSub ||
        engDub ||
        mandarinDub ||
        cantoneseDub) {
      return 0;
    }
    return 1;
  }

  /// Short badge labels for the result row.
  List<String> get badges {
    final List<String> out = <String>[];
    if (dualAudio) out.add('Dual-Audio');
    if (multiSubs) out.add('Multi-Subs');
    if (engSub) out.add('Eng Sub');
    if (engDub) out.add('English Dub');
    if (mandarinDub) out.add('Mandarin Dub');
    if (cantoneseDub) out.add('Cantonese Dub');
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
    mandarinDub: isMandarinDubTitle(title),
    cantoneseDub: isCantoneseDubTitle(title),
    raw: raw,
    subtitleOnly: subtitleOnly && !raw,
  );
}

/// Chinese dub language for a torrent search (2.4.12).
enum ChineseDub { mandarin, cantonese }

const List<String> _mandarinMarkers = <String>[
  '国语',
  '國語',
  '普通话',
  '普通話',
  '国配',
  '國配',
  '台配',
  '华语',
  '華語',
];
const List<String> _cantoneseMarkers = <String>[
  '粤语',
  '粵語',
  '粤配',
  '粵配',
  '港配',
  '廣東話',
  '广东话',
];

/// True when a release title says it carries a Mandarin dub. Pure —
/// unit-tested.
bool isMandarinDubTitle(String title) {
  final String t = title.toLowerCase();
  return _mandarinMarkers.any(title.contains) ||
      RegExp(r'\bmandarin\b').hasMatch(t) ||
      RegExp(r'\b(?:chi|chn|chinese)[ ._-]?dub').hasMatch(t);
}

/// True when a release title says it carries a Cantonese dub. Pure —
/// unit-tested.
bool isCantoneseDubTitle(String title) {
  final String t = title.toLowerCase();
  return _cantoneseMarkers.any(title.contains) ||
      RegExp(r'\bcantonese\b').hasMatch(t);
}

/// True when a release carries the wanted Chinese dub.
bool hasChineseDub(String title, ChineseDub dub) => switch (dub) {
  ChineseDub.mandarin => isMandarinDubTitle(title),
  ChineseDub.cantonese => isCantoneseDubTitle(title),
};

/// Search keywords for a Chinese dub, most common first.
List<String> chineseDubKeywords(ChineseDub dub) => switch (dub) {
  ChineseDub.mandarin => const <String>['国语', '國語', 'Mandarin'],
  ChineseDub.cantonese => const <String>['粤语', '粵語', 'Cantonese'],
};

final RegExp _hanRun = RegExp(r'[\u4e00-\u9fff]{2,}');

/// Title match that also understands Chinese names (2.4.12): Chinese
/// dub releases are often named only in Chinese ("[字幕组][海贼王]
/// [1000][国语]"), which [matchesAnimeTitle]'s Latin tokens cannot
/// see. A variant made of Han characters matches when the release
/// contains it verbatim.
bool matchesAnimeTitleCjk(String rawTitle, List<String> titleVariants) {
  if (matchesAnimeTitle(rawTitle, titleVariants)) return true;
  for (final String v in titleVariants) {
    for (final RegExpMatch m in _hanRun.allMatches(v)) {
      if (rawTitle.contains(m.group(0)!)) return true;
    }
  }
  return false;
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
  final double value = double.tryParse(m.group(1)!.replaceAll(',', '')) ?? 0;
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
  return bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();
}
