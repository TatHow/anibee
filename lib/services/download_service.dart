import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Color;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../models.dart';
import '../settings_store.dart';
import 'miruro_resolver.dart';

/// One HLS media-playlist segment: its URI (as written in the
/// playlist) + duration seconds.
class HlsSegment {
  const HlsSegment({required this.uri, required this.duration});

  final String uri;
  final double duration;
}

/// One parsed HLS media playlist: segments in order, plus the
/// encryption-key and init-map URIs it references (null when absent).
class HlsMediaPlaylist {
  const HlsMediaPlaylist({
    required this.segments,
    required this.keyUris,
    required this.mapUris,
  });

  final List<HlsSegment> segments;

  /// Distinct EXT-X-KEY URIs in first-seen order (AES-128 keys).
  final List<String> keyUris;

  /// Distinct EXT-X-MAP URIs in first-seen order (fMP4 init segments).
  final List<String> mapUris;
}

/// One parsed HLS master-playlist variant.
class HlsVariant {
  const HlsVariant({
    required this.uri,
    required this.bandwidth,
    required this.height,
  });

  final String uri;
  final int bandwidth;

  /// Vertical resolution (0 when the playlist gives no RESOLUTION).
  final int height;
}

/// Real offline downloads (0.2.5) — replaces the M1 simulation that
/// only animated a timer and saved NO file (tapping a "downloaded"
/// episode did nothing, and leaving the detail screen cancelled the
/// timer, freezing progress at ~50-70% — exactly what the user
/// reported on the phone).
///
/// How it works:
/// - HLS streams (.m3u8, Miruro/Anikoto): fetch the master playlist,
///   pick the variant matching Settings → Download quality, fetch the
///   media playlist, download every segment to the app documents
///   dir, download any AES-128 keys / init maps alongside, and write
///   a LOCAL playlist.m3u8 with relative URIs. mpv opens the local
///   playlist offline. Subtitles are downloaded too.
/// - Direct files (TorBox / Real-Debrid / AnimeSalt Abyss links):
///   probed for HTTP Range support; when the server honours Range
///   and the file is large, it downloads as parallel parts (one
///   connection per part) and is assembled on completion. Otherwise
///   a single streamed download with Range resume.
/// - Resume: progress is persisted per segment (index + durations)
///   in the store's download record. An interrupted download — app
///   killed, backgrounded, network hiccup — resumes by skipping the
///   segments already on disk; a fresh resolve that returns the same
///   segment list reuses them by index. Nothing here is tied to any
///   screen's lifetime: the service lives in AppServices, so leaving
///   the detail screen can no longer stall a download.
/// - Each segment is retried (3 attempts) before the download is
///   marked 'failed'; the record is kept so the user can retry.
///
/// 0.2.37 (user report: episode download "bohot slow", stuck at 1%):
/// HLS segments were fetched strictly one-by-one (hundreds of serial
/// round trips on one connection), direct files used a single
/// connection, and the direct-file path never updated progress until
/// the whole file had finished — so the % sat frozen for the entire
/// download. Now: HLS segments download [hlsConcurrency] at a time,
/// direct files use parallel Range parts when the server allows it,
/// progress is reported live (throttled), and every request/stream
/// has a timeout so a hung connection retries instead of stalling
/// the download silently forever.
class DownloadService {
  DownloadService({
    http.Client? client,
    Directory? baseDirOverride,
    this.isWifiOverride,
    this.hlsConcurrency = 6,
    this.fileParts = 4,
    this.parallelMinBytes = 16 * 1024 * 1024,
    this.progressInterval = const Duration(milliseconds: 400),
    this.retryDelay = const Duration(seconds: 1),
  }) : _client = client ?? http.Client() {
    _baseDirOverride = baseDirOverride;
  }

  final http.Client _client;
  Directory? _baseDirOverride;

  /// HLS segments fetched at the same time.
  final int hlsConcurrency;

  /// Parallel Range connections for a large direct file.
  final int fileParts;

  /// Direct files at least this big use parallel parts (when the
  /// server honours Range); smaller files stay single-stream.
  final int parallelMinBytes;

  /// Minimum gap between progress writes to the store (each write is
  /// a SharedPreferences JSON encode + UI notify, so per-chunk /
  /// per-segment writes would tax the download itself).
  final Duration progressInterval;

  /// Pause between retry attempts.
  final Duration retryDelay;

  /// Test seam: when set, the Wi-Fi check uses this instead of the
  /// real connectivity plugin (whose platform channel has no mock in
  /// unit tests).
  final Future<bool> Function()? isWifiOverride;

  /// True when the device is on Wi-Fi (or ethernet) right now.
  /// A failed platform call is treated as "not Wi-Fi" — Wi-Fi-only
  /// must fail closed, never silently download on mobile data.
  Future<bool> _isWifi() async {
    final Future<bool> Function()? override = isWifiOverride;
    if (override != null) return override();
    try {
      final List<ConnectivityResult> results = await Connectivity()
          .checkConnectivity();
      return results.contains(ConnectivityResult.wifi) ||
          results.contains(ConnectivityResult.ethernet);
    } catch (_) {
      return false;
    }
  }

  static const int _maxSegmentAttempts = 3;

  /// A request that produces no response headers within this long is
  /// treated as failed and retried (before 0.2.37 there was no
  /// timeout at all — one hung segment stalled the whole download).
  static const Duration _requestTimeout = Duration(seconds: 30);

  /// A download stream that delivers no bytes for this long is
  /// treated as stalled and retried from what's already on disk.
  static const Duration _stallTimeout = Duration(seconds: 30);

  final Set<String> _active = <String>{};
  final Set<String> _cancelled = <String>{};
  final Set<String> _paused = <String>{};

  bool get isBusy => _active.isNotEmpty;

  /// True while this episode's download is running.
  bool isActive(String key) => _active.contains(key);

