/// Dart side of the on-device subtitle AI bridge (iOS only).
///
/// Thin wrapper over the `anibee/ai_subs` MethodChannel. Every call is
/// best-effort: off iOS, or when the plugin is missing, the
/// capabilities report nothing available and the calls throw
/// [AiSubsException].
library;

import 'dart:io';

import 'package:flutter/services.dart';

/// What this phone can do right now.
class AiCapabilities {
  const AiCapabilities({
    this.osVersion = '',
    this.foundationModels = 'unsupportedOS',
    this.fmSupportsTarget = false,
    this.fmSupportsJapanese = false,
    this.fmSupportsEnglish = false,
    this.appleTranslate = false,
    this.speechAnalyzer = false,
    this.sfSpeech = false,
    this.sfSpeechOnDevice = false,
  });

  factory AiCapabilities.fromMap(Map<Object?, Object?> m) => AiCapabilities(
    osVersion: '${m['os'] ?? ''}',
    foundationModels: '${m['foundationModels'] ?? 'unsupportedOS'}',
    fmSupportsTarget: m['fmSupportsTarget'] == true,
    fmSupportsJapanese: m['fmSupportsJapanese'] == true,
    fmSupportsEnglish: m['fmSupportsEnglish'] == true,
    appleTranslate: m['appleTranslate'] == true,
    speechAnalyzer: m['speechAnalyzer'] == true,
    sfSpeech: m['sfSpeech'] == true,
    sfSpeechOnDevice: m['sfSpeechOnDevice'] == true,
  );

  final String osVersion;

  /// available | deviceNotEligible | appleIntelligenceNotEnabled |
  /// modelNotReady | unavailable | unsupportedOS
  final String foundationModels;
  final bool fmSupportsTarget;
  final bool fmSupportsJapanese;
  final bool fmSupportsEnglish;

  /// Apple's Translation framework (iOS 18+).
  final bool appleTranslate;

  /// iOS 26 SpeechAnalyzer / SpeechTranscriber.
  final bool speechAnalyzer;

  /// Classic SFSpeechRecognizer for Japanese.
  final bool sfSpeech;
  final bool sfSpeechOnDevice;

  bool get fmAvailable => foundationModels == 'available';

  /// Human sentence for the Apple Intelligence state.
  String get foundationModelsLabel => switch (foundationModels) {
    'available' => 'Ready',
    'deviceNotEligible' => 'Not supported on this iPhone',
    'appleIntelligenceNotEnabled' =>
      'Turn on Apple Intelligence in iOS Settings',
    'modelNotReady' => 'Model still downloading',
    'unsupportedOS' => 'Needs iOS 26',
    _ => 'Unavailable',
  };
}

class AiSubsException implements Exception {
  AiSubsException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'AiSubsException($code): $message';
}

/// One transcribed stretch of audio, relative to the file start.
class SpeechPiece {
  const SpeechPiece(this.start, this.end, this.text);
  final Duration start;
  final Duration end;
  final String text;
}

class AnibeeAiSubs {
  AnibeeAiSubs({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('anibee/ai_subs');

  final MethodChannel _channel;

  bool get _supported => Platform.isIOS;

  Future<T?> _call<T>(String method, [Map<String, Object?>? args]) async {
    if (!_supported) {
      throw AiSubsException('unsupported', 'On-device AI is iOS only.');
    }
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw AiSubsException(e.code, e.message ?? e.code);
    } on MissingPluginException {
      throw AiSubsException('missing_plugin', 'AI plugin not in this build.');
    }
  }

  Future<AiCapabilities> capabilities(String target) async {
    try {
      final Map<Object?, Object?>? m = await _call<Map<Object?, Object?>>(
        'capabilities',
        <String, Object?>{'target': target},
      );
      return m == null ? const AiCapabilities() : AiCapabilities.fromMap(m);
    } catch (_) {
      return const AiCapabilities();
    }
  }

  /// Run the on-device Apple Intelligence model once.
  Future<String> respond({
    required String instructions,
    required String prompt,
    int maxTokens = 800,
  }) async {
    final String? out = await _call<String>('respond', <String, Object?>{
      'instructions': instructions,
      'prompt': prompt,
      'maxTokens': maxTokens,
    });
    return out ?? '';
  }

  /// installed | supported | unsupported | unavailable | unknown
  Future<String> translationStatus(String source, String target) async {
    try {
      return await _call<String>('translationStatus', <String, Object?>{
            'source': source,
            'target': target,
          }) ??
          'unknown';
    } catch (_) {
      return 'unavailable';
    }
  }

  Future<List<String>> appleTranslate(
    List<String> lines, {
    required String source,
    required String target,
  }) async {
    final List<Object?>? out = await _call<List<Object?>>(
      'appleTranslate',
      <String, Object?>{'lines': lines, 'source': source, 'target': target},
    );
    final List<String> got = <String>[
      for (final Object? o in out ?? const <Object?>[]) '${o ?? ''}',
    ];
    if (got.length != lines.length) {
      throw AiSubsException('translate_mismatch', 'Line count changed.');
    }
    return got;
  }

  /// Returns {status: ready|denied|unsupported, engine: ...}.
  Future<Map<String, Object?>> speechPrepare(String locale) async {
    try {
      final Map<Object?, Object?>? m = await _call<Map<Object?, Object?>>(
        'speechPrepare',
        <String, Object?>{'locale': locale},
      );
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> e
            in (m ?? const <Object?, Object?>{}).entries)
          '${e.key}': e.value,
      };
    } on AiSubsException catch (e) {
      return <String, Object?>{'status': 'error', 'message': e.message};
    }
  }

  Future<List<SpeechPiece>> transcribe(
    String path, {
    String locale = 'ja-JP',
    List<String> hints = const <String>[],
    String engine = 'speechAnalyzer',
  }) async {
    final List<Object?>? out = await _call<List<Object?>>(
      'transcribe',
      <String, Object?>{
        'path': path,
        'locale': locale,
        'hints': hints,
        'engine': engine,
      },
    );
    return <SpeechPiece>[
      for (final Object? o in out ?? const <Object?>[])
        if (o is Map)
          SpeechPiece(
            Duration(milliseconds: (o['start'] as num?)?.toInt() ?? 0),
            Duration(milliseconds: (o['end'] as num?)?.toInt() ?? 0),
            '${o['text'] ?? ''}',
          ),
    ];
  }
}
