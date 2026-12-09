/// AI subtitles for the player (2.6.0).
///
/// Two sources, picked by the user:
///  - `subs`: the episode's English subtitle track. Its cues are
///    translated in place, so timing is the track's own.
///  - `audio`: the Japanese audio. A headless mpv decodes it ahead of
///    playback ([AudioExtractor]), ~30 s chunks are cut at quiet
///    points and transcribed on the phone (SpeechTranscriber on iOS
///    26, SFSpeechRecognizer before), and the transcript is
///    translated. For when the English subs drift from what is said.
///
/// Translation runs ahead of the playhead in batches of 8 lines, each
/// sent with the 4 lines before (and their translations) and the 2
/// after, the show's premise and the glossary entries the batch
/// mentions. Engines, best first: Apple Intelligence on-device model
/// (iOS 26), Apple Translate (iOS 18, offline once the language is
/// downloaded), Google (online, last resort).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anibee_ai_subs/anibee_ai_subs.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../subtitle_translator.dart';
import 'ai_languages.dart';
import 'ai_text.dart';
import 'audio_extractor.dart';
import 'glossary.dart';

enum AiSubSource { off, subs, audio }

AiSubSource aiSubSourceFrom(String v) => switch (v) {
  'subs' => AiSubSource.subs,
  'audio' => AiSubSource.audio,
  _ => AiSubSource.off,
};

String engineLabel(String engine) => switch (engine) {
  'fm' => 'Apple Intelligence (on-device)',
  'apple' => 'Apple Translate (on-device)',
  'google' => 'Google Translate (online)',
  _ => 'Automatic',
};

class AiSubtitleController extends ChangeNotifier {
  AiSubtitleController({AnibeeAiSubs? ai, SubtitleTranslator? online})
    : ai = ai ?? AnibeeAiSubs(),
      _online = online ?? SubtitleTranslator();

  final AnibeeAiSubs ai;
  final SubtitleTranslator _online;

  // ---------------------------------------------------------------- config
  AiSubSource source = AiSubSource.off;
  String target = 'zh-Hans';

  /// User's engine preference: auto | fm | apple | google.
  String enginePref = 'auto';
  bool bilingual = false;
  AnimeGlossary? glossary;
  String showTitle = '';

  // ---------------------------------------------------------------- state
  final List<AiCue> cues = <AiCue>[];
  String status = '';
  String? error;

  /// Engine actually in use (fm | apple | google), '' before start.
  String engine = '';
  AiCapabilities caps = const AiCapabilities();
  Duration _position = Duration.zero;
  int _gen = 0;
  String _cacheKey = '';
  Timer? _saveTimer;
  final Set<AiCue> _failed = Set<AiCue>.identity();

  // audio mode
  AudioExtractor? _extractor;
  int _consumed = 0;
  Duration _frontier = Duration.zero;
  bool _firstChunk = true;
  final List<(Duration, Duration)> _covered = <(Duration, Duration)>[];
  bool _restartRequested = false;
  String _speechEngine = 'speechAnalyzer';
  String? _streamUrl;
  Map<String, String>? _streamHeaders;

  bool get active => source != AiSubSource.off && _gen > 0 && _running;
  bool _running = false;

  String get sourceCode => source == AiSubSource.audio ? 'ja' : 'en';

  int get translatedCount => cues.where((AiCue c) => c.done).length;

  /// Lines to show at [position]: translations (plus the source line
  /// when [bilingual]); in subs mode an untranslated cue shows its
  /// English so nothing is ever blank.
  List<String> linesAt(Duration position) {
    final List<String> out = <String>[];
    for (final AiCue c in cuesAt(cues, position)) {
      if (c.done) {
        if (c.translated!.isNotEmpty) out.add(c.translated!);
        if (bilingual && c.source.isNotEmpty) out.add(c.source);
      } else if (source == AiSubSource.subs) {
        out.add(c.source);
      }
    }
    return out;
  }