  Future<Directory> _downloadsDir() async {
    // Local copy: the field is mutable (set in the constructor body),
    // so it does not promote after the null check.
    final Directory? override = _baseDirOverride;
    if (override != null) {
      final Directory dir = Directory('${override.path}/downloads');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    }
    final Directory docs = await getApplicationDocumentsDirectory();
    final Directory dir = Directory('${docs.path}/downloads');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static String _sanitizeKey(String key) {
    return key.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  }

  Future<Directory> _dirFor(String key) async {
    final Directory base = await _downloadsDir();
    final Directory dir = Directory('${base.path}/${_sanitizeKey(key)}');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  // ---------------------------------------------------------- pure helpers

  /// Resolve a playlist-relative URI against its playlist URL.
  static String resolveUrl(String baseUrl, String ref) {
    if (ref.startsWith('http://') || ref.startsWith('https://')) return ref;
    return Uri.parse(baseUrl).resolve(ref).toString();
  }

  static bool isPlaylistBody(String body) =>
      body.trimLeft().startsWith('#EXTM3U');

  static bool isMasterPlaylist(String body) =>
      body.contains('#EXT-X-STREAM-INF');

  /// Parse master-playlist variants (URI = the line after each
  /// #EXT-X-STREAM-INF). Pure — unit-tested.
  static List<HlsVariant> parseMasterPlaylist(String body) {
    final List<HlsVariant> variants = <HlsVariant>[];
    final List<String> lines = body.split('\n');
    for (int i = 0; i < lines.length; i++) {
      final String line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
      int bandwidth = 0;
      int height = 0;
      final RegExpMatch? bw = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
      if (bw != null) bandwidth = int.tryParse(bw.group(1)!) ?? 0;
      final RegExpMatch? res = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(line);
      if (res != null) height = int.tryParse(res.group(1)!) ?? 0;
      String? uri;
      for (int j = i + 1; j < lines.length; j++) {
        final String next = lines[j].trim();
        if (next.isEmpty) continue;
        if (!next.startsWith('#')) uri = next;
        break;
      }
      if (uri != null) {
        variants.add(
          HlsVariant(uri: uri, bandwidth: bandwidth, height: height),
        );
      }
    }
    return variants;
  }

  /// Pick the variant for a quality setting ('1080p' / '720p' /
  /// '480p'): the highest variant whose height fits the cap; when
  /// no variant reports a resolution, the highest-bandwidth one.
  static HlsVariant? pickVariant(List<HlsVariant> variants, String quality) {
    if (variants.isEmpty) return null;
    final int cap =
        int.tryParse(quality.replaceAll(RegExp(r'[^0-9]'), '')) ?? 1080;
    final List<HlsVariant> withRes = variants
        .where((HlsVariant v) => v.height > 0)
        .toList();
    if (withRes.isNotEmpty) {
      withRes.sort(
        (HlsVariant a, HlsVariant b) => a.height.compareTo(b.height),
      );
      HlsVariant chosen = withRes.first;
      for (final HlsVariant v in withRes) {
        if (v.height <= cap) chosen = v;
      }
      return chosen;
    }
    final List<HlsVariant> sorted = List<HlsVariant>.of(
      variants,
    )..sort((HlsVariant a, HlsVariant b) => a.bandwidth.compareTo(b.bandwidth));
    return sorted.last;
  }

  /// Parse an HLS media playlist: segments (URI + #EXTINF duration)
  /// plus distinct key / init-map URIs. Pure — unit-tested.
  static HlsMediaPlaylist parseMediaPlaylist(String body) {
    final List<HlsSegment> segments = <HlsSegment>[];
    final List<String> keyUris = <String>[];
    final List<String> mapUris = <String>[];
    double pendingDuration = 0;
    for (final String raw in body.split('\n')) {
      final String line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-KEY')) {
        final RegExpMatch? m = RegExp(r'URI="([^"]+)"').firstMatch(line);
        if (m != null && !keyUris.contains(m.group(1)!)) {
          keyUris.add(m.group(1)!);
        }
        continue;
      }
      if (line.startsWith('#EXT-X-MAP')) {
        final RegExpMatch? m = RegExp(r'URI="([^"]+)"').firstMatch(line);
        if (m != null && !mapUris.contains(m.group(1)!)) {
          mapUris.add(m.group(1)!);
        }
        continue;
      }
      if (line.startsWith('#EXTINF:')) {
        final String num = line
            .substring('#EXTINF:'.length)
            .split(',')
            .first
            .trim();
        pendingDuration = double.tryParse(num) ?? 0;
        continue;
      }
      if (line.startsWith('#')) continue;
      segments.add(HlsSegment(uri: line, duration: pendingDuration));
      pendingDuration = 0;
    }
    return HlsMediaPlaylist(
      segments: segments,
      keyUris: keyUris,
      mapUris: mapUris,
    );
  }

  /// Rewrite a media playlist so every remote URI points at a local
  /// file in the same dir: segments -> [segmentFile] (by index),
  /// EXT-X-KEY URIs -> [keyFile] (by key URI), EXT-X-MAP URIs ->
  /// [mapFile] (by map URI). All other lines pass through verbatim.
  /// Pure — unit-tested.
  static String buildLocalPlaylist(
    String body, {
    required String Function(int index, String uri) segmentFile,
    required String Function(String uri) keyFile,
    required String Function(String uri) mapFile,
  }) {
    final StringBuffer out = StringBuffer();
    int segmentIndex = -1;
    for (final String raw in body.split('\n')) {
      final String line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-KEY')) {
        final RegExpMatch? m = RegExp(r'URI="([^"]+)"').firstMatch(line);
        if (m != null) {
          out.writeln(
            line.replaceAll('"${m.group(1)!}"', '"${keyFile(m.group(1)!)}"'),
          );
        } else {
          out.writeln(line);
        }
        continue;
      }
      if (line.startsWith('#EXT-X-MAP')) {
        final RegExpMatch? m = RegExp(r'URI="([^"]+)"').firstMatch(line);
        if (m != null) {
          out.writeln(
            line.replaceAll('"${m.group(1)!}"', '"${mapFile(m.group(1)!)}"'),
          );
        } else {
          out.writeln(line);
        }
        continue;
      }
      if (line.startsWith('#')) {
        out.writeln(line);
        continue;
      }
      segmentIndex++;
      out.writeln(segmentFile(segmentIndex, line));
    }
    return out.toString();
  }

  // ------------------------------------------------------------- downloads

  /// Start (or resume) downloading an episode's resolved stream.
  /// No-op when this episode is already downloading. Throws nothing:
  /// failures mark the download 'failed' (record kept for retry).
  /// Returns true when the download started, false when it did not
  /// (already running, failed to start, or blocked by the Wi-Fi-only
  /// rule — 0.2.11: when Wi-Fi-only is ON and the device is on mobile
  /// data, the download is marked 'paused' and never starts).
  Future<bool> startDownload({
    required Anime anime,
    required Episode episode,
    required ResolvedStream stream,
    required SettingsStore store,
  }) async {
    final String key = '${anime.id}:${episode.number}';
    if (_active.contains(key)) return false;
    if (store.wifiOnly && !(await _isWifi())) {
      await store.setDownloadStatus(key, 'paused');
      return false;
    }
    _active.add(key);
    _cancelled.remove(key);
    _paused.remove(key);
    try {
      await store.setDownloadStatus(key, 'downloading');
      final Map<String, dynamic>? existing = store.downloadRecordFor(key);
      final bool isHls =
          stream.url.toLowerCase().contains('.m3u8') ||
          stream.url.toLowerCase().contains('m3u8');
      if (isHls) {
        await _downloadHls(
          key: key,
          anime: anime,
          episode: episode,
          stream: stream,
          store: store,
          existing: existing,
        );
      } else {
        await _downloadFile(
          key: key,
          anime: anime,
          episode: episode,
          stream: stream,
          store: store,
          existing: existing,
        );
      }
      return store.downloadStatus[key] == 'downloaded';
    } catch (_) {
      // A failed download keeps its record (partial segments stay on
      // disk) so the next tap resumes instead of starting over. When
      // the user deleted the download mid-flight, removeDownload has
      // already cleaned the row up — don't resurrect it as 'failed'.
      if (!_cancelled.contains(key)) {
        await store.setDownloadStatus(key, 'failed');
      }
      return false;
    } finally {
      _active.remove(key);
    }
  }

