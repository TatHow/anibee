/// Japanese audio for on-device transcription (2.6.0).
///
/// The visible player is libmpv (media_kit), which gives Flutter no
/// access to decoded audio. So a SECOND, headless mpv instance opens
/// the same stream with mpv's built-in `pcm` audio output, which
/// writes raw samples to a file instead of a speaker. mpv's pcm output
/// has no clock, so it decodes as fast as the network delivers — ahead
/// of playback. Format: 16 kHz mono s16le, what speech models want.
/// The second instance has no video output and video decoding off
/// (`vid=no`), so it only costs the download and an audio decode.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';

import 'ai_text.dart';

class AudioExtractor {
  AudioExtractor({required this.url, this.headers, required this.dir});

  final String url;
  final Map<String, String>? headers;
  final Directory dir;

  Player? _player;
  File? _file;
  Duration _origin = Duration.zero;
  bool _ended = false;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<String>? _errorSub;
  String? error;

  /// Media time of the first PCM byte.
  Duration get origin => _origin;

  /// True once mpv reached the end of the file.
  bool get ended => _ended;

  bool get running => _player != null;

  /// Start decoding at [from] (media time).
  Future<void> start(Duration from) async {
    await stop();
    _ended = false;
    error = null;
    _origin = from < Duration.zero ? Duration.zero : from;
    await dir.create(recursive: true);
    final File f = File(
      '${dir.path}/pcm_${DateTime.now().millisecondsSinceEpoch}.raw',
    );
    if (f.existsSync()) f.deleteSync();
    _file = f;
    final Player p = Player();
    _player = p;
    final PlatformPlayer? platform = p.platform;
    if (platform is NativePlayer) {
      for (final (String, String) prop in <(String, String)>[
        ('vid', 'no'),
        ('sid', 'no'),
        ('ao', 'pcm'),
        ('ao-pcm-file', f.path),
        ('ao-pcm-waveheader', 'no'),
        ('ao-pcm-append', 'no'),
        ('audio-format', 's16'),
        ('audio-samplerate', '$kPcmRate'),
        ('audio-channels', 'mono'),
        ('volume', '100'),
        ('mute', 'no'),
        ('demuxer-max-bytes', '${24 * 1024 * 1024}'),
        ('demuxer-max-back-bytes', '${4 * 1024 * 1024}'),
        ('cache-on-disk', 'no'),
      ]) {
        try {
          await platform.setProperty(prop.$1, prop.$2);
        } catch (_) {}
      }
    }
    _completedSub = p.stream.completed.listen((bool done) {
      if (done) _ended = true;
    });
    _errorSub = p.stream.error.listen((String e) => error = e);
    await p.open(
      Media(
        url,
        httpHeaders: headers,
        start: _origin > Duration.zero ? _origin : null,
      ),
      play: true,
    );
  }

  /// Bytes of PCM written so far.
  int get length {
    final File? f = _file;
    if (f == null || !f.existsSync()) return 0;
    try {
      return f.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  /// Media time decoded so far.
  Duration get decodedUntil =>
      _origin +
      Duration(milliseconds: length * 1000 ~/ kPcmBytesPerSecond);

  /// Read PCM bytes [from, to) (byte offsets in this extraction).
  Future<Uint8List> read(int from, int to) async {
    final File? f = _file;
    if (f == null || to <= from) return Uint8List(0);
    final RandomAccessFile raf = await f.open();
    try {
      await raf.setPosition(from);
      return await raf.read(to - from);
    } finally {
      await raf.close();
    }
  }

  Future<void> stop() async {
    final Player? p = _player;
    _player = null;
    await _completedSub?.cancel();
    await _errorSub?.cancel();
    _completedSub = null;
    _errorSub = null;
    if (p != null) {
      try {
        await p.dispose();
      } catch (_) {}
    }
    final File? f = _file;
    _file = null;
    if (f != null) {
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
}
