import 'dart:async';

import 'package:flutter/material.dart';

import '../models.dart';
import '../services/torrent_matching.dart';
import '../services/torrent_search.dart';
import '../services/torrent_service.dart';
import '../theme.dart';

/// "Torrent Stream" tab content on the Detail screen (0.2.36 as a
/// section below episodes; 0.2.37 moved into its own tab) —
/// separate from the server picker / Sources list. P2P only, no
/// debrid. Each row offers Play (stream while downloading) and
/// Download (keep the file, Downloads tab).
///
/// - Series: results for one episode (stepper to change it; default =
///   the episode PLAY would open). Movies: title-only search, no
///   episode number, no stepper.
/// - Every row shows: source + title + quality badge + seeder count
///   + size. 2160p ("4K") sorts first — the user wants movies in 4K.
/// - 0-seeder torrents hide behind a "Show dead torrents" toggle
///   (default off); a 0-seeder result is never auto-selected.
/// - No-results / source-down shows an honest message + Retry, never
///   a fake stream.
/// - Tapping a row starts streaming in the full player (via
///   [onPlayTorrent]); a running session shows its progress +
///   pause/resume here, and a partial download shows "Resume • n%".
/// - Removing a download deletes its partial files ([onRemove]).
class TorrentSection extends StatefulWidget {
  const TorrentSection({
    super.key,
    required this.anime,
    required this.initialEpisode,
    required this.search,
    required this.torrents,
    required this.onPlayTorrent,
    this.onDownloadTorrent,
  });

  final Anime anime;
  final int initialEpisode;
  final TorrentSearchService search;
  final TorrentService torrents;

  /// Start streaming [result] for [episode] (`null` for movies) in
  /// the full player. The section itself never opens the player.
  final Future<void> Function(TorrentResult result, int? episode) onPlayTorrent;

  /// Download [result] to keep (Downloads tab). Null hides the
  /// per-row download button.
  final Future<void> Function(TorrentResult result, int? episode)?
  onDownloadTorrent;

  @override
  State<TorrentSection> createState() => _TorrentSectionState();
}

class _TorrentSectionState extends State<TorrentSection> {
  late int _episode;
  bool get _isMovie => widget.anime.isMovie;

  List<TorrentResult> _results = <TorrentResult>[];
  List<String> _errors = <String>[];
  bool _loading = false;
  bool _showDead = false;
  bool _showAll = false;

  /// infoHash -> partial download on disk (for "Resume • n%").
  Map<String, TorrentPartial> _partials = <String, TorrentPartial>{};

  /// Guards stale search responses (episode changed mid-search).
  int _searchGen = 0;

  @override
  void initState() {
    super.initState();
    _episode = widget.initialEpisode;
    unawaited(_search());
  }