  /// Cancel an in-progress download. The partial files stay on disk
  /// (resume on the next tap); the caller removes the record when
  /// the user explicitly deletes the download.
  void cancelDownload(String key) {
    _cancelled.add(key);
  }

  /// Pause an in-progress download (0.2.37, Downloads card button):
  /// the transfer stops at the next chunk/segment boundary, partial
  /// files + record stay, status becomes 'paused'. No-op when the
  /// download is not running.
  void pauseDownload(String key) {
    if (_active.contains(key)) _paused.add(key);
  }

  /// Resume a paused/failed download from its record alone (the
  /// Downloads screen has no Anime/Episode/ResolvedStream at hand):
  /// the record carries the stream URL, headers and subtitle tracks
  /// from when the download started, and the partial files on disk
  /// carry the progress. Returns false when there is no resumable
  /// record (or Wi-Fi-only blocks the start — status stays
  /// 'paused').
  Future<bool> resumeDownload(String key, SettingsStore store) async {
    final Map<String, dynamic>? record = store.downloadRecordFor(key);
    final String? url = record?['streamUrl'] as String?;
    if (record == null || url == null || url.isEmpty) return false;
    final Map<String, String> headers = <String, String>{};
    final Map<dynamic, dynamic>? savedHeaders =
        record['headers'] as Map<dynamic, dynamic>?;
    if (savedHeaders != null) {
      savedHeaders.forEach((dynamic k, dynamic v) {
        headers[k.toString()] = v.toString();
      });
    }
    final List<SubtitleInfo> subtitles = <SubtitleInfo>[];
    final List<dynamic>? savedSubs = record['subtitleTracks'] as List<dynamic>?;
    if (savedSubs != null) {
      for (final dynamic s in savedSubs) {
        final Map<dynamic, dynamic> m = s as Map<dynamic, dynamic>;
        final String? subUrl = m['url'] as String?;
        if (subUrl != null && subUrl.isNotEmpty) {
          subtitles.add(
            SubtitleInfo(
              label: m['label'] as String? ?? 'Subtitle',
              url: subUrl,
            ),
          );
        }
      }
    }
    final Anime anime = Anime(
      id: record['animeId'] as String? ?? key.split(':').first,
      anilistId: (record['anilistId'] as num?)?.toInt(),
      title: record['title'] as String? ?? 'Download',
      rating: 0,
      year: 0,
      episodeCount: (record['episodeCount'] as num?)?.toInt() ?? 0,
      genres: const <String>[],
      synopsis: '',
      gradient: const <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
      posterUrl: record['posterUrl'] as String?,
    );
    final Episode episode = Episode(
      number: (record['episode'] as num?)?.toInt() ?? 1,
      title: record['episodeTitle'] as String? ?? '',
      duration: '24:00',
      synopsis: '',
      airDate: '',
      hasDub: true,
    );
    return startDownload(
      anime: anime,
      episode: episode,
      stream: ResolvedStream(
        url: url,
        label: record['label'] as String? ?? 'Download',
        source: record['source'] as String? ?? 'Download',
        headers: headers,
        subtitles: subtitles,
      ),
      store: store,
    );
  }

  /// Delete a download entirely: files + record + status/progress.
  Future<void> removeDownload(String key, SettingsStore store) async {
    cancelDownload(key);
    _paused.remove(key);
    // Give a running loop a moment to notice the cancel flag before
    // the dir is deleted under it.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final Directory dir = await _dirFor(key);
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
    await store.removeDownloadRecord(key);
    await store.removeDownload(key);
  }

  /// True when this episode has a complete local file.
  bool isDownloaded(String key, SettingsStore store) {
    if (store.downloadStatus[key] != 'downloaded') return false;
    final Map<String, dynamic>? record = store.downloadRecordFor(key);
    final String? path = record?['localPath'] as String?;
    if (path == null || path.isEmpty) return false;
    return File(path).existsSync();
  }

  /// A local playable stream for a downloaded episode (offline):
  /// file:// playlist (HLS) or file (direct), local subtitles.
  /// Null when the episode isn't fully downloaded.
  ResolvedStream? localStreamFor(String key, SettingsStore store) {
    if (!isDownloaded(key, store)) return null;
    final Map<String, dynamic>? record = store.downloadRecordFor(key);
    final String? path = record?['localPath'] as String?;
    if (path == null) return null;
    final List<SubtitleInfo> subs = <SubtitleInfo>[];
    final List<dynamic>? savedSubs = record?['subtitles'] as List<dynamic>?;
    if (savedSubs != null) {
      for (final dynamic s in savedSubs) {
        final Map<String, dynamic> m = s as Map<String, dynamic>;
        final String? subPath = m['path'] as String?;
        final String label = m['label'] as String? ?? 'Subtitle';
        if (subPath != null && File(subPath).existsSync()) {
          subs.add(SubtitleInfo(label: label, url: 'file://$subPath'));
        }
      }
    }
    // 0.2.40: a completed torrent download plays back through
    // the torrent source — the player records it so Continue
    // Watching resumes via torrent, not online.
    final bool isTorrent = record?['kind'] == 'torrent';
    return ResolvedStream(
      url: 'file://$path',
      label: 'Offline',
      source: 'Offline',
      subtitles: subs,
      torrentInfoHash: isTorrent ? record!['infoHash'] as String? : null,
      torrentMagnet: isTorrent ? record!['magnet'] as String? : null,
      torrentUrl: isTorrent ? record!['torrentUrl'] as String? : null,
      torrentTitle: isTorrent ? record!['torrentTitle'] as String? : null,
      torrentSource: isTorrent ? record!['source'] as String? : null,
      torrentSeeders: isTorrent
          ? (record!['seeders'] as num?)?.toInt()
          : null,
      torrentSizeBytes: isTorrent
          ? (record!['totalBytes'] as num?)?.toInt()
          : null,
    );
  }

  /// Prune stale download state left by the M1 simulation (rows that
  /// claim 'downloaded'/'downloading' but have no record and no file
  /// on disk). Runs once at app start — those rows could never play.
  Future<void> pruneStale(SettingsStore store) async {
    for (final String key in store.downloadStatus.keys.toList()) {
      final String? status = store.downloadStatus[key];
      final Map<String, dynamic>? record = store.downloadRecordFor(key);
      final String? path = record?['localPath'] as String?;
      final bool hasFile =
          path != null && path.isNotEmpty && File(path).existsSync();
      if (status == 'downloaded' && !hasFile) {
        await store.removeDownloadRecord(key);
        await store.removeDownload(key);
      } else if ((status == 'downloading' || status == 'paused') &&
          record == null) {
        // Simulated in-progress download (timer-based, no file): drop
        // it so the button offers a real download again. A 'paused'
        // row with no record is the same stale state.
        await store.removeDownload(key);
      }
    }
  }

