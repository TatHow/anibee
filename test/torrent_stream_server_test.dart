import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anibee/services/torrent_stream_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// 0.2.36: the loopback HTTP server that serves a partial torrent
/// file to mpv — Range/206 behaviour, waiting for bytes that have
/// not arrived yet, and the MKV tail-probe fast fail.
void main() {
  late Directory tmp;
  late File file;

  // A 1 MiB file of known bytes, written in two halves so the
  // "wait for bytes" path can be exercised by appending mid-request.
  final Uint8List firstHalf = Uint8List.fromList(
    List<int>.generate(512 * 1024, (int i) => i % 251),
  );
  final Uint8List secondHalf = Uint8List.fromList(
    List<int>.generate(512 * 1024, (int i) => (i * 7) % 251),
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('torrent_server_test');
    file = File('${tmp.path}/episode.mkv');
    await file.writeAsBytes(firstHalf);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  int available() {
    try {
      return file.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  Future<TorrentStreamServer> startServer({
    int totalBytes = 1024 * 1024,
    void Function(int offset)? onSeek,
  }) async {
    final TorrentStreamServer server = TorrentStreamServer(
      file: file,
      totalBytes: totalBytes,
      availableBytes: available,
      onSeekBeyondBuffer: onSeek ?? (_) {},
    );
    await server.start();
    addTearDown(server.stop);
    return server;
  }

  test('full GET serves the whole file with 200', () async {
    // Second half present so the full file is on disk.
    await file.writeAsBytes(secondHalf, mode: FileMode.append);
    final TorrentStreamServer server = await startServer();
    final http.Response resp = await http.get(Uri.parse(server.url));
    expect(resp.statusCode, 200);
    expect(resp.headers['accept-ranges'], 'bytes');
    expect(resp.headers['content-type'], 'video/x-matroska');
    expect(resp.bodyBytes.length, 1024 * 1024);
    expect(resp.bodyBytes.sublist(0, 4), firstHalf.sublist(0, 4));
  });

  test('Range request returns 206 with Content-Range', () async {
    await file.writeAsBytes(secondHalf, mode: FileMode.append);
    final TorrentStreamServer server = await startServer();
    final http.Response resp = await http.get(
      Uri.parse(server.url),
      headers: <String, String>{'Range': 'bytes=100-199'},
    );
    expect(resp.statusCode, 206);
    expect(resp.headers['content-range'], 'bytes 100-199/1048576');
    expect(resp.bodyBytes.length, 100);
    expect(resp.bodyBytes, firstHalf.sublist(100, 200));
  });

  test('open-ended Range serves to the end of the file', () async {
    await file.writeAsBytes(secondHalf, mode: FileMode.append);
    final TorrentStreamServer server = await startServer();
    final http.Response resp = await http.get(
      Uri.parse(server.url),
      headers: <String, String>{'Range': 'bytes=1048500-'},
    );
    expect(resp.statusCode, 206);
    expect(resp.headers['content-range'], 'bytes 1048500-1048575/1048576');
    expect(resp.bodyBytes.length, 76);
  });

  test('out-of-range request returns 416', () async {
    final TorrentStreamServer server = await startServer();
    final http.Response resp = await http.get(
      Uri.parse(server.url),
      headers: <String, String>{'Range': 'bytes=2000000-2000100'},
    );
    expect(resp.statusCode, 416);
    expect(resp.headers['content-range'], 'bytes */1048576');
  });

  test('HEAD returns headers only', () async {
    final TorrentStreamServer server = await startServer();
    final http.Response resp = await http.head(Uri.parse(server.url));
    expect(resp.statusCode, 200);
    expect(resp.headers['content-length'], '1048576');
    expect(resp.bodyBytes, isEmpty);
  });

  test('unknown path returns 404', () async {
    final TorrentStreamServer server = await startServer();
    final http.Response resp = await http.get(
      Uri.parse('${server.url}../other.mkv'),
    );
    expect(resp.statusCode, 404);
  });

  test('waits for bytes that arrive mid-request', () async {
    final TorrentStreamServer server = await startServer();
    // Request the second half (not on disk yet). The server must
    // wait, not fail. Append it 300 ms in.
    Future<void>.delayed(const Duration(milliseconds: 300), () async {
      await file.writeAsBytes(secondHalf, mode: FileMode.append);
    });
    final http.Response resp = await http.get(
      Uri.parse(server.url),
      headers: <String, String>{'Range': 'bytes=524288-524387'},
    );
    expect(resp.statusCode, 206);
    expect(resp.bodyBytes, secondHalf.sublist(0, 100));
  });

  test('seek beyond the buffer notifies the engine', () async {
    final List<int> seeks = <int>[];
    final TorrentStreamServer server = await startServer(
      onSeek: (int offset) {
        seeks.add(offset);
        // Simulate the engine fetching that region.
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 100), () async {
            await file.writeAsBytes(secondHalf, mode: FileMode.append);
          }),
        );
      },
    );
    final http.Response resp = await http.get(
      Uri.parse(server.url),
      headers: <String, String>{'Range': 'bytes=600000-600099'},
    );
    expect(resp.statusCode, 206);
    expect(seeks, <int>[600000]);
    expect(resp.bodyBytes.length, 100);
  });

  test('tail probe fails fast with 416 when the tail is not on disk', () async {
    // A 4 MiB file with only the first 512 KiB on disk; mpv's cue
    // read at the very tail must fail fast, not wait 60 s.
    final TorrentStreamServer server = await startServer(
      totalBytes: 4 * 1024 * 1024,
    );
    final Stopwatch sw = Stopwatch()..start();
    final http.Response resp = await http.get(
      Uri.parse(server.url),
      headers: <String, String>{'Range': 'bytes=4194000-4194303'},
    );
    sw.stop();
    expect(resp.statusCode, 416);
    // Fast — well under the 60 s byte wait.
    expect(sw.elapsed < const Duration(seconds: 5), isTrue);
  });
}
