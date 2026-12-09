/// Target languages for AI subtitles (2.6.0).
///
/// The list is the languages Apple's Translation framework covers
/// (the fallback engine), so every entry works on some engine. Codes
/// are BCP-47 as Apple's frameworks take them; [gtxCode] maps to the
/// Google endpoint the online engine uses.
library;

class AiLanguage {
  const AiLanguage(this.code, this.name, this.nativeName);
  final String code;
  final String name;
  final String nativeName;

  String get label => name == nativeName ? name : '$name · $nativeName';
}

const List<AiLanguage> kAiLanguages = <AiLanguage>[
  AiLanguage('zh-Hans', 'Chinese (Simplified)', '简体中文'),
  AiLanguage('zh-Hant', 'Chinese (Traditional)', '繁體中文'),
  AiLanguage('en', 'English', 'English'),
  AiLanguage('ja', 'Japanese', '日本語'),
  AiLanguage('ko', 'Korean', '한국어'),
  AiLanguage('es', 'Spanish', 'Español'),
  AiLanguage('fr', 'French', 'Français'),
  AiLanguage('de', 'German', 'Deutsch'),
  AiLanguage('it', 'Italian', 'Italiano'),
  AiLanguage('pt-BR', 'Portuguese (Brazil)', 'Português'),
  AiLanguage('ru', 'Russian', 'Русский'),
  AiLanguage('uk', 'Ukrainian', 'Українська'),
  AiLanguage('pl', 'Polish', 'Polski'),
  AiLanguage('nl', 'Dutch', 'Nederlands'),
  AiLanguage('tr', 'Turkish', 'Türkçe'),
  AiLanguage('ar', 'Arabic', 'العربية'),
  AiLanguage('hi', 'Hindi', 'हिन्दी'),
  AiLanguage('id', 'Indonesian', 'Bahasa Indonesia'),
  AiLanguage('vi', 'Vietnamese', 'Tiếng Việt'),
  AiLanguage('th', 'Thai', 'ไทย'),
];

AiLanguage aiLanguage(String code) => kAiLanguages.firstWhere(
  (AiLanguage l) => l.code.toLowerCase() == code.toLowerCase(),
  orElse: () => AiLanguage(code, code, code),
);

/// Plain English name for prompts ("Chinese (Simplified)").
String aiLanguageName(String code) => aiLanguage(code).name;

/// Google gtx code for the online engine.
String gtxCode(String code) => switch (code) {
  'zh-Hans' => 'zh-CN',
  'zh-Hant' => 'zh-TW',
  'pt-BR' => 'pt',
  _ => code,
};

/// Targets that read kanji: Japanese-origin names stay in kanji.
bool isKanjiTarget(String code) =>
    code.startsWith('zh') || code.toLowerCase() == 'ja';

/// Default target: Chinese when the subtitle preference is Chinese,
/// else the phone's language when listed, else Simplified Chinese.
String defaultAiTarget(String subtitleLanguage, String deviceLocale) {
  if (subtitleLanguage == 'zh-hant') return 'zh-Hant';
  if (subtitleLanguage == 'zh-hans') return 'zh-Hans';
  final String lc = deviceLocale.replaceAll('_', '-').toLowerCase();
  if (lc.startsWith('zh')) {
    return lc.contains('hant') || lc.contains('tw') || lc.contains('hk')
        ? 'zh-Hant'
        : 'zh-Hans';
  }
  for (final AiLanguage l in kAiLanguages) {
    if (l.code == 'en') continue;
    if (lc.startsWith(l.code.toLowerCase().split('-').first)) return l.code;
  }
  return 'zh-Hans';
}