  @override
  void didUpdateWidget(TorrentSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.anime.id != widget.anime.id) {
      _episode = widget.initialEpisode;
      unawaited(_search());
    }
  }

  List<String> get _titles {
    final List<String> titles = <String>[widget.anime.title];
    final String? romaji = widget.anime.romajiTitle;
    if (romaji != null && romaji.isNotEmpty && romaji != widget.anime.title) {
      titles.add(romaji);
    }
    return titles;
  }

  Future<void> _search() async {
    final int gen = ++_searchGen;
    setState(() {
      _loading = true;
      _errors = <String>[];
    });
    final TorrentSearchOutcome outcome;
    if (_isMovie) {
      outcome = await widget.search.searchMovie(
        titles: _titles,
        year: widget.anime.year > 0 ? widget.anime.year : null,
        includeDead: _showDead,
      );
    } else {
      outcome = await widget.search.searchEpisode(
        titles: _titles,
        episode: _episode,
        season: widget.anime.seasonNumber,
        includeDead: _showDead,
      );
    }
    if (!mounted || gen != _searchGen) return;
    final Map<String, TorrentPartial> partials = <String, TorrentPartial>{};
    for (final TorrentResult r in outcome.results) {
      final TorrentPartial? p = await widget.torrents.partialFor(r.infoHash);
      if (p != null) partials[r.infoHash] = p;
    }
    if (!mounted || gen != _searchGen) return;
    setState(() {
      _results = outcome.results;
      _errors = outcome.errors;
      _partials = partials;
      _loading = false;
      _showAll = false;
    });
  }

  void _changeEpisode(int delta) {
    final int next = (_episode + delta).clamp(1, widget.anime.episodeCount);
    if (next == _episode) return;
    setState(() => _episode = next);
    unawaited(_search());
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color accent = Theme.of(context).colorScheme.primary;
    final Color primaryText = isDark
        ? AppTheme.textPrimaryDark
        : AppTheme.textPrimaryLight;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    final Color card = isDark ? AppTheme.cardDark : AppTheme.cardLight;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                'TORRENTS',
                style: TextStyle(
                  color: secondaryText,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.5,
                ),
              ),
              const Spacer(),
              if (!_isMovie) ...<Widget>[
                InkWell(
                  onTap: _episode > 1 ? () => _changeEpisode(-1) : null,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Icon(
                      Icons.chevron_left_rounded,
                      size: 20,
                      color: _episode > 1 ? primaryText : secondaryText,
                    ),
                  ),
                ),
                Text(
                  'EP $_episode',
                  style: TextStyle(
                    color: primaryText,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                InkWell(
                  onTap: _episode < widget.anime.episodeCount
                      ? () => _changeEpisode(1)
                      : null,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: _episode < widget.anime.episodeCount
                          ? primaryText
                          : secondaryText,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          // Active session (any episode): progress + pause/resume +
          // remove, so a download started from here stays visible
          // while it runs.
          ValueListenableBuilder<TorrentSession?>(
            valueListenable: widget.torrents.activeSession,
            builder:
                (BuildContext context, TorrentSession? session, Widget? _) {
                  if (session == null) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _ActiveSessionCard(
                      session: session,
                      cardColor: card,
                      primaryText: primaryText,
                      secondaryText: secondaryText,
                      accent: accent,
                      onPause: () => widget.torrents.pauseSession(),
                      onResume: () => widget.torrents.resumeSession(),
                      onRemove: () =>
                          widget.torrents.stopSession(deleteFiles: true),
                    ),
                  );
                },
          ),
          if (_loading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: accent,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      'Searching Nyaa + AnimeTosho…',
                      style: TextStyle(color: secondaryText, fontSize: 13),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            )
          else if (_results.isEmpty)
            _EmptyState(
              errors: _errors,
              isMovie: _isMovie,
              episode: _episode,
              onRetry: _search,
            )
          else ...<Widget>[
            ..._visibleResults.map(
              (TorrentResult r) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _TorrentRow(
                  result: r,
                  partial: _partials[r.infoHash],
                  isActive:
                      widget.torrents.activeSession.value?.result.infoHash ==
                      r.infoHash,
                  isDownloading:
                      widget.torrents.activeSession.value?.result.infoHash ==
                          r.infoHash &&
                      (widget.torrents.activeSession.value?.isDownload ??
                          false),
                  cardColor: card,
                  primaryText: primaryText,
                  secondaryText: secondaryText,
                  accent: accent,
                  onTap: () =>
                      widget.onPlayTorrent(r, _isMovie ? null : _episode),
                  onDownload: widget.onDownloadTorrent == null
                      ? null
                      : () => widget.onDownloadTorrent!(
                          r,
                          _isMovie ? null : _episode,
                        ),
                ),
              ),
            ),
            if (_results.length > 8)
              Center(
                child: TextButton(
                  onPressed: () => setState(() => _showAll = !_showAll),
                  child: Text(
                    _showAll
                        ? 'Show less'
                        : 'Show all ${_results.length} torrents',
                  ),
                ),
              ),
          ],
          // Dead-torrent toggle + source note.
          Row(
            children: <Widget>[
              Flexible(
                child: InkWell(
                  onTap: () {
                    setState(() => _showDead = !_showDead);
                    unawaited(_search());
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          _showDead
                              ? Icons.check_box_rounded
                              : Icons.check_box_outline_blank_rounded,
                          size: 18,
                          color: secondaryText,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'Show dead torrents (0 seeders)',
                            style: TextStyle(
                              color: secondaryText,
                              fontSize: 12,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Text(
                'P2P · no debrid',
                style: TextStyle(color: secondaryText, fontSize: 11),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<TorrentResult> get _visibleResults {
    if (_showAll || _results.length <= 8) return _results;
    return _results.sublist(0, 8);
  }
}

/// Honest empty state: no matches, or both sources down.
class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.errors,
    required this.isMovie,
    required this.episode,
    required this.onRetry,
  });

  final List<String> errors;
  final bool isMovie;
  final int episode;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    final String target = isMovie ? 'this movie' : 'episode $episode';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            errors.length >= 2
                ? 'Couldn\'t reach Nyaa or AnimeTosho — check your connection and retry.'
                : 'No torrents found for $target.',
            style: TextStyle(color: secondaryText, fontSize: 13),
          ),
          if (errors.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              errors.join(' · '),
              style: TextStyle(color: secondaryText, fontSize: 11),
            ),
          ],
          const SizedBox(height: 8),
          OutlinedButton(onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    );
  }
}

/// One torrent result row: source + title + quality badge + seeders
/// + size (+ flags / Batch / partial state). Solid dark card, current
/// style — no redesign.
class _TorrentRow extends StatelessWidget {
  const _TorrentRow({
    required this.result,
    required this.partial,
    required this.isActive,
    required this.isDownloading,
    required this.cardColor,
    required this.primaryText,
    required this.secondaryText,
    required this.accent,
    required this.onTap,
    required this.onDownload,
  });

  final TorrentResult result;
  final TorrentPartial? partial;
  final bool isActive;

  /// Active session is a kept download (Downloads tab), not just
  /// streaming.
  final bool isDownloading;
  final Color cardColor;
  final Color primaryText;
  final Color secondaryText;
  final Color accent;
  final VoidCallback onTap;

  /// Download-to-keep action; null hides the button.
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final List<String> badges = <String>[
      if (result.isBatch) 'Batch/Pack',
      ...result.flags.badges,
    ];
    final bool downloaded =
        partial != null && partial!.downloadedBytes >= partial!.fileSize;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // Quality badge: 4K in accent, the rest outlined.
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
              decoration: BoxDecoration(
                color: result.quality == TorrentQuality.q2160
                    ? accent
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
                border: result.quality == TorrentQuality.q2160
                    ? null
                    : Border.all(color: secondaryText),
              ),
              child: Text(
                result.qualityBadge,
                style: TextStyle(
                  color: result.quality == TorrentQuality.q2160
                      ? Colors.white
                      : primaryText,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    result.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: primaryText,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${result.source} · ${result.seeders} seeders · ${result.sizeLabel}',
                    style: TextStyle(color: secondaryText, fontSize: 12),
                  ),
                  if (badges.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      badges.join(' · '),
                      style: TextStyle(color: accent, fontSize: 11),
                    ),
                  ],
                  if (isActive)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        isDownloading
                            ? 'Downloading — progress above + Downloads tab'
                            : 'Streaming now — see progress above',
                        style: TextStyle(color: accent, fontSize: 11),
                      ),
                    )
                  else if (downloaded)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'Downloaded — tap to play offline',
                        style: TextStyle(color: accent, fontSize: 11),
                      ),
                    )
                  else if (partial != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'Resume • ${(partial!.fraction * 100).round()}% downloaded',
                        style: TextStyle(color: accent, fontSize: 11),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            // Play (tap row / play icon) + Download-to-keep button.
            Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  downloaded
                      ? Icons.play_circle_fill_rounded
                      : Icons.play_arrow_rounded,
                  color: accent,
                  size: 26,
                ),
                if (onDownload != null && !downloaded)
                  InkWell(
                    onTap: onDownload,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        isDownloading
                            ? Icons.downloading_rounded
                            : Icons.download_rounded,
                        color: isDownloading ? accent : secondaryText,
                        size: 22,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// The running session's card: progress bar + % + speed + peers +
/// pause/resume + remove (deletes the partial files).
class _ActiveSessionCard extends StatelessWidget {
  const _ActiveSessionCard({
    required this.session,
    required this.cardColor,
    required this.primaryText,
    required this.secondaryText,
    required this.accent,
    required this.onPause,
    required this.onResume,
    required this.onRemove,
  });

  final TorrentSession session;
  final Color cardColor;
  final Color primaryText;
  final Color secondaryText;
  final Color accent;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withValues(alpha: 0.4)),
      ),
      child: ValueListenableBuilder<TorrentProgress>(
        valueListenable: session.progress,
        builder: (BuildContext context, TorrentProgress p, Widget? _) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.download_rounded, size: 16, color: accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      p.complete
                          ? 'Downloaded — ${session.result.title}'
                          : p.paused
                          ? 'Paused — ${session.result.title}'
                          : 'Downloading — ${session.result.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: primaryText,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: p.complete ? null : (p.paused ? onResume : onPause),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        p.paused
                            ? Icons.play_arrow_rounded
                            : Icons.pause_rounded,
                        size: 20,
                        color: p.complete ? secondaryText : accent,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: () async {
                      final bool? remove = await showDialog<bool>(
                        context: context,
                        builder: (BuildContext context) => AlertDialog(
                          title: const Text('Remove download?'),
                          content: const Text(
                            'This deletes the partially downloaded '
                            'files. You can start the torrent again '
                            'later.',
                          ),
                          actions: <Widget>[
                            TextButton(
                              onPressed: () => Navigator.of(context).pop(false),
                              child: const Text('Cancel'),
                            ),
                            TextButton(
                              onPressed: () => Navigator.of(context).pop(true),
                              child: const Text('Remove'),
                            ),
                          ],
                        ),
                      );
                      if (remove == true) onRemove();
                    },
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.delete_outline_rounded,
                        size: 20,
                        color: secondaryText,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: p.fraction,
                  minHeight: 4,
                  backgroundColor: secondaryText.withValues(alpha: 0.25),
                  valueColor: AlwaysStoppedAnimation<Color>(accent),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                p.complete
                    ? '100% · ${session.result.sizeLabel}'
                    : '${p.percentLabel} · ${p.speedLabel} · '
                          '${p.peers} connected · ${p.peersFound} found',
                style: TextStyle(color: secondaryText, fontSize: 12),
              ),
            ],
          );
        },
      ),
    );
  }
}
