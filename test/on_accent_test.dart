// 0.2.38: foreground on accent backgrounds adapts to luminance.
// User screenshot: white accent -> PLAY button, selected tab and
// SUB pill were blank white pills with invisible white text.
import 'package:anibee/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('light accents get dark foreground', () {
    expect(AppTheme.onAccent(Colors.white), AppTheme.textPrimaryLight);
    expect(
      AppTheme.onAccent(const Color(0xFFFFD60A)),
      AppTheme.textPrimaryLight,
    );
    expect(
      AppTheme.onAccent(const Color(0xFFF59E0B)),
      AppTheme.textPrimaryLight,
    );
  });

  test('dark accents keep white foreground', () {
    expect(AppTheme.onAccent(const Color(0xFF7C5CFF)), Colors.white);
    expect(AppTheme.onAccent(const Color(0xFF2F7CF6)), Colors.white);
    expect(AppTheme.onAccent(const Color(0xFFEC5A9E)), Colors.white);
    expect(AppTheme.onAccent(Colors.black), Colors.white);
  });

  test('theme onPrimary follows onAccent', () {
    expect(
      AppTheme.dark(Colors.white).colorScheme.onPrimary,
      AppTheme.textPrimaryLight,
    );
    expect(
      AppTheme.dark(const Color(0xFFEC5A9E)).colorScheme.onPrimary,
      Colors.white,
    );
  });
}
