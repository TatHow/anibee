/// Per-anime translation glossary (2.6.0) — the "Get context" button.
///
/// Built from AniList: the show's titles, its characters (romaji +
/// native names) and its synopsis. Each entry decides how a name is
/// written in the translation, following the user's hybrid rule
/// (2026-12-09): names that read better in English stay English
/// ("One Piece", "Monkey D. Luffy"), Japanese names keep their kanji
/// ("光月おでん"). The deterministic rule: for kanji-reading targets
/// (Chinese, Japanese) a name whose native form contains kanji is
/// written natively; a katakana-only native name (ワンピース,
/// モンキー・D・ルフィ) means the name is a foreign word in Japanese
/// too, so the English form is kept. Other targets keep English /
/// romaji. Every entry can be overridden in the glossary editor.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'ai_languages.dart';

class GlossaryEntry {
  GlossaryEntry({
    required this.source,
    this.native = '',
    List<String>? aliases,
    List<String>? nativeAliases,
    this.kind = 'character',
    this.custom,
    this.main = false,
  }) : aliases = aliases ?? <String>[],
       nativeAliases = nativeAliases ?? <String>[];

  factory GlossaryEntry.fromJson(Map<String, dynamic> j) => GlossaryEntry(
    source: '${j['s'] ?? ''}',
    native: '${j['n'] ?? ''}',
    aliases: <String>[
      for (final Object? a in (j['a'] as List<dynamic>? ?? <dynamic>[])) '$a',
    ],
    nativeAliases: <String>[
      for (final Object? a in (j['na'] as List<dynamic>? ?? <dynamic>[])) '$a',
    ],
    kind: '${j['k'] ?? 'character'}',
    custom: j['c'] as String?,
    main: j['m'] == true,
  );

  /// English / romaji form ("Kozuki Oden", "One Piece").
  String source;

  /// Native Japanese form ("光月おでん", "ワンピース"); may be empty.
  String native;

  /// Shorter English forms that also name this entry ("Oden").
  List<String> aliases;

  /// Native forms of [aliases], same order; '' when unknown.
  List<String> nativeAliases;

  /// title | character | term
  String kind;

  /// The user's own output, overriding the rule.
  String? custom;

  /// A main character (always offered to the model in audio mode).
  bool main;

  Map<String, dynamic> toJson() => <String, dynamic>{
    's': source,
    if (native.isNotEmpty) 'n': native,
    if (aliases.isNotEmpty) 'a': aliases,
    if (nativeAliases.isNotEmpty) 'na': nativeAliases,
    'k': kind,
    if (custom != null) 'c': custom,
    if (main) 'm': true,
  };

  /// True when the rule writes this entry natively for [target].
  bool usesNative(String target) {
    if (native.trim().isEmpty) return false;
    if (target.toLowerCase() == 'ja') return true;
    return isKanjiTarget(target) && containsHan(native);
  }

  /// How the full name is written in [target].
  String outputFor(String target) {
    final String? c = custom?.trim();
    if (c != null && c.isNotEmpty) return c;
    return usesNative(target) ? native.trim() : source.trim();
  }

  /// How alias [i] is written in [target].
  String aliasOutputFor(int i, String target) {
    final String? c = custom?.trim();
    final bool writesNative = c != null && c.isNotEmpty
        ? c == native.trim()
        : usesNative(target);
    if (c != null && c.isNotEmpty && !writesNative) return c;
    if (!writesNative) return aliases[i];
    if (i < nativeAliases.length && nativeAliases[i].isNotEmpty) {
      return nativeAliases[i];
    }
    return native.trim();
  }
}

class AnimeGlossary {
  AnimeGlossary({
    required this.anilistId,
    this.title = '',
    this.context = '',
    List<GlossaryEntry>? entries,
    this.builtAt,
  }) : entries = entries ?? <GlossaryEntry>[];

  factory AnimeGlossary.fromJson(Map<String, dynamic> j) => AnimeGlossary(
    anilistId: (j['id'] as num?)?.toInt() ?? 0,
    title: '${j['t'] ?? ''}',
    context: '${j['ctx'] ?? ''}',
    entries: <GlossaryEntry>[
      for (final dynamic e in (j['e'] as List<dynamic>? ?? <dynamic>[]))
        if (e is Map<String, dynamic>) GlossaryEntry.fromJson(e),
    ],
    builtAt: DateTime.tryParse('${j['at'] ?? ''}'),
  );

  final int anilistId;
  String title;

  /// Short premise / tone note given to the model with every batch.
  String context;
  List<GlossaryEntry> entries;
  DateTime? builtAt;

