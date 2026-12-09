/// Pure helpers for AI subtitles (2.6.0): prompts, answer parsing,
/// speech → cue grouping, WAV chunks. No I/O, all unit-tested.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'ai_languages.dart';

/// One subtitle cue in the AI pipeline. [source] is the English
/// subtitle text (subs mode) or the Japanese transcript (audio mode).
class AiCue {
  AiCue(this.start, this.end, this.source, {this.translated});
  final Duration start;
  Duration end;
  final String source;
  String? translated;

  bool get done => translated != null;
}

// ------------------------------------------------------------ prompts

String buildInstructions({
  required String sourceCode,
  required String targetCode,
  bool fromSpeech = false,
}) {
  final String src = aiLanguageName(sourceCode);
  final String tgt = aiLanguageName(targetCode);
  final String names = isKanjiTarget(targetCode)
      ? 'Names and terms missing from the glossary: keep Western-style names '
            'and well-known English titles in English; write Japanese names '
            'in their Japanese kanji or kana when you are sure of them, '
            'otherwise keep them as written.'
      : 'Names and terms missing from the glossary: keep them as written in '
            'the source (romanized), never translate their meaning.';
  return <String>[
    'You are a professional anime subtitle translator. You translate '
        'subtitle lines from $src into $tgt for an adult viewer, including '
        'battle, insults and other mature dialogue, faithfully.',
    'Rules:',
    '1. Translate the meaning naturally and concisely, the way real '
        'subtitles read. Keep each line short.',
    '2. Follow the glossary exactly. When a term on its left appears, '
        'write the form on its right, even when that form is English or '
        'Japanese. Do not translate or transliterate those names.',
    '3. $names',
    '4. Earlier and next lines are context only: use them to understand '
        'who is speaking and keep wording consistent, but do not translate '
        'them.',
    if (fromSpeech)
      '5. The lines come from automatic speech recognition of the Japanese '
          'audio and can contain mistakes. Infer what was meant from '
          'context. If a line is only noise, a sound or a cry, write -.',
    'Reply with exactly one line per numbered input line, formatted as '
        '"number: translation" with the same numbers, and nothing else.',
  ].join('\n');
}

String buildBatchPrompt({
  required String showTitle,
  required String context,
  required List<String> glossary,
  required List<AiCue> before,
  required List<String> lines,
  required List<String> after,
}) {
  final StringBuffer sb = StringBuffer();
  if (showTitle.trim().isNotEmpty) sb.writeln('Anime: ${showTitle.trim()}');
  if (context.trim().isNotEmpty) sb.writeln('About the show: ${context.trim()}');
  if (glossary.isNotEmpty) {
    sb.writeln('Glossary:');
    for (final String g in glossary) {
      sb.writeln('- $g');
    }
  }
  if (before.isNotEmpty) {
    sb.writeln('Earlier lines (context only):');
    for (final AiCue c in before) {
      sb.writeln(
        c.translated == null ? c.source : '${c.source} => ${c.translated}',
      );
    }
  }
  sb.writeln('Lines to translate:');
  for (int i = 0; i < lines.length; i++) {
    sb.writeln('${i + 1}: ${lines[i]}');
  }
  if (after.isNotEmpty) {
    sb.writeln('Next lines (context only):');
    for (final String a in after) {
      sb.writeln(a);
    }
  }
  return sb.toString().trimRight();
}

final RegExp _numbered = RegExp(
  r'^\s*[\[(（]?(\d{1,3})[\])）]?\s*[:：.、．)）-]\s?(.*)$',
);

