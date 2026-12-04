import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:b_encode_decode/b_encode_decode.dart';
import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../settings_store.dart';
import 'torrent_search.dart';
import 'torrent_stream_server.dart';

/// Honest failure from the torrent engine — the UI shows [message]
/// as-is, never a fake stream or a silent empty state.
class TorrentException implements Exception {
  const TorrentException(this.message);

  final String message;

  @override
  String toString() => 'TorrentException: $message';
}

/// One poll snapshot of a running torrent download.
class TorrentProgress {
  const TorrentProgress({
    required this.fraction,
    required this.downloadedBytes,
    required this.totalBytes,
    required this.speedBytesPerSec,
    required this.peers,
    this.peersFound = 0,
    this.trackerLines = const <String>[],
    required this.paused,
    required this.complete,
  });

  /// 0..1 of the selected video file.
  final double fraction;

  final int downloadedBytes;

  /// Selected video file size in bytes.
  final int totalBytes;

  final double speedBytesPerSec;

  /// Peers currently connected.
  final int peers;

  /// Peers discovered so far (trackers + DHT), connected or not.
  /// Diagnostics (0.2.37): "found 50 · connected 0" vs "found 0"
  /// tells apart tracker failure from peer-connect failure — the
  /// 0.2.36 UI could not, it just spun on "Connecting to peers...".
  final int peersFound;

  /// Per-tracker announce results (0.2.38), e.g.
  /// 'tracker.opentrackr.org: 50 peers' / 'nyaa.tracker.wf: error:
  /// timeout'. Shown small in the connecting dialog so the next
  /// phone test proves which trackers answered.
  final List<String> trackerLines;
  final bool paused;
  final bool complete;

  String get percentLabel => '${(fraction * 100).round()}%';

  String get speedLabel {
    if (speedBytesPerSec <= 0) return '0 KB/s';
    if (speedBytesPerSec < 1024 * 1024) {
      return '${(speedBytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }
    return '${(speedBytesPerSec / 1024 / 1024).toStringAsFixed(1)} MB/s';
  }

  /// Tracker diagnostics as small multiline text for the
  /// connecting dialog / failure message ('' when none yet).
  String get trackerSummary =>
      trackerLines.isEmpty ? '' : '\n${trackerLines.join('\n')}';
}

/// A partially-downloaded torrent found on disk (from an earlier
/// session that was paused or killed). Tapping its row resumes it.
class TorrentPartial {
  const TorrentPartial({
    required this.infoHash,
    required this.fileName,
    required this.fileSize,
    required this.downloadedBytes,
  });

  final String infoHash;
  final String fileName;
  final int fileSize;
  final int downloadedBytes;

  double get fraction =>
      fileSize > 0 ? (downloadedBytes / fileSize).clamp(0.0, 1.0) : 0;
}

/// Display metadata for a torrent download's Downloads-tab card
/// (0.2.37): which anime/episode this torrent belongs to.
class TorrentDownloadMeta {
  const TorrentDownloadMeta({
    required this.animeTitle,
    this.posterUrl,
    this.episodeNumber,
    this.animeId,
    this.anilistId,
  });

  final String animeTitle;
  final String? posterUrl;

  /// Null for movies.
  final int? episodeNumber;
  final String? animeId;
  final int? anilistId;
}

/// One active torrent session: the result, the video file being
/// served to mpv (streaming) or saved (download), and a live
/// progress notifier (polled, see below). Owned by
/// [TorrentService]; at most one session runs at a time — starting
/// another torrent stops this one (partial files stay, resumable).
class TorrentSession {
  TorrentSession({
    required this.result,
    required this.dirPath,
    required this.fileName,
    required this.fileSize,
  }) : progress = ValueNotifier<TorrentProgress>(
         TorrentProgress(
           fraction: 0,
           downloadedBytes: 0,
           totalBytes: fileSize,
           speedBytesPerSec: 0,
           peers: 0,
           paused: false,
           complete: false,
         ),
       );

  final TorrentResult result;
  final String dirPath;
  final String fileName;
  final int fileSize;

  /// True when this session is registered in the Downloads tab
  /// (user tapped Download, 0.2.37) — it then runs to completion
  /// and keeps the file, with progress mirrored into the store.
  /// A streaming session can be upgraded in place (same session,
  /// no restart) when Download is tapped on the same torrent.
  bool isDownload = false;

  /// True when started from the Download button (no player): on
  /// completion the session clears itself. A streaming session
  /// that was upgraded to a download keeps serving the player.
  bool downloadOnly = false;

  /// Store key (`torrent:<infoHash>`) when [isDownload].
  String? storeKey;
  SettingsStore? store;
  TorrentDownloadMeta? meta;

  /// When the engine task (re)started — zero-peer watchdog clock.
  DateTime startedAt = DateTime.now();

  /// Last time downloadedBytes grew — stall watchdog clock.
  DateTime lastBytesAt = DateTime.now();
  int lastBytesSeen = 0;

  /// Polled every 500 ms — `StateFileUpdated` events do NOT reach
  /// listeners (verified), so the service polls `task.progress` /
  /// `task.downloaded` / `task.currentDownloadSpeed` /
  /// `task.connectedPeersNumber` instead.
  final ValueNotifier<TorrentProgress> progress;

  String get filePath => '$dirPath/$fileName';

