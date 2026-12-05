import 'dart:io';

import 'package:anibee/models.dart';
import 'package:anibee/services/torrent_search.dart';
import 'package:anibee/services/torrent_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.40: streamed torrent files auto-delete on app close.
/// purgeStreamCache deletes only dirs with NO Downloads record
/// (streamed-only temps) and keeps explicit Downloads — any
/// status — plus the live session's dir. The freed bytes are
/// recorded in the store for the Downloads storage summary.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (MethodCall call) async => null,
        );
  });

  late Directory tmp;
  late TorrentService service;
  late SettingsStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('torrent_purge_test');
    store = await SettingsStore.load();
    service = TorrentService(baseDirOverride: tmp);
    addTearDown(() async {
      service.dispose();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
  });

  TorrentResult resultFor(String hash) => TorrentResult(
    source: 'Nyaa',
    title: '[Test] $hash 1080p',
    infoHash: hash,
    magnet: 'magnet:?xt=urn:btih:$hash',
    seeders: 10,
    leechers: 1,
    downloads: 5,
    sizeBytes: 1000,
  );

  Future<Directory> writeTorrentDir(String hash, {int bytes = 1000}) async {
    final Directory dir = Directory('${tmp.path}/downloads/torrents/$hash');
    await dir.create(recursive: true);
    await File('${dir.path}/episode.mkv').writeAsBytes(
      List<int>.filled(bytes, 0),
    );
    return dir;
  }

  test('deletes streamed-only dirs and reports freed bytes', () async {
    final Directory dir = await writeTorrentDir('streamhash', bytes: 1000);
    final int freed = await service.purgeStreamCache(store);
    expect(freed, 1000);
    expect(await dir.exists(), isFalse);
    expect(store.lastStreamPurgeBytes, 1000);
    expect(store.lastStreamPurgeAt, greaterThan(0));
  });

  test('keeps dirs with a Downloads record, any status', () async {
    final Directory kept = await writeTorrentDir(
      'keephash',
      bytes: 500,
    );
    await store.setDownloadRecord('torrent:keephash', <String, dynamic>{
      'kind': 'torrent',
      'title': 'Kept',
      'localPath': '${kept.path}/episode.mkv',
      'totalBytes': 500,
    });
    await store.setDownloadStatus('torrent:keephash', 'paused');
    await writeTorrentDir('streamhash', bytes: 700);
    final int freed = await service.purgeStreamCache(store);
    expect(freed, 700);
    expect(await kept.exists(), isTrue);
    expect(
      await Directory(
        '${tmp.path}/downloads/torrents/streamhash',
      ).exists(),
      isFalse,
    );
  });

  test('skips the live session dir', () async {
    final Directory dir = await writeTorrentDir('livehash', bytes: 300);
    service.activeSession.value = TorrentSession(
      result: resultFor('livehash'),
      dirPath: dir.path,
      fileName: 'episode.mkv',
      fileSize: 300,
    );
    final int freed = await service.purgeStreamCache(store);
    expect(freed, 0);
    expect(await dir.exists(), isTrue);
  });

  test('returns 0 and records nothing when there is nothing to purge',
      () async {
    // Order-independent: earlier tests in this file may have
    // recorded a purge in the shared mock prefs — a no-op purge
    // must leave the recorded value untouched.
    final int before = store.lastStreamPurgeBytes;
    final int freed = await service.purgeStreamCache(store);
    expect(freed, 0);
    expect(store.lastStreamPurgeBytes, before);
  });

  test('belongsTo matches anime + episode + season only', () {
    const Anime blackClover = Anime(
      id: 'anilist-999',
      title: 'Black Clover',
      rating: 4.5,
      year: 2017,
      episodeCount: 12,
      genres: <String>['Action'],
      synopsis: 'Asta.',
      gradient: <Color>[Colors.blue, Colors.black],
      anilistId: 999,
      seasonNumber: 2,
    );
    const Anime yourName = Anime(
      id: 'anilist-555',
      title: 'Your Name.',
      rating: 4.8,
      year: 2016,
      episodeCount: 1,
      genres: <String>['Romance'],
      synopsis: 'Mitsuha.',
      gradient: <Color>[Colors.blue, Colors.black],
      anilistId: 555,
      isMovie: true,
    );
    final TorrentSession session = TorrentSession(
      result: TorrentResult(
        source: 'Nyaa',
        title: '[Test] Black Clover S02E09',
        infoHash: 'h',
        magnet: 'magnet:?xt=urn:btih:h',
        seeders: 1,
        leechers: 0,
        downloads: 0,
        sizeBytes: 1,
      ),
      dirPath: '/tmp',
      fileName: 'ep.mkv',
      fileSize: 1,
      animeId: 'anilist-999',
      anilistId: 999,
      episodeNumber: 9,
      seasonNumber: 2,
    );
    expect(session.belongsTo(blackClover, episode: 9), isTrue);
    expect(session.belongsTo(blackClover, episode: 10), isFalse);
    expect(session.belongsTo(yourName), isFalse);
    expect(
      session.belongsTo(
        blackClover.copyWith(seasonNumber: 1),
        episode: 9,
      ),
      isFalse,
    );
    // No identity recorded → never matches a Detail page.
    final TorrentSession legacy = TorrentSession(
      result: TorrentResult(
        source: 'Nyaa',
        title: 'x',
        infoHash: 'g',
        magnet: 'magnet:?xt=urn:btih:g',
        seeders: 1,
        leechers: 0,
        downloads: 0,
        sizeBytes: 1,
      ),
      dirPath: '/tmp',
      fileName: 'x.mkv',
      fileSize: 1,
    );
    expect(legacy.belongsTo(blackClover, episode: 9), isFalse);
  });
}
