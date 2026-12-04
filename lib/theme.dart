import 'package:flutter/material.dart';

/// App-wide motion language (0.2.39 smoothness pass, 120 Hz
/// ProMotion): ONE curve/duration family everywhere so tab switches,
/// sheets, dialogs, pills and the nav morph all feel like the same
/// app. Entrances 260 ms easeOutCubic (fast start, soft landing),
/// exits 200 ms easeInCubic (quicker out than in), press feedback
/// 120 ms. Longer travel (hero carousel page) gets 420 ms of the
/// same curve family. Springs stay only where they already were
/// (Cupertino page push / swipe-back, bottom-sheet drag).
class AppMotion {
  static const Duration enter = Duration(milliseconds: 260);
  static const Duration exit = Duration(milliseconds: 200);
  static const Duration press = Duration(milliseconds: 120);
  static const Duration carousel = Duration(milliseconds: 420);
  static const Curve enterCurve = Curves.easeOutCubic;
  static const Curve exitCurve = Curves.easeInCubic;

  /// Bottom-sheet open/close style for every showModalBottomSheet.
  static const AnimationStyle sheetStyle = AnimationStyle(
    duration: enter,
    reverseDuration: exit,
    curve: enterCurve,
    reverseCurve: exitCurve,
  );
}

/// Visual-polish tokens (0.2.39): ONE spacing / radius / type
/// rhythm for every screen, so Home, Search, Detail, Collection,
/// Downloads and Settings read as the same app. Values are the
/// ones the approved designs already used most — outliers were
/// pulled onto these, nothing was redesigned.
class AppSpace {
  /// Page side padding (every section's left edge).
  static const double page = 16;

  /// Gap between major sections.
  static const double section = 24;

  /// Bottom clearance so the last row scrolls clear of the
  /// floating nav pill (all five tabs).
  static const double navClearance = 110;
}

class AppRadius {
  /// Cards (settings, downloads, server, torrent, My List).
  static const double card = 14;

  /// Poster art / episode cards.
  static const double poster = 12;

  /// Pills, chips, buttons, fields.
  static const double control = 10;

  /// Small grid cells (episode number boxes).
  static const double cell = 8;

  /// Tiny badges (quality, SUB/DUB, CACHED).
  static const double badge = 6;

  /// Bottom sheets (top corners) and dialogs.
  static const double sheet = 20;
}

/// aniBee design tokens.
/// Dark mode: SOLID dark cards (no glassy/frosted panels).
/// Liquid glass lives ONLY on the bottom navigation pill.
class AppTheme {
  // Dark surfaces.
  static const Color bgDark = Color(0xFF0A0A13);
  static const Color cardDark = Color(0xFF17171F);
  static const Color cardDark2 = Color(0xFF1E1E2A);
  static const Color dividerDark = Color(0x1FFFFFFF);
  static const Color textPrimaryDark = Colors.white;
  static const Color textSecondaryDark = Color(0xFF8E8EA3);

  // Light surfaces.
  static const Color bgLight = Color(0xFFF4F4F8);
  static const Color cardLight = Colors.white;
  static const Color dividerLight = Color(0x1A000000);
  static const Color textPrimaryLight = Color(0xFF111118);
  static const Color textSecondaryLight = Color(0xFF6E6E80);

  static const Color success = Color(0xFF34C759);

  /// Progress-bar / slider / empty-star track — one colour per
  /// brightness everywhere (was a mix of solid greys and
  /// secondary-text alpha washes).
  static const Color trackDark = Color(0xFF2A2A38);
  static const Color trackLight = Color(0xFFD5D5DE);

  /// Foreground (text/icon) that stays readable ON an accent
  /// background (0.2.38): dark on light accents (white, yellow,
  /// orange), white on dark accents. White accent made PLAY/tab/
  /// SUB labels invisible white-on-white (user screenshot).
  static Color onAccent(Color accent) =>
      accent.computeLuminance() > 0.35 ? textPrimaryLight : Colors.white;

