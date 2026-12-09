import 'dart:typed_data';

import 'package:anibee/services/ai_subs/ai_languages.dart';
import 'package:anibee/services/ai_subs/ai_text.dart';
import 'package:anibee/services/ai_subs/glossary.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _onePiece() => <String, dynamic>{
  'Media': <String, dynamic>{
    'title': <String, dynamic>{
      'romaji': 'ONE PIECE',
      'english': 'ONE PIECE',
      'native': 'ONE PIECE',
    },
    'description': 'Gold Roger was known as the Pirate King.<br><br>(Source: Crunchyroll)',
    'characters': <String, dynamic>{
      'edges': <dynamic>[
        <String, dynamic>{
          'role': 'MAIN',
          'node': <String, dynamic>{
            'name': <String, dynamic>{
              'full': 'Luffy Monkey D.',
              'native': 'モンキー・D・ルフィ',
              'first': 'Luffy',
              'last': 'Monkey D.',
            },
          },
        },
        <String, dynamic>{
          'role': 'SUPPORTING',
          'node': <String, dynamic>{
            'name': <String, dynamic>{
              'full': 'Oden Kouzuki',
              'native': '光月おでん',
              'first': 'Oden',
              'last': 'Kouzuki',
            },
          },
        },
        <String, dynamic>{
          'role': 'SUPPORTING',
          'node': <String, dynamic>{
            'name': <String, dynamic>{
              'full': 'Tanjirou Kamado',
              'native': '竈門炭治郎',
              'first': 'Tanjirou',
              'last': 'Kamado',
            },
          },
        },
      ],
    },
  },
};

