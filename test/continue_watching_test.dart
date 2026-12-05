import 'package:anibee/models.dart';
import 'package:anibee/services/miruro_resolver.dart';
import 'package:anibee/services/torrent_search.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.3: Continue Watching must be driven by REAL persisted progress
/// — the row showed mock values (Solo Leveling EP 7, JJK EP 5, Demon
/// Slayer EP 5) while the user had actually watched JJK EP 1 and
/// Chainsaw Man EP 2. These tests pin the real-progress behaviour:
/// record → history entry, resume round-trip across a fresh store
/// instance, canonical identity (Home id vs Search id), most-recent
/// ordering, and Clear All.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Anime anime({
    required String id,
    int? anilistId,
    String title = 'JUJUTSU KAISEN',
  }) {
    return Anime(
      id: id,
      title: title,
      rating: 8.5,
      year: 2023,
      episodeCount: 24,
      genres: const <String>['Action'],
      synopsis: '',
      gradient: const <Color>[Colors.black],
      anilistId: anilistId,
    );
  }

  late SettingsStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    store = await SettingsStore.load();
  });

  test('recordWatch creates a real entry (episode, position, minutes left)', () async {
    final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
    await store.recordWatch(
      anime: jjk,
      episode: 1,
      positionSeconds: 332,
      durationSeconds: 1420,
    );
    expect(store.watchHistory, hasLength(1));
    final WatchEntry entry = store.watchHistory.first;
    expect(entry.episode, 1);
    expect(entry.positionSeconds, 332);
    expect(entry.durationSeconds, 1420);
    // (1420 - 332) / 60 = 18.13 -> ceil = 19 minutes left.
    expect(entry.minutesLeft, 19);
    expect(entry.title, 'JUJUTSU KAISEN');
    expect(entry.key, 'al:113415');
    expect(entry.progress, closeTo(332 / 1420, 0.001));
  });

  test('resume position round-trips across a fresh store instance', () async {
    final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
    await store.setResumeSeconds(store.resumeKeyFor(jjk, 1), 332);
    await store.recordWatch(
      anime: jjk,
      episode: 1,
      positionSeconds: 332,
      durationSeconds: 1420,
    );

    // A fresh store reading the same persisted prefs sees the same
    // position — this is what the player restores on return.
    final SettingsStore reopened = await SettingsStore.load();
    expect(reopened.resumePositionFor(jjk, 1), 332);
    expect(reopened.progressEpisodeFor(jjk), 1);
    expect(reopened.watchHistory, hasLength(1));
    expect(reopened.watchHistory.first.episode, 1);
  });

  test('Home id and Search id share one canonical key', () async {
    // Home opens JJK as 'jujutsu-kaisen'; Search opens the same title
    // as 'anilist-113415'. Both carry anilistId 113415, so progress
    // recorded under one must be visible under the other.
    final Anime fromHome = anime(id: 'jujutsu-kaisen', anilistId: 113415);
    final Anime fromSearch = anime(id: 'anilist-113415', anilistId: 113415);
    expect(SettingsStore.keyFor(fromHome), SettingsStore.keyFor(fromSearch));
    expect(SettingsStore.keyFor(fromHome), 'al:113415');

    await store.setResumeSeconds(store.resumeKeyFor(fromHome, 1), 120);
    expect(store.resumePositionFor(fromSearch, 1), 120);
    expect(store.progressEpisodeFor(fromSearch), isNull);

    await store.recordWatch(
      anime: fromHome,
      episode: 1,
      positionSeconds: 120,
      durationSeconds: 1400,
    );
    expect(store.progressEpisodeFor(fromSearch), 1);
  });

  test('playing episodes then leaving updates the row, most recent first', () async {
    // The user's real case: JJK EP 1, then Chainsaw Man EP 2.
    final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
    final Anime csm = anime(
      id: 'chainsaw-man',
      anilistId: 131681,
      title: 'Chainsaw Man',
    );
    await store.recordWatch(
      anime: jjk,
      episode: 1,
      positionSeconds: 300,
      durationSeconds: 1400,
    );
    await store.recordWatch(
      anime: csm,
      episode: 2,
      positionSeconds: 600,
      durationSeconds: 1400,
    );
    expect(store.watchHistory, hasLength(2));
    expect(store.watchHistory.first.title, 'Chainsaw Man');
    expect(store.watchHistory.first.episode, 2);
    expect(store.watchHistory.last.title, 'JUJUTSU KAISEN');
    expect(store.watchHistory.last.episode, 1);

    // Re-watching JJK moves it back to the front, same episode.
    await store.recordWatch(
      anime: jjk,
      episode: 1,
      positionSeconds: 900,
      durationSeconds: 1400,
    );
    expect(store.watchHistory, hasLength(2));
    expect(store.watchHistory.first.title, 'JUJUTSU KAISEN');
    expect(store.watchHistory.first.positionSeconds, 900);
  });

  test('markProgress keeps the resume episode in step', () async {
    final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
    await store.markProgress(jjk, 3);
    expect(store.progressEpisodeFor(jjk), 3);
  });

  test('clearWatchHistory empties the row and the resume episode', () async {
    final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
    await store.recordWatch(
      anime: jjk,
      episode: 1,
      positionSeconds: 300,
      durationSeconds: 1400,
    );
    await store.markProgress(jjk, 1);
    expect(store.watchHistory, isNotEmpty);

    await store.clearWatchHistory();
    expect(store.watchHistory, isEmpty);
    expect(store.progressEpisodeFor(jjk), isNull);

    final SettingsStore reopened = await SettingsStore.load();
    expect(reopened.watchHistory, isEmpty);
  });

  group('source memory (0.2.40)', () {
    test('recordWatch persists torrent source + identity, round-trips',
        () async {
      final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
      await store.recordWatch(
        anime: jjk,
        episode: 2,
        positionSeconds: 500,
        durationSeconds: 1400,
        source: 'torrent',
        torrentInfoHash: 'abc123',
        torrentMagnet: 'magnet:?xt=urn:btih:abc123',
        torrentUrl: 'https://nyaa.si/download/1.torrent',
        torrentTitle: '[Erai] JJK - 02 [1080p]',
        torrentSource: 'Nyaa',
        torrentSeeders: 42,
        torrentSizeBytes: 1500000000,
      );
      final WatchEntry entry = store.watchHistory.first;
      expect(entry.source, 'torrent');
      expect(entry.torrentInfoHash, 'abc123');
      expect(entry.torrentMagnet, 'magnet:?xt=urn:btih:abc123');
      expect(entry.torrentTitle, '[Erai] JJK - 02 [1080p]');
      expect(entry.torrentSeeders, 42);

      final SettingsStore reopened = await SettingsStore.load();
      final WatchEntry? again = reopened.watchEntryFor(jjk);
      expect(again, isNotNull);
      expect(again!.source, 'torrent');
      expect(again.torrentInfoHash, 'abc123');
      final TorrentResult? result = again.torrentResult();
      expect(result, isNotNull);
      expect(result!.infoHash, 'abc123');
      expect(result.magnet, 'magnet:?xt=urn:btih:abc123');
      expect(result.torrentUrl, 'https://nyaa.si/download/1.torrent');
      expect(result.title, '[Erai] JJK - 02 [1080p]');
      expect(result.source, 'Nyaa');
      expect(result.seeders, 42);
      expect(result.sizeBytes, 1500000000);
    });

    test('online entries default to online and have no torrent result',
        () async {
      final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
      await store.recordWatch(
        anime: jjk,
        episode: 1,
        positionSeconds: 100,
        durationSeconds: 1400,
      );
      final WatchEntry entry = store.watchHistory.first;
      expect(entry.source, 'online');
      expect(entry.torrentResult(), isNull);
      expect(store.watchEntryFor(jjk)?.source, 'online');
    });

    test('a later online recordWatch overwrites a torrent entry', () async {
      final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
      await store.recordWatch(
        anime: jjk,
        episode: 1,
        positionSeconds: 100,
        durationSeconds: 1400,
        source: 'torrent',
        torrentInfoHash: 'abc123',
      );
      expect(store.watchHistory.first.source, 'torrent');
      await store.recordWatch(
        anime: jjk,
        episode: 1,
        positionSeconds: 200,
        durationSeconds: 1400,
      );
      final WatchEntry entry = store.watchHistory.first;
      expect(entry.source, 'online');
      expect(entry.torrentInfoHash, isNull);
      expect(entry.torrentResult(), isNull);
    });

    test('copyWith (markProgress path) preserves torrent identity', () async {
      final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
      await store.recordWatch(
        anime: jjk,
        episode: 2,
        positionSeconds: 500,
        durationSeconds: 1400,
        source: 'torrent',
        torrentInfoHash: 'abc123',
      );
      await store.markProgress(jjk, 3);
      final WatchEntry entry = store.watchHistory.first;
      expect(entry.episode, 3);
      expect(entry.source, 'torrent');
      expect(entry.torrentInfoHash, 'abc123');
      expect(entry.torrentResult(), isNotNull);
    });

    test('watchEntryFor returns null for an unwatched title', () async {
      final Anime jjk = anime(id: 'jujutsu-kaisen', anilistId: 113415);
      expect(store.watchEntryFor(jjk), isNull);
    });

    test('ResolvedStream.isTorrent drives the recorded source', () {
      // What _recordWatchForCurrent uses: a Torrent-labelled stream
      // records 'torrent'; an online stream records 'online'; a
      // stream carrying an info-hash counts as torrent even under
      // another label.
      const ResolvedStream torrent = ResolvedStream(
        url: 'file:///tmp/ep.mkv',
        label: 'Torrent • Downloaded',
        source: 'Torrent',
        torrentInfoHash: 'abc123',
      );
      expect(torrent.isTorrent, isTrue);
      const ResolvedStream withHash = ResolvedStream(
        url: 'https://cdn.example/ep.m3u8',
        label: 'Miruro 1080p',
        source: 'Miruro',
        torrentInfoHash: 'abc123',
      );
      expect(withHash.isTorrent, isTrue);
      const ResolvedStream online = ResolvedStream(
        url: 'https://cdn.example/ep.m3u8',
        label: 'Miruro 1080p',
        source: 'Miruro',
      );
      expect(online.isTorrent, isFalse);
    });
  });
}
