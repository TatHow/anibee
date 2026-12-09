import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../player/chinese_subtitles.dart';
import 'miruro_resolver.dart' show SubtitleInfo;

/// Auto-translated Chinese subtitles (2.4.13).
///
/// No Chinese subtitle source works without an account (assrt.net
/// needs a personal token; user, 2026-12-08: "Can't register on
/// assrt.net"). Every episode the streaming sources serve DOES carry
/// an English track, already timed to that exact video — so the
/// player translates it: download the English .vtt/.srt, translate
/// the cue texts in a few batched requests to Google Translate's
/// public `client=gtx` endpoint (no key, verified live 2026-12-08:
/// newline-separated lines come back one per line, zh-CN and zh-TW),
/// and load the result as a local .srt. Timing is always right
/// because the cues are the stream's own. Machine translation, so
/// the label says so.
///
/// Best-effort: any failure returns null and the player keeps the
/// English fallback.
class SubtitleTranslator {
  SubtitleTranslator({http.Client? client, this.cacheDir})
    : _client = client ?? http.Client();

  final http.Client _client;

  /// Where translated .srt files go (tests pass a temp dir).
  final Directory? cacheDir;

  static const Duration _timeout = Duration(seconds: 20);

  /// Max characters of cue text per translate request (the endpoint
  /// takes a POST body; keep batches modest so one failure costs
  /// little).
  static const int batchChars = 3500;

