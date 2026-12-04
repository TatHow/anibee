import 'dart:async';
import 'dart:io';

/// Local HTTP server that serves a partially-downloaded torrent file
/// to the app's own libmpv player (0.2.36). dtorrent has no server of
/// its own, so this is built on `dart:io` HttpServer:
///
/// - Binds 127.0.0.1 on an ephemeral port (loopback only; no ATS
///   issue — the default policy permits http://127.0.0.1).
/// - Full Range support: 206 + Content-Range + Accept-Ranges, so
///   mpv can seek and resume.
/// - A read for bytes that have not arrived yet WAITS for them
///   (polls the on-disk length) instead of failing — that is what
///   makes "play while downloading" work. A wait that times out
///   closes the stream; mpv retries the range.
/// - A seek beyond the buffered region tells the engine first
///   ([onSeekBeyondBuffer] -> `task.setPlaybackPosition`), so the
///   sequential downloader reprioritises that region.
/// - MKV tail probe: mpv reads the file tail first for the cue
///   index. The tail is the LAST thing a sequential download
///   fetches, so waiting for it would stall playback start for up
///   to a minute. A range inside the last 1 MiB that is not on disk
///   yet is answered 416 immediately — mpv then plays without the
///   index (seeking to an unbuffered MKV position stalls until that
///   region arrives — accepted caveat, see torrent_service.dart).
class TorrentStreamServer {
  TorrentStreamServer({
    required this.file,
    required this.totalBytes,
    required this.availableBytes,
    required this.onSeekBeyondBuffer,
  });

  /// The partial video file on disk (grows as pieces arrive).
  final File file;

  /// Full size of the video file, from the torrent model.
  final int totalBytes;

  /// Current on-disk length of [file] (0 when nothing arrived yet).
  final int Function() availableBytes;

  /// Called when a request needs bytes past the buffered head, so
  /// the engine can reprioritise that region before we wait for it.
  final void Function(int byteOffset) onSeekBeyondBuffer;

  HttpServer? _server;

  /// `http://127.0.0.1:<port>/<file name>` — hand this to mpv.
  String get url {
    final HttpServer? server = _server;
    if (server == null) {
      throw StateError('TorrentStreamServer is not started');
    }
    final String name = Uri.encodeComponent(
      file.uri.pathSegments.last,
    );
    return 'http://${server.address.address}:${server.port}/$name';
  }

  bool get isRunning => _server != null;

  static const Duration _waitTimeout = Duration(seconds: 60);
  static const Duration _pollInterval = Duration(milliseconds: 200);

  /// Bytes at the file tail treated as the MKV cue probe.
  static const int _tailProbeSize = 1024 * 1024;

  static const int _chunkSize = 256 * 1024;

  Future<void> start() async {
    if (_server != null) return;
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    _server = server;
    server.listen(_handle, onError: (_) {});
  }

  Future<void> stop() async {
    final HttpServer? server = _server;
    _server = null;
    try {
      await server?.close(force: true);
    } catch (_) {}
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      await _serve(request);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final HttpResponse response = request.response;
    if (totalBytes <= 0) {
      response.statusCode = HttpStatus.internalServerError;
      await response.close();
      return;
    }
    final String wanted = request.uri.pathSegments.isEmpty
        ? ''
        : request.uri.pathSegments.last;
    final String actual = file.uri.pathSegments.last;
    if (Uri.decodeComponent(wanted) != actual) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    response.headers.set('Accept-Ranges', 'bytes');
    response.headers.set('Content-Type', _contentType(actual));

    final String? range = request.headers.value('Range');
    int start = 0;
    int end = totalBytes - 1;
    bool partial = false;
    if (range != null) {
      final RegExpMatch? m = RegExp(
        r'bytes=(\d*)-(\d*)',
      ).firstMatch(range);
      if (m != null) {
        final String s = m.group(1)!;
        final String e = m.group(2)!;
        if (s.isNotEmpty) {
          start = int.tryParse(s) ?? 0;
          partial = true;
        }
        if (e.isNotEmpty) {
          end = int.tryParse(e) ?? (totalBytes - 1);
          partial = true;
        }
        // Suffix range ("bytes=-500"): last 500 bytes.
        if (s.isEmpty && e.isNotEmpty) {
          final int suffix = int.tryParse(e) ?? 0;
          start = (totalBytes - suffix).clamp(0, totalBytes - 1);
          end = totalBytes - 1;
          partial = true;
        }
      }
    }
    if (start < 0 || start >= totalBytes || end < start) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        'Content-Range',
        'bytes */$totalBytes',
      );
      await response.close();
      return;
    }
    end = end.clamp(0, totalBytes - 1);

    // MKV tail probe: mpv reads the cue index at the file tail
    // before playback. The tail arrives last sequentially — fail
    // fast so playback starts instead of stalling for a minute.
    // Only for files meaningfully larger than the probe window
    // (a file barely bigger than 1 MiB IS mostly tail — the probe
    // must not swallow ordinary seeks in it).
    if (totalBytes > _tailProbeSize * 2 &&
        start >= totalBytes - _tailProbeSize &&
        availableBytes() < start &&
        availableBytes() < totalBytes) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        'Content-Range',
        'bytes */$totalBytes',
      );
      await response.close();
      return;
    }

    // A seek past the buffered head: tell the engine first, then
    // wait for the first needed byte.
    if (start >= availableBytes()) {
      onSeekBeyondBuffer(start);
      final bool arrived = await _waitFor(start + 1);
      if (!arrived) {
        response.statusCode = HttpStatus.serviceUnavailable;
        await response.close();
        return;
      }
    }

    final int length = end - start + 1;
    if (partial) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        'Content-Range',
        'bytes $start-$end/$totalBytes',
      );
    } else {
      response.statusCode = HttpStatus.ok;
    }
    response.headers.set('Content-Length', length.toString());
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    // Stream the range in chunks, waiting for each chunk's bytes
    // when the download hasn't reached them yet. A chunk wait that
    // times out ends the stream here — mpv retries the range.
    final RandomAccessFile raf = await file.open();
    try {
      int offset = start;
      final List<int> buf = List<int>.filled(_chunkSize, 0);
      while (offset <= end) {
        final int want = (end - offset + 1).clamp(0, _chunkSize);
        final bool arrived = await _waitFor(offset + want);
        if (!arrived) break;
        await raf.setPosition(offset);
        final int read = await raf.readInto(buf, 0, want);
        if (read <= 0) break;
        response.add(buf.sublist(0, read));
        await response.flush();
        offset += read;
      }
    } finally {
      await raf.close();
    }
    await response.close();
  }

  Future<bool> _waitFor(int bytesNeeded) async {
    final DateTime deadline = DateTime.now().add(_waitTimeout);
    while (DateTime.now().isBefore(deadline)) {
      if (availableBytes() >= bytesNeeded) return true;
      await Future<void>.delayed(_pollInterval);
    }
    return availableBytes() >= bytesNeeded;
  }

  static String _contentType(String name) {
    final String lower = name.toLowerCase();
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) {
      return 'video/mp4';
    }
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    return 'application/octet-stream';
  }
}