  bool get isEmpty => entries.isEmpty && context.trim().isEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': anilistId,
    't': title,
    'ctx': context,
    'e': <Map<String, dynamic>>[for (final GlossaryEntry e in entries) e.toJson()],
    if (builtAt != null) 'at': builtAt!.toIso8601String(),
  };

  /// Glossary lines for a prompt: only entries that [sourceText]
  /// mentions (plus main characters when [includeMain]), capped.
  List<String> promptLines(
    String sourceText,
    String target, {
    bool japaneseSource = false,
    bool includeMain = false,
    int max = 24,
  }) {
    final List<String> out = <String>[];
    final Set<GlossaryEntry> picked = <GlossaryEntry>{};
    final String norm = japaneseSource ? '' : _normalizedPhraseText(sourceText);
    for (final GlossaryEntry e in entries) {
      if (out.length >= max) break;
      final bool hit = japaneseSource
          ? _mentionsNative(e, sourceText)
          : _mentionsEnglish(e, norm);
      if (!hit && !(includeMain && e.main)) continue;
      if (!picked.add(e)) continue;
      out.add(_entryLine(e, target, japaneseSource));
    }
    return out;
  }

  String _entryLine(GlossaryEntry e, String target, bool japaneseSource) {
    final String full = e.outputFor(target);
    final StringBuffer sb = StringBuffer();
    if (japaneseSource) {
      final String src = e.native.isNotEmpty ? e.native : e.source;
      sb.write('$src (${e.source}) → $full');
      for (int i = 0; i < e.nativeAliases.length && i < e.aliases.length; i++) {
        final String na = e.nativeAliases[i];
        if (na.isEmpty || na == e.native) continue;
        sb.write('; $na → ${e.aliasOutputFor(i, target)}');
      }
    } else {
      sb.write('${e.source} → $full');
      for (int i = 0; i < e.aliases.length; i++) {
        final String alias = e.aliases[i];
        if (alias.length < 2) continue;
        sb.write('; $alias → ${e.aliasOutputFor(i, target)}');
      }
    }
    return sb.toString();
  }

  /// Replace mentions with their target forms (for translators that
  /// take no glossary — Apple Translate). Only entries written
  /// natively change; English-kept names are already right.
  String substitute(String text, String target) {
    String out = text;
    for (final GlossaryEntry e in entries) {
      if (!e.usesNative(target) && (e.custom ?? '').trim().isEmpty) continue;
      final String full = e.outputFor(target);
      if (full == e.source) continue;
      out = _replaceWord(out, e.source, full);
      for (int i = 0; i < e.aliases.length; i++) {
        if (e.aliases[i].length < 3) continue;
        out = _replaceWord(out, e.aliases[i], e.aliasOutputFor(i, target));
      }
    }
    return out;
  }

  /// Strings that help the speech recognizer spell names.
  List<String> speechHints() => <String>[
    for (final GlossaryEntry e in entries) ...<String>[
      if (e.native.isNotEmpty) e.native,
      for (final String a in e.nativeAliases)
        if (a.isNotEmpty) a,
    ],
  ];
}

String _replaceWord(String text, String word, String replacement) {
  if (word.trim().isEmpty) return text;
  return text.replaceAllMapped(
    RegExp(
      '(?<![A-Za-z])${RegExp.escape(word)}(?![A-Za-z])',
      caseSensitive: false,
    ),
    (_) => replacement,
  );
}

// ------------------------------------------------------------ matching

const Set<String> _stopWords = <String>{
  'the', 'and', 'you', 'king', 'man', 'god', 'boy', 'girl', 'one', 'two',
  'big', 'red', 'blue', 'black', 'white', 'green', 'old', 'new', 'mom',
  'dad', 'sir', 'lady', 'lord', 'captain', 'doctor', 'master', 'little',
};

/// Matching key for a romanized word: lowercase letters/digits, long
/// vowels folded so "Tanjirou" (AniList) matches "Tanjiro" (subs).
String romajiKey(String word) {
  String s = word.toLowerCase();
  s = s
      .replaceAll('ō', 'o')
      .replaceAll('ū', 'u')
      .replaceAll('ā', 'a')
      .replaceAll('ē', 'e')
      .replaceAll('ī', 'i');
  s = s.replaceAll(RegExp(r'[^a-z0-9]'), '');
  s = s.replaceAll('ou', 'o').replaceAll('oo', 'o').replaceAll('uu', 'u');
  return s;
}

String _normalizedPhraseText(String text) {
  final Iterable<String> words = text
      .split(RegExp(r'[^A-Za-z0-9À-ɏĀ-ſ]+'))
      .where((String w) => w.isNotEmpty)
      .map(romajiKey);
  return ' ${words.join(' ')} ';
}