  Future<http.Response> _getWithRetry(
    String url,
    Map<String, String> headers,
  ) async {
    Object? lastError;
    for (int attempt = 0; attempt < _maxSegmentAttempts; attempt++) {
      try {
        final http.Response res = await _client
            .get(Uri.parse(url), headers: headers)
            .timeout(_requestTimeout);
        if (res.statusCode >= 200 && res.statusCode < 300) return res;
        lastError = 'HTTP ${res.statusCode}';
      } catch (e) {
        lastError = e;
      }
      if (attempt + 1 < _maxSegmentAttempts) {
        await Future<void>.delayed(retryDelay);
      }
    }
    throw Exception('GET $url failed: $lastError');
  }

  Future<void> _downloadHls({
    required String key,
    required Anime anime,
    required Episode episode,
    required ResolvedStream stream,
    required SettingsStore store,
    required Map<String, dynamic>? existing,
  }) async {
    final Directory dir = await _dirFor(key);
    // 1. Master (or media) playlist.
    final http.Response masterRes = await _getWithRetry(
      stream.url,
      stream.headers,
    );
    final String masterBody = utf8.decode(masterRes.bodyBytes);
    String mediaUrl = stream.url;
    String mediaBody = masterBody;
    if (isMasterPlaylist(masterBody)) {
      final List<HlsVariant> variants = parseMasterPlaylist(masterBody);
      final HlsVariant? chosen = pickVariant(variants, store.downloadQuality);
      if (chosen == null) throw Exception('No stream variants found');
      mediaUrl = resolveUrl(stream.url, chosen.uri);
      final http.Response mediaRes = await _getWithRetry(
        mediaUrl,
        stream.headers,
      );
      mediaBody = utf8.decode(mediaRes.bodyBytes);
    }
    if (!isPlaylistBody(mediaBody)) {
      throw Exception('Stream is not an HLS playlist');
    }
    final HlsMediaPlaylist playlist = parseMediaPlaylist(mediaBody);
    if (playlist.segments.isEmpty) throw Exception('Playlist has no segments');

    // 2. Resume check: same segment list (count + durations) as the
    //    persisted record -> reuse on-disk segments by index. A
    //    different list (new encode / quality change) -> start fresh.
    final List<double> durations = playlist.segments
        .map((HlsSegment s) => s.duration)
        .toList();
    final List<dynamic>? oldDurations =
        existing?['segmentDurations'] as List<dynamic>?;
    final List<int> done = <int>[];
    final bool resumable =
        existing != null &&
        existing['kind'] == 'hls' &&
        oldDurations != null &&
        oldDurations.length == durations.length &&
        _durationsMatch(
          oldDurations.map((dynamic d) => (d as num).toDouble()).toList(),
          durations,
        );
    if (!resumable) {
      // Fresh download: clear any partial files from another encode.
      for (final FileSystemEntity e in dir.listSync()) {
        if (e is File &&
            (e.path.endsWith('.ts') ||
                e.path.endsWith('.m4s') ||
                e.path.endsWith('.key') ||
                e.path.endsWith('.mp4'))) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    } else {
      final List<dynamic>? oldDone = existing['doneSegments'] as List<dynamic>?;
      if (oldDone != null) {
        for (final dynamic i in oldDone) {
          final int idx = (i as num).toInt();
          if (idx < 0 || idx >= playlist.segments.length) continue;
          final File f = File(
            '${dir.path}/${_segmentFile(idx, playlist.segments[idx].uri)}',
          );
          if (await f.exists() && await f.length() > 0) {
            done.add(idx);
          }
        }
      }
    }

    final Map<String, dynamic> record = <String, dynamic>{
      'animeId': anime.id,
      'anilistId': anime.anilistId,
      'title': anime.title,
      'posterUrl': anime.posterUrl,
      'episodeCount': anime.episodeCount,
      'episode': episode.number,
      'episodeTitle': episode.title,
      'kind': 'hls',
      'streamUrl': stream.url,
      'headers': stream.headers,
      'source': stream.source,
      'label': stream.label,
      // Kept so resumeDownload can rebuild the stream from the
      // record alone (Downloads screen pause/resume, 0.2.37).
      'subtitleTracks': <Map<String, String>>[
        for (final SubtitleInfo s in stream.subtitles)
          <String, String>{'label': s.label, 'url': s.url},
      ],
      'quality': store.downloadQuality,
      'localPath': '${dir.path}/playlist.m3u8',
      'totalSegments': playlist.segments.length,
      'doneSegments': done,
      'segmentDurations': durations,
    };
    await store.setDownloadRecord(key, record);
    await store.setDownloadProgress(
      key,
      playlist.segments.isEmpty ? 0 : done.length / playlist.segments.length,
    );

    // 3. Keys + init maps (once each, up front).
    final Map<String, String> keyFiles = <String, String>{};
    for (int i = 0; i < playlist.keyUris.length; i++) {
      final String uri = playlist.keyUris[i];
      final String name = 'key$i.key';
      final File f = File('${dir.path}/$name');
      if (!await f.exists() || await f.length() == 0) {
        final http.Response res = await _getWithRetry(
          resolveUrl(mediaUrl, uri),
          stream.headers,
        );
        await f.writeAsBytes(res.bodyBytes);
      }
      keyFiles[uri] = name;
    }
    final Map<String, String> mapFiles = <String, String>{};
    for (int i = 0; i < playlist.mapUris.length; i++) {
      final String uri = playlist.mapUris[i];
      final String name = 'init$i.mp4';
      final File f = File('${dir.path}/$name');
      if (!await f.exists() || await f.length() == 0) {
        final http.Response res = await _getWithRetry(
          resolveUrl(mediaUrl, uri),
          stream.headers,
        );
        await f.writeAsBytes(res.bodyBytes);
      }
      mapFiles[uri] = name;
    }

    // 4. Segments in parallel (0.2.37): up to [hlsConcurrency]
    //    workers pull from the pending list. Before, segments were
    //    fetched strictly one-by-one — a 300-segment episode paid
    //    300 serial round trips on a single connection, plus two
    //    awaited store writes per segment. Resume is unchanged:
    //    finished segments are recorded (throttled to ~1 write/sec;
    //    the segment file is always written before it is recorded,
    //    so a kill mid-download only costs re-fetching the last
    //    second's segments) and reused by index on the next tap.
    //    A segment that fails after its retries stops new work;
    //    in-flight segments still finish and are kept.
    final List<int> pending = <int>[
      for (int i = 0; i < playlist.segments.length; i++)
        if (!done.contains(i)) i,
    ];
    final _ProgressReporter reporter = _ProgressReporter(
      store,
      key,
      progressInterval,
    );
    final _RecordPersister persister = _RecordPersister(
      store,
      key,
      record,
      const Duration(seconds: 1),
    );
    final _WifiGate wifi = _WifiGate(this, store);
    int cursor = 0;
    Object? failure;
    _StopReason stop = _StopReason.none;
    // Byte accounting for the Downloads card (0.2.37): resumed
    // segments count from disk; the total is estimated from the
    // average segment size so far (HLS gives no total up front).
    int bytesDone = 0;
    for (final int i in done) {
      final File f = File(
        '${dir.path}/${_segmentFile(i, playlist.segments[i].uri)}',
      );
      if (await f.exists()) bytesDone += await f.length();
    }
    void syncBytes() {
      reporter.bytesDone = bytesDone;
      reporter.bytesTotal = done.isEmpty
          ? null
          : (bytesDone * playlist.segments.length / done.length).round();
    }

    syncBytes();

    Future<void> worker() async {
      while (failure == null && stop == _StopReason.none) {
        if (_cancelled.contains(key)) {
          stop = _StopReason.cancelled;
          return;
        }
        if (_paused.contains(key)) {
          stop = _StopReason.paused;
          return;
        }
        if (cursor >= pending.length) return;
        final int i = pending[cursor++];
        // 0.2.11: Wi-Fi-only is enforced mid-download too — when the
        // device leaves Wi-Fi, stop and mark 'paused' (the record
        // keeps the finished segments, so the next tap resumes).
        // The gate throttles the platform check to one per 2s.
        if (!await wifi.allowed()) {
          stop = _StopReason.wifi;
          return;
        }
        if (_cancelled.contains(key)) {
          stop = _StopReason.cancelled;
          return;
        }
        if (_paused.contains(key)) {
          stop = _StopReason.paused;
          return;
        }
        final HlsSegment seg = playlist.segments[i];
        final File f = File('${dir.path}/${_segmentFile(i, seg.uri)}');
        int segmentBytes = 0;
        try {
          final http.Response res = await _getWithRetry(
            resolveUrl(mediaUrl, seg.uri),
            stream.headers,
          );
          segmentBytes = res.bodyBytes.length;
          await f.writeAsBytes(res.bodyBytes);
        } catch (e) {
          failure ??= e;
          return;
        }
        done.add(i);
        bytesDone += segmentBytes;
        reporter.meter.add(segmentBytes);
        syncBytes();
        await reporter.report(done.length / playlist.segments.length);
        await persister.persist();
      }
    }

    final int workers = pending.length < hlsConcurrency
        ? pending.length
        : hlsConcurrency;
    await Future.wait(<Future<void>>[
      for (int w = 0; w < workers; w++) worker(),
    ]);
    if (stop == _StopReason.cancelled || _cancelled.contains(key)) return;
    await persister.persist(force: true);
    await reporter.report(done.length / playlist.segments.length, force: true);
    if (stop == _StopReason.wifi || stop == _StopReason.paused) {
      await store.setDownloadStatus(key, 'paused');
      return;
    }
    if (failure != null) throw failure!;

    // 5. Local playlist + subtitles, then mark complete.
    final String localPlaylist = buildLocalPlaylist(
      mediaBody,
      segmentFile: (int index, String uri) => _segmentFile(index, uri),
      keyFile: (String uri) => keyFiles[uri] ?? uri,
      mapFile: (String uri) => mapFiles[uri] ?? uri,
    );
    await File('${dir.path}/playlist.m3u8').writeAsString(localPlaylist);
    // Completed size for the Downloads card (0.2.37): sum of the
    // segment files actually on disk.
    int totalBytes = 0;
    await for (final FileSystemEntity e in dir.list()) {
      if (e is File) {
        try {
          totalBytes += await e.length();
        } catch (_) {}
      }
    }
    record['totalBytes'] = totalBytes;
    record['subtitles'] = await _downloadSubtitles(dir: dir, stream: stream);
    await store.setDownloadRecord(key, record);
    await store.setDownloadStatus(key, 'downloaded');
  }

  static String _segmentFile(int index, String uri) {
    final String path = uri.split('?').first;
    final String ext = path.endsWith('.m4s')
        ? '.m4s'
        : path.endsWith('.mp4')
        ? '.mp4'
        : '.ts';
    return 'seg${index.toString().padLeft(6, '0')}$ext';
  }

  static bool _durationsMatch(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if ((a[i] - b[i]).abs() > 0.5) return false;
    }
    return true;
  }

