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
}