  bool get isComplete => progress.value.complete;
}

/// P2P torrent streaming (0.2.36) — Nyaa / AnimeTosho results played
/// through the local engine + local HTTP server, straight into the
/// existing libmpv player. NO debrid (TorBox / Real-Debrid are never
/// involved here).
///
/// Engine: dtorrent_task_v2 0.6.0 (pure Dart). Verified behaviours
/// and workarounds (all confirmed in the 0.6.0 source / live on this
/// VM — do not "fix" these without re-verifying):
/// 1. UPnP crash + LSD hang can kill/hang start: `task.start()` runs
///    inside `runZonedGuarded` with a 45 s timeout.
/// 2. `task.pause()` / `resume()` is BROKEN (permanent 0 KB/s stall
///    after resume). NEVER called. UI pause = `task.stop()` + keep
///    the state file; UI resume = a NEW TorrentTask on the same
///    directory (fast resume from StateFileV2).
/// 3. `StateFileUpdated` events don't reach listeners: progress is
///    POLLED on a 500 ms timer (see [TorrentSession.progress]).
/// 4. Web seeds are peer-gated (never fire with zero peers) — not
///    relied on.
/// 5. `_comingIp` drops incoming peers after the first — outgoing
///    connections (how a phone leecher connects) are unaffected.
/// 6. No hash-check of pre-placed files on start — the app never
///    pre-places files, so nothing to verify.
///
/// iOS background limits are real: a download PAUSES when the app
/// backgrounds (iOS suspends the process). It resumes on reopen by
/// creating a new task from the state file — never claim background
/// downloading works.
///
/// Files live under the app documents dir
/// (`.../downloads/torrents/<infoHash>/`), following the existing
/// download_service layout — never tmp/cache (iOS may purge them,
/// and 4K files are large).
class TorrentService {
  TorrentService({http.Client? client, this._baseDirOverride})
    : _client = client ?? http.Client();

  final http.Client _client;
  final Directory? _baseDirOverride;

  /// The session currently streaming (or paused), if any.
  final ValueNotifier<TorrentSession?> activeSession =
      ValueNotifier<TorrentSession?>(null);

  TorrentTask? _task;
  TorrentModel? _model;
  int _selectedFileIndex = 0;
  TorrentStreamServer? _server;
  Timer? _pollTimer;

  /// Bumped by every [stopSession]: a task whose start finishes
  /// after a stop (e.g. the user hit Cancel mid-start) must stop
  /// itself instead of becoming the live task.
  int _sessionGeneration = 0;

  /// Playback starts once this much of the video file's head is on
  /// disk (or the file is complete when smaller).
  static const int _bufferHeadBytes = 10 * 1024 * 1024;

  static const Duration _startTimeout = Duration(seconds: 45);
  static const Duration _bufferTimeout = Duration(seconds: 90);
  static const Duration _metadataTimeout = Duration(seconds: 90);

  /// No peer discovered at all within this long = peer discovery is
  /// broken on this network (trackers/DHT unreachable) — fail with
  /// diagnostics instead of spinning (0.2.37).
  static const Duration _zeroPeerTimeout = Duration(seconds: 60);

  /// Extra public HTTP trackers announced for every torrent
  /// (0.2.37). Nyaa torrents carry one HTTP tracker
  /// (nyaa.tracker.wf:7777) plus UDP trackers; when UDP is
  /// filtered (mobile networks, iOS) that single HTTP tracker is
  /// the whole peer supply. These four answered a live announce
  /// for a real Nyaa torrent from the VM on 2026-12-05
  /// (opentrackr returned 50 peers over HTTP). Announced via
  /// task.startAnnounceUrl in addition to the torrent's own list.
  static const List<String> extraHttpTrackers = <String>[
    'http://tracker.opentrackr.org:1337/announce',
    'http://open.tracker.cl:1337/announce',
    'http://tracker.dler.org:6969/announce',
    'https://tracker.zhuqiy.com:443/announce',
  ];

  /// Downloads-tab key for a torrent download.
  static String storeKeyFor(String infoHash) => 'torrent:$infoHash';

  static const List<String> _videoExtensions = <String>[
    '.mkv',
    '.mp4',
    '.m4v',
    '.webm',
    '.avi',
  ];

  Future<Directory> _torrentsDir() async {
    final Directory? override = _baseDirOverride;
    final Directory base;
    if (override != null) {
      base = Directory('${override.path}/downloads/torrents');
    } else {
      final Directory docs = await getApplicationDocumentsDirectory();
      base = Directory('${docs.path}/downloads/torrents');
    }
    if (!await base.exists()) await base.create(recursive: true);
    return base;
  }

  static String _sanitize(String s) =>
      s.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

