import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:b_encode_decode/b_encode_decode.dart';
import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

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
    required this.paused,
    required this.complete,
  });

  /// 0..1 of the selected video file.
  final double fraction;

  final int downloadedBytes;

  /// Selected video file size in bytes.
  final int totalBytes;

  final double speedBytesPerSec;
  final int peers;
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

/// One active torrent playback session: the result, the video file
/// being served to mpv, and a live progress notifier (polled, see
/// below). Owned by [TorrentService]; at most one session runs.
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
    // when smaller. 0 bytes for the whole window = nobody is
    // sharing this torrent right now.
    final int headTarget = fileSize < _bufferHeadBytes
        ? fileSize
        : _bufferHeadBytes;
    final DateTime deadline = DateTime.now().add(_bufferTimeout);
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
      onStatus?.call(
        p.peers > 0
            ? 'Buffering… ${p.percentLabel} · ${p.speedLabel}'
            : 'Connecting to peers…',
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final int have = _fileBytes(session.filePath);
    if (have < headTarget) {
      await stopSession();
      throw const TorrentException(
        'No peers are sharing this torrent right now. '
        'Try a release with more seeders.',
      );
    }
    return session;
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
      paused: true,
      complete: p.complete,
    );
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
      paused: false,
      complete: p.complete,
    );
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
              headers: <String, String>{'User-Agent': 'AniBee/0.2.36'},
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
      throw TorrentException('Bad magnet link ($e).');
    }
    final Completer<TorrentModel> done = Completer<TorrentModel>();
    final listener = downloader.createListener();
    listener.on<MetaDataDownloadComplete>((MetaDataDownloadComplete event) {
      if (done.isCompleted) return;
      try {
        final Object decoded = decode(Uint8List.fromList(event.data));
        final TorrentModel model = TorrentParser.parseFromMap(
          <String, dynamic>{
            'info': Map<String, dynamic>.from(decoded as Map),
          },
        );
        done.complete(model);
      } catch (e) {
        done.completeError(
          TorrentException('Could not read this torrent ($e).'),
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
  static int pickVideoFile(TorrentModel model) =>
      _pickVideoFile(model);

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

  /// Create + start a task on [dir]. The UPnP crash / LSD hang can
  /// kill or hang `start()` — it runs inside `runZonedGuarded` with
  /// a timeout, and any zone error is rethrown as a TorrentException.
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
      throw TorrentException('Torrent engine failed to start ($e).');
    }
    if (zoneError != null) {
      try {
        await task.stop();
      } catch (_) {}
      throw TorrentException(
        'Torrent engine crashed while starting ($zoneError).',
      );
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
      session.progress.value = TorrentProgress(
        fraction: fraction,
        downloadedBytes: downloaded,
        totalBytes: session.fileSize,
        speedBytesPerSec: speed < 0 ? 0 : speed,
        peers: task.connectedPeersNumber,
        paused: old.paused,
        complete: fraction >= 1.0 || task.progress >= 1.0,
      );
    });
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
