import 'package:anibee/models.dart';
import 'package:anibee/player/trailer_player.dart';
import 'package:anibee/screens/full_player_screen.dart';
import 'package:anibee/settings_store.dart';
import 'package:anibee/widgets/settings_row.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 2.4 player dividers: the Subtitles panel rows (Font, Bold,
// Background, Outline, Position, Text opacity…) had no separators
// between them. The user pointed at the Settings screen — its rows
// are split by SettingsDivider — and asked for the same thin line
// after EVERY row in the player panels ("harek chij k baad").
// The panels now reuse the exact same SettingsDivider widget
// (same colour, thickness, insets) after every row.
//
// The row helpers (_panelTrackRow / _stepperRow / _dropdownRow /
// _toggleRow) emit the divider themselves, so every row built with
// them carries one; the one-off rows (Load subtitle file, Manual
// position, Delay) have one added at the call site.
//
// Harness copied from subtitle_panel_toggle_test.dart.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    MediaKit.ensureInitialized();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (MethodCall call) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.alexmercerind/media_kit_video'),
      (MethodCall call) async {
        if (call.method == 'VideoOutputManager.Create') {
          final Map<Object?, Object?> args =
              call.arguments as Map<Object?, Object?>;
          final int handle = int.parse(args['handle'] as String);
          await messenger.handlePlatformMessage(
            'com.alexmercerind/media_kit_video',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('VideoOutput.Resize', <String, Object>{
                'handle': handle,
                'rect': <String, Object>{
                  'left': 0.0,
                  'top': 0.0,
                  'width': 800.0,
                  'height': 600.0,
                },
                'id': 1,
              }),
            ),
            null,
          );
        }
        return null;
      },
    );
  });

  const Anime anime = Anime(
    id: 'divider-test',
    title: 'Divider Test Anime',
    rating: 4.0,
    year: 2024,
    episodeCount: 12,
    genres: <String>['Action'],
    synopsis: 'Test anime for the 2.4 panel divider fix.',
    gradient: <Color>[Color(0xFF3B2A6B), Color(0xFF120E24)],
  );

  Future<void> pumpPlayer(WidgetTester tester) async {
    final SettingsStore store = await SettingsStore.load();
    late TrailerPlayer trailer;
    await tester.runAsync(() async {
      trailer = TrailerPlayer();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: FullPlayerScreen(
          trailer: trailer,
          store: store,
          anime: anime,
          episodes: mockEpisodes(anime),
          initialEpisode: mockEpisodes(anime).first,
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> openPanel(WidgetTester tester, String tooltip) async {
    await tester.tap(find.byTooltip(tooltip));
    await tester.pump();
  }

  /// A row wrapper is a 2-child Column ending in a SettingsDivider
  /// (the row itself + the divider after it). Assert the row
  /// labelled [label] lives inside one — i.e. a divider really
  /// follows that exact row, not just somewhere in the panel.
  void expectDividerAfterRow(WidgetTester tester, String label) {
    final Finder wrappers = find.byWidgetPredicate(
      (Widget w) =>
          w is Column &&
          w.children.length == 2 &&
          w.children.last is SettingsDivider,
    );
    final Finder row = find.descendant(
      of: wrappers,
      matching: find.text(label),
    );
    expect(row, findsOneWidget, reason: 'no divider after "$label" row');
  }

  /// One-off rows (e.g. 'Load subtitle file') are direct children
  /// of the panel Column, not wrapped rows: assert the next sibling
  /// in that Column is a SettingsDivider.
  void expectDividerAfterOneOffRow(WidgetTester tester, String label) {
    bool found = false;
    for (final Column column in tester.widgetList<Column>(
      find.byType(Column),
    )) {
      final List<Widget> kids = column.children;
      for (int i = 0; i + 1 < kids.length; i++) {
        final Widget child = kids[i];
        if (child is ListTile &&
            child.title is Text &&
            (child.title as Text).data == label) {
          expect(
            kids[i + 1],
            isA<SettingsDivider>(),
            reason: 'no divider after "$label" row',
          );
          found = true;
        }
      }
    }
    expect(found, isTrue, reason: 'no one-off row for "$label"');
  }

  testWidgets('Subtitles panel: a divider follows every style row', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester);
    await openPanel(tester, 'Subtitles');

    // Style rows (the ones in the user's screenshot + the rest).
    for (final String label in <String>[
      'Text size',
      'Text colour',
      'Font',
      'Bold',
      'Background',
      'Outline',
      'Position',
      'Text opacity',
      'Encoding',
      'Auto-Adjust',
    ]) {
      expectDividerAfterRow(tester, label);
    }
    // Track rows + the one-off Load subtitle file row.
    expectDividerAfterRow(tester, 'Off');
    expectDividerAfterOneOffRow(tester, 'Load subtitle file');

    // 2.6.0 AI translation section: 3 source rows + Into + Show
    // original line too, each with its divider.
    for (final String label in <String>[
      'Don\'t translate',
      'From English subtitles',
      'From Japanese audio',
      'Show original line too',
    ]) {
      expectDividerAfterRow(tester, label);
    }

    // Full count with no stream loaded: 1 track row (Off) + Load
    // subtitle file + 10 style rows + Manual position + Delay (14),
    // + the AI section's 5 rows and the divider closing it (6).
    expect(find.byType(SettingsDivider), findsNWidgets(20));
  });

  testWidgets('Audio panel: a divider follows every track row', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester);
    await openPanel(tester, 'Audio');

    // No stream loaded: Auto + Off only.
    expectDividerAfterRow(tester, 'Auto');
    expectDividerAfterRow(tester, 'Off');
    expect(find.byType(SettingsDivider), findsNWidgets(2));
  });

  testWidgets('Quality panel: a divider follows every row', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester);
    await openPanel(tester, 'Quality');

    // No stream loaded: single Auto video-track row.
    expectDividerAfterRow(tester, 'Auto (single quality)');
    expect(find.byType(SettingsDivider), findsNWidgets(1));
  });

  testWidgets('Sleep panel: a divider follows every row', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester);
    await openPanel(tester, 'Sleep timer');

    for (final String label in <String>[
      'Off',
      'End of episode',
      'After 15 minutes',
      'After 30 minutes',
      'After 60 minutes',
    ]) {
      expectDividerAfterRow(tester, label);
    }
    expect(find.byType(SettingsDivider), findsNWidgets(5));
  });

  testWidgets('panel dividers are the Settings divider style', (
    WidgetTester tester,
  ) async {
    await pumpPlayer(tester);
    await openPanel(tester, 'Audio');

    // The exact Settings look: height 1, 16pt insets, the theme's
    // divider colour — the same widget the Settings screen uses,
    // not a hand-rolled Divider.
    final SettingsDivider divider =
        tester.widget<SettingsDivider>(find.byType(SettingsDivider).first);
    expect(divider, isA<SettingsDivider>());
    final Divider rendered = tester.widget<Divider>(
      find.descendant(
        of: find.byType(SettingsDivider).first,
        matching: find.byType(Divider),
      ),
    );
    expect(rendered.height, 1);
    expect(rendered.indent, 16);
    expect(rendered.endIndent, 16);
    expect(
      rendered.color,
      Theme.of(tester.element(find.byType(FullPlayerScreen))).dividerColor,
    );
  });
}
