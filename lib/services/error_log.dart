import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Last-resort diagnostic capture (2.4.8).
///
/// Collection still threw on the user's phone in 2.4.7, but the
/// fallback only said "Something went wrong" — the actual exception
/// was lost. The latest Flutter/build error is now kept here and in
/// SharedPreferences, and Settings → About shows a "Last app error"
/// row (only when one exists) with the full text selectable/copyable
/// so it can be screenshotted or sent back. English-only, quiet:
/// no row at all on a healthy install.
class ErrorLog {
  ErrorLog._();

  static const String _prefsKey = 'last_app_error';

  /// Latest captured error text (exception + stack), or null.
  static final ValueNotifier<String?> lastError = ValueNotifier<String?>(null);

  static String? _lastSignature;

  /// Record a Flutter framework error. Safe to call from
  /// ErrorWidget.builder / FlutterError.onError: never throws, and
  /// the same error reported twice (both hooks fire for one build
  /// throw) is stored once.
  static void record(FlutterErrorDetails details) {
    try {
      final StringBuffer buffer = StringBuffer()
        ..writeln('Time: ${DateTime.now().toIso8601String()}')
        ..writeln('Error: ${details.exception}');
      final StackTrace? stack = details.stack;
      if (stack != null) {
        buffer
          ..writeln()
          ..writeln(stack.toString());
      }
      String text = buffer.toString().trim();
      // Keep the stored copy bounded; the top of the stack is what
      // identifies the throw.
      if (text.length > 6000) text = text.substring(0, 6000);
      final String signature = '${details.exception}';
      if (signature == _lastSignature && lastError.value != null) return;
      _lastSignature = signature;
      lastError.value = text;
      SharedPreferences.getInstance()
          .then((SharedPreferences prefs) => prefs.setString(_prefsKey, text))
          .catchError((Object _) => false);
    } catch (_) {
      // Diagnostics must never become the crash.
    }
  }

  /// Load a previously stored error (survives relaunch, so the user
  /// can open Settings after restarting the app and still send it).
  static Future<void> load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? stored = prefs.getString(_prefsKey);
      if (stored != null && stored.isNotEmpty && lastError.value == null) {
        lastError.value = stored;
      }
    } catch (_) {
      // Best-effort only.
    }
  }
}