/// Lines from a "1: …" answer, in order; null when any number from 1
/// to [count] is missing. "-" (noise) becomes ''.
List<String>? parseNumberedLines(String response, int count) {
  final Map<int, String> got = <int, String>{};
  for (final String raw in response.split('\n')) {
    final RegExpMatch? m = _numbered.firstMatch(raw);
    if (m == null) continue;
    final int n = int.parse(m.group(1)!);
    if (n < 1 || n > count || got.containsKey(n)) continue;
    String t = m.group(2)!.trim();
    // Quotes the model wrapped around the whole line.
    if (t.length >= 2 &&
        ((t.startsWith('"') && t.endsWith('"')) ||
            (t.startsWith('“') && t.endsWith('”')))) {
      t = t.substring(1, t.length - 1).trim();
    }
    if (t == '-' || t == '—' || t == '－') t = '';
    got[n] = t;
  }
  if (got.length != count) return null;
  return <String>[for (int i = 1; i <= count; i++) got[i]!];
}

// ------------------------------------------------------------ speech → cues

const String _sentenceEnd = '。！？!?…';

/// Group recognizer pieces (words or phrases, absolute times) into
/// readable cues: split on pauses, sentence ends, length and time;
/// long phrases are split at punctuation.
List<AiCue> groupSpeechPieces(
  List<({Duration start, Duration end, String text})> pieces, {
  Duration maxGap = const Duration(milliseconds: 650),
  int maxChars = 28,
  Duration maxLength = const Duration(seconds: 6),
}) {
  final List<AiCue> cues = <AiCue>[];
  Duration? s;
  Duration? e;
  final StringBuffer text = StringBuffer();

  void flush() {
    final String t = text.toString().trim();
    if (s != null && t.isNotEmpty) {
      cues.addAll(_splitLong(AiCue(s!, e!, t), maxChars * 2));
    }
    s = null;
    e = null;
    text.clear();
  }

  for (final ({Duration start, Duration end, String text}) p in pieces) {
    final String t = p.text.trim();
    if (t.isEmpty) continue;
    if (s != null) {
      final String cur = text.toString();
      final bool pause = p.start - e! > maxGap;
      final bool ended =
          cur.isNotEmpty && _sentenceEnd.contains(cur[cur.length - 1]);
      final bool tooLong =
          cur.length + t.length > maxChars || p.end - s! > maxLength;
      if (pause || ended || tooLong) flush();
    }
    s ??= p.start;
    e = p.end;
    if (text.isNotEmpty && _needsSpace(text.toString(), t)) text.write(' ');
    text.write(t);
  }
  flush();
  // Keep each cue on screen at least a second, without overlapping.
  for (int i = 0; i < cues.length; i++) {
    final Duration minEnd = cues[i].start + const Duration(seconds: 1);
    if (cues[i].end < minEnd) {
      final Duration limit = i + 1 < cues.length ? cues[i + 1].start : minEnd;
      cues[i].end = minEnd < limit ? minEnd : limit;
    }
  }
  return cues;
}

bool _needsSpace(String a, String b) {
  bool latin(String ch) => RegExp(r'[A-Za-z0-9]').hasMatch(ch);
  return latin(a[a.length - 1]) && latin(b[0]);
}

List<AiCue> _splitLong(AiCue c, int maxChars) {
  if (c.source.length <= maxChars) return <AiCue>[c];
  final List<String> parts = <String>[];
  final StringBuffer cur = StringBuffer();
  for (final String ch in c.source.split('')) {
    cur.write(ch);
    if ('。！？!?、，,'.contains(ch) && cur.length >= maxChars ~/ 3) {
      parts.add(cur.toString());
      cur.clear();
    }
  }
  if (cur.isNotEmpty) parts.add(cur.toString());
  // Re-join tiny pieces so lines stay readable.
  final List<String> merged = <String>[];
  for (final String p in parts) {
    if (merged.isNotEmpty && merged.last.length + p.length <= maxChars) {
      merged[merged.length - 1] = merged.last + p;
    } else {
      merged.add(p);
    }
  }
  if (merged.length == 1) return <AiCue>[c];
  final int total = c.source.length;
  final int span = (c.end - c.start).inMilliseconds;
  final List<AiCue> out = <AiCue>[];
  int at = 0;
  for (final String p in merged) {
    final Duration a = c.start + Duration(milliseconds: span * at ~/ total);
    at += p.length;
    final Duration b = c.start + Duration(milliseconds: span * at ~/ total);
    out.add(AiCue(a, b, p.trim()));
  }
  return out;
}

