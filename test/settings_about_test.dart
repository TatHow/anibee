import 'package:anibee/screens/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 0.2.32 Settings ABOUT section (Zeus About-card layout):
/// Developer / Discord / GitHub / Version rows in one dark
/// card. The `versionLabel` seam lets the test pass a label
/// without the PackageInfo platform channel. The links are NOT
/// tapped in tests (url_launcher platform channel unmocked).
void main() {
  testWidgets('About renders all four rows with the real version',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SettingsAboutSection(versionLabel: '0.2.32'),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('ABOUT'), findsOneWidget);
    expect(find.text('Developer'), findsOneWidget);
    expect(find.text('Toji'), findsOneWidget);
    expect(find.text('Discord'), findsOneWidget);
    expect(find.text('Join the AniBee server'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('github.com/sezkc16'), findsOneWidget);
    expect(find.text('Version'), findsOneWidget);
    expect(find.text('AniBee for iOS'), findsOneWidget);
    expect(find.text('0.2.32'), findsOneWidget);
    // No Zeus rows are copied — layout only.
    expect(find.textContaining('SkyStream'), findsNothing);
    expect(find.textContaining('Telegram'), findsNothing);
    expect(find.textContaining('Legion'), findsNothing);
  });

  testWidgets('About without a version still shows all rows',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SettingsAboutSection(versionLabel: '')),
      ),
    );
    await tester.pump();

    expect(find.text('Developer'), findsOneWidget);
    expect(find.text('Discord'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Version'), findsOneWidget);
    expect(find.text('AniBee for iOS'), findsOneWidget);
  });
}
