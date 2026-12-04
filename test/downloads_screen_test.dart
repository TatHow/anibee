import 'package:anibee/screens/downloads_screen.dart';
import 'package:anibee/settings_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.37 fancy Downloads cards (design approved): storage
/// summary, poster/title/episode + quality badge, progress bar
/// with % + downloaded/total + live speed (+ peers for torrents),
/// pause/resume/delete, completed = Play + file size.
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

  test('formatBytes / formatSpeed', () {
    expect(formatBytes(500), '500 B');
    expect(formatBytes(2048), '2.0 KiB');
    expect(formatBytes(450 * 1024 * 1024), '450 MiB');
    expect(formatBytes(1932735283), '1.8 GiB');
    expect(formatSpeed(2.5 * 1024 * 1024), '2.5 MiB/s');
  });

  testWidgets('cards show speed/size/peers, summary, completed play', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final SettingsStore store = await SettingsStore.load();

    // Regular episode download, mid-flight.
    const String epKey = 'jjk-s3:2';
    await store.setDownloadRecord(epKey, <String, dynamic>{
      'kind': 'file',
      'title': 'JUJUTSU KAISEN Season 3',
      'episode': 2,
      'quality': '1080p',
      'totalBytes': 450 * 1024 * 1024,
    });
    await store.setDownloadStatus(epKey, 'downloading');
    await store.setDownloadProgress(
      epKey,
      0.42,
      speedBps: 2.5 * 1024 * 1024,
      bytesDone: 189 * 1024 * 1024,
      bytesTotal: 450 * 1024 * 1024,
    );

    // Torrent download, mid-flight with peers.
    const String torrentKey = 'torrent:abc123';
    await store.setDownloadRecord(torrentKey, <String, dynamic>{
      'kind': 'torrent',
      'title': 'Spirited Away',
      'episode': 0,
      'quality': '4K',
      'source': 'Nyaa',
      'infoHash': 'abc123',
      'totalBytes': 1932735283,
    });
    await store.setDownloadStatus(torrentKey, 'downloading');
    await store.setDownloadProgress(
      torrentKey,
      0.1,
      speedBps: 1024 * 1024,
      bytesDone: 193273528,
      bytesTotal: 1932735283,
      peers: 12,
    );

    // Completed download.
    const String doneKey = 'frieren:1';
    await store.setDownloadRecord(doneKey, <String, dynamic>{
      'kind': 'hls',
      'title': 'Frieren',
      'episode': 1,
      'quality': '720p',
      'totalBytes': 300 * 1024 * 1024,
    });
    await store.setDownloadStatus(doneKey, 'downloaded');
    await store.setDownloadProgress(doneKey, 1.0);

    // Paused + failed entries too.
    const String pausedKey = 'paused-anime:3';
    await store.setDownloadRecord(pausedKey, <String, dynamic>{
      'kind': 'file',
      'title': 'Paused Anime',
      'episode': 3,
      'quality': '720p',
      'totalBytes': 100 * 1024 * 1024,
    });
    await store.setDownloadStatus(pausedKey, 'paused');
    await store.setDownloadProgress(
      pausedKey,
      0.5,
      bytesDone: 50 * 1024 * 1024,
      bytesTotal: 100 * 1024 * 1024,
    );
    const String failedKey = 'torrent:deadbeef';
    await store.setDownloadRecord(failedKey, <String, dynamic>{
      'kind': 'torrent',
      'title': 'Dead Torrent Movie',
      'episode': 0,
      'quality': '1080p',
      'source': 'Nyaa',
      'infoHash': 'deadbeef',
      'failReason': 'No peers found — trackers/DHT gave nobody in 60s.',
    });
    await store.setDownloadStatus(failedKey, 'failed');

    await tester.pumpWidget(
      MaterialApp(home: DownloadsScreen(store: store, embedded: true)),
    );
    await tester.pump();

    // Storage summary (path_provider absent in tests -> count only).
    expect(find.textContaining('5 items'), findsOneWidget);

    // Episode card: title, episode + quality, % + sizes + speed.
    expect(find.text('JUJUTSU KAISEN Season 3'), findsOneWidget);
    expect(find.text('Episode 2'), findsOneWidget);
    expect(find.text('1080p'), findsNWidgets(2)); // episode + failed torrent badges
    expect(
      find.textContaining('42% · 189 MiB / 450 MiB · 2.5 MiB/s'),
      findsOneWidget,
    );
    // Pause button on downloading cards.
    expect(find.byIcon(Icons.pause_circle_filled_rounded), findsNWidgets(2));

    // Torrent card: Movie + source, 4K badge, peers.
    expect(find.text('Spirited Away'), findsOneWidget);
    expect(find.text('Movie · Torrent · Nyaa'), findsNWidgets(2));
    expect(find.text('4K'), findsOneWidget);
    expect(find.textContaining('12 peers'), findsOneWidget);

    // Completed: Ready offline + size + Play.
    expect(find.text('Frieren'), findsOneWidget);
    expect(find.textContaining('Ready offline · 300 MiB'), findsOneWidget);
    // Completed Play + paused/failed Resume share the play icon.
    expect(find.byIcon(Icons.play_circle_fill_rounded), findsNWidgets(3));

    // Paused + failed states explicit (scroll: 5 cards + summary).
    await tester.scrollUntilVisible(find.text('Dead Torrent Movie'), 120);
    await tester.pump();
    expect(find.textContaining('Paused · 50%'), findsOneWidget);
    expect(
      find.textContaining('No peers found — trackers/DHT gave nobody'),
      findsOneWidget,
    );
  });
}