  /// Download the stream's subtitle tracks next to the video
  /// (best-effort: a failed track is skipped, the video still
  /// downloads). Returns [{label, path}] for the record.
  Future<List<Map<String, String>>> _downloadSubtitles({
    required Directory dir,
    required ResolvedStream stream,
  }) async {
    final List<Map<String, String>> saved = <Map<String, String>>[];
    for (int i = 0; i < stream.subtitles.length; i++) {
      final SubtitleInfo info = stream.subtitles[i];
      final String lower = info.url.toLowerCase().split('?').first;
      final String ext = lower.endsWith('.srt')
          ? '.srt'
          : lower.endsWith('.ass')
          ? '.ass'
          : '.vtt';
      final String name = 'sub$i$ext';
      final File f = File('${dir.path}/$name');
      try {
        final http.Response res = await _getWithRetry(info.url, stream.headers);
        await f.writeAsBytes(res.bodyBytes);
        saved.add(<String, String>{'label': info.label, 'path': f.path});
      } catch (_) {
        // Best-effort only.
      }
    }
    return saved;
  }

  /// Direct-file download (0.2.37 rewrite). Three shapes:
  /// - Resume an interrupted parallel download: the record carries
  ///   partCount + totalBytes and the part files on disk say how
  ///   much is already here.
  /// - Resume an old-style single-stream partial (pre-0.2.37): append
  ///   the missing tail with a Range request.
  /// - Fresh: probe Range support with a 1-byte request. A 206 with
  ///   a known total + a large file -> parallel parts; a 200 means
  ///   the server ignores Range and that very response IS the file,
  ///   so it is consumed as the single-stream download (no waste).
  /// Progress is reported live throughout (throttled) — before, it
  /// was only written after the whole file finished, so the % sat
  /// frozen for the entire download.
  Future<void> _downloadFile({
    required String key,
    required Anime anime,
    required Episode episode,
    required ResolvedStream stream,
    required SettingsStore store,
    required Map<String, dynamic>? existing,
  }) async {
    final Directory dir = await _dirFor(key);
    final String lower = stream.url.toLowerCase().split('?').first;
    final String ext = lower.endsWith('.mkv')
        ? '.mkv'
        : lower.endsWith('.webm')
        ? '.webm'
        : lower.endsWith('.mp4')
        ? '.mp4'
        : '.bin';
    final String name = 'episode$ext';
    final File f = File('${dir.path}/$name');
    final bool sameUrl =
        existing != null &&
        existing['kind'] == 'file' &&
        existing['streamUrl'] == stream.url;
    final int? savedParts = sameUrl
        ? (existing['partCount'] as num?)?.toInt()
        : null;
    final int? savedTotal = sameUrl
        ? (existing['totalBytes'] as num?)?.toInt()
        : null;
    final Map<String, dynamic> record = <String, dynamic>{
      'animeId': anime.id,
      'anilistId': anime.anilistId,
      'title': anime.title,
      'posterUrl': anime.posterUrl,
      'episodeCount': anime.episodeCount,
      'episode': episode.number,
      'episodeTitle': episode.title,
      'kind': 'file',
      'streamUrl': stream.url,
      'headers': stream.headers,
      'source': stream.source,
      'label': stream.label,
      'subtitleTracks': <Map<String, String>>[
        for (final SubtitleInfo s in stream.subtitles)
          <String, String>{'label': s.label, 'url': s.url},
      ],
      'quality': store.downloadQuality,
      'localPath': f.path,
      'bytesDownloaded': 0,
    };
    final _ProgressReporter reporter = _ProgressReporter(
      store,
      key,
      progressInterval,
    );
    final _WifiGate wifi = _WifiGate(this, store);

    _FileOutcome outcome;
    if (savedParts != null &&
        savedParts > 1 &&
        savedTotal != null &&
        savedTotal > 0) {
      record['partCount'] = savedParts;
      record['totalBytes'] = savedTotal;
      await store.setDownloadRecord(key, record);
      outcome = await _runPartsOrFallback(
        key: key,
        stream: stream,
        dir: dir,
        name: name,
        file: f,
        total: savedTotal,
        partCount: savedParts,
        record: record,
        store: store,
        reporter: reporter,
        wifi: wifi,
      );
    } else if (sameUrl && await f.exists() && await f.length() > 0) {
      final int downloaded = await f.length();
      record['bytesDownloaded'] = downloaded;
      if (savedTotal != null && savedTotal > 0) {
        record['totalBytes'] = savedTotal;
      }
      await store.setDownloadRecord(key, record);
      if (savedTotal != null && downloaded >= savedTotal) {
        // File already complete (the app died before marking it).
        outcome = _FileOutcome(savedTotal, _StopReason.none);
      } else {
        if (savedTotal != null && savedTotal > 0) {
          await reporter.report(downloaded / savedTotal, force: true);
        }
        outcome = await _downloadSingle(
          key: key,
          stream: stream,
          file: f,
          downloaded: downloaded,
          initial: null,
          reporter: reporter,
          wifi: wifi,
        );
      }
    } else {
      // Fresh download: drop stale parts from another encode/URL and
      // clear any stale progress % left by an earlier attempt.
      await _deleteParts(dir, name);
      await store.setDownloadRecord(key, record);
      await reporter.report(0, force: true);
      final _Probe probe = await _probeRange(stream);
      final int? rangeTotal = probe.rangeTotal;
      if (rangeTotal != null &&
          rangeTotal >= parallelMinBytes &&
          fileParts > 1) {
        record['partCount'] = fileParts;
        record['totalBytes'] = rangeTotal;
        await store.setDownloadRecord(key, record);
        outcome = await _runPartsOrFallback(
          key: key,
          stream: stream,
          dir: dir,
          name: name,
          file: f,
          total: rangeTotal,
          partCount: fileParts,
          record: record,
          store: store,
          reporter: reporter,
          wifi: wifi,
        );
      } else {
        outcome = await _downloadSingle(
          key: key,
          stream: stream,
          file: f,
          downloaded: 0,
          initial: probe.fullResponse,
          reporter: reporter,
          wifi: wifi,
        );
      }
    }

    if (outcome.stop == _StopReason.cancelled || _cancelled.contains(key)) {
      return;
    }
    if (outcome.stop == _StopReason.wifi ||
        outcome.stop == _StopReason.paused) {
      await store.setDownloadStatus(key, 'paused');
      return;
    }
    final int downloaded = await f.length();
    record.remove('partCount');
    record['bytesDownloaded'] = downloaded;
    // Completed file size for the Downloads card (0.2.37).
    record['totalBytes'] = outcome.total > 0 ? outcome.total : downloaded;
    await store.setDownloadRecord(key, record);
    await reporter.report(
      outcome.total > 0 ? downloaded / outcome.total : 1.0,
      force: true,
    );
    record['subtitles'] = await _downloadSubtitles(dir: dir, stream: stream);
    await store.setDownloadRecord(key, record);
    await store.setDownloadStatus(key, 'downloaded');
  }