  Future<Directory> _dirFor(String infoHash) async {
    final Directory base = await _torrentsDir();
    final Directory dir = Directory('${base.path}/${_sanitize(infoHash)}');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Start streaming [result]: resolve its .torrent file (or magnet
  /// metadata), start the engine in sequential streaming mode, serve
  /// the partial file over loopback HTTP, and wait until the buffered
  /// head is sufficient for playback. Returns the session — the
  /// caller hands `session.streamUrl` to the player as a
  /// `ResolvedStream(url: streamUrl, source: 'Torrent')`.
  /// Throws [TorrentException] with an honest message on failure
  /// (no peers, no .torrent file, engine failed to start).
  /// Any other session is stopped first (one torrent at a time).
  Future<TorrentSession> startStreaming(
    TorrentResult result, {
    void Function(String status)? onStatus,
  }) async {
    final TorrentSession? current = activeSession.value;
    if (current != null && current.result.infoHash == result.infoHash) {
      // Reuse the running session (streaming or downloading — one
      // engine task per torrent, never two). A download-only
      // session has no HTTP server yet; start it for the player.
      current.downloadOnly = false;
      if (_server == null || !_server!.isRunning) {
        await _startServer(current);
      }
      if (current.progress.value.paused) {
        await resumeSession();
        return current;
      }
      return current;
    }
    await stopSession();

    onStatus?.call('Getting torrent file…');
    final TorrentModel model = await _resolveModel(result);
    final Directory dir = await _dirFor(result.infoHash);

    // Pick the video file: largest video file wins; multi-file
    // torrents download ONLY that file (applySelectedFiles).
    final int selected = _pickVideoFile(model);
    final TorrentFileModel video = model.files[selected];
    final int fileSize = video.length;
    await _writeSessionFile(dir, result, video);

    final TorrentSession session = TorrentSession(
      result: result,
      dirPath: dir.path,
      fileName: video.path,
      fileSize: fileSize,
    );
    activeSession.value = session;
    _model = model;
    _selectedFileIndex = selected;

    onStatus?.call('Connecting to peers…');
    try {
      await _startTask(model, dir, selected);
      await _startServer(session);
      _startPolling(session);
    } catch (_) {
      await stopSession();
      rethrow;
    }

    // Wait for a playable head: 10 MB buffered, or the whole file
    // when smaller. Diagnostics in the status text (0.2.37):
    // peers found vs connected separates "trackers/DHT gave
    // nobody" from "peers exist but won't connect". Zero peers
    // found for _zeroPeerTimeout fails fast with that diagnosis
    // instead of spinning on "Connecting to peers...".
    final int headTarget = fileSize < _bufferHeadBytes
        ? fileSize
        : _bufferHeadBytes;
    final DateTime started = DateTime.now();
    final DateTime deadline = started.add(_bufferTimeout);
    while (DateTime.now().isBefore(deadline)) {
      final int have = _fileBytes(session.filePath);
      if (have >= headTarget) break;
      if (_task == null) {
        await stopSession();
        throw const TorrentException(
          'Torrent stopped before playback could start.',
        );
      }
      final TorrentProgress p = session.progress.value;
      final int elapsed = DateTime.now().difference(started).inSeconds;
      if (p.peersFound == 0 &&
          p.peers == 0 &&
          have == 0 &&
          DateTime.now().difference(started) > _zeroPeerTimeout) {
        await stopSession();
        throw TorrentException(
          'No peers found — trackers/DHT gave nobody in 60s. '
          'Your network may block torrent traffic; try another '
          'release or Wi-Fi.${p.trackerSummary}',
        );
      }
      onStatus?.call(
        p.peers > 0
            ? 'Buffering… ${p.percentLabel} · ${p.speedLabel} · '
                  '${p.peers} peers connected'
            : 'Connecting to peers… found ${p.peersFound} · '
                  'connected 0 · ${elapsed}s${p.trackerSummary}',
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final int have = _fileBytes(session.filePath);
    if (have < headTarget) {
      final TorrentProgress p = session.progress.value;
      await stopSession();
      throw TorrentException(
        'Torrent too slow to start — found ${p.peersFound} peers, '
        '${p.peers} connected, ${p.percentLabel} downloaded. '
        'Try a release with more seeders.${p.trackerSummary}',
      );
    }
    return session;
  }

  /// Start (or upgrade to) a kept download of [result] (0.2.37,
  /// "nice download vi dalo"): runs to completion, keeps the file
  /// in app documents, and registers a Downloads-tab entry whose
  /// card mirrors progress/speed/peers. Reuses the active session
  /// when the same torrent is already streaming/downloading.
  /// Returns once peers are connected (or the file is already
  /// complete); the download then continues in the background of
  /// the app. Throws [TorrentException] with diagnostics when no
  /// peer is found — the Downloads card is marked failed with the
  /// same reason, never left spinning.
  /// iOS background limit applies: backgrounding pauses the
  /// transfer; reopening resumes it (polling/watchdog clocks are
  /// wall-clock, so a long background stay can trip the watchdog —
  /// the card then shows failed with a Resume path via re-tap).
  Future<TorrentSession> startDownload(
    TorrentResult result, {
    required TorrentDownloadMeta meta,
    required SettingsStore store,
    void Function(String status)? onStatus,
  }) async {
    final TorrentSession? current = activeSession.value;
    if (current != null && current.result.infoHash == result.infoHash) {
      await _registerDownload(current, meta, store);
      if (current.progress.value.complete) {
        await _finishDownload(current);
        return current;
      }
      if (current.progress.value.paused) {
        await resumeSession();
      }
      await _waitForPeers(current, onStatus);
      return current;
    }
    await stopSession();

    onStatus?.call('Getting torrent file…');
    final TorrentModel model = await _resolveModel(result);
    final Directory dir = await _dirFor(result.infoHash);
    final int selected = _pickVideoFile(model);
    final TorrentFileModel video = model.files[selected];
    await _writeSessionFile(dir, result, video);

    final TorrentSession session = TorrentSession(
      result: result,
      dirPath: dir.path,
      fileName: video.path,
      fileSize: video.length,
    )..downloadOnly = true;
    activeSession.value = session;
    _model = model;
    _selectedFileIndex = selected;
    await _registerDownload(session, meta, store);

    onStatus?.call('Connecting to peers…');
    try {
      await _startTask(model, dir, selected);
      _startPolling(session);
    } catch (_) {
      await stopSession();
      rethrow;
    }
    if (session.progress.value.complete ||
        _fileBytes(session.filePath) >= session.fileSize) {
      await _finishDownload(session);
      return session;
    }
    await _waitForPeers(session, onStatus);
    return session;
  }

  /// Wait until at least one peer is connected (or bytes are
  /// flowing / file complete). Zero peers found for
  /// [_zeroPeerTimeout] — or nobody connected within
  /// [_bufferTimeout] — fails the download honestly.
  Future<void> _waitForPeers(
    TorrentSession session,
    void Function(String status)? onStatus,
  ) async {
    final DateTime started = DateTime.now();
    while (true) {
      final TorrentProgress p = session.progress.value;
      if (p.complete || p.peers > 0 || p.downloadedBytes > 0) return;
      if (_task == null && !p.paused) {
        throw const TorrentException('Torrent stopped before peers connected.');
      }
      final Duration elapsed = DateTime.now().difference(started);
      if (p.peersFound == 0 && elapsed > _zeroPeerTimeout) {
        final String reason =
            'No peers found — trackers/DHT gave nobody in 60s. '
            'Your network may block torrent traffic; try another '
            'release or Wi-Fi.${p.trackerSummary}';
        await _failDownload(session, reason);
        throw TorrentException(reason);
      }
      if (elapsed > _bufferTimeout) {
        final String reason =
            'Found ${p.peersFound} peers but none connected in '
            '90s. Try a release with more seeders.${p.trackerSummary}';
        await _failDownload(session, reason);
        throw TorrentException(reason);
      }
      onStatus?.call(
        'Connecting to peers… found ${p.peersFound} · connected 0 '
        '· ${elapsed.inSeconds}s${p.trackerSummary}',
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  /// Register [session] in the Downloads tab (record + status +
  /// initial progress from any partial already on disk).
  Future<void> _registerDownload(
    TorrentSession session,
    TorrentDownloadMeta meta,
    SettingsStore store,
  ) async {
    final TorrentResult result = session.result;
    final String key = storeKeyFor(result.infoHash);
    session
      ..isDownload = true
      ..storeKey = key
      ..store = store
      ..meta = meta;
    await store.setDownloadRecord(key, <String, dynamic>{
      'kind': 'torrent',
      'title': meta.animeTitle,
      'posterUrl': meta.posterUrl,
      'animeId': meta.animeId,
      'anilistId': meta.anilistId,
      'episode': meta.episodeNumber ?? 0,
      'episodeTitle': result.title,
      'quality': result.qualityBadge,
      'localPath': session.filePath,
      'totalBytes': session.fileSize,
      'infoHash': result.infoHash,
      'torrentTitle': result.title,
      'source': result.source,
      'magnet': result.magnet,
      'torrentUrl': result.torrentUrl,
      'seeders': result.seeders,
    });
    final int have = _fileBytes(session.filePath);
    await store.setDownloadProgress(
      key,
      session.fileSize > 0 ? (have / session.fileSize).clamp(0.0, 1.0) : 0,
      bytesDone: have,
      bytesTotal: session.fileSize,
      peers: session.progress.value.peers,
    );
    await store.setDownloadStatus(
      key,
      session.progress.value.paused ? 'paused' : 'downloading',
    );
  }

  /// Pause a torrent download from its Downloads card.
  Future<void> pauseTorrentDownload(String infoHash) async {
    final TorrentSession? session = activeSession.value;
    if (session != null && session.result.infoHash == infoHash) {
      await pauseSession();
    }
  }

  /// Resume a torrent download from its Downloads card — live
  /// session when present, otherwise rebuilt from the store
  /// record (app restart / session was stopped). Failures land on
  /// the card as 'failed' with the reason.
  Future<void> resumeTorrentDownload(
    String infoHash,
    SettingsStore store,
  ) async {
    final TorrentSession? session = activeSession.value;
    if (session != null && session.result.infoHash == infoHash) {
      if (session.progress.value.paused) await resumeSession();
      return;
    }
    final String key = storeKeyFor(infoHash);
    final Map<String, dynamic>? record = store.downloadRecordFor(key);
    if (record == null) return;
    final TorrentResult result = TorrentResult(
      source: record['source'] as String? ?? 'Torrent',
      title: record['torrentTitle'] as String? ?? 'Torrent',
      infoHash: infoHash,
      magnet: record['magnet'] as String? ?? 'magnet:?xt=urn:btih:$infoHash',
      torrentUrl: record['torrentUrl'] as String?,
      seeders: (record['seeders'] as num?)?.toInt() ?? 0,
      leechers: 0,
      downloads: 0,
      sizeBytes: (record['totalBytes'] as num?)?.toInt() ?? 0,
    );
    final int episode = (record['episode'] as num?)?.toInt() ?? 0;
    final TorrentDownloadMeta meta = TorrentDownloadMeta(
      animeTitle: record['title'] as String? ?? result.title,
      posterUrl: record['posterUrl'] as String?,
      episodeNumber: episode > 0 ? episode : null,
      animeId: record['animeId'] as String?,
      anilistId: (record['anilistId'] as num?)?.toInt(),
    );
    try {
      await startDownload(result, meta: meta, store: store);
    } on TorrentException {
      // Already marked failed with the reason by startDownload /
      // the watchdog; the card shows it.
    }
  }

  /// Delete a torrent download from its Downloads card: stops the
  /// session/seeding when active, deletes the kept file and the
  /// Downloads entry.
  Future<void> removeTorrentDownload(
    String infoHash,
    SettingsStore store,
  ) async {
    final TorrentSession? session = activeSession.value;
    if (session != null && session.result.infoHash == infoHash) {
      await stopSession(deleteFiles: true);
      return;
    }
    await removeDownload(infoHash);
    final String key = storeKeyFor(infoHash);
    await store.removeDownloadRecord(key);
    await store.removeDownload(key);
  }

  /// The loopback URL mpv should open for [session].
  String streamUrlFor(TorrentSession session) {
    final TorrentStreamServer? server = _server;
    if (server == null || !server.isRunning) {
      throw const TorrentException('Torrent server is not running.');
    }
    return server.url;
  }

  /// UI pause: STOP the task (never pause() — it stalls forever)
  /// and keep the state file + partial file. The server keeps
  /// serving what is on disk; mpv buffers when it runs out.
  Future<void> pauseSession() async {
    final TorrentSession? session = activeSession.value;
    if (session == null || session.progress.value.paused) return;
    await _stopTask();
    final TorrentProgress p = session.progress.value;
    session.progress.value = TorrentProgress(
      fraction: p.fraction,
      downloadedBytes: p.downloadedBytes,
      totalBytes: p.totalBytes,
      speedBytesPerSec: 0,
      peers: 0,
      peersFound: p.peersFound,
      paused: true,
      complete: p.complete,
    );
    if (session.isDownload &&
        session.store != null &&
        session.storeKey != null) {
      await session.store!.setDownloadStatus(session.storeKey!, 'paused');
    }
  }

  /// UI resume: a NEW task on the same directory — fast resume from
  /// the StateFileV2 state file. The server is rebound to the new
  /// task (its closures read the live task, not a captured one).
  Future<void> resumeSession() async {
    final TorrentSession? session = activeSession.value;
    if (session == null || !session.progress.value.paused) return;
    final TorrentModel? model = _model;
    if (model == null) {
      throw const TorrentException(
        'Torrent state was lost — tap the torrent again to restart it.',
      );
    }
    final Directory dir = Directory(session.dirPath);
    await _startTask(model, dir, _selectedFileIndex);
    final TorrentProgress p = session.progress.value;
    session.progress.value = TorrentProgress(
      fraction: p.fraction,
      downloadedBytes: p.downloadedBytes,
      totalBytes: p.totalBytes,
      speedBytesPerSec: 0,
      peers: 0,
      peersFound: p.peersFound,
      paused: false,
      complete: p.complete,
    );
    if (session.isDownload &&
        session.store != null &&
        session.storeKey != null) {
      await session.store!.setDownloadStatus(session.storeKey!, 'downloading');
    }
  }

  /// Stop the active session entirely. With [deleteFiles], the
  /// partial download is removed from disk too.
  Future<void> stopSession({bool deleteFiles = false}) async {
    _sessionGeneration++;
    _pollTimer?.cancel();
    _pollTimer = null;
    await _stopTask();
    final TorrentStreamServer? server = _server;
    _server = null;
    await server?.stop();
    final TorrentSession? session = activeSession.value;
    activeSession.value = null;
    _model = null;
    if (deleteFiles && session != null) {
      try {
        final Directory dir = Directory(session.dirPath);
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }
    // Registered download stopped (another torrent took over,
    // server switch, cancel): its Downloads card goes 'paused'
    // (resumable), or disappears entirely when files were deleted.
    if (session != null &&
        session.isDownload &&
        session.store != null &&
        session.storeKey != null) {
      final SettingsStore store = session.store!;
      final String key = session.storeKey!;
      if (deleteFiles) {
        await store.removeDownloadRecord(key);
        await store.removeDownload(key);
      } else if (!session.progress.value.complete) {
        await store.setDownloadStatus(key, 'paused');
      }
    }
    // NOTE: the session's progress notifier is deliberately NOT
    // disposed here — a widget may still hold a listener on it
    // until the next frame rebuilds after activeSession became
    // null (disposing a listened-to ChangeNotifier trips a debug
    // assert on removeListener). It is a small object; dropping
    // the reference lets it be collected once the UI lets go.
  }

  /// A partial download left on disk for [infoHash] (paused session
  /// or killed app), or null when there is nothing to resume.
  Future<TorrentPartial?> partialFor(String infoHash) async {
    final Directory base = await _torrentsDir();
    final Directory dir = Directory('${base.path}/${_sanitize(infoHash)}');
    final File meta = File('${dir.path}/session.json');
    if (!await meta.exists()) return null;
    try {
      final Map<String, dynamic> json =
          jsonDecode(await meta.readAsString()) as Map<String, dynamic>;
      final String fileName = json['fileName'] as String? ?? '';
      final int fileSize = (json['fileSize'] as num?)?.toInt() ?? 0;
      if (fileName.isEmpty || fileSize <= 0) return null;
      final File video = File('${dir.path}/$fileName');
      if (!await video.exists()) return null;
      final int have = await video.length();
      if (have <= 0) return null;
      // A complete file with no state file is a finished download,
      // not a partial — the player can open it directly; the
      // torrent section treats it as complete via [isDownloaded].
      return TorrentPartial(
        infoHash: infoHash,
        fileName: fileName,
        fileSize: fileSize,
        downloadedBytes: have,
      );
    } catch (_) {
      return null;
    }
  }

  /// True when [infoHash] has a fully-downloaded video file on disk.
  Future<bool> isDownloaded(String infoHash) async {
    final TorrentPartial? partial = await partialFor(infoHash);
    if (partial == null) return false;
    return partial.downloadedBytes >= partial.fileSize;
  }

  /// Local file URL for a fully-downloaded torrent (offline play).
  /// Null unless [isDownloaded] is true.
  Future<String?> localFileUrl(String infoHash) async {
    final TorrentPartial? partial = await partialFor(infoHash);
    if (partial == null || partial.downloadedBytes < partial.fileSize) {
      return null;
    }
    return 'file://${(await _dirFor(infoHash)).path}/${partial.fileName}';
  }

  /// Delete a partial (or complete) torrent download from disk.
  Future<void> removeDownload(String infoHash) async {
    final TorrentSession? session = activeSession.value;
    if (session != null && session.result.infoHash == infoHash) {
      await stopSession(deleteFiles: true);
      return;
    }
    try {
      final Directory dir = Directory(
        '${(await _torrentsDir()).path}/${_sanitize(infoHash)}',
      );
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  void dispose() {
    _pollTimer?.cancel();
    _pollTimer = null;
    unawaited(_stopTask());
    unawaited(_server?.stop());
    activeSession.value = null;
    _client.close();
  }

  // ------------------------------------------------------------ internals

  Future<TorrentModel> _resolveModel(TorrentResult result) async {
    if (result.torrentUrl != null && result.torrentUrl!.isNotEmpty) {
      try {
        final http.Response resp = await _client
            .get(
              Uri.parse(result.torrentUrl!),
              headers: <String, String>{'User-Agent': 'AniBee/0.2.37'},
            )
            .timeout(const Duration(seconds: 20));
        if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
          return TorrentParser.parseBytes(resp.bodyBytes);
        }
      } catch (_) {
        // Fall through to the magnet when the .torrent fetch fails.
      }
    }
    return _modelFromMagnet(result.magnet);
  }

  /// Magnet-only results (AnimeTosho without a dllink): fetch the
  /// info dictionary via BEP 9 (DHT + the magnet's trackers). The
  /// downloader handles its own tracker announces; bounded by a
  /// timeout so a dead magnet fails honestly instead of hanging.
  Future<TorrentModel> _modelFromMagnet(String magnet) async {
    final MetadataDownloader downloader;
    try {
      downloader = MetadataDownloader.fromMagnet(magnet);
    } catch (e) {
      debugPrint('Bad magnet link: $e');
      throw const TorrentException(
        'This magnet link is not valid — try another release.',
      );
    }
    final Completer<TorrentModel> done = Completer<TorrentModel>();
    final listener = downloader.createListener();
    listener.on<MetaDataDownloadComplete>((MetaDataDownloadComplete event) {
      if (done.isCompleted) return;
      try {
        final Object decoded = decode(Uint8List.fromList(event.data));
        final TorrentModel model = TorrentParser.parseFromMap(<String, dynamic>{
          'info': Map<String, dynamic>.from(decoded as Map),
        });
        done.complete(model);
      } catch (e) {
        debugPrint('Could not read torrent metadata: $e');
        done.completeError(
          const TorrentException(
            'Could not read this torrent — try another release.',
          ),
        );
      }
    });
    try {
      unawaited(
        Future<void>(() async {
          try {
            await downloader.startDownload();
          } catch (_) {
            // A failed metadata fetch surfaces as the timeout below.
          }
        }),
      );
      return await done.future.timeout(_metadataTimeout);
    } on TimeoutException {
      throw const TorrentException(
        'No peers answered for this magnet — try another release.',
      );
    } finally {
      try {
        await downloader.stop();
      } catch (_) {}
    }
  }

  /// Index of the video file to download: largest file with a video
  /// extension; when the torrent has no video extension at all, the
  /// largest file overall. Pure — unit-tested via [pickVideoFile].
  static int pickVideoFile(TorrentModel model) => _pickVideoFile(model);

  /// Whether an async engine error during start is non-fatal.
  /// Socket failures from discovery sockets (UPnP/NAT-PMP/DHT/
  /// trackers) must never kill the session — HTTP trackers alone
  /// can still find peers (0.2.38 phone crash). Pure — unit-tested.
  @visibleForTesting
  static bool isNonFatalStartError(Object error) => error is SocketException;

  /// Plain-language start failure for the UI. Raw exception text
  /// (SocketException, errno, addresses) goes to logs only, never
  /// to the user. Pure — unit-tested.
  @visibleForTesting
  static String startFailureMessage(Object error) =>
      'Torrent could not start — peers se connect nahi ho paya. '
      'Dobara try karo, ya dusri release chuno.';

  static int _pickVideoFile(TorrentModel model) {
    int best = -1;
    int bestSize = -1;
    for (int i = 0; i < model.files.length; i++) {
      final TorrentFileModel f = model.files[i];
      final String lower = f.path.toLowerCase();
      if (!_videoExtensions.any(lower.endsWith)) continue;
      if (f.length > bestSize) {
        bestSize = f.length;
        best = i;
      }
    }
    if (best >= 0) return best;
    // No video extension — largest file overall.
    for (int i = 0; i < model.files.length; i++) {
      if (model.files[i].length > bestSize) {
        bestSize = model.files[i].length;
        best = i;
      }
    }
    return best < 0 ? 0 : best;
  }

  Future<void> _writeSessionFile(
    Directory dir,
    TorrentResult result,
    TorrentFileModel video,
  ) async {
    final File meta = File('${dir.path}/session.json');
    await meta.writeAsString(
      jsonEncode(<String, dynamic>{
        'infoHash': result.infoHash,
        'title': result.title,
        'source': result.source,
        'fileName': video.path,
        'fileSize': video.length,
      }),
    );
  }

  /// Create + start a task on [dir]. Engine start runs inside
  /// `runZonedGuarded` with a timeout so a hang or stray async
  /// error cannot wedge the session. Socket errors from the
  /// engine's discovery sockets (UPnP/NAT-PMP/DHT/trackers) are
  /// NON-FATAL — logged only, start continues and HTTP trackers
  /// still get their chance (0.2.38: an UPnP SSDP multicast
  /// failure on iOS surfaced as "Torrent engine crashed while
  /// starting (SocketException...)" and killed the session
  /// before any tracker announce). Any other zone error, and any
  /// start failure, surfaces as a plain-language [TorrentException]
  /// — raw exception text never reaches the user.
  Future<void> _startTask(
    TorrentModel model,
    Directory dir,
    int selectedFile,
  ) async {
    final TorrentTask task = TorrentTask.newTask(
      model,
      dir.path,
      true,
      null,
      null,
      SequentialConfig.forVideoStreaming(),
    );
    if (model.files.length > 1) {
      task.applySelectedFiles(<int>[selectedFile]);
    }
    final int gen = _sessionGeneration;
    Object? zoneError;
    try {
      await runZonedGuarded<Future<void>>(
        () async {
          await task.start().timeout(_startTimeout);
        },
        (Object error, StackTrace stack) {
          if (isNonFatalStartError(error)) {
            debugPrint('Torrent engine socket error (ignored): $error');
            return;
          }
          zoneError ??= error;
        },
      );
    } on TimeoutException {
      try {
        await task.stop();
      } catch (_) {}
      throw const TorrentException(
        'Torrent engine timed out while starting — try again.',
      );
    } catch (e) {
      try {
        await task.stop();
      } catch (_) {}
      debugPrint('Torrent engine failed to start: $e');
      throw TorrentException(startFailureMessage(e));
    }
    if (zoneError != null) {
      try {
        await task.stop();
      } catch (_) {}
      debugPrint('Torrent engine crashed while starting: $zoneError');
      throw TorrentException(startFailureMessage(zoneError!));
    }
    // Cancelled mid-start (generation moved): stop this task
    // instead of letting it become the live one.
    if (gen != _sessionGeneration) {
      try {
        await task.stop();
      } catch (_) {}
      throw const TorrentException('Torrent stopped before it started.');
    }
    _task = task;
    // Extra public HTTP trackers (0.2.37): the torrent's own list
    // is mostly UDP, which mobile networks/iOS often filter. HTTP
    // announce is plain TCP and works wherever the app itself can
    // reach the internet. Skip any already in the torrent.
    final Set<String> existingHosts = model.announces
        .map((Uri u) => u.host)
        .toSet();
    for (final String tracker in extraHttpTrackers) {
      final Uri uri = Uri.parse(tracker);
      if (existingHosts.contains(uri.host)) continue;
      try {
        task.startAnnounceUrl(uri, model.infoHashBuffer);
      } catch (_) {
        // One bad tracker must not kill the session.
      }
    }
    final TorrentSession? session = activeSession.value;
    if (session != null) {
      session.startedAt = DateTime.now();
      session.lastBytesAt = DateTime.now();
      session.lastBytesSeen = _fileBytes(session.filePath);
    }
  }

  Future<void> _stopTask() async {
    final TorrentTask? task = _task;
    _task = null;
    if (task == null) return;
    try {
      await task.stop().timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  Future<void> _startServer(TorrentSession session) async {
    // Closures read the LIVE task/file, not a captured one — resume
    // creates a new task and the server follows it automatically.
    final TorrentStreamServer server = TorrentStreamServer(
      file: File(session.filePath),
      totalBytes: session.fileSize,
      availableBytes: () => _fileBytes(session.filePath),
      onSeekBeyondBuffer: (int offset) {
        try {
          _task?.setPlaybackPosition(offset);
        } catch (_) {}
      },
    );
    _server = server;
    await server.start();
  }

  DateTime _lastStoreSync = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastDhtRequest = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastReannounce = DateTime.fromMillisecondsSinceEpoch(0);

  void _startPolling(TorrentSession session) {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final TorrentTask? task = _task;
      final TorrentProgress old = session.progress.value;
      if (task == null) {
        if (!old.paused) {
          session.progress.value = TorrentProgress(
            fraction: old.fraction,
            downloadedBytes: old.downloadedBytes,
            totalBytes: old.totalBytes,
            speedBytesPerSec: 0,
            peers: 0,
            peersFound: old.peersFound,
            paused: old.paused,
            complete: old.complete,
          );
        }
        return;
      }
      final int downloaded = _fileBytes(session.filePath);
      // currentDownloadSpeed is KB/s (see SpeedCalculator).
      final double speed = task.currentDownloadSpeed * 1024;
      final double fraction = session.fileSize > 0
          ? (downloaded / session.fileSize).clamp(0.0, 1.0)
          : 0;
      final bool complete = fraction >= 1.0 || task.progress >= 1.0;
      final TorrentProgress progress = TorrentProgress(
        fraction: fraction,
        downloadedBytes: downloaded,
        totalBytes: session.fileSize,
        speedBytesPerSec: speed < 0 ? 0 : speed,
        peers: task.connectedPeersNumber,
        peersFound: task.allPeersNumber,
        trackerLines: task.trackerDiagnostics.entries
            .map((MapEntry<String, String> e) => '${e.key}: ${e.value}')
            .toList(),
        paused: old.paused,
        complete: complete,
      );
      session.progress.value = progress;
      if (downloaded > session.lastBytesSeen) {
        session.lastBytesSeen = downloaded;
        session.lastBytesAt = DateTime.now();
      }
      // Keep asking DHT for peers while nobody is connected (the
      // bootstrap announce can be skipped when it times out).
      final DateTime now = DateTime.now();
      if (!complete &&
          !old.paused &&
          progress.peers == 0 &&
          now.difference(_lastDhtRequest) > const Duration(seconds: 15)) {
        _lastDhtRequest = now;
        try {
          task.requestPeersFromDHT();
        } catch (_) {}
      }
      // 0.2.38: while nobody is connected, re-announce trackers
      // every 25s — fresh peer lists keep arriving instead of one
      // announce at start + a 30-minute interval. In-flight
      // announces are not stacked (engine guard).
      if (!complete &&
          !old.paused &&
          progress.peers == 0 &&
          now.difference(_lastReannounce) > const Duration(seconds: 25)) {
        _lastReannounce = now;
        try {
          task.reannounceTrackers();
        } catch (_) {}
      }
      if (session.isDownload) {
        unawaited(_syncDownloadStore(session, progress));
        if (complete && !old.complete) {
          unawaited(_finishDownload(session));
        } else if (!complete && !old.paused) {
          _watchdog(session, progress);
        }
      }
    });
  }

  /// Mirror a registered download's progress into the store for
  /// the Downloads card (throttled to 1 write/sec).
  Future<void> _syncDownloadStore(
    TorrentSession session,
    TorrentProgress progress,
  ) async {
    final SettingsStore? store = session.store;
    final String? key = session.storeKey;
    if (store == null || key == null) return;
    final DateTime now = DateTime.now();
    if (now.difference(_lastStoreSync) < const Duration(seconds: 1) &&
        !progress.complete) {
      return;
    }
    _lastStoreSync = now;
    await store.setDownloadProgress(
      key,
      progress.fraction,
      speedBps: progress.paused ? 0 : progress.speedBytesPerSec,
      bytesDone: progress.downloadedBytes,
      bytesTotal: progress.totalBytes,
      peers: progress.peers,
    );
  }

  /// A registered download that discovers nobody (or connects to
  /// nobody and downloads nothing) must fail honestly with the
  /// diagnosis on its Downloads card, never spin forever.
  void _watchdog(TorrentSession session, TorrentProgress progress) {
    final DateTime now = DateTime.now();
    final bool zeroPeers =
        progress.peersFound == 0 &&
        progress.peers == 0 &&
        progress.downloadedBytes == 0 &&
        now.difference(session.startedAt) > _zeroPeerTimeout;
    final bool stalled =
        progress.downloadedBytes == 0 &&
        now.difference(session.startedAt) > _bufferTimeout;
    if (!zeroPeers && !stalled) return;
    final String reason = zeroPeers
        ? 'No peers found — trackers/DHT gave nobody in 60s. '
              'Network may block torrent traffic.'
        : 'Found ${progress.peersFound} peers but none connected '
              'in 90s. Try another release.';
    unawaited(_failDownload(session, reason));
  }

  Future<void> _failDownload(TorrentSession session, String reason) async {
    final SettingsStore? store = session.store;
    final String? key = session.storeKey;
    await stopSession();
    if (store != null && key != null) {
      final Map<String, dynamic>? record = store.downloadRecordFor(key);
      if (record != null) {
        record['failReason'] = reason;
        await store.setDownloadRecord(key, record);
      }
      await store.setDownloadStatus(key, 'failed');
    }
  }

  /// Registered download reached 100%: keep the file, mark the
  /// Downloads entry downloaded, stop seeding (task stop). The
  /// session/server stay up only when the player is using them —
  /// a pure download session is cleared.
  Future<void> _finishDownload(TorrentSession session) async {
    final SettingsStore? store = session.store;
    final String? key = session.storeKey;
    await _stopTask();
    if (store != null && key != null) {
      await store.setDownloadProgress(
        key,
        1.0,
        speedBps: 0,
        bytesDone: session.fileSize,
        bytesTotal: session.fileSize,
        peers: 0,
      );
      await store.setDownloadStatus(key, 'downloaded');
    }
    if (activeSession.value == session && session.downloadOnly) {
      _pollTimer?.cancel();
      _pollTimer = null;
      final TorrentStreamServer? server = _server;
      _server = null;
      await server?.stop();
      activeSession.value = null;
      _model = null;
    }
  }

  static int _fileBytes(String path) {
    try {
      final File f = File(path);
      if (!f.existsSync()) return 0;
      return f.lengthSync();
    } catch (_) {
      return 0;
    }
  }
}
