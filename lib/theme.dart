import 'package:flutter/material.dart';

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

  /// Foreground (text/icon) that stays readable ON an accent
  /// background (0.2.38): dark on light accents (white, yellow,
  /// orange), white on dark accents. White accent made PLAY/tab/
  /// SUB labels invisible white-on-white (user screenshot).
  static Color onAccent(Color accent) =>
      accent.computeLuminance() > 0.35 ? textPrimaryLight : Colors.white;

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
      ),
      cardColor: cardDark,
      dividerColor: dividerDark,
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
        inactiveTrackColor: const Color(0xFF3A3A48),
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
          fontWeight: FontWeight.w700,
          decoration: TextDecoration.none,
        ),
        bodyMedium: TextStyle(
          color: textPrimaryDark,
          decoration: TextDecoration.none,
        ),
        bodySmall: TextStyle(
          color: textSecondaryDark,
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
      ),
      cardColor: cardLight,
      dividerColor: dividerLight,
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
        inactiveTrackColor: const Color(0xFFD5D5DE),
        thumbColor: Colors.white,
      ),
      // 0.2.10: same hardening as the dark theme (see above).
      textTheme: const TextTheme(
        titleLarge: TextStyle(
          color: textPrimaryLight,
          fontWeight: FontWeight.w700,
          decoration: TextDecoration.none,
        ),
        bodyMedium: TextStyle(
          color: textPrimaryLight,
          decoration: TextDecoration.none,
        ),
        bodySmall: TextStyle(
          color: textSecondaryLight,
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
