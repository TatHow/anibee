// 2.4.7 movie torrent coverage (user: "kuch anime movie pe nahi
// dikhrha torrent source"). Live-probed 2026-12-06 with the app's
// real searchMovie over ~120 movies: most returned plenty, but
// Free! Road to the World returned ZERO, several returned 1-3
// (quoted round blocking the unquoted round), and sequel movies
// topped their predecessor's page (Cardcaptor Sakura: The Movie
// -> Movie 2 Sealed Card; Ne Zha -> Ne Zha 2; BanG Dream! Film
// Live -> 2nd Stage). These tests pin the widened candidates
// (generic movie words / leading "the" / short trailing segment
// dropped, subtitle always required) and the sequel guard,
// without reopening the Two Heroes franchise bug.
import 'package:anibee/services/torrent_matching.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('matchesMovie 2.4.7 coverage', () {
    test('Free! Road to the World matches its Yume releases', () {
      const List<String> titles = <String>[
        'Free! Road to the World: The Dream',
        'Free! Movie 3: Road to the World - Yume',
      ];
      expect(
        matchesMovie('[HorribleSubs] Free! Road to the World - Yume [1080p]', titles),
        isTrue,
      );
      expect(
        matchesMovie('Free Road to the World The Dream (2019) [BD 1080p]', titles),
        isTrue,
      );
      // Other Free! movies must not leak in.
      expect(
        matchesMovie('[G] Free! The Final Stroke [BD 1080p]', titles),
        isFalse,
      );
      expect(
        matchesMovie('[G] Free! Timeless Medley [BD 1080p]', titles),
        isFalse,
      );
    });

    test('Gekijouban prefix dropped in releases still matches', () {
      const List<String> titles = <String>[
        'Sound! Euphonium the Movie: Our Promise: A Brand New Day',
        'Gekijouban Hibike! Euphonium: Chikai no Finale',
      ];
      expect(
        matchesMovie('[MTBB] Hibike! Euphonium Chikai no Finale [BD 1080p]', titles),
        isTrue,
      );
      expect(
        matchesMovie(
          '[MTBB] Sound! Euphonium the Movie: Our Promise: A Brand New Day (BD 1080p)',
          titles,
        ),
        isTrue,
      );
    });

    test('"the Movie" insertion dropped in releases', () {
      const List<String> titles = <String>[
        'Sword Art Online the Movie: Ordinal Scale',
        'Gekijouban Sword Art Online: Ordinal Scale',
      ];
      expect(
        matchesMovie('[G] Sword Art Online Ordinal Scale [BD 1080p]', titles),
        isTrue,
      );
      // The series itself is not the movie.
      expect(
        matchesMovie('[G] Sword Art Online [BD Batch]', titles),
        isFalse,
      );
    });

    test('leading "the" dropped in releases', () {
      const List<String> titles = <String>[
        'The End of Evangelion',
        'Shin Seiki Evangelion Movie: Air/Magokoro wo, Kimi ni',
      ];
      expect(
        matchesMovie('End of Evangelion (1997) [1080p BluRay]', titles),
        isTrue,
      );
    });

    test("possessive spelling: Heaven's vs Heavens", () {
      const List<String> titles = <String>[
        "Fate/stay night: Heaven's Feel I. Presage Flower",
        "Gekijouban Fate/stay night: Heaven's Feel I. Presage Flower",
      ];
      expect(
        matchesMovie(
          "[LYS1TH3A] Fate/stay night Heavens Feel I. Presage Flower (2017) [BD 1080p]",
          titles,
        ),
        isTrue,
      );
      expect(
        matchesMovie(
          "[G] Fate/stay night Heaven's Feel II. Lost Butterfly [BD 1080p]",
          titles,
        ),
        isFalse,
      );
    });

    test('year range in parens is not an episode pack', () {
      expect(
        matchesMovie('[G] Suzume (2022-2023) [1080p]', <String>[
          'Suzume',
          'Suzume no Tojimari',
        ]),
        isTrue,
      );
      // A real episode range still rejects.
      expect(
        matchesMovie('[G] Suzume (01-12) [1080p]', <String>['Suzume']),
        isFalse,
      );
    });

    test('sequel number right after the title rejects', () {
      expect(
        matchesMovie(
          '[NOGRP] Cardcaptor Sakura the Movie 2: The Sealed Card (2000) [BD 1080p]',
          <String>[
            'Cardcaptor Sakura: The Movie',
            'Gekijouban Cardcaptor Sakura',
          ],
        ),
        isFalse,
      );
      expect(
        matchesMovie(
          '[G] Cardcaptor Sakura The Movie (1999) [BD 1080p]',
          <String>[
            'Cardcaptor Sakura: The Movie',
            'Gekijouban Cardcaptor Sakura',
          ],
        ),
        isTrue,
      );
      expect(
        matchesMovie('Ne.Zha.2.2025.1080p.WEB.H264 [English Dub]', <String>[
          'Ne Zha',
          'Nezha Zhi Motong Jiangshi',
        ]),
        isFalse,
      );
      expect(
        matchesMovie('[G] Ne Zha (2019) [1080p]', <String>[
          'Ne Zha',
          'Nezha Zhi Motong Jiangshi',
        ]),
        isTrue,
      );
      expect(
        matchesMovie(
          '[Erai-raws] Bang Dream! Film Live 2nd Stage - Movie [1080p]',
          <String>['BanG Dream! Film Live'],
        ),
        isFalse,
      );
      expect(
        matchesMovie('[G] BanG Dream! Film Live [BD 1080p]', <String>[
          'BanG Dream! Film Live',
        ]),
        isTrue,
      );
    });

    test('franchise-only remainder never becomes a candidate', () {
      // "Given: The Movie" must not match the TV series.
      expect(
        matchesMovie('[G] Given [BD 1080p Batch]', <String>[
          'Given: The Movie',
          'Gekijouban Given',
        ]),
        isFalse,
      );
      expect(
        matchesMovie('[G] Given The Movie [BD 1080p]', <String>[
          'Given: The Movie',
          'Gekijouban Given',
        ]),
        isTrue,
      );
      // Cardcaptor Sakura TV batch is not the movie.
      expect(
        matchesMovie('[G] Cardcaptor Sakura [BD Batch]', <String>[
          'Cardcaptor Sakura: The Movie',
          'Gekijouban Cardcaptor Sakura',
        ]),
        isFalse,
      );
    });

    test('Two Heroes still returns only Two Heroes', () {
      const List<String> titles = <String>[
        'My Hero Academia: Two Heroes',
        'Boku no Hero Academia the Movie: Futari no Hero',
        'My Hero Academia',
      ];
      expect(
        matchesMovie(
          '[FLE] My Hero Academia: Two Heroes (2018) [BD 1080p]',
          titles,
        ),
        isTrue,
      );
      expect(
        matchesMovie(
          '[G] Boku no Hero Academia the Movie Futari no Hero [BD 1080p]',
          titles,
        ),
        isTrue,
      );
      expect(
        matchesMovie(
          '[EMBER] My Hero Academia World Heroes Mission [1080p]',
          titles,
        ),
        isFalse,
      );
      expect(
        matchesMovie("[G] My Hero Academia: You're Next [1080p]", titles),
        isFalse,
      );
      expect(
        matchesMovie('[G] My Hero Academia Season 8 [BD Batch]', titles),
        isFalse,
      );
      expect(
        matchesMovie(
          '[G] My Hero Academia Vigilantes [1080p]',
          titles,
        ),
        isFalse,
      );
    });

    test('other franchise movies do not leak', () {
      const List<String> titles = <String>[
        'Demon Slayer: Kimetsu no Yaiba - The Movie: Mugen Train',
        'Gekijouban Kimetsu no Yaiba: Mugen Ressha-hen',
      ];
      expect(
        matchesMovie(
          '[G] Demon Slayer Kimetsu no Yaiba Mugen Train [1080p]',
          titles,
        ),
        isTrue,
      );
      expect(
        matchesMovie(
          '[G] Demon Slayer To the Swordsmith Village [1080p]',
          titles,
        ),
        isFalse,
      );
      expect(
        matchesMovie('[G] Kimetsu no Yaiba Season 3 [BD Batch]', titles),
        isFalse,
      );
    });
  });
}
