/// Chinese subtitle detection (2.4.11).
///
/// Chinese tracks arrive under many names: online sources label them
/// "Chinese", "Chinese (Simplified)", "Chinese - Traditional",
/// "zh-Hans", "zh-TW"; fansub MKVs (torrents) carry titles like
/// "简体中文", "繁體中文", "简日双语", "CHS", "CHT", "SC", "TC"; mpv
/// reports the container's ISO 639 code ('chi', 'zho', 'zh',
/// 'zh-Hans', …). This file maps all of those to one of three
/// buckets so the player can honour Settings → Player → Subtitle
/// language = Chinese (Simplified) / Chinese (Traditional).
/// Pure — unit-tested.
library;

/// Which Chinese script a subtitle track carries.
enum ChineseScript {
  /// 简体 — Mainland / Singapore.
  simplified,

  /// 繁體 — Taiwan / Hong Kong / Macau.
  traditional,

  /// Chinese, script not stated ("Chinese", 'chi', 'zh', "中文").
  unspecified,
}

/// Subtitle-language setting values for Chinese.
const String kSubLangChineseSimplified = 'zh-hans';
const String kSubLangChineseTraditional = 'zh-hant';

/// True for the two Chinese subtitle-language setting values.
bool isChineseSubtitleLanguage(String language) =>
    language == kSubLangChineseSimplified ||
    language == kSubLangChineseTraditional;

/// The script a preference asks for, or null when [language] is
/// not a Chinese preference.
ChineseScript? chineseScriptForLanguage(String language) {
  switch (language) {
    case kSubLangChineseSimplified:
      return ChineseScript.simplified;
    case kSubLangChineseTraditional:
      return ChineseScript.traditional;
    default:
      return null;
  }
}

// Whole-token markers (label split on non-alphanumerics, lowercase).
const Set<String> _simplifiedTokens = <String>{
  'chs',
  'sc',
  'gb',
  'hans',
  'zhs',
  'zhcn',
  'zhhans',
  'zhsg',
  'simplified',
  'simp',
  'mainland',
  'prc',
};
const Set<String> _traditionalTokens = <String>{
  'cht',
  'tc',
  'big5',
  'hant',
  'zht',
  'zhtw',
  'zhhk',
  'zhmo',
  'zhhant',
  'traditional',
  'trad',
  'taiwan',
  'taiwanese',
  'hongkong',
};
const Set<String> _chineseTokens = <String>{
  'chinese',
  'chi',
  'zho',
  'zh',
  'chn',
  'mandarin',
  'cantonese',
  'yue',
};

// CJK markers — matched as substrings (CJK has no word breaks).
const List<String> _simplifiedCjk = <String>['简', '简体', '简中'];
const List<String> _traditionalCjk = <String>['繁', '繁體', '繁体', '繁中', '正體'];
const List<String> _chineseCjk = <String>[
  '中文',
  '中字',
  '汉语',
  '漢語',
  '华语',
  '華語',
  '国语',
  '國語',
  '普通话',
  '粤语',
  '粵語',
  '中日',
  '中英',
];

/// Normalize "zh-Hans" / "zh_TW" / "Chinese (Simplified)" into
/// lowercase tokens, also emitting joined pairs so 'zh-cn' becomes
/// both 'zh', 'cn' and 'zhcn', and "Hong Kong" becomes 'hongkong'.
List<String> _tokens(String s) {
  final List<String> parts = s
      .toLowerCase()
      .split(RegExp(r'[^a-z0-9]+'))
      .where((String p) => p.isNotEmpty)
      .toList();
  return <String>[
    ...parts,
    for (int i = 0; i + 1 < parts.length; i++) parts[i] + parts[i + 1],
  ];
}

ChineseScript? _scriptOf(String text) {
  final String raw = text.trim();
  if (raw.isEmpty) return null;
  final List<String> tokens = _tokens(raw);
  final bool trad =
      tokens.any(_traditionalTokens.contains) ||
      _traditionalCjk.any(raw.contains);
  final bool simp =
      tokens.any(_simplifiedTokens.contains) ||
      _simplifiedCjk.any(raw.contains);
  // 'sc'/'tc'/'gb' alone are too generic to mean Chinese unless
  // they are the whole label (fansub "SC"/"TC" tracks) or appear
  // next to another Chinese marker.
  final bool chinese =
      tokens.any(_chineseTokens.contains) ||
      _chineseCjk.any(raw.contains) ||
      _simplifiedCjk.any(raw.contains) ||
      _traditionalCjk.any(raw.contains);
  final bool strongScript =
      tokens.any(
        (String t) =>
            (_simplifiedTokens.contains(t) || _traditionalTokens.contains(t)) &&
            t != 'sc' &&
            t != 'tc' &&
            t != 'gb' &&
            t != 'simp' &&
            t != 'trad' &&
            t != 'mainland' &&
            t != 'prc',
      ) ||
      tokens.length == 1;
  if (!chinese && !strongScript) return null;
  // Both scripts named (e.g. "简繁双语", "CHS&CHT") — Simplified
  // comes first in such labels by convention; treat as Simplified.
  if (simp) return ChineseScript.simplified;
  if (trad) return ChineseScript.traditional;
  if (chinese) return ChineseScript.unspecified;
  return null;
}

/// Classify a subtitle track by its visible [label] (track title)
/// and its [code] (mpv language code). Returns null when the track
/// is not Chinese. A script found in either wins over an unspecified
/// Chinese marker in the other ("Chinese" titled track with code
/// 'zh-TW' → Traditional).
ChineseScript? chineseScriptOf(String? label, String? code) {
  final ChineseScript? fromLabel = _scriptOf(label ?? '');
  final ChineseScript? fromCode = _scriptOf(code ?? '');
  if (fromLabel == null) return fromCode;
  if (fromLabel == ChineseScript.unspecified &&
      fromCode != null &&
      fromCode != ChineseScript.unspecified) {
    return fromCode;
  }
  return fromLabel;
}

/// True when the track is Chinese in any script.
bool isChineseSubtitle(String? label, String? code) =>
    chineseScriptOf(label, code) != null;

/// Rank of a Chinese track for the wanted [script]: 0 = exact
/// script, 1 = script not stated, 2 = the other script, null = not
/// Chinese. Lower is better.
int? chineseMatchRank(String? label, String? code, ChineseScript script) {
  final ChineseScript? got = chineseScriptOf(label, code);
  if (got == null) return null;
  if (got == script) return 0;
  if (got == ChineseScript.unspecified) return 1;
  return 2;
}