  /// Run the parallel-parts download; if the server turns out not
  /// to honour Range after all (a part request answers 200), drop
  /// the parts and fall back to a single-stream download.
  Future<_FileOutcome> _runPartsOrFallback({
    required String key,
    required ResolvedStream stream,
    required Directory dir,
    required String name,
    required File file,
    required int total,
    required int partCount,
    required Map<String, dynamic> record,
    required SettingsStore store,
    required _ProgressReporter reporter,
    required _WifiGate wifi,
  }) async {
    try {
      final _StopReason stop = await _downloadParts(
        key: key,
        stream: stream,
        dir: dir,
        name: name,
        total: total,
        partCount: partCount,
        reporter: reporter,
        wifi: wifi,
      );
      return _FileOutcome(total, stop);
    } on _RangeUnsupported {
      await _deleteParts(dir, name);
      record.remove('partCount');
      await store.setDownloadRecord(key, record);
      await reporter.report(0, force: true);
      return _downloadSingle(
        key: key,
        stream: stream,
        file: file,
        downloaded: 0,
        initial: null,
        reporter: reporter,
        wifi: wifi,
      );
    }
  }

  /// 1-byte Range probe on a fresh direct-file download. A 206
  /// proves Range support and gives the total size; a 200 means
  /// the server ignores Range and the response already carries the
  /// whole file. Any failure returns an empty probe and the caller
  /// falls back to a plain single-stream download (whose retries
  /// surface the real error).
  Future<_Probe> _probeRange(ResolvedStream stream) async {
    try {
      final http.Request req = http.Request('GET', Uri.parse(stream.url));
      req.headers.addAll(stream.headers);
      req.headers['Range'] = 'bytes=0-0';
      final http.StreamedResponse res = await _client
          .send(req)
          .timeout(_requestTimeout);
      if (res.statusCode == 206) {
        final String? contentRange =
            res.headers['content-range'] ?? res.headers['Content-Range'];
        await _discard(res);
        final RegExpMatch? m = contentRange == null
            ? null
            : RegExp(r'bytes \d+-\d+/(\d+)').firstMatch(contentRange);
        return _Probe(rangeTotal: m == null ? null : int.tryParse(m.group(1)!));
      }
      if (res.statusCode == 200) return _Probe(fullResponse: res);
      await _discard(res);
      return const _Probe();
    } catch (_) {
      return const _Probe();
    }
  }