  /// Dialogs match the sheets: 20 radius, 18/w800 title, 14 body
  /// (Material's default 28 radius + 24 title clashed with every
  /// bottom sheet in the app).
  static DialogThemeData _dialogTheme(bool isDark) => DialogThemeData(
    backgroundColor: isDark ? cardDark : cardLight,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.sheet),
    ),
    titleTextStyle: TextStyle(
      color: isDark ? textPrimaryDark : textPrimaryLight,
      fontSize: 18,
      fontWeight: FontWeight.w800,
      decoration: TextDecoration.none,
    ),
    contentTextStyle: TextStyle(
      color: isDark ? textSecondaryDark : textSecondaryLight,
      fontSize: 14,
      height: 1.45,
      decoration: TextDecoration.none,
    ),
    actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
  );

  /// One button family: 44 min height, control radius, 14/w700
  /// label — dialog actions, empty-state CTAs and account
  /// Login/Logout all land on the same tap target.
  static ElevatedButtonThemeData _elevatedTheme(Color accent) =>
      ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: onAccent(accent),
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: 20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.control),
          ),
          textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
          elevation: 0,
        ),
      );

  static OutlinedButtonThemeData _outlinedTheme(Color accent) =>
      OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: accent,
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: 20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.control),
          ),
          textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
      );

  static TextButtonThemeData _textButtonTheme(Color accent) =>
      TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: accent,
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.control),
          ),
          textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
      );

  static ThemeData dark(Color accent) {
    return ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: bgDark,
      colorScheme: ColorScheme.dark(
        primary: accent,
        onPrimary: onAccent(accent),
        secondary: accent,
        onSecondary: onAccent(accent),
        surface: cardDark,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: bgDark,
        foregroundColor: Colors.white,
        elevation: 0,
        centerTitle: true,
        titleTextStyle: TextStyle(
          color: textPrimaryDark,
          fontSize: 18,
          fontWeight: FontWeight.w800,
          decoration: TextDecoration.none,
        ),
      ),
      cardColor: cardDark,
      dividerColor: dividerDark,
      dialogTheme: _dialogTheme(true),
      elevatedButtonTheme: _elevatedTheme(accent),
      outlinedButtonTheme: _outlinedTheme(accent),
      textButtonTheme: _textButtonTheme(accent),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: accent,
        linearTrackColor: trackDark,
        circularTrackColor: trackDark,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.all(Colors.white),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? success
              : const Color(0xFF3A3A48),
        ),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: accent,
        inactiveTrackColor: trackDark,
        thumbColor: Colors.white,
      ),
      // 0.2.10: explicit `decoration: none` on every theme text
      // style. No Dart code in the app draws an underline, yet the
      // phone renders a yellow line under text (splash wordmark,
      // then the top banner) — so the style is hardened at the
      // inheritance root: any Text that falls back to the theme can
      // never pick up an underline from DefaultTextStyle.
      textTheme: const TextTheme(
        titleLarge: TextStyle(
          color: textPrimaryDark,
          fontSize: 20,
          fontWeight: FontWeight.w900,
          decoration: TextDecoration.none,
        ),
        titleMedium: TextStyle(
          color: textPrimaryDark,
          fontSize: 16,
          fontWeight: FontWeight.w800,
          decoration: TextDecoration.none,
        ),
        bodyMedium: TextStyle(
          color: textPrimaryDark,
          fontSize: 14,
          decoration: TextDecoration.none,
        ),
        bodySmall: TextStyle(
          color: textSecondaryDark,
          fontSize: 12,
          decoration: TextDecoration.none,
        ),
      ),
    );
  }

  static ThemeData light(Color accent) {
    return ThemeData(
      brightness: Brightness.light,
      scaffoldBackgroundColor: bgLight,
      colorScheme: ColorScheme.light(
        primary: accent,
        onPrimary: onAccent(accent),
        secondary: accent,
        onSecondary: onAccent(accent),
        surface: cardLight,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: bgLight,
        foregroundColor: textPrimaryLight,
        elevation: 0,
        centerTitle: true,
        titleTextStyle: TextStyle(
          color: textPrimaryLight,
          fontSize: 18,
          fontWeight: FontWeight.w800,
          decoration: TextDecoration.none,
        ),
      ),
      cardColor: cardLight,
      dividerColor: dividerLight,
      dialogTheme: _dialogTheme(false),
      elevatedButtonTheme: _elevatedTheme(accent),
      outlinedButtonTheme: _outlinedTheme(accent),
      textButtonTheme: _textButtonTheme(accent),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: accent,
        linearTrackColor: trackLight,
        circularTrackColor: trackLight,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.all(Colors.white),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? success
              : const Color(0xFFD5D5DE),
        ),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: accent,
        inactiveTrackColor: trackLight,
        thumbColor: Colors.white,
      ),
      // 0.2.10: same hardening as the dark theme (see above).
      textTheme: const TextTheme(
        titleLarge: TextStyle(
          color: textPrimaryLight,
          fontSize: 20,
          fontWeight: FontWeight.w900,
          decoration: TextDecoration.none,
        ),
        titleMedium: TextStyle(
          color: textPrimaryLight,
          fontSize: 16,
          fontWeight: FontWeight.w800,
          decoration: TextDecoration.none,
        ),
        bodyMedium: TextStyle(
          color: textPrimaryLight,
          fontSize: 14,
          decoration: TextDecoration.none,
        ),
        bodySmall: TextStyle(
          color: textSecondaryLight,
          fontSize: 12,
          decoration: TextDecoration.none,
        ),
      ),
    );
  }
}

/// Accent color choices (Zeus-style theme cards + color picker).
class AccentOption {
  const AccentOption(this.name, this.color);

  final String name;
  final Color color;
}

const List<AccentOption> kAccentOptions = <AccentOption>[
  AccentOption('Violet', Color(0xFF7C5CFF)),
  AccentOption('Blue', Color(0xFF2F7CF6)),
  AccentOption('Pink', Color(0xFFEC5A9E)),
  AccentOption('Green', Color(0xFF34C759)),
  AccentOption('Orange', Color(0xFFF59E0B)),
  // White is an accent choice too (player accent follows the picker,
  // and white-on-dark is a valid player look).
  AccentOption('White', Colors.white),
];

/// Subtitle color choices for the player settings preview.
const List<Color> kSubtitleColors = <Color>[
  Colors.white,
  Color(0xFFFFD60A),
  Color(0xFF2F7CF6),
  Color(0xFF34C759),
  Color(0xFFEC5A9E),
];

const List<String> kSubtitleColorNames = <String>[
  'White',
  'Yellow',
  'Blue',
  'Green',
  'Pink',
];
