import 'dart:io';
import 'dart:typed_data';

import 'package:anibee/models.dart';
import 'package:anibee/services/poster_cache.dart';
import 'package:anibee/widgets/cached_poster_image.dart';
import 'package:anibee/widgets/poster.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 2.4.1: poster loading — cached posters must appear (never a
/// blank gradient tile), a failed download must retry and recover,
/// and a scrolled Home grid must show posters, not blank blocks.
///
/// The disk cache itself is covered by poster_cache_test.dart
/// (plain `test`, real async). These widget tests use a
/// [FakePosterCache] that answers from memory: real disk I/O
/// started inside a testWidgets (FakeAsync) body never completes
/// — a `File.exists()` awaited from a widget's `initState` stalls
/// forever, even across `runAsync` + pumps (proven by diagnosis
/// 2026-12-06). So the widget tests prove the WIDGET contract
/// (image shown when the cache has the file; retry on null; every
/// visible tile shows its poster), not the disk I/O.
void main() {
  late Directory tempDir;
  late Map<String, File> files;

  final Uint8List pngBytes = Uint8List.fromList(<int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
    0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00,
    0x0A, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0x60, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x01, 0xE2, 0x21, 0xBC, 0x33, 0x00, 0x00, 0x00, 0x00, 0x49,
    0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
  ]);

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('cached_poster_test');
    files = <String, File>{};
    for (int i = 0; i < 12; i++) {
      final File f = File('${tempDir.path}/p$i.png');
      await f.writeAsBytes(pngBytes);
      files['https://s4.anilist.co/file/cover/large/bx${100 + i}.jpg'] = f;
    }
    final File hero = File('${tempDir.path}/hero.png');
    await hero.writeAsBytes(pngBytes);
    files['https://s4.anilist.co/file/cover/large/bx21-a.jpg'] = hero;
    final File flaky = File('${tempDir.path}/flaky.png');
    await flaky.writeAsBytes(pngBytes);
    files['https://s4.anilist.co/file/cover/large/bx22-b.jpg'] = flaky;
  });

  tearDownAll(() async {
    await tempDir.delete(recursive: true);
  });

  Anime animeWithPoster(String url) => Anime(
        id: 'test',
        title: 'Solo Leveling',
        rating: 4.3,
        year: 2024,
        episodeCount: 25,
        genres: const <String>['Action'],
        synopsis: 'Test synopsis.',
        gradient: const <Color>[Colors.purple, Colors.blue],
        posterUrl: url,
      );

  testWidgets('cached poster shows the image, never a blank tile',
      (WidgetTester tester) async {
    const String url = 'https://s4.anilist.co/file/cover/large/bx21-a.jpg';
    final FakePosterCache cache = FakePosterCache(files);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 200,
            height: 300,
            child: PosterArt(anime: animeWithPoster(url), cache: cache),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('failed download retries with backoff and recovers',
      (WidgetTester tester) async {
    const String url = 'https://s4.anilist.co/file/cover/large/bx22-b.jpg';
    final FakePosterCache cache = FakePosterCache(files, failTimes: 2);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 200,
            height: 300,
            child: CachedPosterImage(
              url: url,
              cache: cache,
              retryDelays: const <Duration>[
                Duration(milliseconds: 50),
                Duration(milliseconds: 50),
              ],
            ),
          ),
        ),
      ),
    );
    // First attempt fails: no image yet (shimmer shows instead).
    await tester.pump();
    await tester.pump();
    expect(find.byType(Image), findsNothing);
    expect(cache.attempts, 1);

    // First retry (50ms) fails again, second retry recovers.
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    expect(cache.attempts, 2);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();
    await tester.pump();
    expect(cache.attempts, 3);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('scrolled grid shows posters on every visible tile',
      (WidgetTester tester) async {
    const int count = 12;
    final List<String> urls = List<String>.generate(
      count,
      (int i) => 'https://s4.anilist.co/file/cover/large/bx${100 + i}.jpg',
    );
    final FakePosterCache cache = FakePosterCache(files);
    final List<Anime> items =
        urls.map((String u) => animeWithPoster(u)).toList();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GridView.builder(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              childAspectRatio: 0.62,
            ),
            itemCount: items.length,
            itemBuilder: (BuildContext context, int index) {
              return PosterArt(anime: items[index], cache: cache);
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    // Every built tile shows its poster image — none is a blank
    // gradient block.
    expect(
      find.byType(Image).evaluate().length,
      find.byType(PosterArt).evaluate().length,
    );

    // Scroll to the bottom: the newly visible tiles must show
    // posters too, not blank blocks.
    await tester.drag(find.byType(GridView), const Offset(0, -800));
    await tester.pump();
    await tester.pump();
    expect(
      find.byType(Image).evaluate().length,
      find.byType(PosterArt).evaluate().length,
    );
    expect(find.byType(PosterArt).evaluate().length, greaterThan(0));
  });
}

/// In-memory [PosterCache]: answers without touching disk, so the
/// widget tests never await real I/O inside FakeAsync. [failTimes]
/// makes the first N [getFile] calls return null (download failure),
/// then the file — the widget's retry path.
class FakePosterCache extends PosterCache {
  FakePosterCache(this._files, {this.failTimes = 0});

  final Map<String, File> _files;
  final int failTimes;
  int attempts = 0;

  @override
  Future<File?> getFile(String url) async {
    attempts++;
    if (attempts <= failTimes) return null;
    return _files[url];
  }

  @override
  Future<File?> peek(String url) async => _files[url];

  @override
  Future<void> invalidate(String url) async {}
}
