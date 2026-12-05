import 'dart:io';
import 'dart:typed_data';

import 'package:anibee/services/poster_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 2.4.1: poster disk cache — the "kavi kavi poster esa hota"
/// fix. A poster must download once, then come back from disk
/// without touching the network (second launch / offline), a
/// failed download must be recoverable, and concurrent requests
/// for the same poster must share one download.
void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('poster_cache_test');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  PosterCache cacheWith(MockClient client, {int maxFiles = 250}) {
    return PosterCache(
      client: client,
      directoryProvider: () async => tempDir,
      maxFiles: maxFiles,
    );
  }

  final Uint8List pngBytes = Uint8List.fromList(<int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR chunk
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x08, 0xD7, 0x63, 0x60, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x01, 0xE2, 0x21, 0xBC, 0x33, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ]);

  test('second getFile comes from disk without network', () async {
    int requests = 0;
    final PosterCache cache = cacheWith(MockClient((http.Request req) async {
      requests++;
      return http.Response.bytes(pngBytes, 200);
    }));
    const String url = 'https://s4.anilist.co/file/cover/large/bx21-x.jpg';

    final File? first = await cache.getFile(url);
    expect(first, isNotNull);
    expect(await first!.exists(), isTrue);
    expect(requests, 1);

    // A fresh cache instance (like a second app launch) must not
    // hit the network at all for the same URL.
    final PosterCache relaunched = cacheWith(MockClient((_) async {
      requests++;
      return http.Response.bytes(pngBytes, 200);
    }));
    final File? second = await relaunched.getFile(url);
    expect(second, isNotNull);
    expect(second!.path, first.path);
    expect(requests, 1);
  });

  test('peek returns null when nothing is cached', () async {
    final PosterCache cache = cacheWith(MockClient((_) async {
      return http.Response.bytes(pngBytes, 200);
    }));
    expect(
      await cache.peek('https://s4.anilist.co/file/cover/large/bx1-a.jpg'),
      isNull,
    );
  });

  test('failed download returns null and recovers on retry', () async {
    int attempts = 0;
    final PosterCache cache = cacheWith(MockClient((http.Request req) async {
      attempts++;
      if (attempts == 1) return http.Response('boom', 500);
      return http.Response.bytes(pngBytes, 200);
    }));
    const String url = 'https://s4.anilist.co/file/cover/large/bx22-y.jpg';

    expect(await cache.getFile(url), isNull);
    expect(attempts, 1);

    final File? recovered = await cache.getFile(url);
    expect(recovered, isNotNull);
    expect(attempts, 2);
  });

  test('concurrent getFile for one URL downloads once', () async {
    int requests = 0;
    final PosterCache cache = cacheWith(MockClient((http.Request req) async {
      requests++;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return http.Response.bytes(pngBytes, 200);
    }));
    const String url = 'https://s4.anilist.co/file/cover/large/bx23-z.jpg';

    final List<File?> results = await Future.wait(<Future<File?>>[
      cache.getFile(url),
      cache.getFile(url),
      cache.getFile(url),
    ]);
    expect(results.whereType<File>().length, 3);
    expect(requests, 1);
  });

  test('LRU eviction drops the oldest posters past maxFiles', () async {
    final PosterCache cache = cacheWith(
      MockClient((_) async => http.Response.bytes(pngBytes, 200)),
      maxFiles: 3,
    );
    for (int i = 0; i < 5; i++) {
      await cache.getFile('https://s4.anilist.co/file/cover/large/bx$i.jpg');
      // Distinct mtimes so the LRU order is deterministic.
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final List<FileSystemEntity> files =
        await Directory('${tempDir.path}/poster_cache').list().toList();
    expect(files.whereType<File>().length, 3);
    expect(
      await cache.peek('https://s4.anilist.co/file/cover/large/bx0.jpg'),
      isNull,
    );
    expect(
      await cache.peek('https://s4.anilist.co/file/cover/large/bx4.jpg'),
      isNotNull,
    );
  });

  test('invalidate forces a re-download', () async {
    int requests = 0;
    final PosterCache cache = cacheWith(MockClient((_) async {
      requests++;
      return http.Response.bytes(pngBytes, 200);
    }));
    const String url = 'https://s4.anilist.co/file/cover/large/bx24-w.jpg';
    await cache.getFile(url);
    expect(requests, 1);
    await cache.invalidate(url);
    await cache.getFile(url);
    expect(requests, 2);
  });
}
