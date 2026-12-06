import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/poster_cache.dart';
import '../theme.dart';

/// A network image backed by the persistent [PosterCache] (2.4.1).
///
/// While the poster downloads it shows a shimmer sweep — never a
/// flat dead block — and a failed download is retried with backoff
/// for as long as the tile stays mounted. A tile that scrolls
/// off-screen is disposed by the grid builder, so scrolling back
/// in re-runs the load: retry on scroll-into-view, for free.
/// A cached file that turns out corrupt is invalidated and
/// re-downloaded instead of looping on the bad file.
class CachedPosterImage extends StatefulWidget {
  const CachedPosterImage({
    super.key,
    required this.url,
    this.fit = BoxFit.cover,
    this.cacheWidth,
    this.cache,
    this.showShimmer = true,
    this.retryDelays = const <Duration>[
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(seconds: 60),
    ],
  });

  final String url;
  final BoxFit fit;
  final int? cacheWidth;

  /// Test seam: defaults to [PosterCache.instance].
  final PosterCache? cache;

  /// False = show nothing while loading / on error (the caller
  /// paints its own fallback underneath, e.g. the episode-card
  /// poster behind a thumbnail).
  final bool showShimmer;

  /// Backoff between retries; the last value repeats. Tests pass
  /// short delays so a retry is observable without real waiting.
  final List<Duration> retryDelays;

  @override
  State<CachedPosterImage> createState() => _CachedPosterImageState();
}

class _CachedPosterImageState extends State<CachedPosterImage> {
  File? _file;
  int _attempt = 0;
  Timer? _retryTimer;

  PosterCache get _cache => widget.cache ?? PosterCache.instance;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(CachedPosterImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _file = null;
      _attempt = 0;
      _load();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    File? file;
    try {
      file = await _cache.getFile(widget.url);
    } catch (_) {
      // A cache failure is a missing poster, never a crashed tile.
      file = null;
    }
    if (!mounted) return;
    if (file != null) {
      setState(() => _file = file);
      return;
    }
    // Failed: retry with backoff while this tile is visible.
    final List<Duration> delays = widget.retryDelays;
    if (delays.isEmpty) return;
    final Duration delay =
        delays[_attempt < delays.length ? _attempt : delays.length - 1];
    _attempt++;
    _retryTimer = Timer(delay, () {
      if (mounted) _load();
    });
  }

  void _reloadAfterBadFile() {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await _cache.invalidate(widget.url);
      if (!mounted) return;
      setState(() => _file = null);
      _attempt = 0;
      _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final File? file = _file;
    if (file != null) {
      return Image.file(
        file,
        fit: widget.fit,
        cacheWidth: widget.cacheWidth,
        gaplessPlayback: true,
        frameBuilder:
            (
              BuildContext context,
              Widget child,
              int? frame,
              bool wasSynchronouslyLoaded,
            ) {
              if (wasSynchronouslyLoaded) return child;
              return AnimatedOpacity(
                opacity: frame == null ? 0 : 1,
                duration: AppMotion.enter,
                curve: AppMotion.enterCurve,
                child: child,
              );
            },
        errorBuilder:
            (BuildContext context, Object error, StackTrace? stackTrace) {
              _reloadAfterBadFile();
              return const SizedBox.shrink();
            },
      );
    }
    return widget.showShimmer
        ? const _PosterShimmer()
        : const SizedBox.shrink();
  }
}

/// Animated loading shimmer: a soft light band sweeping across the
/// tile, so a poster that is still downloading reads as "loading",
/// never as a dead flat block.
class _PosterShimmer extends StatefulWidget {
  const _PosterShimmer();

  @override
  State<_PosterShimmer> createState() => _PosterShimmerState();
}

class _PosterShimmerState extends State<_PosterShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? child) {
        final double t = _controller.value;
        return Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment(-1.4 + t * 2.8, -0.6),
              end: Alignment(0.0 + t * 2.8, 0.6),
              colors: <Color>[
                Colors.white.withValues(alpha: 0.0),
                Colors.white.withValues(alpha: 0.10),
                Colors.white.withValues(alpha: 0.0),
              ],
              stops: const <double>[0.35, 0.5, 0.65],
            ),
          ),
        );
      },
    );
  }
}
