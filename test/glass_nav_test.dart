import 'package:anibee/widgets/glass_nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_bottom_nav/liquid_glass_bottom_nav.dart';

/// 0.2.13 Liquid Glass nav: 0.2.12 only copied the package's
/// blur/surface VALUES into a hand-rolled pill, so the phone saw
/// plain transparency ("transparent toh huwa lekin liquid glass
/// type nahi huwa"). The look comes from the package's shader
/// refraction, not values — so 'glass' now renders the REAL
/// `LiquidGlassNavBar` (same forked 0.0.14 package Zeus uses,
/// vendored at packages/liquid_glass_bottom_nav), and 'blurry'
/// keeps the old frosted BackdropFilter pill.
void main() {
  Future<void> pumpNav(
    WidgetTester tester, {
    required String navStyle,
    required bool isDark,
  }) async {
    // Phone-size surface (390x844): the shell Stack must be the
    // full phone screen or the 844-tall box gets clamped to the
    // default 800x600 test viewport and the bottom: 22 math breaks.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: isDark ? Brightness.dark : Brightness.light,
        ),
        home: Scaffold(
          body: GlassNavBar(
            currentIndex: 0,
            onTap: (_) {},
            accent: const Color(0xFF34C759),
            isDark: isDark,
            navStyle: navStyle,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('glass renders the real package bar, not a fake blur',
      (WidgetTester tester) async {
    await pumpNav(tester, navStyle: 'glass', isDark: true);
    // The package bar itself — shader refraction, not BackdropFilter.
    expect(find.byType(LiquidGlassNavBar), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
    final LiquidGlassNavBar bar =
        tester.widget<LiquidGlassNavBar>(find.byType(LiquidGlassNavBar));
    expect(bar.items.length, 5);
    expect(
      bar.items.map((LiquidGlassNavItem i) => i.label).toList(),
      <String>['Home', 'Search', 'Collection', 'Downloads', 'Settings'],
    );
    expect(bar.activeColor, const Color(0xFF34C759));
    expect(bar.selectedIndex, 0);
    expect(bar.insets, 0); // shell already insets 28 pt each side (0.2.37)
    expect(bar.borderRadius, GlassNavBar.pillRadius);
    // The thin white rim sits above the glass.
    expect(find.byType(IgnorePointer), findsWidgets);
  });

  testWidgets('glass on a light theme still uses the clear dark pill',
      (WidgetTester tester) async {
    await pumpNav(tester, navStyle: 'glass', isDark: false);
    expect(find.byType(LiquidGlassNavBar), findsOneWidget);
    // The bar is wrapped in a dark-brightness Theme (Zeus's
    // clearNavGlassFor) so the package paints its clear pill
    // instead of the milky light-mode one.
    final Iterable<Theme> themes = tester.widgetList<Theme>(
      find.ancestor(
        of: find.byType(LiquidGlassNavBar),
        matching: find.byType(Theme),
      ),
    );
    expect(
      themes.any((Theme t) => t.data.brightness == Brightness.dark),
      isTrue,
    );
  });

  testWidgets('blurry keeps the frosted BackdropFilter pill',
      (WidgetTester tester) async {
    await pumpNav(tester, navStyle: 'blurry', isDark: true);
    expect(find.byType(LiquidGlassNavBar), findsNothing);
    expect(find.byType(BackdropFilter), findsOneWidget);
    final Container container = tester.widget<Container>(
      find.descendant(
        of: find.byType(BackdropFilter),
        matching: find.byType(Container),
      ),
    );
    final BoxDecoration decoration = container.decoration as BoxDecoration;
    expect(decoration.color, GlassNavBar.blurrySurfaceDark);
    expect(GlassNavBar.blurryBlurSigma, 4.0);
  });

  /// 0.2.14 REGRESSION ("navigation hi gayeb?", user 2026-11-24
  /// 01:00): the 0.2.13 glass branch wrapped the package bar in a
  /// Stack whose children were ALL positioned (the bar's root
  /// `Positioned` + the rim's `Positioned.fill`), so the Stack sized
  /// to 0x0 and `Clip.hardEdge` clipped the whole nav away on the
  /// phone — the 0.2.13 tests only checked the bar was PRESENT,
  /// never its size. These tests pump the nav the way app_shell does
  /// (Stack + Positioned left:16 / right:16 / bottom:20) and assert
  /// REAL geometry — height, position, tappability — not presence.
  Future<void> pumpNavInShell(
    WidgetTester tester, {
    required String navStyle,
    required bool isDark,
    required ValueChanged<int> onTap,
    EdgeInsets padding = EdgeInsets.zero,
    bool shrunk = false,
  }) async {
    // Same phone-size surface as pumpNav — the shell Stack must be
    // the full 390x844 screen or the box clamps to the 800x600 test
    // viewport and the bottom: 22 math breaks.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: isDark ? Brightness.dark : Brightness.light,
        ),
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(padding: padding),
            child: SizedBox(
              width: 390,
              height: 844,
              child: Stack(
                children: <Widget>[
                  Positioned(
                    left: shrunk ? 72 : 28,
                    right: shrunk ? 72 : 28,
                    bottom: 22,
                    child: GlassNavBar(
                      currentIndex: 0,
                      onTap: onTap,
                      accent: const Color(0xFF34C759),
                      isDark: isDark,
                      navStyle: navStyle,
                      shrunk: shrunk,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('0.2.37: glass nav has real 56pt height in the shell',
      (WidgetTester tester) async {
    await pumpNavInShell(
      tester,
      navStyle: 'glass',
      isDark: true,
      onTap: (_) {},
    );
    final Rect rect = tester.getRect(find.byType(GlassNavBar));
    expect(rect.height, GlassNavBar.glassPillHeight); // 56, never 0
    expect(rect.width, 334); // 390 - 28 - 28 (0.2.37 smaller pill)
    // Bottom edge sits exactly at the shell's bottom: 22.
    expect(rect.bottom, 844 - 22);
  });

  testWidgets(
      '0.2.14: glass nav keeps its height with home-indicator padding',
      (WidgetTester tester) async {
    await pumpNavInShell(
      tester,
      navStyle: 'glass',
      isDark: true,
      onTap: (_) {},
      padding: const EdgeInsets.only(bottom: 34),
    );
    final Rect rect = tester.getRect(find.byType(GlassNavBar));
    expect(rect.height, GlassNavBar.glassPillHeight);
    expect(rect.bottom, 844 - 22);
  });

  testWidgets('0.2.14: glass nav items are tappable',
      (WidgetTester tester) async {
    int tapped = -1;
    await pumpNavInShell(
      tester,
      navStyle: 'glass',
      isDark: true,
      onTap: (int i) => tapped = i,
    );
    // Two 'Search' labels exist (base layer + package bar, same
    // spot) — tap the coordinate; the topmost (package bar) must
    // answer.
    await tester.tapAt(
      tester.getCenter(find.text('Search').first),
    );
    await tester.pump();
    expect(tapped, 1);
  });

  testWidgets('0.2.14: glass base layer is present under the package bar',
      (WidgetTester tester) async {
    await pumpNavInShell(
      tester,
      navStyle: 'glass',
      isDark: true,
      onTap: (_) {},
    );
    // The base pill (no BackdropFilter) is the fallback if the
    // package shader ever paints nothing — and it is what gives the
    // glass Stack its non-zero height.
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byType(LiquidGlassNavBar), findsOneWidget);
    // 0.2.16: exactly ONE 'Home' — the base layer is background-only
    // now, so the package bar is the only copy of the items (before,
    // the base pill rendered the same buttons and every icon + label
    // appeared twice on the phone — the "reflection").
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets('0.2.37: blurry nav keeps 56pt height and taps work',
      (WidgetTester tester) async {
    int tapped = -1;
    await pumpNavInShell(
      tester,
      navStyle: 'blurry',
      isDark: true,
      onTap: (int i) => tapped = i,
    );
    final Rect rect = tester.getRect(find.byType(GlassNavBar));
    expect(rect.height, 56);
    expect(rect.bottom, 844 - 22);
    expect(rect.width, 390 - 56); // 28pt insets each side
    await tester.tapAt(
      tester.getCenter(find.text('Downloads').first),
    );
    await tester.pump();
    expect(tapped, 3);
  });

  /// 0.2.15 OPAQUE PILL (user 2026-11-24 01:21, from his 0.2.14
  /// phone test: "navigation k andar k icon ka reflect naho"): the
  /// 0.2.14 glass pill's ~4% fill let the poster grid bleed through
  /// behind the nav icons (year/episodes text visible behind them).
  /// The pill surface is now FULLY OPAQUE in both styles — dark
  /// 0xFF181C20 / solid white light — so no scrolling content can
  /// show behind the icons. Geometry, tabs and tappability are
  /// unchanged (the 0.2.14 tests above still cover them).
  group('0.2.15 opaque pill — no content behind the icons', () {
    testWidgets('blurry dark pill surface is opaque',
        (WidgetTester tester) async {
      await pumpNav(tester, navStyle: 'blurry', isDark: true);
      expect(GlassNavBar.blurrySurfaceDark.a, 1.0);
      final Container container = tester.widget<Container>(
        find.descendant(
          of: find.byType(BackdropFilter),
          matching: find.byType(Container),
        ),
      );
      final Color? color = (container.decoration as BoxDecoration).color;
      expect(color, GlassNavBar.blurrySurfaceDark);
      expect(color!.a, 1.0);
    });

    testWidgets('blurry light pill surface is opaque',
        (WidgetTester tester) async {
      await pumpNav(tester, navStyle: 'blurry', isDark: false);
      final Container container = tester.widget<Container>(
        find.descendant(
          of: find.byType(BackdropFilter),
          matching: find.byType(Container),
        ),
      );
      final Color? color = (container.decoration as BoxDecoration).color;
      expect(color, Colors.white);
      expect(color!.a, 1.0);
    });

    testWidgets('glass dark base layer is opaque',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: true,
        onTap: (_) {},
      );
      // The base pill is the _buildPill Container whose fill is
      // blurrySurfaceDark — it sits behind the package bar's own
      // translucent fill and blocks everything behind it.
      final Iterable<Container> bases = tester.widgetList<Container>(
        find.byWidgetPredicate(
          (Widget w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color ==
                  GlassNavBar.blurrySurfaceDark,
        ),
      );
      expect(bases, isNotEmpty);
      for (final Container c in bases) {
        expect((c.decoration as BoxDecoration).color!.a, 1.0);
      }
    });

    testWidgets('glass light base layer is opaque',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: false,
        onTap: (_) {},
      );
      final Iterable<Container> bases = tester.widgetList<Container>(
        find.byWidgetPredicate(
          (Widget w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color == Colors.white,
        ),
      );
      expect(bases, isNotEmpty);
      for (final Container c in bases) {
        expect((c.decoration as BoxDecoration).color!.a, 1.0);
      }
    });
  });

  /// 0.2.16 SINGLE-RENDER NAV (user 2026-11-24 01:45, Downloads tab
  /// screenshot on 0.2.15: "navigation icon and letter reflection"):
  /// every nav icon + label showed a faint ghost copy above/below
  /// it. Root cause: `_buildLiquidGlass` stacked TWO copies of the
  /// same five items — the base pill's full Row of `_NavButton`s
  /// UNDER the package bar's own five items — slightly offset, the
  /// base copy showing through the package bar's translucent fill.
  /// The 0.2.15 opaque surface only blocked the poster bleed-through,
  /// not the base layer's own icons. Fix: the glass base layer is
  /// background-only (surface + border + sheen, no buttons); the
  /// package bar is the only item renderer. Headless rendering hides
  /// the offset, so these tests assert the single-copy structure,
  /// not pixels — the phone test is the proof.
  group('0.2.16 single-render nav — no ghost/reflection', () {
    const List<String> labels = <String>[
      'Home',
      'Search',
      'Collection',
      'Downloads',
      'Settings',
    ];

    testWidgets('glass renders each nav label exactly once',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: true,
        onTap: (_) {},
      );
      for (final String label in labels) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
    });

    testWidgets('glass dark base layer renders no buttons',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: true,
        onTap: (_) {},
      );
      // The base pill Container (opaque dark fill) must have no
      // child Row of buttons — otherwise its icons show through the
      // package bar as a ghost copy.
      final Iterable<Container> bases = tester.widgetList<Container>(
        find.byWidgetPredicate(
          (Widget w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color ==
                  GlassNavBar.blurrySurfaceDark,
        ),
      );
      expect(bases, isNotEmpty);
      for (final Container c in bases) {
        expect(c.child, isNull);
      }
    });

    testWidgets('glass light base layer renders no buttons',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: false,
        onTap: (_) {},
      );
      final Iterable<Container> bases = tester.widgetList<Container>(
        find.byWidgetPredicate(
          (Widget w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color == Colors.white,
        ),
      );
      expect(bases, isNotEmpty);
      for (final Container c in bases) {
        expect(c.child, isNull);
      }
    });

    testWidgets('blurry still renders each nav label exactly once',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'blurry',
        isDark: true,
        onTap: (_) {},
      );
      // Blurry keeps its own buttons (no package bar there) — but
      // still exactly one copy of each label.
      for (final String label in labels) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
    });
  });

  /// 0.2.38 SCROLL-SHRINK NAV (user reference video, design
  /// approved "nice"): expanded = wide pill, icons + labels,
  /// selected filled pink; shrunk (scrolling down) = compact
  /// centered pill, icons only, selected in a soft pink bubble.
  /// The shell animates insets 28 -> 72 and drives [GlassNavBar
  /// .shrunk] from scroll direction; height morphs 56 -> 48.
  group('0.2.38 scroll-shrink nav', () {
    test('navShrunkForScroll thresholds', () {
      // 0.2.39 (user video: "navigation start se hi chota nhi
      // hota neeche scroll pe"): shrink IMMEDIATELY when downward
      // scrolling begins — no 80px dead zone. Only a few px past
      // the top are ignored (bounce/jitter at pixels ~0).
      expect(
        navShrunkForScroll(
          current: false,
          direction: ScrollDirection.reverse,
          pixels: 20,
        ),
        isTrue,
      );
      expect(
        navShrunkForScroll(
          current: false,
          direction: ScrollDirection.reverse,
          pixels: 9,
        ),
        isTrue,
      );
      // Tiny reverse wiggle at the very top does not shrink.
      expect(
        navShrunkForScroll(
          current: false,
          direction: ScrollDirection.reverse,
          pixels: 0,
        ),
        isFalse,
      );
      expect(
        navShrunkForScroll(
          current: true,
          direction: ScrollDirection.reverse,
          pixels: 8,
        ),
        isFalse,
      );
      // Scrolling down deep in the page shrinks (unchanged).
      expect(
        navShrunkForScroll(
          current: false,
          direction: ScrollDirection.reverse,
          pixels: 200,
        ),
        isTrue,
      );
      // Scrolling up expands immediately, anywhere.
      expect(
        navShrunkForScroll(
          current: true,
          direction: ScrollDirection.forward,
          pixels: 200,
        ),
        isFalse,
      );
      expect(
        navShrunkForScroll(
          current: true,
          direction: ScrollDirection.forward,
          pixels: 20,
        ),
        isFalse,
      );
      // Near the top: always expanded, whatever the direction.
      expect(
        navShrunkForScroll(
          current: true,
          direction: ScrollDirection.idle,
          pixels: 8,
        ),
        isFalse,
      );
      // Idle keeps the current state (past the top guard).
      expect(
        navShrunkForScroll(
          current: true,
          direction: ScrollDirection.idle,
          pixels: 200,
        ),
        isTrue,
      );
      expect(
        navShrunkForScroll(
          current: false,
          direction: ScrollDirection.idle,
          pixels: 200,
        ),
        isFalse,
      );
    });

    testWidgets('blurry shrunk: icons only, 48pt, bubble, taps work',
        (WidgetTester tester) async {
      int tapped = -1;
      await pumpNavInShell(
        tester,
        navStyle: 'blurry',
        isDark: true,
        shrunk: true,
        onTap: (int i) => tapped = i,
      );
      await tester.pumpAndSettle();
      final Rect rect = tester.getRect(find.byType(GlassNavBar));
      expect(rect.height, GlassNavBar.shrunkPillHeight); // 48
      expect(rect.width, 390 - 144); // 72pt insets each side
      expect(rect.bottom, 844 - 22);
      // Labels are gone in the shrunk state.
      for (final String label in <String>[
        'Home',
        'Search',
        'Collection',
        'Downloads',
        'Settings',
      ]) {
        expect(find.text(label), findsNothing, reason: label);
      }
      // Soft pink bubble behind the selected icon.
      final Iterable<Container> bubbles = tester.widgetList<Container>(
        find.byWidgetPredicate(
          (Widget w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).color ==
                  const Color(0xFF34C759).withValues(alpha: 0.22),
        ),
      );
      expect(bubbles, isNotEmpty);
      // All tabs still tappable: tap the 4th cell (Downloads).
      await tester.tapAt(
        Offset(rect.left + rect.width * 3.5 / 5, rect.center.dy),
      );
      await tester.pump();
      expect(tapped, 3);
    });

    testWidgets('glass shrunk: labels off, 48pt bar, taps work',
        (WidgetTester tester) async {
      int tapped = -1;
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: true,
        shrunk: true,
        onTap: (int i) => tapped = i,
      );
      await tester.pumpAndSettle();
      final Rect rect = tester.getRect(find.byType(GlassNavBar));
      expect(rect.height, GlassNavBar.shrunkPillHeight);
      expect(rect.width, 390 - 144);
      final LiquidGlassNavBar bar =
          tester.widget<LiquidGlassNavBar>(find.byType(LiquidGlassNavBar));
      expect(bar.showLabels, isFalse);
      expect(bar.height, GlassNavBar.shrunkPillHeight);
      expect(bar.bubbleColor, isNotNull);
      expect(find.text('Home'), findsNothing);
      await tester.tapAt(
        Offset(rect.left + rect.width * 1.5 / 5, rect.center.dy),
      );
      await tester.pump();
      expect(tapped, 1);
    });

    testWidgets('glass expanded: labels on, 56pt bar',
        (WidgetTester tester) async {
      await pumpNavInShell(
        tester,
        navStyle: 'glass',
        isDark: true,
        onTap: (_) {},
      );
      await tester.pumpAndSettle();
      final LiquidGlassNavBar bar =
          tester.widget<LiquidGlassNavBar>(find.byType(LiquidGlassNavBar));
      expect(bar.showLabels, isTrue);
      expect(bar.height, GlassNavBar.glassPillHeight);
      expect(bar.bubbleColor, isNull);
      expect(find.text('Home'), findsOneWidget);
    });
  });
}