// ------------------------------------------------------------ audio

/// PCM layout the extractor asks mpv for: 16 kHz mono signed 16-bit.
const int kPcmRate = 16000;
const int kPcmBytesPerSecond = kPcmRate * 2;

/// A 44-byte WAV header + [pcm] (16 kHz mono s16le).
Uint8List wavFromPcm(Uint8List pcm) {
  final ByteData h = ByteData(44);
  void ascii(int at, String s) {
    for (int i = 0; i < s.length; i++) {
      h.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  h.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little); // PCM
  h.setUint16(22, 1, Endian.little); // mono
  h.setUint32(24, kPcmRate, Endian.little);
  h.setUint32(28, kPcmBytesPerSecond, Endian.little);
  h.setUint16(32, 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  h.setUint32(40, pcm.length, Endian.little);
  final Uint8List out = Uint8List(44 + pcm.length);
  out.setRange(0, 44, h.buffer.asUint8List());
  out.setRange(44, out.length, pcm);
  return out;
}

/// Where to end a chunk of [pcm] (bytes, s16le mono): the quietest
/// 100 ms frame between [minSeconds] and [maxSeconds], so speech is
/// not cut mid-word. Returns a byte offset (even).
int quietCutOffset(Uint8List pcm, {double minSeconds = 20, double maxSeconds = 32}) {
  final int total = pcm.length & ~1;
  final int minB = (minSeconds * kPcmBytesPerSecond).round() & ~1;
  final int maxB = math.min(total, (maxSeconds * kPcmBytesPerSecond).round() & ~1);
  if (total <= minB || maxB <= minB) return total;
  const int frame = kPcmBytesPerSecond ~/ 10;
  final ByteData d = ByteData.sublistView(pcm);
  int best = maxB;
  double bestEnergy = double.infinity;
  for (int at = minB; at + frame <= maxB; at += frame) {
    double sum = 0;
    for (int i = at; i < at + frame; i += 2) {
      final int v = d.getInt16(i, Endian.little);
      sum += v * v;
    }
    if (sum < bestEnergy) {
      bestEnergy = sum;
      best = at + frame ~/ 2;
    }
  }
  return best & ~1;
}

// ------------------------------------------------------------ scheduling

/// Next batch to translate: the first untranslated cue that is still
/// ahead of (or on screen at) [position], then up to [size] following
/// untranslated cues, as long as they are within [lookahead]. Empty
/// when everything near the viewer is done.
List<int> nextBatch(
  List<AiCue> cues,
  Duration position, {
  int size = 8,
  Duration lookahead = const Duration(minutes: 8),
  Set<int> skip = const <int>{},
}) {
  final Duration from = position - const Duration(seconds: 2);
  final Duration until = position + lookahead;
  int first = -1;
  for (int i = 0; i < cues.length; i++) {
    if (cues[i].end < from) continue;
    if (cues[i].start > until) break;
    if (!cues[i].done && !skip.contains(i)) {
      first = i;
      break;
    }
  }
  if (first < 0) return <int>[];
  final List<int> out = <int>[];
  for (int i = first; i < cues.length && out.length < size; i++) {
    if (cues[i].done || skip.contains(i)) break;
    out.add(i);
  }
  return out;
}

/// The cue(s) on screen at [position].
List<AiCue> cuesAt(List<AiCue> cues, Duration position) {
  // Binary search for the last cue starting at or before position.
  int lo = 0;
  int hi = cues.length - 1;
  int idx = -1;
  while (lo <= hi) {
    final int mid = (lo + hi) >> 1;
    if (cues[mid].start <= position) {
      idx = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  final List<AiCue> out = <AiCue>[];
  for (int i = idx; i >= 0 && i > idx - 4; i--) {
    if (cues[i].end > position) out.insert(0, cues[i]);
  }
  return out;
}
