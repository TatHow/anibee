import 'package:anibee/services/torrent_matching.dart';
import 'package:flutter_test/flutter_test.dart';

/// 0.2.36: torrent title / episode / quality matching.
/// Titles are real forms seen live on Nyaa (2026-12-04).
void main() {
  group('normalizeTitle', () {
    test('strips release-group bracket prefix', () {
      expect(
        normalizeTitle('[Judas] Jujutsu Kaisen - 1158 [1080p]'),
        'jujutsu kaisen - 1158 [1080p]',
      );
    });

    test('dots and underscores become spaces', () {
      expect(
        normalizeTitle('[SubsPlease] Frieren - 07 [1080p]'),
        'frieren - 07 [1080p]',
      );
      expect(
        normalizeTitle('One_Piece_-_1162_[1080p]'),
        'one piece - 1162 [1080p]',
      );
    });

    test('strips trailing CRC bracket', () {
      expect(
        normalizeTitle('[Group] Title - 01 [1080p][A1B2C3D4]'),
        'title - 01 [1080p]',
      );
    });
  });

  group('parseQuality', () {
    test('2160p / 4K / UHD map to 4K', () {
      expect(parseQuality('[G] Your Name [2160p]'), TorrentQuality.q2160);
      expect(parseQuality('[G] Your Name [4K]'), TorrentQuality.q2160);
      expect(parseQuality('[G] Your Name [UHD]'), TorrentQuality.q2160);
    });

    test('1080p / 720p / 480p', () {
      expect(parseQuality('[G] Title [1080p]'), TorrentQuality.q1080);
      expect(parseQuality('[G] Title [720p]'), TorrentQuality.q720);
      expect(parseQuality('[G] Title [480p]'), TorrentQuality.q480);
    });

    test('no marker is Unknown', () {
      expect(
        parseQuality('[G] Title [BD]'),
        TorrentQuality.unknown,
      );
    });

    test('first match wins: 2160p beats 1080p in the same title', () {
      expect(
        parseQuality('[G] Title [2160p] [1080p]'),
        TorrentQuality.q2160,
      );
    });

    test('labels', () {
      expect(qualityLabel(TorrentQuality.q2160), '4K');
      expect(qualityLabel(TorrentQuality.q1080), '1080p');
      expect(qualityLabel(TorrentQuality.unknown), 'Unknown');
    });
  });

  group('matchEpisode', () {
    test('classic "- NN" form', () {
      expect(
        matchEpisode('[Judas] Jujutsu Kaisen - 1158 [1080p]', 1158).matched,
        isTrue,
      );
      expect(
        matchEpisode('[Judas] Jujutsu Kaisen - 1158 [1080p]', 1159).matched,
        isFalse,
      );
    });

    test('One Piece "- 1162" with a leading zero variant', () {
      expect(
        matchEpisode('[Erai-raws] One Piece - 1162 [1080p]', 1162).matched,
        isTrue,
      );
      expect(
        matchEpisode('[SubsPlease] Frieren - 07 [1080p]', 7).matched,
        isTrue,
      );
      expect(
        matchEpisode('[SubsPlease] Frieren - 07 [1080p]', 8).matched,
        isFalse,
      );
    });

    test('SxxEyy form', () {
      expect(
        matchEpisode('[G] Show S01E1162 [1080p]', 1162).matched,
        isTrue,
      );
      expect(
        matchEpisode('[G] Show S23E07 [1080p]', 7).matched,
        isTrue,
      );
      expect(
        matchEpisode('[G] Show S23E07 [1080p]', 8).matched,
        isFalse,
      );
    });

    test('SxxEyy season must match when known', () {
      expect(
        matchEpisode('[G] Show S03E05 [1080p]', 5, season: 2).matched,
        isFalse,
      );
      expect(
        matchEpisode('[G] Show S02E05 [1080p]', 5, season: 2).matched,
        isTrue,
      );
    });

    test('EP / E forms', () {
      expect(matchEpisode('[G] Show EP1159', 1159).matched, isTrue);
      expect(matchEpisode('[G] Show E1160', 1160).matched, isTrue);
      expect(matchEpisode('[G] Show EP 12', 12).matched, isTrue);
      expect(matchEpisode('[G] Show - E1159', 1159).matched, isTrue);
    });

    test('range "(48-59)" matches inside, flagged as batch', () {
      final EpisodeMatch m = matchEpisode('[G] Show (48-59) [1080p]', 52);
      expect(m.matched, isTrue);
      expect(m.isBatch, isTrue);
      expect(matchEpisode('[G] Show (48-59) [1080p]', 60).matched, isFalse);
    });

    test('episode list "(Episodes 3,4,5,12)" matches, flagged batch', () {
      const String title =
          '[Anime Time] Jujutsu Kaisen Season 3 (Episodes 3,4,5 (Fixed),12) '
          '[BD] [Dual Audio][1080p][HEVC 10bit x265][OPUS][Eng Sub] [Batch]';
      expect(matchEpisode(title, 4).matched, isTrue);
      expect(matchEpisode(title, 4).isBatch, isTrue);
      expect(matchEpisode(title, 12).matched, isTrue);
      expect(matchEpisode(title, 6).matched, isFalse);
    });

    test('season pack without episode info does not match', () {
      expect(
        matchEpisode(
          '[SonicMaster] Jujutsu Kaisen Season 3 (BD 1080p HEVC) '
          '[Multi-Audio] [Multi-Sub]',
          1,
        ).matched,
        isFalse,
      );
    });

    test('single-episode releases are not batches', () {
      expect(
        matchEpisode('[Judas] Jujutsu Kaisen - 1158 [1080p]', 1158).isBatch,
        isFalse,
      );
    });
  });

  group('matchesMovie', () {
    test('English title contains', () {
      expect(
        matchesMovie(
          '[G] Your Name (2016) [2160p] [BluRay]',
          <String>['Your Name.', 'Kimi no Na wa'],
        ),
        isTrue,
      );
    });

    test('Romaji title contains', () {
      expect(
        matchesMovie(
          '[G] Kimi no Na wa (2016) [1080p]',
          <String>['Your Name.', 'Kimi no Na wa'],
        ),
        isTrue,
      );
    });

    test('episode-pattern titles are excluded', () {
      expect(
        matchesMovie(
          '[G] Your Name - 01 [1080p]',
          <String>['Your Name.', 'Kimi no Na wa'],
        ),
        isFalse,
      );
      expect(
        matchesMovie(
          '[G] Your Name S01E01 [1080p]',
          <String>['Your Name.', 'Kimi no Na wa'],
        ),
        isFalse,
      );
    });

    test('different title does not match', () {
      expect(
        matchesMovie(
          '[G] Weathering With You (2019) [1080p]',
          <String>['Your Name.', 'Kimi no Na wa'],
        ),
        isFalse,
      );
    });

    test('word boundaries: "Your Name" does not match "Your Names"', () {
      expect(
        matchesMovie(
          '[G] Your Names [1080p]',
          <String>['Your Name'],
        ),
        isFalse,
      );
    });
  });

  group('parseFlags', () {
    test('dual audio / multi-subs / eng sub / english dub', () {
      final TorrentFlags f = parseFlags(
        '[G] Title [BD] [Dual Audio][1080p][Eng Sub]',
      );
      expect(f.dualAudio, isTrue);
      expect(f.engSub, isTrue);
      expect(f.badges, contains('Dual-Audio'));
    });

    test('raw is flagged and ranked below subtitled', () {
      final TorrentFlags raw = parseFlags('[G] Title - 01 [RAW] [1080p]');
      final TorrentFlags sub = parseFlags('[G] Title - 01 [Eng Sub] [1080p]');
      expect(raw.raw, isTrue);
      expect(raw.subRank, greaterThan(sub.subRank));
    });

    test('subtitle-only is flagged and ranked last', () {
      final TorrentFlags f = parseFlags('[G] Title - 01 Sub Only');
      expect(f.subtitleOnly, isTrue);
      expect(f.subRank, 3);
    });
  });

  group('parseSizeBytes / formatSize', () {
    test('human sizes', () {
      expect(parseSizeBytes('1.4 GiB'), 1503238554);
      expect(parseSizeBytes('735 MiB'), 770703360);
      // AnimeTosho's "8.305 GB" is binary (its own byte count is
      // 8,917,822,210) — GB and GiB both mean 1024^3 here. The
      // display rounds to 3 decimals, so the parsed value is the
      // string's own value, not the site's exact byte count.
      expect(parseSizeBytes('8.305 GB'), 8917425848);
      expect(parseSizeBytes('8917822210'), 8917822210);
      expect(parseSizeBytes(''), 0);
      expect(parseSizeBytes('nonsense'), 0);
    });

    test('round trip', () {
      expect(formatSize(1503238554), '1.4 GiB');
      expect(formatSize(770703360), '735 MiB');
      expect(formatSize(0), '—');
    });
  });

  group('infoHashToHex', () {
    test('hex passes through lowercased', () {
      expect(
        infoHashToHex('5BF638DEF5443D4D828298EE9EF17C04B6DA9F65'),
        '5bf638def5443d4d828298ee9ef17c04b6da9f65',
      );
    });

    test('base32 decodes to hex', () {
      // Live AnimeTosho magnet hash (2026-12-04) + a constructed
      // 32-char vector (bytes 00..13).
      expect(
        infoHashToHex('QYBRTAG2KT74AHABCNBX3F2234ZSYZL6'),
        '86031980da54ffc01c0113437d975adf332c657e',
      );
      expect(
        infoHashToHex('AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQT'),
        '000102030405060708090a0b0c0d0e0f10111213',
      );
    });
  });

  group('matchesAnimeTitle (2.4.4 wrong-anime bug)', () {
    // User screenshots 2026-12-06: DAN DA DAN EP 1 / EP 12 / S2 EP 1
    // torrent lists were ALL wrong anime — the sources match "dan"
    // inside Danchi/Dangerous/WANDANCE and only the episode number
    // was checked. Every title below must be rejected.
    const List<String> danDaDan = <String>['DAN DA DAN', 'Dandadan'];
    const List<String> wrong = <String>[
      '[ToonsHub] Ingoku Danchi Deviants Apartment Complex S01E01 '
          '1080p UNCENSORED ADN WEB-DL DUAL AAC2.0 H.264',
      '[ToonsHub] The Dangerous Convenience Store S01E01 1080p',
      '[DB] Boku no Kokoro no Yabai Yatsu | The Dangers in My '
          'Heart (Season 1-2) [1080p][Batch]',
      'The Gorilla Gods Go To Girl S01E12 1080p CR WEB-DL',
      '[ToonsHub] WANDANCE S01E12 1080p DSNP WEB-DL',
      "[Yameii] The Gorilla God's Go-To Girl - S01E12 [English Dub]",
      '[Yameii] DARK MOON: THE BLOOD ALTAR - S01E12 v2 [English Dub]',
      'DARK MOON THE BLOOD ALTAR S01E12 1080p',
      '[Judas] Sket Dance (Seasons 1-2 + OVA) [1080p][Batch]',
      '[Aeenald] Honzuki no Gekokujou (Seasons 1-2 + OVA) [1080p]',
      '[ToonsHub] Ron Kamonohashis Forbidden Deductions S02E01 '
          '2160p B-Global WEB-DL',
      'Maou Gakuin no Futekigousha: Shijou Saikyou no Maou no '
          'Shiso, Tensei shite Shison-tachi no Gakkou e S02E01',
      '[Erai-raws] Juuou Mujin Dandivine - 09 [1080p]',
    ];

    test('every wrong-anime screenshot title is rejected', () {
      for (final String title in wrong) {
        expect(
          matchesAnimeTitle(title, danDaDan),
          isFalse,
          reason: title,
        );
      }
    });

    test('real DAN DA DAN releases match (spaced + one-word)', () {
      const List<String> right = <String>[
        '[Yaichi_JK] [CR] DAN DA DAN S01E1 [1080p] [Multi Audio]',
        '[ToonsHub] DAN DA DAN S01E12 1080p CR WEB-DL AAC2.0 H.264',
        '[Judas] Dan Da Dan - S01E12 [1080p][HEVC x265 10bit]',
        '[SubsPlease] Dandadan - 01 (1080p)',
        '[EMBER] Dandadan S02E12 [1080p] [Dual Audio HEVC WEBRip]',
        '[Erai-raws] Dan Da Dan Season 2 - 01 [1080p CR WEBRip]',
        'DAN.DA.DAN.S02E12.2025.1080p.CR.WEBRip.10bits.x265',
        '[DB] Dandadan 2nd Season | Dan Da Dan Season 2 [Batch]',
      ];
      for (final String title in right) {
        expect(
          matchesAnimeTitle(title, danDaDan),
          isTrue,
          reason: title,
        );
      }
    });

    test('season-suffixed variants match bare releases', () {
      // AniList S2 entries: English "DAN DA DAN Season 2",
      // Romaji "Dandadan 2nd Season".
      const List<String> s2 = <String>[
        'DAN DA DAN Season 2',
        'Dandadan 2nd Season',
      ];
      expect(
        matchesAnimeTitle('[Erai-raws] Dan Da Dan Season 2 - 01', s2),
        isTrue,
      );
      expect(
        matchesAnimeTitle('[EMBER] Dandadan S02E01 [1080p]', s2),
        isTrue,
      );
      expect(
        matchesAnimeTitle('[ToonsHub] WANDANCE S02E01 1080p', s2),
        isFalse,
      );
    });

    test('normal titles still match their torrents', () {
      expect(
        matchesAnimeTitle(
          '[Judas] Jujutsu Kaisen - 1158 [1080p]',
          <String>['Jujutsu Kaisen'],
        ),
        isTrue,
      );
      expect(
        matchesAnimeTitle(
          '[Erai-raws] Jujutsu Kaisen: Shimetsu Kaiyuu - Zenpen - 01',
          <String>['Jujutsu Kaisen'],
        ),
        isTrue,
      );
      // Demon Slayer: English carries the romaji as a subtitle;
      // releases use either half.
      const List<String> demonSlayer = <String>[
        'Demon Slayer: Kimetsu no Yaiba',
        'Kimetsu no Yaiba',
      ];
      expect(
        matchesAnimeTitle('[SubsPlease] Kimetsu no Yaiba - 01', demonSlayer),
        isTrue,
      );
      expect(
        matchesAnimeTitle('[Erai-raws] Demon Slayer - 01 [1080p]', demonSlayer),
        isTrue,
      );
      expect(
        matchesAnimeTitle('[G] Demon Lord, Retry! - 01 [1080p]', demonSlayer),
        isFalse,
      );
      // Frieren: pre-colon candidate + romaji.
      const List<String> frieren = <String>[
        "Frieren: Beyond Journey's End",
        'Sousou no Frieren',
      ];
      expect(
        matchesAnimeTitle('[SubsPlease] Sousou no Frieren - 07', frieren),
        isTrue,
      );
      expect(
        matchesAnimeTitle('[SubsPlease] Frieren - 07 [1080p]', frieren),
        isTrue,
      );
    });

    test('joined spelling: JoJos vs JoJo\'s', () {
      expect(
        matchesAnimeTitle(
          '[G] JoJos Bizarre Adventure - 01 [1080p]',
          <String>["JoJo's Bizarre Adventure"],
        ),
        isTrue,
      );
    });

    test('indistinctive variants never match', () {
      // A lone numeric/letter title would match half the index.
      expect(matchesAnimeTitle('[G] 86 - 01 [1080p]', <String>['86']), isFalse);
      expect(matchesAnimeTitle('[G] K - 01 [1080p]', <String>['K']), isFalse);
      expect(
        matchesAnimeTitle(
          '[Erai-raws] 86 Eighty Six - 01 [1080p]',
          <String>['86 EIGHTY-SIX'],
        ),
        isTrue,
      );
    });
  });

  group('seasonMarkerAllows (2.4.4)', () {
    test('SxxEyy marker must equal the season', () {
      expect(seasonMarkerAllows('[G] DAN DA DAN S02E01', 1), isFalse);
      expect(seasonMarkerAllows('[G] DAN DA DAN S02E01', 2), isTrue);
      expect(seasonMarkerAllows('[G] DAN DA DAN S01E12', 1), isTrue);
    });

    test('"Season N" / "Nth Season" / standalone SN markers', () {
      expect(
        seasonMarkerAllows('[Erai-raws] Dan Da Dan Season 2 - 01', 1),
        isFalse,
      );
      expect(
        seasonMarkerAllows('[Erai-raws] Dan Da Dan Season 2 - 01', 2),
        isTrue,
      );
      expect(seasonMarkerAllows('[DB] Dandadan 2nd Season [Batch]', 2), isTrue);
      expect(seasonMarkerAllows('[DB] Dandadan 2nd Season [Batch]', 1), isFalse);
      expect(seasonMarkerAllows('[Salieri] DAN DA DAN S2 - BD', 2), isTrue);
      expect(seasonMarkerAllows('[Salieri] DAN DA DAN S2 - BD', 1), isFalse);
      expect(
        seasonMarkerAllows('[Feibanyama] JUJUTSU KAISEN S3 - 01', 3),
        isTrue,
      );
    });

    test('batch season ranges/lists allow contained seasons', () {
      expect(
        seasonMarkerAllows('[Judas] Sket Dance (Seasons 1-2 + OVA)', 1),
        isTrue,
      );
      expect(
        seasonMarkerAllows('[Judas] Sket Dance (Seasons 1-2 + OVA)', 2),
        isTrue,
      );
      expect(
        seasonMarkerAllows(
          '[Anime Time] Jujutsu Kaisen (Season 1,2,3 & Movie) [Batch]',
          2,
        ),
        isTrue,
      );
      expect(
        seasonMarkerAllows(
          '[Anime Time] Jujutsu Kaisen (Season 1,2,3 & Movie) [Batch]',
          4,
        ),
        isFalse,
      );
    });

    test('no marker allows any season; null season always allows', () {
      expect(seasonMarkerAllows('[SubsPlease] Frieren - 07', 1), isTrue);
      expect(
        seasonMarkerAllows(
          '[Erai-raws] Jujutsu Kaisen: Shimetsu Kaiyuu - Zenpen - 01',
          3,
        ),
        isTrue,
      );
      expect(seasonMarkerAllows('[G] DAN DA DAN S02E01', null), isTrue);
    });

    test('cour/part 2 rejected for S1, allowed when variant names it', () {
      const String cour2 =
          '[Erai-raws] Spy x Family Cour 2 - 01 ~ 13 [1080p]';
      const String part2 =
          '[Erai-raws] Spy x Family Part 2 - 01 ~ 13 (v2) [1080p][BATCH]';
      const String part1 =
          '[ABdex] Spy x Family S01E01-E12 | Part 1 (BD 1080p)';
      expect(
        seasonMarkerAllows(cour2, 1, titleVariants: <String>['SPY x FAMILY']),
        isFalse,
      );
      expect(
        seasonMarkerAllows(part2, 1, titleVariants: <String>['SPY x FAMILY']),
        isFalse,
      );
      expect(
        seasonMarkerAllows(part1, 1, titleVariants: <String>['SPY x FAMILY']),
        isTrue,
      );
      // The AniList Part 2 entry itself may take Part 2 releases.
      expect(
        seasonMarkerAllows(
          part2,
          1,
          titleVariants: <String>['SPY x FAMILY Part 2'],
        ),
        isTrue,
      );
      expect(
        seasonMarkerAllows(cour2, 2, titleVariants: <String>['SPY x FAMILY']),
        isTrue,
      );
    });
  });

  group('matchEpisode batch ranges (2.4.4 SPY x FAMILY bug)', () {
    test('S01E01-E12 pack is a batch, not a single EP 1', () {
      final EpisodeMatch m = matchEpisode(
        '[ABdex] Spy x Family S01E01-E12 | Part 1 (BD 1080p)',
        1,
        season: 1,
      );
      expect(m.matched, isTrue);
      expect(m.isBatch, isTrue);
      expect(
        matchEpisode('[ABdex] Spy x Family S01E01-E12 | Part 1', 12).matched,
        isTrue,
      );
      expect(
        matchEpisode('[ABdex] Spy x Family S01E01-E12 | Part 1', 13).matched,
        isFalse,
      );
    });

    test('"- 01 ~ 13" tilde range is a batch (Cour 2 form)', () {
      final EpisodeMatch m = matchEpisode(
        '[Erai-raws] Spy x Family Cour 2 - 01 ~ 13 [1080p]',
        5,
      );
      expect(m.matched, isTrue);
      expect(m.isBatch, isTrue);
      expect(
        matchEpisode('[SubsPlease] Dandadan - 01 ~ 12 (1080p)', 1).isBatch,
        isTrue,
      );
    });

    test('"Season 2 - 01" is a single episode, not a range', () {
      final EpisodeMatch m = matchEpisode(
        '[Erai-raws] Dan Da Dan Season 2 - 01 [1080p]',
        1,
      );
      expect(m.matched, isTrue);
      expect(m.isBatch, isFalse);
    });

    test('[BATCH] tag flags a batch', () {
      expect(
        matchEpisode('[G] Show - 01 [1080p][BATCH]', 1).isBatch,
        isTrue,
      );
    });

    test('old-format version suffix "- 01v2" matches', () {
      expect(matchEpisode('[Group] Old Show - 01v2 [XviD]', 1).matched, isTrue);
      expect(matchEpisode('[Group] Old Show EP01v2', 1).matched, isTrue);
      expect(matchEpisode('[Group] Old Show S01E01v2', 1).matched, isTrue);
    });
  });
}