void main() {
  group('glossary rule', () {
    final AnimeGlossary g = glossaryFromAnilist(21, _onePiece());
    GlossaryEntry e(String s) => g.entries.firstWhere((GlossaryEntry x) => x.source == s);

    test('title with no kanji stays English for Chinese', () {
      expect(e('ONE PIECE').outputFor('zh-Hans'), 'ONE PIECE');
    });
    test('katakana name stays English, kanji name keeps kanji', () {
      expect(e('Luffy Monkey D.').outputFor('zh-Hans'), 'Luffy Monkey D.');
      expect(e('Oden Kouzuki').outputFor('zh-Hant'), '光月おでん');
      expect(e('Oden Kouzuki').outputFor('es'), 'Oden Kouzuki');
      expect(e('Luffy Monkey D.').outputFor('ja'), 'モンキー・D・ルフィ');
    });
    test('kanji + kana names split into family and given', () {
      expect(splitNativeName('光月おでん'), <String>['光月', 'おでん']);
      expect(splitNativeName('竈門炭治郎'), <String>['竈門炭治郎']);
      final GlossaryEntry oden = e('Oden Kouzuki');
      expect(oden.aliasOutputFor(0, 'zh-Hans'), 'おでん');
      expect(oden.aliasOutputFor(1, 'zh-Hans'), '光月');
    });
    test('prompt lines match long-vowel spellings and family-first order', () {
      final List<String> lines = g.promptLines('Kozuki Oden! Tanjiro, run!', 'zh-Hans');
      expect(lines.any((String l) => l.startsWith('Oden Kouzuki → 光月おでん')), isTrue);
      expect(lines.any((String l) => l.startsWith('Tanjirou Kamado → 竈門炭治郎')), isTrue);
      expect(lines.any((String l) => l.contains('ONE PIECE')), isFalse);
    });
    test('substitute only changes names written natively', () {
      expect(
        g.substitute('Luffy met Oden.', 'zh-Hans'),
        'Luffy met おでん.',
      );
    });
    test('custom output wins and survives a rebuild', () {
      e('Luffy Monkey D.').custom = '路飞';
      final AnimeGlossary again = mergeGlossary(glossaryFromAnilist(21, _onePiece()), g);
      final GlossaryEntry l = again.entries.firstWhere((GlossaryEntry x) => x.source == 'Luffy Monkey D.');
      expect(l.outputFor('zh-Hans'), '路飞');
      expect(l.aliasOutputFor(0, 'zh-Hans'), '路飞');
    });
    test('json round trip', () {
      final AnimeGlossary back = AnimeGlossary.fromJson(g.toJson());
      expect(back.entries.length, g.entries.length);
      expect(back.context, contains('Pirate King'));
      expect(back.context, isNot(contains('Source')));
    });
  });

  group('prompt + parse', () {
    test('instructions follow target', () {
      expect(buildInstructions(sourceCode: 'en', targetCode: 'zh-Hans'), contains('Chinese (Simplified)'));
      expect(buildInstructions(sourceCode: 'ja', targetCode: 'fr', fromSpeech: true), contains('speech recognition'));
    });
    test('parse numbered answer', () {
      expect(parseNumberedLines('1: 你好\n2. "走吧"\n3：-', 3), <String>['你好', '走吧', '']);
      expect(parseNumberedLines('1: a', 2), isNull);
      expect(parseNumberedLines('Here you go:\n1) a\n2) b', 2), <String>['a', 'b']);
    });
    test('batch prompt lists lines and context', () {
      final String p = buildBatchPrompt(
        showTitle: 'X',
        context: 'ctx',
        glossary: <String>['A → B'],
        before: <AiCue>[AiCue(Duration.zero, Duration.zero, 'hi', translated: '嗨')],
        lines: <String>['one', 'two'],
        after: <String>['three'],
      );
      expect(p, contains('hi => 嗨'));
      expect(p, contains('2: two'));
      expect(p, contains('Next lines (context only):\nthree'));
    });
  });

  group('speech', () {
    test('groups words on pauses and sentence ends', () {
      Duration ms(int v) => Duration(milliseconds: v);
      final List<AiCue> c = groupSpeechPieces(<({Duration start, Duration end, String text})>[
        (start: ms(0), end: ms(300), text: 'おい'),
        (start: ms(300), end: ms(700), text: '待て。'),
        (start: ms(800), end: ms(1200), text: '行くぞ'),
        (start: ms(3000), end: ms(3500), text: 'ルフィ'),
      ]);
      expect(c.map((AiCue x) => x.source).toList(), <String>['おい待て。', '行くぞ', 'ルフィ']);
      expect(c[1].end, ms(1800));
    });
    test('splits a long phrase at punctuation', () {
      final String long = '${'あ' * 30}、${'い' * 30}。';
      final List<AiCue> c = groupSpeechPieces(<({Duration start, Duration end, String text})>[
        (start: Duration.zero, end: const Duration(seconds: 6), text: long),
      ]);
      expect(c.length, 2);
      expect(c.first.end, greaterThan(Duration.zero));
    });
    test('wav header and quiet cut', () {
      final Uint8List pcm = Uint8List(kPcmBytesPerSecond * 30);
      final ByteData d = ByteData.sublistView(pcm);
      for (int i = 0; i < pcm.length; i += 2) {
        final double sec = i / kPcmBytesPerSecond;
        final bool quiet = sec >= 24.0 && sec < 24.3;
        d.setInt16(i, quiet ? 0 : 8000 * ((i ~/ 2).isEven ? 1 : -1), Endian.little);
      }
      final int cut = quietCutOffset(pcm, minSeconds: 20, maxSeconds: 30);
      expect(cut / kPcmBytesPerSecond, closeTo(24.1, 0.2));
      final Uint8List wav = wavFromPcm(Uint8List(10));
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(wav.length, 54);
    });
  });

  group('scheduling', () {
    List<AiCue> make() => <AiCue>[
      for (int i = 0; i < 30; i++)
        AiCue(Duration(seconds: i * 3), Duration(seconds: i * 3 + 2), 'l$i'),
    ];
    test('starts at the playhead and stops at a done cue', () {
      final List<AiCue> c = make();
      c[14].translated = 'x';
      expect(nextBatch(c, const Duration(seconds: 32)), <int>[10, 11, 12, 13]);
      expect(nextBatch(c, const Duration(seconds: 32), skip: <int>{10}), <int>[11, 12, 13]);
    });
    test('cuesAt finds the cue on screen', () {
      final List<AiCue> c = make();
      expect(cuesAt(c, const Duration(seconds: 31)).single.source, 'l10');
      expect(cuesAt(c, const Duration(milliseconds: 32500)), isEmpty);
    });
  });

  test('default target', () {
    expect(defaultAiTarget('zh-hant', 'en_US'), 'zh-Hant');
    expect(defaultAiTarget('auto', 'es_ES'), 'es');
    expect(defaultAiTarget('auto', 'en_US'), 'zh-Hans');
    expect(gtxCode('zh-Hans'), 'zh-CN');
  });
}
