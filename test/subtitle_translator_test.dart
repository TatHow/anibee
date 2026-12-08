import 'dart:convert';
import 'dart:io';

import 'package:anibee/player/chinese_subtitles.dart';
import 'package:anibee/services/miruro_resolver.dart';
import 'package:anibee/services/subtitle_translator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 2.4.13: auto-translated Chinese subtitles (no account needed).
void main() {
  const String vtt = '''WEBVTT

1
00:00:01.000 --> 00:00:03.500 line:90%
<i>Luffy!</i>
Wait!

00:00:04.000 --> 00:00:06.000
I'm gonna be King of the Pirates!

00:00:07.000 --> 00:00:08.000

''';

  group('parseSubtitleCues', () {
    test('WebVTT: tags stripped, lines joined, empty cues dropped', () {
      final List<SubtitleCue> cues = parseSubtitleCues(vtt);
      expect(cues, hasLength(2));
      expect(cues[0].start, const Duration(seconds: 1));
      expect(cues[0].end, const Duration(seconds: 3, milliseconds: 500));
      expect(cues[0].text, 'Luffy! Wait!');
      expect(cues[1].text, "I'm gonna be King of the Pirates!");
    });

    test('SRT', () {
      final List<SubtitleCue> cues = parseSubtitleCues(
        '1\r\n00:01:02,050 --> 00:01:04,000\r\nHello\r\n\r\n',
      );
      expect(
        cues.single.start,
        const Duration(minutes: 1, seconds: 2, milliseconds: 50),
      );
      expect(cues.single.text, 'Hello');
    });

    test('ASS dialogue lines', () {
      final List<SubtitleCue> cues = parseSubtitleCues('''[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:05.00,0:00:06.50,Default,,0,0,0,,{\\i1}Second{\\i0}, line\\Nbreak
Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,First
''');
      expect(cues.map((SubtitleCue c) => c.text), <String>[
        'First',
        'Second, line break',
      ]);
    });
  });

  test('buildSrt round-trips through the parser', () {
    final List<SubtitleCue> cues = parseSubtitleCues(vtt);
    final String srt = buildSrt(cues);
    expect(srt, contains('00:00:01,000 --> 00:00:03,500'));
    expect(parseSubtitleCues(srt).map((SubtitleCue c) => c.text), <String>[
      'Luffy! Wait!',
      "I'm gonna be King of the Pirates!",
    ]);
  });

  test('batchIndexes respects the size cap and keeps order', () {
    expect(batchIndexes(<String>['aaaa', 'bbbb', 'cccc'], 10), <List<int>>[
      <int>[0, 1],
      <int>[2],
    ]);
  });

  test('parseGtxLines joins segments and splits lines', () {
    expect(
      parseGtxLines(
        '[[["路飞！等等！\\n","Luffy! Wait!\\n",null],["我要成为海贼王！","x",null]],null,"en"]',
      ),
      <String>['路飞！等等！', '我要成为海贼王！'],
    );
    expect(parseGtxLines('nope'), isNull);
  });

  group('SubtitleTranslator.translate', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('subtr'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('downloads, translates, writes a local .srt', () async {
      final List<http.Request> reqs = <http.Request>[];
      final MockClient client = MockClient((http.Request req) async {
        reqs.add(req);
        if (req.url.host == 'subs.example') {
          expect(req.headers['Referer'], 'https://ref/');
          return http.Response(vtt, 200);
        }
        expect(req.url.queryParameters['tl'], 'zh-TW');
        final String q = Uri.splitQueryString(req.body)['q']!;
        expect(q.split('\n'), hasLength(2));
        return http.Response.bytes(
          utf8.encode(
            jsonEncode(<Object>[
              <Object>[
                <Object?>['魯夫！等等！\n', 'x', null],
                <Object?>['我要成為海賊王！', 'x', null],
              ],
            ]),
          ),
          200,
        );
      });
      final SubtitleInfo? got =
          await SubtitleTranslator(client: client, cacheDir: tmp).translate(
            const SubtitleInfo(
              label: 'English',
              url: 'https://subs.example/e1.vtt',
            ),
            ChineseScript.traditional,
            headers: <String, String>{'Referer': 'https://ref/'},
          );
      expect(got, isNotNull);
      expect(got!.label, 'Chinese (Traditional) · auto-translated');
      expect(chineseScriptOf(got.label, null), ChineseScript.traditional);
      final String srt = File(Uri.parse(got.url).toFilePath())
          .readAsStringSync();
      expect(srt, contains('魯夫！等等！'));
      expect(srt, contains('00:00:04,000 --> 00:00:06,000\n我要成為海賊王！'));

      // Second call hits the cache: no network.
      final int before = reqs.length;
      await SubtitleTranslator(client: client, cacheDir: tmp).translate(
        const SubtitleInfo(
          label: 'English',
          url: 'https://subs.example/e1.vtt',
        ),
        ChineseScript.traditional,
      );
      expect(reqs.length, before);
    });

    test('translate endpoint down: null (player keeps English)', () async {
      final MockClient client = MockClient((http.Request req) async {
        if (req.url.host == 'subs.example') return http.Response(vtt, 200);
        return http.Response('busy', 429);
      });
      expect(
        await SubtitleTranslator(client: client, cacheDir: tmp).translate(
          const SubtitleInfo(
            label: 'English',
            url: 'https://subs.example/e2.vtt',
          ),
          ChineseScript.simplified,
        ),
        isNull,
      );
    });
  });
}