  /// Short status for the player ("Translating 40/312 · Apple Intelligence").
  String get statusLine {
    if (error != null) return error!;
    final String eng = engine.isEmpty ? '' : ' · ${engineLabel(engine)}';
    if (status.isNotEmpty) return '$status$eng';
    return '';
  }

  /// Audio mode: the transcription hasn't reached [position] yet.
  bool waitingAt(Duration position) {
    if (source != AiSubSource.audio || !active) return false;
    for (final (Duration a, Duration b) in _covered) {
      if (position >= a && position < b) return false;
    }
    return true;
  }

  /// Stop with a message for the panel (e.g. no English track).
  void fail(AiSubSource mode, String message) {
    stop();
    source = mode;
    cues.clear();
    _fail(message);
  }

  void updatePosition(Duration position) {
    final Duration jump = position - _position;
    _position = position;
    if (source == AiSubSource.audio &&
        (jump.inSeconds.abs() > 20) &&
        _needsAudioRestart(position)) {
      _restartRequested = true;
    }
  }

  void stop() {
    _gen++;
    _running = false;
    _saveTimer?.cancel();
    unawaited(_flushCache());
    final AudioExtractor? x = _extractor;
    _extractor = null;
    if (x != null) unawaited(x.stop());
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  // ------------------------------------------------------------ subs mode

  /// Translate the English track at [url] ([key] identifies the
  /// episode for the on-disk cache).
  Future<void> startFromSubtitles({
    required String url,
    Map<String, String>? headers,
    required String key,
    required Duration position,
  }) async {
    stop();
    final int gen = ++_gen;
    source = AiSubSource.subs;
    _running = true;
    _position = position;
    cues.clear();
    _failed.clear();
    error = null;
    status = 'Loading English subtitles…';
    notifyListeners();
    final String? text = await _online.downloadText(url, headers);
    if (gen != _gen) return;
    final List<SubtitleCue> parsed = text == null
        ? <SubtitleCue>[]
        : parseSubtitleCues(text);
    if (parsed.isEmpty) {
      _fail('Couldn\'t read the English subtitles for this episode.');
      return;
    }
    cues.addAll(<AiCue>[
      for (final SubtitleCue c in parsed) AiCue(c.start, c.end, c.text),
    ]);
    _cacheKey = _keyFor('subs', key);
    await _loadCache();
    if (gen != _gen) return;
    await _pickEngine();
    if (gen != _gen) return;
    unawaited(_translateLoop(gen));
  }

  // ------------------------------------------------------------ audio mode

  /// Transcribe and translate the Japanese audio of [url].
  Future<void> startFromAudio({
    required String url,
    Map<String, String>? headers,
    required String key,
    required Duration position,
  }) async {
    stop();
    final int gen = ++_gen;
    source = AiSubSource.audio;
    _running = true;
    _position = position;
    _streamUrl = url;
    _streamHeaders = headers;
    cues.clear();
    _covered.clear();
    _failed.clear();
    error = null;
    status = 'Preparing Japanese speech recognition…';
    notifyListeners();
    final Map<String, Object?> prep = await ai.speechPrepare('ja-JP');
    if (gen != _gen) return;
    final String st = '${prep['status']}';
    if (st == 'denied') {
      _fail(
        'Speech recognition is off for AniBee. Allow it in iOS Settings > '
        'AniBee, then pick Japanese audio again.',
      );
      return;
    }
    if (st != 'ready') {
      _fail(
        'This iPhone can\'t recognise Japanese speech on the device '
        '(${prep['message'] ?? st}). Use English subtitles as the source.',
      );
      return;
    }
    _speechEngine = '${prep['engine'] ?? 'speechAnalyzer'}';
    _cacheKey = _keyFor('audio', key);
    await _loadCache();
    if (gen != _gen) return;
    await _pickEngine();
    if (gen != _gen) return;
    unawaited(_audioLoop(gen));
    unawaited(_translateLoop(gen));
  }

  bool _needsAudioRestart(Duration p) {
    for (final (Duration a, Duration b) in _covered) {
      if (p >= a && p < b) return false;
    }
    // Inside the live extraction window, just ahead of the frontier.
    final AudioExtractor? x = _extractor;
    if (x != null &&
        p >= x.origin - const Duration(seconds: 2) &&
        p <= _frontier + const Duration(seconds: 45)) {
      return false;
    }
    return true;
  }

  Future<void> _restartExtractor(Duration at) async {
    final Directory tmp = await getTemporaryDirectory();
    _extractor ??= AudioExtractor(
      url: _streamUrl!,
      headers: _streamHeaders,
      dir: Directory('${tmp.path}/ai_subs_audio'),
    );
    final Duration from = at - const Duration(seconds: 1);
    await _extractor!.start(from < Duration.zero ? Duration.zero : from);
    _consumed = 0;
    _frontier = _extractor!.origin;
    _firstChunk = true;
  }

  Future<void> _audioLoop(int gen) async {
    final Directory tmp = await getTemporaryDirectory();
    final Directory chunkDir = Directory('${tmp.path}/ai_subs_chunks');
    await chunkDir.create(recursive: true);
    // Already transcribed (cache) up to here? Start after it.
    await _restartExtractor(_position);
    int stalls = 0;
    int lastLength = 0;
    while (gen == _gen) {
      final AudioExtractor? x = _extractor;
      if (x == null) return;
      if (_restartRequested) {
        _restartRequested = false;
        await _restartExtractor(_position);
        continue;
      }
      // Skip ahead over stretches transcribed earlier.
      for (final (Duration a, Duration b) in _covered) {
        if (_frontier >= a &&
            _frontier < b - const Duration(seconds: 5) &&
            b - _frontier > const Duration(seconds: 20)) {
          await _restartExtractor(b);
          break;
        }
      }
      // Far enough ahead: rest (battery, data).
      if (_frontier - _position > const Duration(minutes: 6)) {
        await Future<void>.delayed(const Duration(seconds: 2));
        continue;
      }
      final int len = x.length;
      final int avail = len - _consumed;
      final double minS = _firstChunk ? 6 : 20;
      final double maxS = _firstChunk ? 12 : 32;
      final bool enough = avail >= (maxS * kPcmBytesPerSecond).round();
      if (!enough && !(x.ended && avail > kPcmBytesPerSecond ~/ 2)) {
        if (x.ended && avail <= kPcmBytesPerSecond ~/ 2) {
          _setStatus();
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        stalls = len == lastLength ? stalls + 1 : 0;
        lastLength = len;
        if (stalls == 40) {
          error = x.error != null
              ? 'Couldn\'t read the audio: ${x.error}'
              : 'The audio isn\'t coming through yet…';
          notifyListeners();
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
        continue;
      }
      if (error != null && error!.startsWith('The audio')) error = null;
      final int take = enough
          ? (maxS * kPcmBytesPerSecond).round() & ~1
          : avail & ~1;
      final Uint8List chunk = await x.read(_consumed, _consumed + take);
      final int cut = enough
          ? quietCutOffset(chunk, minSeconds: minS, maxSeconds: maxS)
          : chunk.length;
      final Uint8List pcm = Uint8List.sublistView(chunk, 0, cut);
      final Duration chunkStart =
          x.origin +
          Duration(milliseconds: _consumed * 1000 ~/ kPcmBytesPerSecond);
      final Duration chunkEnd =
          chunkStart + Duration(milliseconds: cut * 1000 ~/ kPcmBytesPerSecond);
      _consumed += cut;
      _firstChunk = false;
      final File wav = File(
        '${chunkDir.path}/c_${chunkStart.inMilliseconds}.wav',
      );
      await wav.writeAsBytes(wavFromPcm(pcm), flush: true);
      status = 'Transcribing ${_clock(chunkStart)}–${_clock(chunkEnd)}…';
      notifyListeners();
      List<SpeechPiece> pieces = <SpeechPiece>[];
      try {
        pieces = await ai.transcribe(
          wav.path,
          hints: glossary?.speechHints() ?? const <String>[],
          engine: _speechEngine,
        );
      } on AiSubsException catch (e) {
        if (_speechEngine != 'sfSpeech') {
          // The iOS 26 transcriber failed: retry with the classic one.
          _speechEngine = 'sfSpeech';
          final Map<String, Object?> p = await ai.speechPrepare('ja-JP');
          if ('${p['status']}' == 'ready') {
            try {
              pieces = await ai.transcribe(
                wav.path,
                hints: glossary?.speechHints() ?? const <String>[],
                engine: 'sfSpeech',
              );
            } catch (_) {}
          }
        }
        if (pieces.isEmpty) {
          error = 'Speech recognition failed: ${e.message}';
        }
      } catch (_) {}
      try {
        wav.deleteSync();
      } catch (_) {}
      if (gen != _gen) return;
      _frontier = chunkEnd;
      _addCovered(chunkStart, chunkEnd);
      final List<AiCue> fresh = groupSpeechPieces(<
        ({Duration start, Duration end, String text})
      >[
        for (final SpeechPiece p in pieces)
          (start: chunkStart + p.start, end: chunkStart + p.end, text: p.text),
      ]);
      _insertCues(fresh, chunkStart, chunkEnd);
      _setStatus();
      notifyListeners();
    }
  }

  void _addCovered(Duration a, Duration b) {
    _covered.add((a, b));
    _covered.sort(((Duration, Duration) x, (Duration, Duration) y) => x.$1.compareTo(y.$1));
    final List<(Duration, Duration)> merged = <(Duration, Duration)>[];
    for (final (Duration, Duration) r in _covered) {
      if (merged.isNotEmpty &&
          r.$1 <= merged.last.$2 + const Duration(milliseconds: 200)) {
        final (Duration, Duration) last = merged.removeLast();
        merged.add((last.$1, r.$2 > last.$2 ? r.$2 : last.$2));
      } else {
        merged.add(r);
      }
    }
    _covered
      ..clear()
      ..addAll(merged);
  }

  void _insertCues(List<AiCue> fresh, Duration from, Duration to) {
    // Drop older cues in the same stretch (a re-transcribed range).
    cues.removeWhere((AiCue c) => c.start >= from && c.start < to);
    cues.addAll(fresh);
    cues.sort((AiCue a, AiCue b) => a.start.compareTo(b.start));
  }

  // ------------------------------------------------------------ engines

  Future<void> _pickEngine() async {
    caps = await ai.capabilities(target);
    final bool fmOk =
        caps.fmAvailable &&
        caps.fmSupportsTarget &&
        (source == AiSubSource.audio
            ? caps.fmSupportsJapanese
            : caps.fmSupportsEnglish);
    String appleState = 'unavailable';
    if (caps.appleTranslate) {
      appleState = await ai.translationStatus(sourceCode, target);
    }
    final bool appleOk = caps.appleTranslate && appleState != 'unsupported';
    String pick;
    switch (enginePref) {
      case 'fm':
        pick = fmOk ? 'fm' : (appleOk ? 'apple' : 'google');
      case 'apple':
        pick = appleOk ? 'apple' : 'google';
      case 'google':
        pick = 'google';
      default:
        pick = fmOk ? 'fm' : (appleOk ? 'apple' : 'google');
    }
    engine = pick;
    _setStatus();
    notifyListeners();
  }

  /// Why Apple Intelligence isn't used, for the panel.
  String fmNote() {
    if (!caps.fmAvailable) return caps.foundationModelsLabel;
    if (!caps.fmSupportsTarget) {
      return 'Apple Intelligence doesn\'t write ${aiLanguageName(target)} yet';
    }
    return 'Ready';
  }

  Future<void> _translateLoop(int gen) async {
    while (gen == _gen) {
      final List<int> batch = nextBatch(
        cues,
        _position,
        skip: <int>{
          for (int i = 0; i < cues.length; i++)
            if (_failed.contains(cues[i])) i,
        },
      );
      if (batch.isEmpty) {
        _setStatus();
        await Future<void>.delayed(const Duration(milliseconds: 700));
        continue;
      }
      // Audio mode: wait for a fuller batch unless the viewer is close.
      if (source == AiSubSource.audio &&
          batch.length < 5 &&
          cues[batch.first].start - _position > const Duration(seconds: 40) &&
          !(_extractor?.ended ?? true)) {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        continue;
      }
      // Hold the cue objects: audio mode can insert cues meanwhile.
      final List<AiCue> targets = <AiCue>[for (final int i in batch) cues[i]];
      final List<String>? out = await _translate(batch, gen);
      if (gen != _gen) return;
      if (out == null) {
        _failed.addAll(targets);
      } else {
        for (int k = 0; k < targets.length; k++) {
          targets[k].translated = out[k];
        }
      }
      _setStatus();
      _scheduleSave();
      notifyListeners();
    }
  }

  Future<List<String>?> _translate(List<int> idx, int gen) async {
    final List<String> lines = <String>[for (final int i in idx) cues[i].source];
    switch (engine) {
      case 'fm':
        final List<String>? r = await _fmBatch(idx, gen);
        if (r != null) return r;
        // A refusal or a bad answer: one line at a time, then the
        // next engine for whatever still fails.
        return _fallback(lines);
      case 'apple':
        return await _appleAsync(lines) ?? await _googleOr(lines);
      default:
        return _googleOr(lines);
    }
  }

  Future<List<String>?> _fmBatch(List<int> idx, int gen, {int depth = 0}) async {
    final int first = idx.first;
    final int last = idx.last;
    final List<AiCue> before = <AiCue>[
      for (int i = (first - 4).clamp(0, cues.length); i < first; i++) cues[i],
    ];
    final List<String> after = <String>[
      for (int i = last + 1; i < cues.length && i <= last + 2; i++)
        cues[i].source,
    ];
    final List<String> lines = <String>[for (final int i in idx) cues[i].source];
    final AnimeGlossary? g = glossary;
    final bool speech = source == AiSubSource.audio;
    final String prompt = buildBatchPrompt(
      showTitle: g?.title.isNotEmpty == true ? g!.title : showTitle,
      context: g?.context ?? '',
      glossary:
          g?.promptLines(
            <String>[...lines, ...after].join('\n'),
            target,
            japaneseSource: speech,
            includeMain: speech,
            max: depth == 0 ? 20 : 10,
          ) ??
          const <String>[],
      before: before,
      lines: lines,
      after: after,
    );
    try {
      final String answer = await ai.respond(
        instructions: buildInstructions(
          sourceCode: sourceCode,
          targetCode: target,
          fromSpeech: speech,
        ),
        prompt: prompt,
        maxTokens: 60 * lines.length + 80,
      );
      final List<String>? parsed = parseNumberedLines(answer, lines.length);
      if (parsed != null) return parsed;
    } on AiSubsException catch (e) {
      if (e.code == 'rate_limited') {
        // Backgrounded: try again shortly.
        await Future<void>.delayed(const Duration(seconds: 3));
        if (gen != _gen) return null;
        if (depth < 3) return _fmBatch(idx, gen, depth: depth + 1);
        return null;
      }
      if (e.code == 'model_not_ready' || e.code == 'fm_unavailable') {
        engine = caps.appleTranslate ? 'apple' : 'google';
        notifyListeners();
        return null;
      }
    } catch (_) {}
    if (gen != _gen || idx.length == 1) return null;
    final int mid = idx.length ~/ 2;
    final List<String>? a = await _fmBatch(idx.sublist(0, mid), gen, depth: depth + 1);
    if (a == null || gen != _gen) return null;
    final List<String>? b = await _fmBatch(idx.sublist(mid), gen, depth: depth + 1);
    if (b == null) return null;
    return <String>[...a, ...b];
  }

  Future<List<String>?> _fallback(List<String> lines) async {
    if (caps.appleTranslate) {
      final List<String>? r = await _appleAsync(lines);
      if (r != null) return r;
    }
    return _googleOr(lines);
  }

  Future<List<String>?> _appleAsync(List<String> lines) async {
    try {
      final AnimeGlossary? g = glossary;
      final List<String> prepared = <String>[
        for (final String l in lines) g == null ? l : g.substitute(l, target),
      ];
      return await ai
          .appleTranslate(prepared, source: sourceCode, target: target)
          .timeout(const Duration(minutes: 3));
    } catch (_) {
      return null;
    }
  }

  Future<List<String>?> _googleOr(List<String> lines) async {
    final List<String>? r = await _online.translateLines(
      lines,
      sl: sourceCode,
      tl: gtxCode(target),
    );
    return r;
  }

  // ------------------------------------------------------------ cache

  String _keyFor(String mode, String episodeKey) {
    int h = 0xcbf29ce484222325;
    for (final int c in utf8.encode('$mode|$episodeKey|$target')) {
      h ^= c;
      h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return h.toUnsigned(64).toRadixString(16);
  }

  Future<File> _cacheFile() async {
    final Directory d = await getApplicationSupportDirectory();
    return File('${d.path}/ai_subs/$_cacheKey.json');
  }

  Future<void> _loadCache() async {
    try {
      final File f = await _cacheFile();
      if (!f.existsSync()) return;
      final Map<String, dynamic> j =
          jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final List<dynamic> list = j['cues'] as List<dynamic>? ?? <dynamic>[];
      if (source == AiSubSource.subs) {
        if (list.length != cues.length) return;
        for (int i = 0; i < list.length; i++) {
          final dynamic t = (list[i] as Map<String, dynamic>)['t'];
          if (t is String) cues[i].translated = t;
        }
      } else {
        for (final dynamic o in list) {
          final Map<String, dynamic> m = o as Map<String, dynamic>;
          cues.add(
            AiCue(
              Duration(milliseconds: (m['a'] as num).toInt()),
              Duration(milliseconds: (m['b'] as num).toInt()),
              '${m['s']}',
              translated: m['t'] as String?,
            ),
          );
        }
        cues.sort((AiCue a, AiCue b) => a.start.compareTo(b.start));
        for (final dynamic r in j['covered'] as List<dynamic>? ?? <dynamic>[]) {
          final List<dynamic> p = r as List<dynamic>;
          _addCovered(
            Duration(milliseconds: (p[0] as num).toInt()),
            Duration(milliseconds: (p[1] as num).toInt()),
          );
        }
      }
      notifyListeners();
    } catch (_) {}
  }

  void _scheduleSave() {
    _saveTimer ??= Timer(const Duration(seconds: 4), () {
      _saveTimer = null;
      unawaited(_flushCache());
    });
  }

  Future<void> _flushCache() async {
    if (_cacheKey.isEmpty || cues.isEmpty) return;
    try {
      final File f = await _cacheFile();
      await f.parent.create(recursive: true);
      await f.writeAsString(
        jsonEncode(<String, dynamic>{
          'cues': <Map<String, dynamic>>[
            for (final AiCue c in cues)
              <String, dynamic>{
                'a': c.start.inMilliseconds,
                'b': c.end.inMilliseconds,
                's': c.source,
                't': c.translated,
              },
          ],
          if (source == AiSubSource.audio)
            'covered': <List<int>>[
              for (final (Duration a, Duration b) in _covered)
                <int>[a.inMilliseconds, b.inMilliseconds],
            ],
        }),
      );
    } catch (_) {}
  }

  /// Forget this episode's translations (after a glossary change).
  Future<void> clearTranslations() async {
    for (final AiCue c in cues) {
      c.translated = null;
    }
    _failed.clear();
    try {
      final File f = await _cacheFile();
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
    notifyListeners();
  }

  // ------------------------------------------------------------ misc

  void _fail(String message) {
    error = message;
    status = '';
    notifyListeners();
  }

  void _setStatus() {
    final int done = translatedCount;
    if (source == AiSubSource.audio) {
      status = cues.isEmpty
          ? 'Listening to the Japanese audio…'
          : 'Heard up to ${_clock(_frontier)} · translated $done/${cues.length}';
    } else {
      status = done >= cues.length && cues.isNotEmpty
          ? 'All ${cues.length} lines translated'
          : 'Translated $done/${cues.length}';
    }
  }

  static String _clock(Duration d) {
    final int m = d.inMinutes;
    final int s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
