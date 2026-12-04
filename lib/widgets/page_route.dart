import 'package:flutter/cupertino.dart';

/// App-wide push route: the standard iOS push (slide from right) via
/// CupertinoPageRoute, which ALSO gives the native left-edge swipe-back
/// gesture for free — interactive, follows the finger, cancels on
/// release — on every pushed screen (Detail, Player, Settings
/// sub-screens, Lock setup). The back arrow button stays as well.
/// (The old PageRouteBuilder slide+fade had no swipe-back at all.)
///
/// 0.2.39 motion polish: CupertinoPageRoute's default 500 ms push
/// feels heavy on a 120 Hz screen; 380 ms in / 320 ms out keeps the
/// native iOS curve and swipe-back, just snappier — in family with
/// AppMotion (260/200) scaled for full-screen travel.
class SmoothPageRoute<T> extends CupertinoPageRoute<T> {
  SmoothPageRoute({required super.builder});

  @override
  Duration get transitionDuration => const Duration(milliseconds: 380);

  @override
  Duration get reverseTransitionDuration =>
      const Duration(milliseconds: 320);
}
