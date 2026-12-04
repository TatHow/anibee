import 'package:flutter/material.dart';

import '../theme.dart';

/// Shared motion helpers (0.2.39 smoothness pass). Every entrance /
/// exit / press in the app draws from [AppMotion] so the whole
/// interface moves with one feel: 260 ms easeOutCubic in, 200 ms
/// easeInCubic out, 120 ms press feedback. No layout shift — press
/// feedback is a transform scale only, tap targets never move.

/// Press feedback: scales the child to 0.97 while pressed (transform
/// only — no layout change, hit area unchanged). Uses a [Listener]
/// so it never competes with the child's own tap / long-press /
/// scroll gestures; scrolling away or lifting restores scale.
class PressScale extends StatefulWidget {
  const PressScale({super.key, required this.child, this.scale = 0.97});

  final Widget child;
  final double scale;

  @override
  State<PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<PressScale> {
  bool _pressed = false;

  void _set(bool value) {
    if (_pressed != value && mounted) setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: _pressed ? widget.scale : 1.0,
        duration: AppMotion.press,
        curve: AppMotion.enterCurve,
        child: widget.child,
      ),
    );
  }
}

/// Content swap (tab body, season episodes, grid <-> cards): the
/// incoming content fades + rises 6 px with the app entrance curve
/// while the outgoing fades out faster. Key the child by identity
/// (tab index / season id / mode) so the switcher knows it changed.
/// [AnimatedSwitcher] keeps both children briefly — layouts are the
/// same size family, so no jump beyond the content's own height.
class FadeSwap extends StatelessWidget {
  const FadeSwap({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: AppMotion.enter,
      reverseDuration: AppMotion.exit,
      switchInCurve: AppMotion.enterCurve,
      switchOutCurve: AppMotion.exitCurve,
      transitionBuilder: (Widget child, Animation<double> animation) {
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.012),
              end: Offset.zero,
            ).animate(animation),
            child: child,
          ),
        );
      },
      // Top-aligned so a shorter incoming tab doesn't center-jump
      // while the taller outgoing one fades.
      layoutBuilder: (Widget? currentChild, List<Widget> previousChildren) {
        return Stack(
          alignment: Alignment.topCenter,
          children: <Widget>[...previousChildren, ?currentChild],
        );
      },
      child: child,
    );
  }
}

/// App dialog: same AlertDialog content as [showDialog], but the
/// appearance matches the motion language — fade + scale from 0.96
/// (260 ms easeOutCubic in, 200 ms easeInCubic out) instead of the
/// default Material zoom. Barrier, dismissibility and return value
/// behave exactly like [showDialog].
Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black54,
    transitionDuration: AppMotion.enter,
    pageBuilder: (
      BuildContext context,
      Animation<double> animation,
      Animation<double> secondaryAnimation,
    ) => builder(context),
    transitionBuilder:
        (
          BuildContext context,
          Animation<double> animation,
          Animation<double> secondaryAnimation,
          Widget child,
        ) {
          final CurvedAnimation curved = CurvedAnimation(
            parent: animation,
            curve: AppMotion.enterCurve,
            reverseCurve: AppMotion.exitCurve,
          );
          return FadeTransition(
            opacity: curved,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.96, end: 1.0).animate(curved),
              child: child,
            ),
          );
        },
  );
}
