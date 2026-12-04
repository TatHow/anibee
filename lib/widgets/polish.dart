import 'package:flutter/material.dart';

import '../theme.dart';

/// Shared visual-polish building blocks (0.2.39): one empty-state
/// treatment, one sheet drag handle, one poster-grid skeleton —
/// so every screen's "nothing here / still loading" moment looks
/// intentional and identical, instead of each screen inventing
/// its own plain centred text.

/// Empty state: soft icon in a tinted circle + title + one short
/// friendly line (+ optional CTA). Same sizes everywhere
/// (44 icon, 15/w800 title, 13 body at 1.5 line height — the
/// Collection empty state that already looked right).
class AppEmptyState extends StatelessWidget {
  const AppEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.body,
    this.action,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String? body;
  final Widget? action;

  /// Tighter vertical padding for in-section empties (Home genre
  /// grid) vs full-tab empties (Downloads, Search).
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color primaryText = isDark
        ? AppTheme.textPrimaryDark
        : AppTheme.textPrimaryLight;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: 32,
        vertical: compact ? 28 : 48,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              color: isDark ? AppTheme.cardDark : AppTheme.cardLight,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 32, color: secondaryText),
          ),
          const SizedBox(height: 16),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: primaryText,
              fontSize: 15,
              fontWeight: FontWeight.w800,
            ),
          ),
          if (body != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              body!,
              textAlign: TextAlign.center,
              style: TextStyle(color: secondaryText, fontSize: 13, height: 1.5),
            ),
          ],
          if (action != null) ...<Widget>[const SizedBox(height: 20), action!],
        ],
      ),
    );
  }
}

/// The one drag handle for every bottom sheet: 40x4, secondary
/// text at 35% (the old hardcoded 0xFF3A3A48 was near-invisible
/// on light sheets and a different grey on dark ones).
class SheetHandle extends StatelessWidget {
  const SheetHandle({super.key});

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    return Center(
      child: Container(
        width: 40,
        height: 4,
        decoration: BoxDecoration(
          color: secondaryText.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    );
  }
}

/// Placeholder block (skeleton). Fades in once on the AppMotion
/// entrance curve, then sits still — an endless pulse would keep
/// the frame scheduler (and widget tests' pumpAndSettle) busy
/// forever for a state that usually lasts <1 s.
class SkeletonBlock extends StatelessWidget {
  const SkeletonBlock({
    super.key,
    this.width,
    this.height,
    this.borderRadius = AppRadius.poster,
  });

  final double? width;
  final double? height;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Widget block = Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: isDark ? AppTheme.cardDark : AppTheme.cardLight,
        borderRadius: BorderRadius.circular(borderRadius),
      ),
    );
    if (MediaQuery.disableAnimationsOf(context)) return block;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.4, end: 1),
      duration: AppMotion.enter,
      curve: AppMotion.enterCurve,
      builder: (BuildContext context, double opacity, Widget? child) =>
          Opacity(opacity: opacity, child: child),
      child: block,
    );
  }
}

/// Poster-grid skeleton with EXACTLY the Search/Collection grid
/// geometry (3 cols, 16/12 spacing, 0.62 aspect, poster + title
/// line) so results landing cause zero layout shift.
class PosterGridSkeleton extends StatelessWidget {
  const PosterGridSkeleton({super.key, this.count = 6});

  final int count;

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 16,
        crossAxisSpacing: 12,
        childAspectRatio: 0.62,
      ),
      itemCount: count,
      itemBuilder: (BuildContext context, int index) {
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(child: SkeletonBlock(width: double.infinity)),
            SizedBox(height: 8),
            SkeletonBlock(width: 72, height: 12, borderRadius: 4),
          ],
        );
      },
    );
  }
}
