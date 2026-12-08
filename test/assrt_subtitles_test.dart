import 'dart:convert';

import 'package:anibee/player/chinese_subtitles.dart';
import 'package:anibee/services/assrt_subtitles.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 2.4.12: Chinese subtitles from assrt.net when the stream has none
/// (user: One Piece EP 1 showed English only).
void main() {
  group('nameMatchesEpisode', () {
    test('common episode spellings', () {
      expect(nameMatchesEpisode('One.Piece.S01E01.1080p', 1), isTrue);
      expect(nameMatchesEpisode('One Piece EP01', 1), isTrue);
      expect(nameMatchesEpisode('One Piece Episode 1', 1), isTrue);
      expect(nameMatchesEpisode('[Sakurato] One Piece [001][CHS]', 1), isTrue);
      expect(nameMatchesEpisode('One Piece - 001 [1080p]', 1), isTrue);
      expect(nameMatchesEpisode('海贼王 第1集', 1), isTrue);
      expect(nameMatchesEpisode('海賊王 第001話', 1), isTrue);
      expect(nameMatchesEpisode('one_piece_01.chs', 1), isTrue);
      expect(nameMatchesEpisode('One Piece 01v2', 1), isTrue);
    });

    test('never matches resolution, codecs, audio or other episodes', () {
      expect(nameMatchesEpisode('One Piece 1080p x264 DDP5.1', 1), isFalse);
      expect(nameMatchesEpisode('One Piece AAC2.0', 2), isFalse);
      expect(nameMatchesEpisode('One Piece - 011', 1), isFalse);
      expect(nameMatchesEpisode('One Piece S01E10', 1), isFalse);
      expect(nameMatchesEpisode('One Piece 第11集', 1), isFalse);
      expect(nameMatchesEpisode('HEVC-10bit', 10), isFalse);
    });
  });

  test('assrtQueries puts Chinese titles first and drops short ones', () {
    expect(
      assrtQueries(<String>['One Piece', 'ワンピース', '海贼王', 'OP', 'one piece']),
      <String>['海贼王', 'One Piece', 'ワンピース'],
    );
  });

  group('rankAssrtHits', () {
    AssrtHit hit(int id, String name, {bool chs = false, bool cht = false}) =>
        AssrtHit(id: id, name: name, chs: chs, cht: cht, dual: false, desc: '');

    test('episode match and script win; non-Chinese dropped', () {
      final List<AssrtHit> ranked = rankAssrtHits(
        <AssrtHit>[
          hit(1, 'One Piece pack', chs: true),
          hit(2, 'One Piece E01', cht: true),
          hit(3, 'One Piece E01', chs: true),
          hit(4, 'One Piece E01'),
        ],
        episode: 1,
        script: ChineseScript.simplified,
      );
      expect(ranked.map((AssrtHit h) => h.id), <int>[3, 2, 1]);
    });
  });

  group('pickAssrtFile', () {
    test('pack: picks the episode file in the wanted script', () {
      final AssrtFile? f = pickAssrtFile(
        const <AssrtFile>[
          AssrtFile('readme.txt', 'u0'),
          AssrtFile('One Piece 001.cht.ass', 'u1'),
          AssrtFile('One Piece 001.chs.ass', 'u2'),
          AssrtFile('One Piece 002.chs.ass', 'u3'),
        ],
        episode: 1,
        script: ChineseScript.simplified,
        hitMatchesEpisode: false,
      );
      expect(f?.url, 'u2');
    });

    test('pack without this episode: nothing', () {
      expect(
        pickAssrtFile(
          const <AssrtFile>[AssrtFile('One Piece 002.ass', 'u')],
          episode: 1,
          script: ChineseScript.simplified,
          hitMatchesEpisode: false,
        ),
        isNull,
      );
    });

    test('single-episode upload: any subtitle file', () {
      expect(
        pickAssrtFile(
          const <AssrtFile>[AssrtFile('sub.srt', 'u')],
          episode: 1,
          script: ChineseScript.traditional,
          hitMatchesEpisode: true,
        )?.url,
        'u',
      );
    });
  });

  group('AssrtSubtitles.findChinese', () {
    http.Response json(Object body) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      200,
      headers: <String, String>{'content-type': 'application/json'},
    );

    test('search → detail → episode file, with the token', () async {
      final List<Uri> calls = <Uri>[];
      final MockClient client = MockClient((http.Request req) async {
        calls.add(req.url);
        expect(req.headers['Authorization'], 'Bearer tok');
        if (req.url.path.endsWith('/sub/search')) {
          return json(<String, Object>{
            'status': 0,
            'sub': <String, Object>{
              'subs': <Object>[
                <String, Object>{
                  'id': 111,
                  'videoname': 'One Piece 001-010',
                  'native_name': '海贼王',
                  'lang': <String, Object>{
                    'desc': '简',
                    'langlist': <String, bool>{'langchs': true},
                  },
                },
              ],
            },
          });
        }
        expect(req.url.queryParameters['id'], '111');
        return json(<String, Object>{
          'status': 0,
          'sub': <String, Object>{
            'subs': <Object>[
              <String, Object>{
                'id': 111,
                'filelist': <Object>[
                  <String, String>{'f': 'OP_001.chs.ass', 'url': 'https://f/1'},
                  <String, String>{'f': 'OP_002.chs.ass', 'url': 'https://f/2'},
                ],
              },
            ],
          },
        });
      });
      final AssrtSubtitles assrt = AssrtSubtitles(token: 'tok', client: client);
      final sub = await assrt.findChinese(
        titles: <String>['海贼王', 'One Piece'],
        episode: 1,
        script: ChineseScript.simplified,
      );
      expect(sub?.url, 'https://f/1');
      expect(sub?.label, 'Chinese (Simplified) · assrt');
      expect(chineseScriptOf(sub?.label, null), ChineseScript.simplified);
      expect(calls.first.queryParameters['q'], '海贼王');
    });

    test('bad token stops after the first search', () async {
      int count = 0;
      final MockClient client = MockClient((http.Request req) async {
        count++;
        return json(<String, Object>{'status': 20001});
      });
      final sub = await AssrtSubtitles(token: 'bad', client: client)
          .findChinese(
            titles: <String>['海贼王', 'One Piece'],
            episode: 1,
            script: ChineseScript.simplified,
          );
      expect(sub, isNull);
      expect(count, 1);
    });

    test('no token: no network', () async {
      final MockClient client = MockClient((http.Request req) async {
        fail('should not call');
      });
      expect(
        await AssrtSubtitles(token: ' ', client: client).findChinese(
          titles: <String>['One Piece'],
          episode: 1,
          script: ChineseScript.simplified,
        ),
        isNull,
      );
    });
  });
}