  /// Translate the subtitle at [source] (English) into Chinese
  /// [script]. [headers] are the stream's request headers (some
  /// subtitle hosts check the referer).
  Future<SubtitleInfo?> translate(
    SubtitleInfo source,
    ChineseScript script, {
    Map<String, String>? headers,
  }) async {
    final String tl = script == ChineseScript.traditional ? 'zh-TW' : 'zh-CN';
    try {
      final Directory dir =
          cacheDir ??
          Directory('${Directory.systemTemp.path}/anibee_translated_subs');
      final File out = File('${dir.path}/${_cacheKey(source.url)}.$tl.srt');
      if (!out.existsSync()) {
        final String? text = await _download(source.url, headers);
        if (text == null) return null;
        final List<SubtitleCue> cues = parseSubtitleCues(text);
        if (cues.isEmpty) return null;
        final List<String>? translated = await _translateAll(<String>[
          for (final SubtitleCue c in cues) c.text,
        ], tl);
        if (translated == null) return null;
        await dir.create(recursive: true);
        await out.writeAsString(
          buildSrt(<SubtitleCue>[
            for (int i = 0; i < cues.length; i++)
              SubtitleCue(cues[i].start, cues[i].end, translated[i]),
          ]),
        );
      }
      return SubtitleInfo(
        label: translatedLabel(script),
        url: Uri.file(out.path).toString(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Download a subtitle file's text (2.6.0: also used by the
  /// on-device AI translator). Null on any failure.
  Future<String?> downloadText(String url, Map<String, String>? headers) async {
    try {
      return await _download(url, headers);
    } catch (_) {
      return null;
    }
  }

  /// Translate [lines] from [sl] to [tl] (Google codes) with the
  /// online endpoint. Lines that fail keep their source text; null
  /// when nothing could be translated (2.6.0: the AI translator's
  /// online engine).
  Future<List<String>?> translateLines(
    List<String> lines, {
    String sl = 'en',
    required String tl,
  }) => _translateAll(lines, tl, sl: sl);

  Future<String?> _download(String url, Map<String, String>? headers) async {
    final Uri uri = Uri.parse(url);
    if (uri.scheme == 'file') {
      final File f = File(uri.toFilePath());
      return f.existsSync() ? f.readAsString() : null;
    }
    final http.Response res = await _client
        .get(uri, headers: headers ?? const <String, String>{})
        .timeout(_timeout);
    if (res.statusCode != 200) return null;
    return utf8.decode(res.bodyBytes, allowMalformed: true);
  }

  /// Translate [lines] in batches; a batch whose line count comes
  /// back wrong is split and retried, and a single line that still
  /// fails keeps its English text (better than a missing cue).
  /// Null when nothing at all could be translated.
  Future<List<String>?> _translateAll(
    List<String> lines,
    String tl, {
    String sl = 'en',
  }) async {
    final List<String> out = List<String>.of(lines);
    int translatedCount = 0;
    final List<List<int>> batches = batchIndexes(lines, batchChars);
    Future<void> run(List<int> idx) async {
      final List<String>? got = await _translateBatch(<String>[
        for (final int i in idx) lines[i],
      ], tl, sl);
      if (got != null) {
        for (int k = 0; k < idx.length; k++) {
          out[idx[k]] = got[k];
        }
        translatedCount += idx.length;
        return;
      }
      if (idx.length == 1) return;
      final int mid = idx.length ~/ 2;
      await run(idx.sublist(0, mid));
      await run(idx.sublist(mid));
    }

    // A few batches in parallel — an episode is usually 2-4 batches.
    for (int i = 0; i < batches.length; i += 3) {
      await Future.wait(<Future<void>>[
        for (final List<int> b in batches.skip(i).take(3)) run(b),
      ]);
    }
    return translatedCount == 0 ? null : out;
  }

  Future<List<String>?> _translateBatch(
    List<String> lines,
    String tl, [
    String sl = 'en',
  ]) async {
    try {
      final http.Response res = await _client
          .post(
            Uri.parse('https://translate.googleapis.com/translate_a/single')
                .replace(
                  queryParameters: <String, String>{
                    'client': 'gtx',
                    'sl': sl,
                    'tl': tl,
                    'dt': 't',
                  },
                ),
            headers: <String, String>{
              'Content-Type': 'application/x-www-form-urlencoded;charset=utf-8',
            },
            body: 'q=${Uri.encodeQueryComponent(lines.join('\n'))}',
          )
          .timeout(_timeout);
      if (res.statusCode != 200) return null;
      final List<String>? got = parseGtxLines(
        utf8.decode(res.bodyBytes, allowMalformed: true),
      );
      if (got == null || got.length != lines.length) return null;
      return got;
    } catch (_) {
      return null;
    }
  }
}

/// Track label for an auto-translated file — reads as Chinese to
/// [chineseScriptOf].
String translatedLabel(ChineseScript script) => switch (script) {
  ChineseScript.traditional => 'Chinese (Traditional) · auto-translated',
  _ => 'Chinese (Simplified) · auto-translated',
};

/// One subtitle cue.
class SubtitleCue {
  const SubtitleCue(this.start, this.end, this.text);
  final Duration start;
  final Duration end;

  /// One line (inner line breaks joined with spaces, tags removed).
  final String text;
}

final RegExp _timing = RegExp(
  r'((?:\d+:)?\d{1,2}:\d{2}[.,]\d{1,3})\s*-->\s*((?:\d+:)?\d{1,2}:\d{2}[.,]\d{1,3})',
);

Duration? _parseTime(String s) {
  final List<String> parts = s.replaceAll(',', '.').split(':');
  try {
    final List<String> secMs = parts.last.split('.');
    final int sec = int.parse(secMs[0]);
    final String msRaw = secMs.length > 1 ? secMs[1] : '0';
    final int ms = int.parse(msRaw.padRight(3, '0').substring(0, 3));
    final int min = int.parse(parts[parts.length - 2]);
    final int hour = parts.length > 2 ? int.parse(parts[parts.length - 3]) : 0;
    return Duration(hours: hour, minutes: min, seconds: sec, milliseconds: ms);
  } catch (_) {
    return null;
  }
}

String _cleanText(String s) => s
    .replaceAll(RegExp(r'<[^>]*>'), '')
    .replaceAll(RegExp(r'\{\\[^}]*\}'), '')
    .replaceAll(r'\N', ' ')
    .replaceAll(r'\n', ' ')
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&nbsp;', ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Parse WebVTT, SRT or ASS/SSA text into cues. Empty cues are
/// dropped. Pure — unit-tested.
List<SubtitleCue> parseSubtitleCues(String raw) {
  final String text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final List<SubtitleCue> cues = <SubtitleCue>[];
  if (text.contains('[Events]') || text.contains('\nDialogue:')) {
    for (final String line in text.split('\n')) {
      if (!line.startsWith('Dialogue:')) continue;
      final List<String> f = line.substring(9).split(',');
      if (f.length < 10) continue;
      final Duration? a = _parseTime(f[1].trim());
      final Duration? b = _parseTime(f[2].trim());
      final String t = _cleanText(f.sublist(9).join(','));
      if (a != null && b != null && t.isNotEmpty) {
        cues.add(SubtitleCue(a, b, t));
      }
    }
    cues.sort((SubtitleCue x, SubtitleCue y) => x.start.compareTo(y.start));
    return cues;
  }
  for (final String block in text.split(RegExp(r'\n\s*\n'))) {
    final List<String> lines = block.split('\n');
    final int at = lines.indexWhere((String l) => _timing.hasMatch(l));
    if (at < 0) continue;
    final RegExpMatch m = _timing.firstMatch(lines[at])!;
    final Duration? a = _parseTime(m.group(1)!);
    final Duration? b = _parseTime(m.group(2)!);
    final String t = _cleanText(lines.sublist(at + 1).join(' '));
    if (a != null && b != null && t.isNotEmpty) cues.add(SubtitleCue(a, b, t));
  }
  return cues;
}

String _srtTime(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final int ms = d.inMilliseconds % 1000;
  return '${two(d.inHours)}:${two(d.inMinutes % 60)}:'
      '${two(d.inSeconds % 60)},${ms.toString().padLeft(3, '0')}';
}

/// Build an SRT file from cues. Pure — unit-tested.
String buildSrt(List<SubtitleCue> cues) {
  final StringBuffer sb = StringBuffer();
  for (int i = 0; i < cues.length; i++) {
    sb
      ..writeln(i + 1)
      ..writeln('${_srtTime(cues[i].start)} --> ${_srtTime(cues[i].end)}')
      ..writeln(cues[i].text)
      ..writeln();
  }
  return sb.toString();
}

/// Split line indexes into batches of at most [maxChars] characters.
/// Pure — unit-tested.
List<List<int>> batchIndexes(List<String> lines, int maxChars) {
  final List<List<int>> out = <List<int>>[];
  List<int> cur = <int>[];
  int size = 0;
  for (int i = 0; i < lines.length; i++) {
    final int len = lines[i].length + 1;
    if (cur.isNotEmpty && size + len > maxChars) {
      out.add(cur);
      cur = <int>[];
      size = 0;
    }
    cur.add(i);
    size += len;
  }
  if (cur.isNotEmpty) out.add(cur);
  return out;
}

/// Lines from a `translate_a/single?dt=t` response: the translated
/// segments (`json[0][i][0]`) concatenated, split on newlines. Null
/// when the body is not that shape. Pure — unit-tested.
List<String>? parseGtxLines(String body) {
  try {
    final dynamic j = jsonDecode(body);
    if (j is! List || j.isEmpty || j[0] is! List) return null;
    final StringBuffer sb = StringBuffer();
    for (final dynamic seg in j[0] as List<dynamic>) {
      if (seg is List && seg.isNotEmpty && seg[0] is String) {
        sb.write(seg[0] as String);
      }
    }
    final List<String> lines = sb.toString().split('\n');
    // A trailing newline in the source comes back as an empty line.
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    return <String>[for (final String l in lines) l.trim()];
  } catch (_) {
    return null;
  }
}

String _cacheKey(String url) {
  // FNV-1a 64-bit — stable file name per source subtitle URL.
  int h = 0xcbf29ce484222325;
  for (final int c in utf8.encode(url)) {
    h ^= c;
    h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return h.toUnsigned(64).toRadixString(16);
}