String _phraseKey(String phrase) => phrase
    .split(RegExp(r'[^A-Za-z0-9À-ɏĀ-ſ]+'))
    .where((String w) => w.isNotEmpty)
    .map(romajiKey)
    .join(' ');

bool _mentionsEnglish(GlossaryEntry e, String normalizedText) {
  bool has(String phrase) {
    final String k = _phraseKey(phrase);
    if (k.length < 3) return false;
    if (!k.contains(' ') && _stopWords.contains(k)) return false;
    return normalizedText.contains(' $k ');
  }

  if (has(e.source)) return true;
  for (final String a in e.aliases) {
    if (has(a)) return true;
  }
  return false;
}

bool _mentionsNative(GlossaryEntry e, String text) {
  final String compact = text.replaceAll(RegExp(r'\s'), '');
  bool has(String s) {
    final String k = s.replaceAll(RegExp(r'[\s・･=＝]'), '');
    return k.length >= 2 && compact.contains(k);
  }

  if (has(e.native)) return true;
  for (final String a in e.nativeAliases) {
    if (has(a)) return true;
  }
  // Recognisers sometimes write names in Latin letters.
  return _mentionsEnglish(e, _normalizedPhraseText(text));
}

// ------------------------------------------------------------ building

/// Any CJK ideograph (kanji / hanzi), including 々.
bool containsHan(String s) =>
    RegExp(r'[㐀-䶿一-鿿豈-﫿々]').hasMatch(s);

bool _isKana(String ch) => RegExp(r'[぀-ヿㇰ-ㇿｦ-ﾟ]').hasMatch(ch);

/// Split a native name into parts: on spaces / ・ / ＝, else at a
/// kanji→kana boundary ("光月おでん" → 光月, おでん). One part when no
/// split is visible (all-kanji names like 竈門炭治郎).
List<String> splitNativeName(String native) {
  final List<String> parts = native
      .split(RegExp(r'[\s　・･=＝]+'))
      .where((String p) => p.isNotEmpty)
      .toList();
  if (parts.length > 1) return parts;
  final String s = native.trim();
  if (s.isEmpty) return <String>[];
  final List<String> runs = <String>[];
  final StringBuffer cur = StringBuffer();
  bool? curKana;
  for (final String ch in s.split('')) {
    // The long-vowel mark belongs to whatever run it follows.
    final bool kana = ch == 'ー' ? (curKana ?? true) : _isKana(ch);
    if (curKana != null && kana != curKana) {
      runs.add(cur.toString());
      cur.clear();
    }
    cur.write(ch);
    curKana = kana;
  }
  if (cur.isNotEmpty) runs.add(cur.toString());
  // Only a clean "kanji family + kana given" split is trusted.
  if (runs.length == 2 && containsHan(runs[0]) && !containsHan(runs[1])) {
    return runs;
  }
  return <String>[s];
}

/// Build a character entry from AniList name fields. [full] is in
/// Western order ("Oden Kouzuki"); the source keeps that order, and
/// the aliases are the given and family names.
GlossaryEntry characterEntry({
  required String full,
  String? native,
  String? first,
  String? last,
  bool main = false,
}) {
  final String nat = (native ?? '').trim();
  final List<String> words = full
      .split(RegExp(r'\s+'))
      .where((String w) => w.isNotEmpty)
      .toList();
  final List<String> aliases = <String>[];
  final List<String> nativeAliases = <String>[];
  final List<String> natParts = splitNativeName(nat);
  final bool hanName = containsHan(nat);
  if (words.length >= 2) {
    // Given name, family name (Western order in AniList's `full`).
    final String given = (first ?? '').trim().isNotEmpty
        ? first!.trim()
        : words.first;
    final String family = (last ?? '').trim().isNotEmpty
        ? last!.trim()
        : words.last;
    String nGiven = '';
    String nFamily = '';
    if (natParts.length == 2 && words.length == 2) {
      if (hanName) {
        nFamily = natParts[0];
        nGiven = natParts[1];
      } else {
        nGiven = natParts[0];
        nFamily = natParts[1];
      }
    } else if (natParts.length == words.length && !hanName) {
      nGiven = natParts.first;
      nFamily = natParts.last;
    }
    // Always given then family, so the model's split can fill them.
    aliases
      ..add(given)
      ..add(family);
    nativeAliases
      ..add(nGiven)
      ..add(nFamily);
    // Subtitles usually write Japanese names family-first ("Kozuki
    // Oden"); match that order too.
    if (words.length == 2) {
      aliases.add('${words[1]} ${words[0]}');
      nativeAliases.add(nat);
    }
  }
  return GlossaryEntry(
    source: full.trim(),
    native: nat,
    aliases: aliases,
    nativeAliases: nativeAliases,
    main: main,
  );
}

