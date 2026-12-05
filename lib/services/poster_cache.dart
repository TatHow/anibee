import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// Persistent on-disk cache for poster images (2.4.1).
///
/// The Home grid used to rely on `Image.network`, which only keeps
/// images in Flutter's in-memory ImageCache: every cold launch
/// re-downloaded every poster from the AniList CDN, and a single
/// failed fetch left a permanently blank gradient tile — the
/// errorBuilder swallowed the failure and nothing ever retried it.
/// That is the "kavi kavi poster esa hota" bug from the 2.4.0 phone
/// report: some posters load, the rest stay blank gradient blocks.
///
/// This cache stores posters under the app documents directory,
/// keyed by the SHA-1 of the URL, so a poster loads instantly from
/// disk on the second launch — even offline — and failed downloads
/// are retried by the widget instead of staying blank forever.
/// Files are LRU-evicted past [maxFiles] / [maxBytes].
class PosterCache {
  PosterCache({
    http.Client? client,
    Future<Directory> Function()? directoryProvider,
    this.maxFiles = 250,
    this.maxBytes = 150 * 1024 * 1024,
  })  : _client = client ?? http.Client(),
        _directoryProvider =
            directoryProvider ?? getApplicationDocumentsDirectory;

  /// App-wide instance; tests replace it with a temp-dir instance
  /// (and must restore it in tearDown).
  static PosterCache instance = PosterCache();

  static const Duration _downloadTimeout = Duration(seconds: 20);

  final http.Client _client;
  final Future<Directory> Function() _directoryProvider;

  /// Max cached poster files / total bytes before LRU eviction.
  final int maxFiles;
  final int maxBytes;

  Directory? _dir;
  final Map<String, Future<File?>> _inFlight = <String, Future<File?>>{};

  Future<Directory> _cacheDir() async {
    final Directory? cached = _dir;
    if (cached != null) return cached;
    final Directory base = await _directoryProvider();
    final Directory dir = Directory('${base.path}/poster_cache');
    if (!await dir.exists()) await dir.create(recursive: true);
    _dir = dir;
    return dir;
  }

  String _fileName(String url) {
    final String digest = sha1.convert(utf8.encode(url)).toString();
    final String path = Uri.tryParse(url)?.path ?? '';
    final String ext = path.split('.').last.toLowerCase();
    const Set<String> ok = <String>{'png', 'jpg', 'jpeg', 'webp', 'gif'};
    return '$digest.${ok.contains(ext) ? ext : 'jpg'}';
  }

  /// The cached file for [url] if it is already on disk, else null.
  /// Never downloads; never throws.
  Future<File?> peek(String url) async {
    try {
      final Directory dir = await _cacheDir();
      final File file = File('${dir.path}/${_fileName(url)}');
      if (await file.exists()) {
        // Touch for LRU: a poster that is still shown stays cached.
        await file.setLastModified(DateTime.now());
        return file;
      }
      return null;
    } on Object {
      return null;
    }
  }

  /// The cached file for [url], downloading it first when missing.
  /// Returns null when the download fails (caller retries); never
  /// throws. Concurrent callers for the same URL share one download.
  Future<File?> getFile(String url) async {
    final Future<File?>? pending = _inFlight[url];
    if (pending != null) return pending;
    final Future<File?> job = _getFile(url);
    _inFlight[url] = job;
    try {
      return await job;
    } finally {
      _inFlight.remove(url);
    }
  }

  Future<File?> _getFile(String url) async {
    try {
      final File? hit = await peek(url);
      if (hit != null) return hit;
      final http.Response res =
          await _client.get(Uri.parse(url)).timeout(_downloadTimeout);
      if (res.statusCode != 200 || res.bodyBytes.isEmpty) return null;
      final Directory dir = await _cacheDir();
      final String name = _fileName(url);
      final File tmp = File('${dir.path}/.$name.tmp');
      await tmp.writeAsBytes(res.bodyBytes, flush: true);
      final File file = File('${dir.path}/$name');
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
      await file.setLastModified(DateTime.now());
      unawaited(_prune());
      return file;
    } on Object {
      return null;
    }
  }

  /// Deletes the cached file for [url] (corrupt or evicted mid-read);
  /// the next [getFile] re-downloads it.
  Future<void> invalidate(String url) async {
    try {
      final Directory dir = await _cacheDir();
      final File file = File('${dir.path}/${_fileName(url)}');
      if (await file.exists()) await file.delete();
    } on Object {
      // A failed delete must never break image loading.
    }
  }

  /// Downloads [urls] into the cache (first [max] only, 4 at a time),
  /// skipping what is already cached. Fire-and-forget from the UI:
  /// a cold Home warms the visible posters in the background so a
  /// scroll never meets a cold download.
  Future<void> precacheUrls(Iterable<String> urls, {int max = 60}) async {
    final List<String> todo = urls
        .where((String u) => u.isNotEmpty)
        .take(max)
        .toList(growable: false);
    for (int i = 0; i < todo.length; i += 4) {
      final List<String> batch = todo.skip(i).take(4).toList(growable: false);
      await Future.wait(batch.map(getFile));
    }
  }

  /// LRU eviction past [maxFiles] / [maxBytes] (oldest last-modified
  /// first). Best-effort: any failure is swallowed.
  Future<void> _prune() async {
    try {
      final Directory dir = await _cacheDir();
      final List<FileSystemEntity> entries = await dir.list().toList();
      final List<_CachedFile> files = <_CachedFile>[];
      int total = 0;
      for (final FileSystemEntity entry in entries) {
        if (entry is! File || entry.path.endsWith('.tmp')) continue;
        final FileStat stat = await entry.stat();
        total += stat.size;
        files.add(_CachedFile(entry, stat.size, stat.modified));
      }
      files.sort((_CachedFile a, _CachedFile b) =>
          a.modified.compareTo(b.modified));
      int remaining = files.length;
      for (final _CachedFile entry in files) {
        if (remaining <= maxFiles && total <= maxBytes) break;
        await entry.file.delete();
        remaining -= 1;
        total -= entry.size;
      }
    } on Object {
      // Pruning must never break image loading.
    }
  }
}

class _CachedFile {
  const _CachedFile(this.file, this.size, this.modified);

  final File file;
  final int size;
  final DateTime modified;
}
