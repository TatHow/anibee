import 'dart:convert';

import 'package:anibee/services/torrent_matching.dart';
import 'package:anibee/services/torrent_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 2.4.12: Mandarin / Cantonese dub search (Nyaa all-anime + DMHY).
void main() {
  group('dub markers', () {
    test('Mandarin', () {
      expect(isMandarinDubTitle('[XX][海贼王][1000][国语][1080P]'), isTrue);
      expect(isMandarinDubTitle('[XX] 航海王 01 國語 1080p'), isTrue);
      expect(isMandarinDubTitle('One Piece 01 [Mandarin Dub]'), isTrue);
      expect(isMandarinDubTitle('One Piece 01 CHI-DUB'), isTrue);
      expect(
        isMandarinDubTitle('[SubsPlease] One Piece - 1000 (1080p)'),
        isFalse,
      );
      expect(isMandarinDubTitle('[XX] 海贼王 01 [粤语]'), isFalse);
    });

    test('Cantonese', () {
      expect(isCantoneseDubTitle('[XX] 海贼王 01 [粤语]'), isTrue);
      expect(isCantoneseDubTitle('[XX] 海賊王 01 粵語 TVB'), isTrue);
      expect(isCantoneseDubTitle('One Piece 01 Cantonese'), isTrue);
      expect(isCantoneseDubTitle('[XX][海贼王][01][国语]'), isFalse);
    });

    test('badges', () {
      expect(parseFlags('[XX][海贼王][01][国语]').badges, contains('Mandarin Dub'));
      expect(parseFlags('[XX][海贼王][01][粤语]').badges, contains('Cantonese Dub'));
    });

    test('Chinese-only release names match a Chinese title variant', () {
      expect(
        matchesAnimeTitleCjk('[XX][海贼王][01][国语]', <String>['One Piece', '海贼王']),
        isTrue,
      );
      expect(
        matchesAnimeTitleCjk('[XX][火影忍者][01][国语]', <String>[
          'One Piece',
          '海贼王',
        ]),
        isFalse,
      );
    });
  });

  test('parseDmhyRss reads title + magnet, seeders unknown', () {
    const String xml = '''
<rss><channel>
<item>
<title><![CDATA[[XX字幕组][海贼王][01][国语][1080P]]]></title>
<link>https://share.dmhy.org/topics/view/1_x.html</link>
<pubDate>Mon, 07 Dec 2026 10:00:00 +0800</pubDate>
<enclosure url="magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&amp;dn=x" length="1" type="application/x-bittorrent" />
</item>
<item><title>no magnet</title></item>
</channel></rss>''';
    final List<TorrentResult> r = TorrentSearchService.parseDmhyRss(xml);
    expect(r, hasLength(1));
    expect(r.single.source, 'DMHY');
    expect(r.single.infoHash, '0123456789abcdef0123456789abcdef01234567');
    expect(r.single.seedersKnown, isFalse);
    expect(r.single.magnet, startsWith('magnet:?xt=urn:btih:0123'));
    expect(r.single.magnet, contains('&dn=x'));
  });

  test('searchChineseDub keeps only matching dub + title + episode', () async {
    final List<Uri> calls = <Uri>[];
    final TorrentSearchService search = TorrentSearchService(
      client: MockClient((http.Request req) async {
        calls.add(req.url);
        if (req.url.host == 'share.dmhy.org') {
          return http.Response.bytes(utf8.encode(_dmhyFeed), 200);
        }
        // Nyaa: one English-named Mandarin release with seeders.
        expect(req.url.queryParameters['c'], '1_0');
        return http.Response.bytes(
          _utf8('''
<rss><channel><item>
<title>[B] One Piece - 01 [Mandarin Dub][1080p]</title>
<link>https://nyaa.si/download/1.torrent</link>
<nyaa:seeders>5</nyaa:seeders><nyaa:leechers>1</nyaa:leechers>
<nyaa:downloads>9</nyaa:downloads>
<nyaa:infoHash>5555555555555555555555555555555555555555</nyaa:infoHash>
<nyaa:size>1.0 GiB</nyaa:size>
</item></channel></rss>'''),
          200,
        );
      }),
    );
    final TorrentSearchOutcome out = await search.searchChineseDub(
      titles: <String>['One Piece', '海贼王'],
      episode: 1,
      dub: ChineseDub.mandarin,
    );
    expect(out.results.map((TorrentResult r) => r.infoHash).toSet(), <String>{
      '1111111111111111111111111111111111111111',
      '5555555555555555555555555555555555555555',
    });
    expect(calls.any((Uri u) => u.host == 'share.dmhy.org'), isTrue);
    expect(
      calls.any(
        (Uri u) => (u.queryParameters['keyword'] ?? '').contains('海贼王 国语'),
      ),
      isTrue,
    );
  });
}

List<int> _utf8(String s) => utf8.encode(s);

const String _dmhyFeed = '''
<rss><channel>
<item><title><![CDATA[[A][海贼王][01][国语][1080P]]]></title>
<enclosure url="magnet:?xt=urn:btih:1111111111111111111111111111111111111111" /></item>
<item><title><![CDATA[[A][海贼王][02][国语][1080P]]]></title>
<enclosure url="magnet:?xt=urn:btih:2222222222222222222222222222222222222222" /></item>
<item><title><![CDATA[[A][海贼王][01][粤语][1080P]]]></title>
<enclosure url="magnet:?xt=urn:btih:3333333333333333333333333333333333333333" /></item>
<item><title><![CDATA[[A][火影忍者][01][国语]]]></title>
<enclosure url="magnet:?xt=urn:btih:4444444444444444444444444444444444444444" /></item>
</channel></rss>''';