const String kGlossaryQuery = r'''
query ($id: Int) {
  Media(id: $id, type: ANIME) {
    title { romaji english native }
    synonyms
    description(asHtml: false)
    characters(sort: [ROLE, RELEVANCE, ID], perPage: 50) {
      edges { role node { name { full native first last alternative } } }
    }
  }
}
''';

/// Build a glossary from an AniList `Media` response (pure).
AnimeGlossary glossaryFromAnilist(int anilistId, Map<String, dynamic> data) {
  final Map<String, dynamic> media =
      (data['Media'] as Map<String, dynamic>?) ?? <String, dynamic>{};
  final Map<String, dynamic> title =
      (media['title'] as Map<String, dynamic>?) ?? <String, dynamic>{};
  final String english = '${title['english'] ?? ''}'.trim();
  final String romaji = '${title['romaji'] ?? ''}'.trim();
  final String native = '${title['native'] ?? ''}'.trim();
  final List<GlossaryEntry> entries = <GlossaryEntry>[];
  final String mainTitle = english.isNotEmpty ? english : romaji;
  if (mainTitle.isNotEmpty) {
    entries.add(
      GlossaryEntry(
        source: mainTitle,
        native: native,
        aliases: <String>[
          if (romaji.isNotEmpty && romaji != mainTitle) romaji,
        ],
        kind: 'title',
      ),
    );
  }
  final Set<String> seen = <String>{mainTitle.toLowerCase()};
  final Map<String, dynamic> chars =
      (media['characters'] as Map<String, dynamic>?) ?? <String, dynamic>{};
  for (final dynamic edge in (chars['edges'] as List<dynamic>? ?? <dynamic>[])) {
    if (edge is! Map<String, dynamic>) continue;
    final Map<String, dynamic>? node = edge['node'] as Map<String, dynamic>?;
    final Map<String, dynamic>? name = node?['name'] as Map<String, dynamic>?;
    if (name == null) continue;
    final String full = '${name['full'] ?? ''}'.trim();
    if (full.isEmpty || !seen.add(full.toLowerCase())) continue;
    entries.add(
      characterEntry(
        full: full,
        native: name['native'] as String?,
        first: name['first'] as String?,
        last: name['last'] as String?,
        main: edge['role'] == 'MAIN',
      ),
    );
  }
  return AnimeGlossary(
    anilistId: anilistId,
    title: mainTitle,
    context: cleanSynopsis('${media['description'] ?? ''}', maxChars: 420),
    entries: entries,
    builtAt: DateTime.now(),
  );
}

/// Strip AniList's markup and source notes; trim to a sentence end.
String cleanSynopsis(String raw, {int maxChars = 420}) {
  String s = raw
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll(RegExp(r'\(Source:[^)]*\)', caseSensitive: false), '')
      .replaceAll(RegExp(r'\[Written by[^\]]*\]', caseSensitive: false), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (s.length <= maxChars) return s;
  final String cut = s.substring(0, maxChars);
  final int end = cut.lastIndexOf('. ');
  return end > 80 ? cut.substring(0, end + 1) : '${cut.trimRight()}…';
}

/// Merge a fresh AniList glossary with the saved one: user edits
/// (custom outputs, added terms, edited context) survive a rebuild.
AnimeGlossary mergeGlossary(AnimeGlossary fresh, AnimeGlossary? old) {
  if (old == null) return fresh;
  final Map<String, GlossaryEntry> oldBySource = <String, GlossaryEntry>{
    for (final GlossaryEntry e in old.entries) e.source.toLowerCase(): e,
  };
  for (final GlossaryEntry e in fresh.entries) {
    final GlossaryEntry? o = oldBySource.remove(e.source.toLowerCase());
    if (o?.custom != null) e.custom = o!.custom;
  }
  // Terms the user added by hand.
  for (final GlossaryEntry o in oldBySource.values) {
    if (o.kind == 'term' || o.custom != null) fresh.entries.add(o);
  }
  return fresh;
}

/// Saved glossaries, one per AniList id.
class GlossaryStore {
  static String _key(int id) => 'ai_glossary_$id';

  Future<AnimeGlossary?> load(int anilistId) async {
    try {
      final SharedPreferences p = await SharedPreferences.getInstance();
      final String? raw = p.getString(_key(anilistId));
      if (raw == null) return null;
      return AnimeGlossary.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> save(AnimeGlossary g) async {
    final SharedPreferences p = await SharedPreferences.getInstance();
    await p.setString(_key(g.anilistId), jsonEncode(g.toJson()));
  }

  Future<void> delete(int anilistId) async {
    final SharedPreferences p = await SharedPreferences.getInstance();
    await p.remove(_key(anilistId));
  }
}
