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
/// debrid.
///
/// Flow (0.2.38, user request): series shows episode boxes
/// (EP 1, EP 2, … — same 5-column grid style as the Online tab);
/// tapping a box opens a bottom-sheet popup listing that
/// episode's torrent links with seeders; choosing one closes the
/// popup and starts streaming (connecting dialog in Detail).
/// Movies have no boxes — one torrent entry button opens the
/// same popup with the movie's torrents.
///
/// - Every row shows: source + title + quality badge + seeder count
///   + size, Play + Download buttons. 2160p ("4K") sorts first.
/// - 0-seeder torrents hide behind a "Show dead torrents" toggle
///   (default off); a 0-seeder result is never auto-selected.
/// - Sheet loading/empty states are honest, never a fake stream.
/// - A running session shows its progress + pause/resume on the
///   tab, and a partial download shows "Resume • n%" in the sheet.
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

  /// Default selected episode box (next unwatched, from Detail).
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

  /// Episode boxes per range page (same 100 as the Online grid).
  static const int kRangeSize = 100;
  late int _rangeStart;

  @override
  void initState() {
    super.initState();
    _episode = widget.initialEpisode;
    _rangeStart = ((_episode - 1) ~/ kRangeSize) * kRangeSize + 1;
  }

  @override
  void didUpdateWidget(TorrentSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // New title, or same title switched season (Detail season
    // picker) — the episode boxes follow the season.
    if (oldWidget.anime.id != widget.anime.id ||
        oldWidget.anime.seasonNumber != widget.anime.seasonNumber) {
      _episode = widget.initialEpisode;
      _rangeStart = ((_episode - 1) ~/ kRangeSize) * kRangeSize + 1;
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

  /// Tap an episode box (or the movie entry): select it and open
  /// the torrent-links popup for it.
  Future<void> _openSheet(int? episode) async {
    if (episode != null) setState(() => _episode = episode);
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? AppTheme.cardDark : AppTheme.cardLight,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext context) => _TorrentSheet(
        anime: widget.anime,
        episode: episode,
        titles: _titles,
        search: widget.search,
        torrents: widget.torrents,
        onPlayTorrent: widget.onPlayTorrent,
        onDownloadTorrent: widget.onDownloadTorrent,
      ),
    );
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
          // Active session: progress + pause/resume + remove, so a
          // download started from the popup stays visible here.
          ValueListenableBuilder<TorrentSession?>(
            valueListenable: widget.torrents.activeSession,
            builder:
                (BuildContext context, TorrentSession? session, Widget? _) {
                  if (session == null) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 16),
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
          if (_isMovie)
            _movieEntry(card, primaryText, secondaryText, accent)
          else if (widget.anime.episodeCount > 0)
            _episodeBoxes(card, primaryText, secondaryText, accent),
        ],
      ),
    );
  }

  /// Movies: no episode boxes — one entry that opens the popup.
  Widget _movieEntry(
    Color card,
    Color primaryText,
    Color secondaryText,
    Color accent,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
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
        const SizedBox(height: 10),
        InkWell(
          onTap: () => unawaited(_openSheet(null)),
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: card,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.play_circle_fill_rounded, color: accent, size: 28),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'Find torrent links',
                        style: TextStyle(
                          color: primaryText,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Seeders ke saath links dikhenge — choose karke play karo',
                        style: TextStyle(color: secondaryText, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right_rounded, color: secondaryText),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Episode boxes (0.2.38): 5-column grid, same cell style as the
  /// Online tab's number grid; the selected episode is filled
  /// accent. Long series page by 100 with range chips, like Online.
  /// Tapping a box opens the torrent-links popup for that episode.
  Widget _episodeBoxes(
    Color card,
    Color primaryText,
    Color secondaryText,
    Color accent,
  ) {
    final int total = widget.anime.episodeCount;
    final int end = (_rangeStart + kRangeSize - 1).clamp(1, total);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: <Widget>[
            Text(
              'EPISODES',
              style: TextStyle(
                color: secondaryText,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
            Text(
              '$total Episodes',
              style: TextStyle(
                color: accent,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          'Episode pe tap karo — torrent links popup mein dikhenge',
          style: TextStyle(color: secondaryText, fontSize: 12),
        ),
        if (total > kRangeSize) ...<Widget>[
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: <Widget>[
                for (int s = 1; s <= total; s += kRangeSize)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: InkWell(
                      onTap: () => setState(() => _rangeStart = s),
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: s == _rangeStart ? accent : card,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '${s.toString().padLeft(3, '0')}-'
                          '${(s + kRangeSize - 1).clamp(1, total).toString().padLeft(3, '0')}',
                          style: TextStyle(
                            color: s == _rangeStart
                                ? AppTheme.onAccent(accent)
                                : primaryText,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 5,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 1.6,
          ),
          itemCount: end - _rangeStart + 1,
          itemBuilder: (BuildContext context, int i) {
            final int ep = _rangeStart + i;
            final bool selected = ep == _episode;
            return InkWell(
              onTap: () => unawaited(_openSheet(ep)),
              borderRadius: BorderRadius.circular(8),
              child: Container(
                decoration: BoxDecoration(
                  color: selected ? accent : card,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Center(
                  child: Text(
                    'EP $ep',
                    style: TextStyle(
                      color: selected ? AppTheme.onAccent(accent) : primaryText,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// The torrent-links popup (0.2.38): searches on open, honest
/// loading/empty states, rows with seeders; choosing Play or
/// Download closes the popup first, then Detail's connecting
/// dialog takes over.
class _TorrentSheet extends StatefulWidget {
  const _TorrentSheet({
    required this.anime,
    required this.episode,
    required this.titles,
    required this.search,
    required this.torrents,
    required this.onPlayTorrent,
    this.onDownloadTorrent,
  });

  final Anime anime;

  /// Null for movies.
  final int? episode;
  final List<String> titles;
  final TorrentSearchService search;
  final TorrentService torrents;
  final Future<void> Function(TorrentResult result, int? episode) onPlayTorrent;
  final Future<void> Function(TorrentResult result, int? episode)?
  onDownloadTorrent;

  @override
  State<_TorrentSheet> createState() => _TorrentSheetState();
}

class _TorrentSheetState extends State<_TorrentSheet> {
  List<TorrentResult> _results = <TorrentResult>[];
  List<String> _errors = <String>[];
  bool _loading = true;
  bool _showDead = false;
  bool _showAll = false;
  Map<String, TorrentPartial> _partials = <String, TorrentPartial>{};
  int _searchGen = 0;

  bool get _isMovie => widget.episode == null;

  @override
  void initState() {
    super.initState();
    unawaited(_search());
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
        titles: widget.titles,
        year: widget.anime.year > 0 ? widget.anime.year : null,
        includeDead: _showDead,
      );
    } else {
      outcome = await widget.search.searchEpisode(
        titles: widget.titles,
        episode: widget.episode!,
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

  List<TorrentResult> get _visibleResults {
    if (_showAll || _results.length <= 8) return _results;
    return _results.sublist(0, 8);
  }

  void _choose(TorrentResult result, {required bool download}) {
    Navigator.of(context).pop();
    if (download) {
      unawaited(widget.onDownloadTorrent!(result, widget.episode));
    } else {
      unawaited(widget.onPlayTorrent(result, widget.episode));
    }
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
    final Color rowCard = isDark ? AppTheme.cardDark2 : AppTheme.bgLight;
    final String title = _isMovie
        ? 'Torrent links'
        : 'EP ${widget.episode} · Torrent links';

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.8,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: secondaryText.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        color: primaryText,
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close_rounded, color: secondaryText),
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Flexible(
                child: _loading
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Row(
                          children: <Widget>[
                            SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: accent,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Flexible(
                              child: Text(
                                _isMovie
                                    ? 'Searching Nyaa + AnimeTosho…'
                                    : 'EP ${widget.episode} ke torrents '
                                          'dhoondh rahe hain…',
                                style: TextStyle(
                                  color: secondaryText,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    : _results.isEmpty
                    ? _SheetEmpty(
                        errors: _errors,
                        episode: widget.episode,
                        onRetry: _search,
                        onClose: () => Navigator.of(context).pop(),
                      )
                    : ListView(
                        shrinkWrap: true,
                        children: <Widget>[
                          ..._visibleResults.map(
                            (TorrentResult r) => Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: _TorrentRow(
                                result: r,
                                partial: _partials[r.infoHash],
                                isActive:
                                    widget
                                        .torrents
                                        .activeSession
                                        .value
                                        ?.result
                                        .infoHash ==
                                    r.infoHash,
                                isDownloading:
                                    widget
                                            .torrents
                                            .activeSession
                                            .value
                                            ?.result
                                            .infoHash ==
                                        r.infoHash &&
                                    (widget
                                            .torrents
                                            .activeSession
                                            .value
                                            ?.isDownload ??
                                        false),
                                cardColor: rowCard,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                accent: accent,
                                onTap: () => _choose(r, download: false),
                                onDownload: widget.onDownloadTorrent == null
                                    ? null
                                    : () => _choose(r, download: true),
                              ),
                            ),
                          ),
                          if (_results.length > 8)
                            Center(
                              child: TextButton(
                                onPressed: () =>
                                    setState(() => _showAll = !_showAll),
                                child: Text(
                                  _showAll
                                      ? 'Show less'
                                      : 'Show all ${_results.length} torrents',
                                ),
                              ),
                            ),
                        ],
                      ),
              ),
              const SizedBox(height: 8),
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
        ),
      ),
    );
  }
}

/// Honest popup empty state: no matches for this episode/movie,
/// or both sources down. Retry + Close, never a fake stream.
class _SheetEmpty extends StatelessWidget {
  const _SheetEmpty({
    required this.errors,
    required this.episode,
    required this.onRetry,
    required this.onClose,
  });

  final List<String> errors;

  /// Null for movies.
  final int? episode;
  final VoidCallback onRetry;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            errors.length >= 2
                ? 'Couldn\'t reach Nyaa or AnimeTosho — check your '
                      'connection and retry.'
                : episode == null
                ? 'Is movie ke liye torrent nahi mila.'
                : 'EP $episode ke liye torrent nahi mila.',
            style: TextStyle(color: secondaryText, fontSize: 13),
          ),
          if (errors.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              errors.join(' · '),
              style: TextStyle(color: secondaryText, fontSize: 11),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              OutlinedButton(onPressed: onRetry, child: const Text('Retry')),
              const SizedBox(width: 10),
              TextButton(onPressed: onClose, child: const Text('Close')),
            ],
          ),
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
                      ? AppTheme.onAccent(accent)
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
