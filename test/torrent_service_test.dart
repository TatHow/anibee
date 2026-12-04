import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anibee/services/torrent_service.dart';
import 'package:anibee/settings_store.dart';
import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 0.2.36: torrent service — file picking, partial-download
/// bookkeeping, progress labels, and (live-engine) start/stop of a
/// real task with no peers. The live-engine test proves the
/// runZonedGuarded start path does not crash or hang on this VM;
/// real peer discovery (tracker/DHT) is NOT proven here — UDP is
/// blocked on this VM — so phone testing must confirm real peers
/// connect.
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

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('torrent_service_test');
    service = TorrentService(baseDirOverride: tmp);
    addTearDown(() async {
      service.dispose();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });
  });

  group('pickVideoFile', () {
    test('picks the largest video file in a multi-file torrent', () async {
      final Directory src = Directory('${tmp.path}/src');
      await src.create();
      await File('${src.path}/subs.srt').writeAsString('subs');
      await File('${src.path}/small.mp4')
          .writeAsBytes(List<int>.filled(100, 1));
      await File('${src.path}/episode.mkv')
          .writeAsBytes(List<int>.filled(5000, 2));
      final TorrentModel model = await TorrentCreator.createTorrent(
        src.path,
        TorrentCreationOptions(),
      );
      expect(model.files.length, 3);
      final int picked = TorrentService.pickVideoFile(model);
      expect(model.files[picked].name, 'episode.mkv');
    });

    test('single-file torrent picks its only file', () async {
      final File f = File('${tmp.path}/movie.mp4');
      await f.writeAsBytes(List<int>.filled(1000, 3));
      final TorrentModel model = await TorrentCreator.createTorrent(
        f.path,
        TorrentCreationOptions(),
      );
      expect(TorrentService.pickVideoFile(model), 0);
      expect(model.files.single.name, 'movie.mp4');
    });
  });

  group('partial downloads on disk', () {
    Future<void> writePartial({
      required String hash,
      required String fileName,
      required int fileSize,
      required int have,
    }) async {
      final Directory dir = Directory('${tmp.path}/downloads/torrents/$hash');
      await dir.create(recursive: true);
      await File('${dir.path}/session.json').writeAsString(
        jsonEncode(<String, dynamic>{
          'infoHash': hash,
          'title': 'Test',
          'source': 'Nyaa',
          'fileName': fileName,
          'fileSize': fileSize,
        }),
      );
      await File('${dir.path}/$fileName')
          .writeAsBytes(List<int>.filled(have, 0));
    }

    test('partialFor reads the session file + on-disk bytes', () async {
      await writePartial(
        hash: 'abc123',
        fileName: 'episode.mkv',
        fileSize: 1000,
        have: 420,
      );
      final TorrentPartial? p = await service.partialFor('abc123');
      expect(p, isNotNull);
      expect(p!.fileName, 'episode.mkv');
      expect(p.fileSize, 1000);
      expect(p.downloadedBytes, 420);
      expect(p.fraction, closeTo(0.42, 0.001));
      expect(await service.isDownloaded('abc123'), isFalse);
    });

    test('isDownloaded is true only when the file is complete', () async {
      await writePartial(
        hash: 'def456',
        fileName: 'movie.mp4',
        fileSize: 100,
        have: 100,
      );
      expect(await service.isDownloaded('def456'), isTrue);
      final String? url = await service.localFileUrl('def456');
      expect(url, startsWith('file://'));
      expect(url, endsWith('movie.mp4'));
    });

    test('partialFor is null without a session file', () async {
      expect(await service.partialFor('nope'), isNull);
      expect(await service.isDownloaded('nope'), isFalse);
      expect(await service.localFileUrl('nope'), isNull);
    });

    test(
      'removeTorrentDownload deletes files + Downloads entry (0.2.37)',
      () async {
        await writePartial(
          hash: 'feed42',
          fileName: 'movie.mkv',
          fileSize: 2000,
          have: 2000,
        );
        final SettingsStore store = await SettingsStore.load();
        final String key = TorrentService.storeKeyFor('feed42');
        expect(key, 'torrent:feed42');
        await store.setDownloadRecord(key, <String, dynamic>{
          'kind': 'torrent',
          'title': 'Test Movie',
          'infoHash': 'feed42',
        });
        await store.setDownloadStatus(key, 'downloaded');
        await service.removeTorrentDownload('feed42', store);
        expect(store.downloadStatus.containsKey(key), isFalse);
        expect(store.downloadRecordFor(key), isNull);
        expect(
          await Directory('${tmp.path}/downloads/torrents/feed42').exists(),
          isFalse,
        );
      },
    );

    test('removeDownload deletes the directory', () async {
      await writePartial(
        hash: 'abc123',
        fileName: 'episode.mkv',
        fileSize: 1000,
        have: 420,
      );
      await service.removeDownload('abc123');
      expect(await service.partialFor('abc123'), isNull);
      expect(
        await Directory('${tmp.path}/downloads/torrents/abc123').exists(),
        isFalse,
      );
    });
  });

  group('TorrentProgress labels', () {
    test('percent + speed labels', () {
      const TorrentProgress p = TorrentProgress(
        fraction: 0.424,
        downloadedBytes: 424,
        totalBytes: 1000,
        speedBytesPerSec: 1536,
        peers: 8,
        paused: false,
        complete: false,
      );
      expect(p.percentLabel, '42%');
      expect(p.speedLabel, '2 KB/s');
      const TorrentProgress fast = TorrentProgress(
        fraction: 0.5,
        downloadedBytes: 500,
        totalBytes: 1000,
        speedBytesPerSec: 2.5 * 1024 * 1024,
        peers: 3,
        paused: false,
        complete: false,
      );
      expect(fast.speedLabel, '2.5 MB/s');
      const TorrentProgress idle = TorrentProgress(
        fraction: 0,
        downloadedBytes: 0,
        totalBytes: 1000,
        speedBytesPerSec: 0,
        peers: 0,
        paused: false,
        complete: false,
      );
      expect(idle.speedLabel, '0 KB/s');
    });
  });

  group('start error handling (0.2.38)', () {
    test('socket errors during start are non-fatal', () {
      // The exact phone crash: UPnP SSDP multicast send failing
      // with EHOSTUNREACH on iOS, delivered as a stream error.
      const SocketException crash = SocketException(
        'Send failed',
        osError: OSError('No route to host', 65),
        address: null,
        port: 0,
      );
      expect(TorrentService.isNonFatalStartError(crash), isTrue);
      expect(
        TorrentService.isNonFatalStartError(StateError('boom')),
        isFalse,
      );
      expect(
        TorrentService.isNonFatalStartError(TimeoutException('slow')),
        isFalse,
      );
    });

    test('start failure message is plain language, never raw', () {
      const SocketException crash = SocketException(
        'Send failed',
        osError: OSError('No route to host', 65),
        port: 0,
      );
      final String message = TorrentService.startFailureMessage(crash);
      expect(message, isNot(contains('SocketException')));
      expect(message, isNot(contains('errno')));
      expect(message, isNot(contains('0.0.0.0')));
      expect(message, isNot(contains('65')));
      expect(message.length, lessThan(120));
    });
  });

  group('live engine (no peers)', () {
    test('a real task starts and stops without crashing', () async {
      // Tiny single-file torrent, no trackers, no peers: start()
      // must return (it announces to nothing) and stop() must end
      // it. The brief's UPnP/LSD hazards are exactly what this
      // guards — a hang here fails the test on timeout.
      final File f = File('${tmp.path}/tiny.mp4');
      await f.writeAsBytes(List<int>.filled(1024, 7));
      final TorrentModel model = await TorrentCreator.createTorrent(
        f.path,
        TorrentCreationOptions(),
      );
      final TorrentService live = TorrentService(
        baseDirOverride: Directory('${tmp.path}/live'),
      );
      addTearDown(live.dispose);
      // Drive the private start path through the public API is
      // impossible without a search result + .torrent bytes, so
      // this test constructs the task directly with the same
      // call the service makes, inside the same guard.
      final TorrentTask task = TorrentTask.newTask(
        model,
        '${tmp.path}/live/torrents/${model.infoHash}',
        true,
        null,
        null,
        SequentialConfig.forVideoStreaming(),
      );
      Object? zoneError;
      await runZonedGuarded<Future<void>>(
        () async {
          await task.start().timeout(const Duration(seconds: 30));
        },
        (Object error, StackTrace stack) {
          zoneError ??= error;
        },
      );
      // 0.2.38: engine start must produce NO zone errors at all.
      // Discovery-socket failures (UPnP/NAT-PMP multicast/UDP on
      // iOS, blocked UDP on this VM) are guarded inside the
      // vendored engine — onError on every socket listen, LSD
      // disabled — so nothing may escape into the zone. Before
      // the fix this VM run DID produce a zone SocketException
      // (and the phone died on it: "Torrent engine crashed while
      // starting"). Real peer discovery is still NOT proven here
      // (UDP blocked on the VM); the phone test proves peers.
      expect(zoneError, isNull);
      expect(task.connectedPeersNumber, 0);
      await task.stop().timeout(const Duration(seconds: 10));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
