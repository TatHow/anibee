import 'package:anibee/player/chinese_subtitles.dart';
import 'package:anibee/player/trailer_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

/// 2.4.11: Chinese subtitles — Settings → Player → Subtitle language
/// = Chinese (Simplified) / Chinese (Traditional).
void main() {
  group('chineseScriptOf', () {
    test('online source labels', () {
      expect(chineseScriptOf('Chinese', null), ChineseScript.unspecified);
      expect(
        chineseScriptOf('Chinese (Simplified)', null),
        ChineseScript.simplified,
      );
      expect(
        chineseScriptOf('Chinese - Traditional', null),
        ChineseScript.traditional,
      );
      expect(
        chineseScriptOf('Chinese (Hong Kong)', null),
        ChineseScript.traditional,
      );
      expect(chineseScriptOf('zh-Hans', null), ChineseScript.simplified);
      expect(chineseScriptOf('zh-TW', null), ChineseScript.traditional);
      expect(chineseScriptOf('zh_CN', null), ChineseScript.simplified);
    });

    test('fansub MKV titles', () {
      expect(chineseScriptOf('简体中文', null), ChineseScript.simplified);
      expect(chineseScriptOf('繁體中文', null), ChineseScript.traditional);
      expect(chineseScriptOf('简日双语', null), ChineseScript.simplified);
      expect(chineseScriptOf('繁日雙語', null), ChineseScript.traditional);
      expect(chineseScriptOf('中文字幕', null), ChineseScript.unspecified);
      expect(chineseScriptOf('CHS', null), ChineseScript.simplified);
      expect(chineseScriptOf('CHT', null), ChineseScript.traditional);
      expect(chineseScriptOf('SC', null), ChineseScript.simplified);
      expect(chineseScriptOf('TC', null), ChineseScript.traditional);
      expect(chineseScriptOf('[CHS] Signs', null), ChineseScript.simplified);
    });

    test('mpv language codes', () {
      expect(chineseScriptOf(null, 'chi'), ChineseScript.unspecified);
      expect(chineseScriptOf(null, 'zho'), ChineseScript.unspecified);
      expect(chineseScriptOf(null, 'zh'), ChineseScript.unspecified);
      expect(chineseScriptOf(null, 'zh-Hant'), ChineseScript.traditional);
      // Script in the code beats an unspecified title.
      expect(chineseScriptOf('Chinese', 'zh-TW'), ChineseScript.traditional);
    });

    test('non-Chinese tracks are not Chinese', () {
      expect(chineseScriptOf('English', 'eng'), isNull);
      expect(chineseScriptOf('English (GB)', null), isNull);
      expect(chineseScriptOf('Arabic', 'ara'), isNull);
      expect(chineseScriptOf('Japanese', 'jpn'), isNull);
      expect(chineseScriptOf('Signs & Songs', null), isNull);
      expect(chineseScriptOf('Spanish (Latin America)', 'spa'), isNull);
      expect(chineseScriptOf('', ''), isNull);
      expect(chineseScriptOf(null, null), isNull);
    });
  });

  group('pickSubtitleTrack (Chinese)', () {
    SubtitleTrack track(String label, {String? lang}) => SubtitleTrack.uri(
      'https://example.com/${Uri.encodeComponent(label)}.vtt',
      title: label,
      language: lang,
    );

    final List<SubtitleTrack> both = <SubtitleTrack>[
      track('English'),
      track('Chinese (Traditional)'),
      track('Chinese (Simplified)'),
    ];

    test('exact script wins', () {
      expect(
        pickSubtitleTrack(both, kSubLangChineseSimplified)?.title,
        'Chinese (Simplified)',
      );
      expect(
        pickSubtitleTrack(both, kSubLangChineseTraditional)?.title,
        'Chinese (Traditional)',
      );
    });

    test('unspecified Chinese beats the other script', () {
      final List<SubtitleTrack> tracks = <SubtitleTrack>[
        track('Chinese (Traditional)'),
        track('Chinese'),
      ];
      expect(
        pickSubtitleTrack(tracks, kSubLangChineseSimplified)?.title,
        'Chinese',
      );
    });

    test('other script beats English', () {
      final List<SubtitleTrack> tracks = <SubtitleTrack>[
        track('English'),
        track('繁體中文'),
      ];
      expect(
        pickSubtitleTrack(tracks, kSubLangChineseSimplified)?.title,
        '繁體中文',
      );
    });

    test('no Chinese falls back to English', () {
      final List<SubtitleTrack> tracks = <SubtitleTrack>[
        track('Arabic'),
        track('English'),
      ];
      expect(
        pickSubtitleTrack(tracks, kSubLangChineseTraditional)?.title,
        'English',
      );
    });

    test('embedded MKV tracks select Chinese by preference', () {
      final List<SubtitleTrack> embedded = <SubtitleTrack>[
        track('English', lang: 'eng'),
        track('Track 2', lang: 'chi'),
      ];
      expect(
        embeddedSubtitleChoice(
          embedded,
          kSubLangChineseSimplified,
          embedded.first.id,
        )?.title,
        'Track 2',
      );
    });
  });
}