  /// Abandon a response body we are not going to read.
  Future<void> _discard(http.StreamedResponse res) async {
    try {
      await res.stream.listen((_) {}).cancel();
    } catch (_) {}
  }

  /// Delete any parallel-part files for [name] in [dir].
  Future<void> _deleteParts(Directory dir, String name) async {
    if (!await dir.exists()) return;
    await for (final FileSystemEntity e in dir.list()) {
      if (e is File && e.path.contains('$name.part')) {
        try {
          await e.delete();
        } catch (_) {}
      }
    }
  }

  /// Single-connection streamed download with Range resume and live
  /// progress. [initial] is a probe response that already carries
  /// the whole file (server ignored Range) — consumed first; any
  /// retry re-requests from what's on disk. A stalled stream (no
  /// bytes for [_stallTimeout]) aborts into the retry instead of
  /// hanging forever.
  Future<_FileOutcome> _downloadSingle({
    required String key,
    required ResolvedStream stream,
    required File file,
    required int downloaded,
    required http.StreamedResponse? initial,
    required _ProgressReporter reporter,
    required _WifiGate wifi,
  }) async {
    Object? lastError;
    http.StreamedResponse? pending = initial;
    int total = -1;
    int have = downloaded;
    for (int attempt = 0; attempt < _maxSegmentAttempts; attempt++) {
      try {
        final http.StreamedResponse res;
        if (pending != null) {
          res = pending;
          pending = null;
        } else {
          final http.Request req = http.Request('GET', Uri.parse(stream.url));
          req.headers.addAll(stream.headers);
          if (have > 0) req.headers['Range'] = 'bytes=$have-';
          res = await _client.send(req).timeout(_requestTimeout);
        }
        if (res.statusCode != 200 && res.statusCode != 206) {
          await _discard(res);
          throw Exception('HTTP ${res.statusCode}');
        }
        // A 200 to a Range request means the server ignored it and
        // is sending the whole file — restart from 0.
        final bool append = res.statusCode == 206 && have > 0;
        if (!append) have = 0;
        total = res.contentLength != null && res.contentLength! > 0
            ? have + res.contentLength!
            : -1;
        final _StopReason stop = await _consumeToFile(
          key: key,
          res: res,
          file: file,
          append: append,
          wifi: wifi,
          onChunk: (int n) async {
            have += n;
            reporter.meter.add(n);
            reporter.bytesDone = have;
            reporter.bytesTotal = total > 0 ? total : null;
            if (total > 0) await reporter.report(have / total);
          },
        );
        return _FileOutcome(total, stop);
      } catch (e) {
        lastError = e;
        // Resume the retry from what's actually on disk (the old
        // code re-requested from the original offset and appended,
        // duplicating bytes after a mid-stream failure).
        have = await file.exists() ? await file.length() : 0;
        if (_cancelled.contains(key)) {
          return _FileOutcome(total, _StopReason.cancelled);
        }
        if (_paused.contains(key)) {
          return _FileOutcome(total, _StopReason.paused);
        }
        if (attempt + 1 < _maxSegmentAttempts) {
          await Future<void>.delayed(retryDelay);
        }
      }
    }
    throw Exception('GET ${stream.url} failed: $lastError');
  }

  /// Parallel Range-parts download: [partCount] connections, each
  /// fetching one contiguous slice into its own part file, then the
  /// parts are concatenated into the final file. Part files are the
  /// resume state — an interrupted download re-requests only the
  /// missing tail of each part. Throws [_RangeUnsupported] when a
  /// part request is answered 200 (server ignores Range).
  Future<_StopReason> _downloadParts({
    required String key,
    required ResolvedStream stream,
    required Directory dir,
    required String name,
    required int total,
    required int partCount,
    required _ProgressReporter reporter,
    required _WifiGate wifi,
  }) async {
    final int partSize = (total + partCount - 1) ~/ partCount;
    final List<int> starts = <int>[];
    final List<int> ends = <int>[];
    for (int i = 0; i < partCount; i++) {
      final int start = i * partSize;
      if (start >= total) break;
      starts.add(start);
      final int end = start + partSize - 1;
      ends.add(end >= total ? total - 1 : end);
    }
    final int parts = starts.length;
    final List<int> partHave = List<int>.filled(parts, 0);
    int haveBytes = 0;
    for (int i = 0; i < parts; i++) {
      final File pf = File('${dir.path}/$name.part$i');
      final int want = ends[i] - starts[i] + 1;
      int have = await pf.exists() ? await pf.length() : 0;
      if (have > want) {
        // Oversized part (stale/corrupt): start that part over.
        await pf.delete();
        have = 0;
      }
      partHave[i] = have;
      haveBytes += have;
    }
    reporter.bytesDone = haveBytes;
    reporter.bytesTotal = total;
    await reporter.report(total > 0 ? haveBytes / total : 0, force: true);

    Object? failure;
    _StopReason stop = _StopReason.none;

    Future<void> partWorker(int i) async {
      final int start = starts[i];
      final int end = ends[i];
      final int want = end - start + 1;
      final File pf = File('${dir.path}/$name.part$i');
      int have = partHave[i];
      if (have >= want) return;
      Object? lastError;
      for (int attempt = 0; attempt < _maxSegmentAttempts; attempt++) {
        if (failure != null || stop != _StopReason.none) return;
        if (_cancelled.contains(key)) {
          stop = _StopReason.cancelled;
          return;
        }
        if (_paused.contains(key)) {
          stop = _StopReason.paused;
          return;
        }
        try {
          final http.Request req = http.Request('GET', Uri.parse(stream.url));
          req.headers.addAll(stream.headers);
          req.headers['Range'] = 'bytes=${start + have}-$end';
          final http.StreamedResponse res = await _client
              .send(req)
              .timeout(_requestTimeout);
          if (res.statusCode == 200) {
            await _discard(res);
            throw const _RangeUnsupported();
          }
          if (res.statusCode != 206) {
            await _discard(res);
            throw Exception('HTTP ${res.statusCode}');
          }
          final _StopReason s = await _consumeToFile(
            key: key,
            res: res,
            file: pf,
            append: have > 0,
            wifi: wifi,
            onChunk: (int n) async {
              have += n;
              haveBytes += n;
              reporter.meter.add(n);
              reporter.bytesDone = haveBytes;
              reporter.bytesTotal = total;
              await reporter.report(haveBytes / total);
              // Another part failed/stopped: abandon this stream
              // now instead of downloading a part nobody will use.
              if (failure != null || stop != _StopReason.none) {
                throw const _AbortConsume();
              }
            },
          );
          if (s != _StopReason.none) {
            stop = s;
            return;
          }
          have = await pf.length();
          if (have >= want) return;
          // Server closed early: retry for the missing tail.
          lastError = 'short read $have/$want';
        } on _RangeUnsupported {
          failure ??= const _RangeUnsupported();
          return;
        } on _AbortConsume {
          return;
        } catch (e) {
          lastError = e;
          have = await pf.exists() ? await pf.length() : 0;
          if (_cancelled.contains(key)) {
            stop = _StopReason.cancelled;
            return;
          }
        }
        if (attempt + 1 < _maxSegmentAttempts) {
          await Future<void>.delayed(retryDelay);
        }
      }
      failure ??= Exception('part $i failed: $lastError');
    }

    await Future.wait(<Future<void>>[
      for (int i = 0; i < parts; i++) partWorker(i),
    ]);
    if (stop != _StopReason.none) return stop;
    if (failure != null) throw failure!;
    if (_cancelled.contains(key)) return _StopReason.cancelled;

    // Assemble: concatenate the parts into the final file. Parts
    // are deleted only after the assembled size checks out, so a
    // kill mid-assembly simply re-assembles on the next tap.
    final File out = File('${dir.path}/$name');
    final IOSink sink = out.openWrite(mode: FileMode.write);
    try {
      for (int i = 0; i < parts; i++) {
        await sink.addStream(File('${dir.path}/$name.part$i').openRead());
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (await out.length() != total) {
      throw Exception('assembled download size mismatch');
    }
    await _deleteParts(dir, name);
    await reporter.report(1.0, force: true);
    return _StopReason.none;
  }

  /// Stream a response body to [file] chunk by chunk (never the
  /// whole file in memory), reporting each chunk and honouring
  /// cancel / Wi-Fi-only between chunks. A stream silent for
  /// [_stallTimeout] throws, so the caller retries from disk state
  /// instead of hanging forever.
  Future<_StopReason> _consumeToFile({
    required String key,
    required http.StreamedResponse res,
    required File file,
    required bool append,
    required _WifiGate wifi,
    required Future<void> Function(int chunkBytes) onChunk,
  }) async {
    final IOSink sink = file.openWrite(
      mode: append ? FileMode.append : FileMode.write,
    );
    int sinceFlush = 0;
    try {
      await for (final List<int> chunk in res.stream.timeout(_stallTimeout)) {
        sink.add(chunk);
        sinceFlush += chunk.length;
        if (sinceFlush >= 8 * 1024 * 1024) {
          sinceFlush = 0;
          await sink.flush();
        }
        await onChunk(chunk.length);
        if (_cancelled.contains(key)) return _StopReason.cancelled;
        if (_paused.contains(key)) return _StopReason.paused;
        if (!await wifi.allowed()) return _StopReason.wifi;
      }
      await sink.flush();
      return _StopReason.none;
    } finally {
      await sink.close();
    }
  }
}

/// Why a download stopped early (none = ran to completion).
enum _StopReason { none, cancelled, wifi, paused }

/// Result of a direct-file download attempt.
class _FileOutcome {
  const _FileOutcome(this.total, this.stop);

  /// Total file size when known, else -1.
  final int total;
  final _StopReason stop;
}

/// The server answered a Range request with 200 — it does not
/// honour Range, so parallel parts are impossible.
class _RangeUnsupported implements Exception {
  const _RangeUnsupported();
}

/// Internal: abandon a part stream because another part already
/// failed or the download is stopping.
class _AbortConsume implements Exception {
  const _AbortConsume();
}

/// Result of the 1-byte Range probe on a fresh direct-file download.
class _Probe {
  const _Probe({this.rangeTotal, this.fullResponse});

  /// Total size from Content-Range when the server honoured the
  /// probe Range (206); null otherwise.
  final int? rangeTotal;

  /// The probe response itself when the server ignored Range (200)
  /// — it already carries the whole file.
  final http.StreamedResponse? fullResponse;
}

/// Throttled progress writes: each store write JSON-encodes to
/// SharedPreferences and notifies the UI, so reporting per chunk /
/// per segment would tax the download it is measuring. Also carries
/// the live telemetry (speed + downloaded/total bytes) the
/// Downloads cards show (0.2.37): callers feed [meter] and set
/// [bytesDone]/[bytesTotal] as bytes land.
class _ProgressReporter {
  _ProgressReporter(this._store, this._key, this._interval);

  final SettingsStore _store;
  final String _key;
  final Duration _interval;
  DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _lastValue = -1;

  final _SpeedMeter meter = _SpeedMeter();
  int? bytesDone;
  int? bytesTotal;

  Future<void> report(double progress, {bool force = false}) async {
    final double p = progress.clamp(0.0, 1.0);
    final DateTime now = DateTime.now();
    if (!force) {
      if (p == _lastValue) return;
      if (now.difference(_lastAt) < _interval) return;
    }
    _lastAt = now;
    _lastValue = p;
    await _store.setDownloadProgress(
      _key,
      p,
      speedBps: meter.bps,
      bytesDone: bytesDone,
      bytesTotal: bytesTotal,
    );
  }
}

/// Sliding-window download speed: bytes landed in the last ~3
/// seconds over that window's span. Chunk/segment arrivals are
/// bursty, so an instantaneous rate would swing wildly in the UI.
class _SpeedMeter {
  final List<DateTime> _times = <DateTime>[];
  final List<int> _cumulative = <int>[];
  int _total = 0;

  void add(int bytes) {
    if (bytes <= 0) return;
    _total += bytes;
    final DateTime now = DateTime.now();
    _times.add(now);
    _cumulative.add(_total);
    final DateTime cutoff = now.subtract(const Duration(seconds: 3));
    while (_times.length > 1 && _times.first.isBefore(cutoff)) {
      _times.removeAt(0);
      _cumulative.removeAt(0);
    }
  }

  double get bps {
    if (_times.length < 2) return 0;
    final double seconds =
        _times.last.difference(_times.first).inMicroseconds / 1e6;
    if (seconds <= 0) return 0;
    return (_cumulative.last - _cumulative.first) / seconds;
  }
}

/// Throttled record persistence (same reasoning as
/// [_ProgressReporter]: the record JSON grows with doneSegments).
class _RecordPersister {
  _RecordPersister(this._store, this._key, this._record, this._interval);

  final SettingsStore _store;
  final String _key;
  final Map<String, dynamic> _record;
  final Duration _interval;
  DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> persist({bool force = false}) async {
    final DateTime now = DateTime.now();
    if (!force && now.difference(_lastAt) < _interval) return;
    _lastAt = now;
    await _store.setDownloadRecord(_key, _record);
  }
}

/// Mid-download Wi-Fi-only gate with the platform connectivity
/// check throttled to one call per 2 seconds (workers/chunks ask
/// far more often than that).
class _WifiGate {
  _WifiGate(this._service, this._store);

  final DownloadService _service;
  final SettingsStore _store;
  bool _ok = true;
  DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<bool> allowed() async {
    if (!_store.wifiOnly) return true;
    final DateTime now = DateTime.now();
    if (now.difference(_lastAt) < const Duration(seconds: 2)) return _ok;
    _lastAt = now;
    _ok = await _service._isWifi();
    return _ok;
  }
}
