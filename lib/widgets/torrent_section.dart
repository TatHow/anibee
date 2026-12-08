import 'dart:async';

import 'motion.dart';
import 'polish.dart';

import 'package:flutter/material.dart';

import '../models.dart';
import '../services/anilist_service.dart' show SeasonInfo;
import '../services/torrent_matching.dart';
import '../services/torrent_search.dart';
import '../services/torrent_service.dart';
import '../settings_store.dart';
import '../theme.dart';
import 'premium_picker.dart';

/// "Torrent Stream" tab content on the Detail screen (0.2.36 as a
/// section below episodes; 0.2.37 moved into its own tab) —
/// separate from the server picker / Sources list. P2P only, no
/// debrid.
///
/// Flow (0.2.38, user request): series shows episode boxes in the
/// same 5-column grid style as the Online tab; tapping a box
/// opens a bottom-sheet popup listing that episode's torrent
/// links with seeders; choosing one closes the popup and starts
/// streaming (connecting dialog in Detail). Movies have no
/// boxes — one torrent entry button opens the same popup with
/// the movie's torrents.
///
/// Layout (0.2.39, user screenshots: "jesa online stream pe hein
/// wesa hi banao"): the series tab mirrors the Online Streaming
/// tab exactly — SEASON pills (same styles as Detail's Online
/// selector, only when there is more than one season), EPISODES
/// header + count, and for long anime (> 24 episodes, the same
/// threshold that makes Online default to its number grid) the
/// grid-controls row: range box (001-047, tap opens the range
/// picker sheet when there are multiple ranges) + "Find number"
/// field. The one Online control with no torrent equivalent is
/// the Sub/Dub dropdown — torrents have no sub/dub filter — so
/// the row is range box + Find only. Short anime gets no
/// controls row (Online shows cards there; the torrent flow
/// keeps plain-number grid cells as the popup tap target, never
/// cards). Grid cells are plain numbers ("1", "2", …) exactly
/// like Online's grid; the popup title keeps 'EP n · Torrent
/// links'.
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
    required this.store,
    required this.onPlayTorrent,
    this.onDownloadTorrent,
    this.seasons = const <SeasonInfo>[],
    this.selectingSeason = false,
    this.onSelectSeason,
  });

  final Anime anime;

  /// Default selected episode box (next unwatched, from Detail).
  final int initialEpisode;
  final TorrentSearchService search;
  final TorrentService torrents;

  /// Owns download progress/status (0.2.41): the live % row above
  /// "Find torrent links" reads the store's active downloads.
  final SettingsStore store;

  /// Start streaming [result] for [episode] (`null` for movies) in
  /// the full player. The section itself never opens the player.
  final Future<void> Function(TorrentResult result, int? episode) onPlayTorrent;

  /// Download [result] to keep (Downloads tab). Null hides the
  /// per-row download button.
  final Future<void> Function(TorrentResult result, int? episode)?
  onDownloadTorrent;

  /// Season chain from Detail (0.2.39): rendered as the same
  /// SEASON pills the Online tab shows, only when there is more
  /// than one season. Detail owns the switch — it swaps [anime]
  /// to that season's entry (seasonNumber set), so the popup
  /// searches that season + episode. Movies never show pills.
  final List<SeasonInfo> seasons;

  /// True while Detail is loading the tapped season (spinner
  /// beside the SEASON label, same as Online).
  final bool selectingSeason;

  /// Tap a season pill (Detail's `_selectSeason`).
  final Future<void> Function(SeasonInfo season)? onSelectSeason;

  @override
  State<TorrentSection> createState() => _TorrentSectionState();
}

class _TorrentSectionState extends State<TorrentSection> {
  late int _episode;
  bool get _isMovie => widget.anime.isMovie;

  /// Episode boxes per range page (same 100 as the Online grid).
  static const int kRangeSize = 100;

  /// Episode count above which Online defaults to its number
  /// grid + grid controls (EpisodeSection.kGridThreshold) — the
  /// same line decides whether the range box + Find row shows
  /// here.
  static const int kGridThreshold = 24;

  late int _rangeStart;
  final TextEditingController _findController = TextEditingController();

  int get _total => widget.anime.episodeCount;
  bool get _isLong => _total > kGridThreshold;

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
    // picker) — the episode boxes follow the season. (Detail also
    // keys this section by anime id, and a season entry's id is
    // 'anilist-<id>', so a season switch normally recreates this
    // state outright; this guard covers a same-id season swap.)
    if (oldWidget.anime.id != widget.anime.id ||
        oldWidget.anime.seasonNumber != widget.anime.seasonNumber) {
      _episode = widget.initialEpisode;
      _rangeStart = ((_episode - 1) ~/ kRangeSize) * kRangeSize + 1;
      _findController.clear();
    } else if (_rangeStart > _total) {
      // Episode count shrank under the current range (metadata
      // heal) — fall back to the first range, like Online.
      _rangeStart = 1;
    }
  }

  @override
  void dispose() {
    _findController.dispose();
    super.dispose();
  }

  List<String> get _titles {
    final List<String> titles = <String>[widget.anime.title];
    final String? romaji = widget.anime.romajiTitle;
    if (romaji != null && romaji.isNotEmpty && romaji != widget.anime.title) {
      titles.add(romaji);
    }
    // 2.4.4: AniList synonyms last (old-anime release names);
    // strict title matching keeps wrong anime out.
    for (final String synonym in widget.anime.synonyms) {
      if (!titles.contains(synonym)) titles.add(synonym);
    }
    return titles;
  }

  List<int> get _rangeStarts {
    final List<int> starts = <int>[];
    for (int s = 1; s <= _total; s += kRangeSize) {
      starts.add(s);
    }
    return starts;
  }

  String _rangeLabel(int start) {
    // Same zero guard as Online: `(start + 99).clamp(1, 0)` would
    // throw for an unreleased season.
    if (_total == 0) return '000-000';
    final int end = (start + kRangeSize - 1).clamp(1, _total);
    return '${start.toString().padLeft(3, '0')}'
        '-${end.toString().padLeft(3, '0')}';
  }

  /// "Find number" submit — same semantics as Online's
  /// `_findEpisode`: invalid input (not a number, < 1, past the
  /// end) is a no-op; a valid number jumps the range to it and
  /// selects it. It does NOT open the popup (Online's find only
  /// highlights; tapping the box opens the torrent links).
  void _findEpisode(String raw) {
    final int? n = int.tryParse(raw.trim());
    if (n == null || n < 1 || n > _total) return;
    setState(() {
      _rangeStart = ((n - 1) ~/ kRangeSize) * kRangeSize + 1;
      _episode = n;
    });
  }

  /// Range picker as a premium bottom sheet — the same sheet
  /// Online's range box opens, never an overlay dropdown.
  Future<void> _showRangeSheet() async {
    final int? picked = await showPremiumPicker<int>(
      context: context,
      title: 'Episode range',
      selected: _rangeStart,
      options: <PremiumPickerOption<int>>[
        for (final int s in _rangeStarts)
          PremiumPickerOption<int>(value: s, label: _rangeLabel(s)),
      ],
    );
    if (picked != null && mounted) setState(() => _rangeStart = picked);
  }

  /// Tap an episode box (or the movie entry): select it and open
  /// the torrent-links popup for it.
  Future<void> _openSheet(int? episode) async {
    if (episode != null) setState(() => _episode = episode);
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    await showModalBottomSheet<void>(
      context: context,
      sheetAnimationStyle: AppMotion.sheetStyle,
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
    final bool showSeasons = !_isMovie && widget.seasons.length > 1;

    // Active session: progress + pause/resume + remove, so a
    // download started from the popup stays visible here. It sits
    // above the mirrored Online layout; with no session running
    // the tab starts exactly where Online's season/episodes do.
    // 0.2.40: the card is SCOPED to this anime (+ episode/season
    // for series) — an active Black Clover download must never
    // show on the Your Name. page. The Downloads tab still shows
    // every download globally.
    return ValueListenableBuilder<TorrentSession?>(
      valueListenable: widget.torrents.activeSession,
      builder: (BuildContext context, TorrentSession? session, Widget? _) {
        final bool showCard =
            session != null &&
            session.belongsTo(
              widget.anime,
              episode: _isMovie ? null : _episode,
            );
        final double topPad = showCard ? 16 : 24;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (showCard)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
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
              ),
            // 0.2.41: live download % for this title (series) —
            // sits above the episode grid when a regular download
            // (or a session-less torrent partial) is active.
            if (!_isMovie)
              _TitleDownloadProgress(
                anime: widget.anime,
                store: widget.store,
                torrents: widget.torrents,
                padding: EdgeInsets.fromLTRB(16, showCard ? 12 : topPad, 16, 0),
                cardColor: card,
                primaryText: primaryText,
                secondaryText: secondaryText,
                accent: accent,
              ),
            if (_isMovie)
              Padding(
                padding: EdgeInsets.fromLTRB(16, topPad, 16, 0),
                child: _movieEntry(card, primaryText, secondaryText, accent),
              )
            else ...<Widget>[
              if (showSeasons)
                _seasonPills(
                  topPad: topPad,
                  card: card,
                  primaryText: primaryText,
                  secondaryText: secondaryText,
                  accent: accent,
                ),
              if (_total > 0)
                _episodeBoxes(
                  // With season pills above, the EPISODES header
                  // keeps Online's own 24 top padding (season
                  // block, then EpisodeSection header); without
                  // them it is the tab's first block.
                  headerTopPad: showSeasons ? 24 : topPad,
                  isDark: isDark,
                  card: card,
                  primaryText: primaryText,
                  secondaryText: secondaryText,
                  accent: accent,
                ),
            ],
          ],
        );
      },
    );
  }

  /// SEASON pills (0.2.39): exact copy of Detail's Online-tab
  /// selector styles — 'SEASON' label, selecting spinner, pills
  /// padding h14/v9 radius 10, selected accent + onAccent text,
  /// 13pt w800. Only rendered when seasons.length > 1 (same rule
  /// as Online).
  Widget _seasonPills({
    required double topPad,
    required Color card,
    required Color primaryText,
    required Color secondaryText,
    required Color accent,
  }) {
    return Padding(
      padding: EdgeInsets.fromLTRB(16, topPad, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                'SEASON',
                style: TextStyle(
                  color: secondaryText,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.5,
                ),
              ),
              if (widget.selectingSeason) ...<Widget>[
                const SizedBox(width: 8),
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: accent,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: <Widget>[
                for (int i = 0; i < widget.seasons.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: InkWell(
                      onTap: () {
                        final Future<void> Function(SeasonInfo)? select =
                            widget.onSelectSeason;
                        if (select != null) {
                          unawaited(select(widget.seasons[i]));
                        }
                      },
                      borderRadius: BorderRadius.circular(10),
                      child: AnimatedContainer(
                        duration: AppMotion.enter,
                        curve: AppMotion.enterCurve,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: widget.seasons[i].id == widget.anime.anilistId
                              ? accent
                              : card,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          'Season ${i + 1}',
                          style: TextStyle(
                            color:
                                widget.seasons[i].id == widget.anime.anilistId
                                ? AppTheme.onAccent(accent)
                                : primaryText,
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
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
        // 0.2.41: live download % — directly above the
        // "Find torrent links" entry, only while this title has
        // an active download the session card doesn't cover.
        _TitleDownloadProgress(
          anime: widget.anime,
          store: widget.store,
          torrents: widget.torrents,
          padding: const EdgeInsets.only(bottom: 10),
          cardColor: card,
          primaryText: primaryText,
          secondaryText: secondaryText,
          accent: accent,
        ),
        InkWell(
          onTap: () => unawaited(_openSheet(null)),
          borderRadius: BorderRadius.circular(14),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: card,
              borderRadius: BorderRadius.circular(14),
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
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: primaryText,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Links will show with seeders — choose one to play',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: secondaryText,
                          fontSize: 12,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: secondaryText,
                  size: 20,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Grid-controls row (0.2.39): Online's row minus the Sub/Dub
  /// dropdown (torrents have no sub/dub filter) — range box +
  /// "Find number" field, same styles/decoration as Online's
  /// `_buildGridControls`. Long anime only (> 24 episodes).
  Widget _gridControls({
    required bool isDark,
    required Color card,
    required Color primaryText,
    required Color secondaryText,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
      child: Row(
        children: <Widget>[
          _RangeBox(
            card: card,
            label: _rangeLabel(_rangeStart),
            hasMultiple: _rangeStarts.length > 1,
            primaryText: primaryText,
            secondaryText: secondaryText,
            onTap: _rangeStarts.length > 1 ? _showRangeSheet : null,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _findController,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.search,
              onSubmitted: _findEpisode,
              style: TextStyle(color: primaryText, fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Find number',
                hintStyle: TextStyle(color: secondaryText, fontSize: 13),
                filled: true,
                fillColor: card,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 11,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(
                    color: isDark ? AppTheme.trackDark : AppTheme.trackLight,
                  ),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(
                    color: isDark ? AppTheme.trackDark : AppTheme.trackLight,
                  ),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Episode boxes: EPISODES header + count (Online's header
  /// padding/styles), grid-controls row for long anime, then the
  /// 5-column plain-number grid — same cell style as Online's
  /// `_buildGrid`; the selected episode is filled accent with
  /// onAccent text. Tapping a box opens the torrent-links popup
  /// for that episode.
  Widget _episodeBoxes({
    required double headerTopPad,
    required bool isDark,
    required Color card,
    required Color primaryText,
    required Color secondaryText,
    required Color accent,
  }) {
    final int total = _total;
    final int end = (_rangeStart + kRangeSize - 1).clamp(1, total);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: EdgeInsets.fromLTRB(16, headerTopPad, 16, 8),
          child: Row(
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
        ),
        if (_isLong) ...<Widget>[
          _gridControls(
            isDark: isDark,
            card: card,
            primaryText: primaryText,
            secondaryText: secondaryText,
          ),
          // Online's sort/eye/grid-toggle row sits between its
          // controls and grid; those toggles have no torrent
          // equivalent, so only a small gap remains here.
          const SizedBox(height: 6),
        ],
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 16),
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
              child: AnimatedContainer(
                duration: AppMotion.enter,
                curve: AppMotion.enterCurve,
                decoration: BoxDecoration(
                  color: selected ? accent : card,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Center(
                  child: Text(
                    '$ep',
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

/// Range selector box: shows the current episode range (001-047).
/// Exact copy of Online's `_RangeBox` (episode_list.dart) —
/// tapping opens the range picker sheet; a single range renders
/// as a static label: no chevron, not tappable.
class _RangeBox extends StatelessWidget {
  const _RangeBox({
    required this.card,
    required this.label,
    required this.hasMultiple,
    required this.primaryText,
    required this.secondaryText,
    required this.onTap,
  });

  final Color card;
  final String label;
  final bool hasMultiple;
  final Color primaryText;
  final Color secondaryText;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
        decoration: BoxDecoration(
          color: card,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(label, style: TextStyle(color: primaryText, fontSize: 13)),
            if (hasMultiple) ...<Widget>[
              const SizedBox(width: 2),
              Icon(
                Icons.keyboard_arrow_down_rounded,
                color: secondaryText,
                size: 18,
              ),
            ],
          ],
        ),
      ),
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
  bool _allDown = false;
  bool _loading = true;
  bool _showDead = false;
  bool _showAll = false;
  Map<String, TorrentPartial> _partials = <String, TorrentPartial>{};
  int _searchGen = 0;

  /// 2.4.12: audio filter — null = the normal (any audio) search,
  /// otherwise the Mandarin / Cantonese dub search.
  ChineseDub? _dub;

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
    } else if (_dub != null) {
      outcome = await widget.search.searchChineseDub(
        titles: widget.titles,
        episode: widget.episode!,
        dub: _dub!,
        season: widget.anime.seasonNumber,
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
      _allDown = outcome.allSourcesFailed;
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
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const SheetHandle(),
              const SizedBox(height: 14),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: primaryText,
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.close_rounded,
                      color: secondaryText,
                      size: 22,
                    ),
                    constraints: const BoxConstraints(
                      minWidth: 40,
                      minHeight: 40,
                    ),
                    padding: EdgeInsets.zero,
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              if (!_isMovie) ...<Widget>[
                const SizedBox(height: 4),
                // 2.4.12: audio filter — Mandarin / Cantonese dubs
                // search Nyaa (all anime) + DMHY instead.
                Wrap(
                  spacing: 8,
                  children: <Widget>[
                    for (final (ChineseDub?, String) opt
                        in const <(ChineseDub?, String)>[
                          (null, 'Any audio'),
                          (ChineseDub.mandarin, 'Mandarin dub'),
                          (ChineseDub.cantonese, 'Cantonese dub'),
                        ])
                      ChoiceChip(
                        label: Text(opt.$2),
                        selected: _dub == opt.$1,
                        showCheckmark: false,
                        selectedColor: accent.withValues(alpha: 0.25),
                        labelStyle: TextStyle(
                          color: _dub == opt.$1 ? accent : secondaryText,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        visualDensity: VisualDensity.compact,
                        onSelected: (bool on) {
                          if (!on || _dub == opt.$1) return;
                          setState(() => _dub = opt.$1);
                          unawaited(_search());
                        },
                      ),
                  ],
                ),
              ],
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
                                    ? 'Searching Nyaa + AnimeTosho + AniDex…'
                                    : _dub == ChineseDub.mandarin
                                    ? 'Searching Mandarin dubs for '
                                          'EP ${widget.episode}…'
                                    : _dub == ChineseDub.cantonese
                                    ? 'Searching Cantonese dubs for '
                                          'EP ${widget.episode}…'
                                    : 'Searching torrents for '
                                          'EP ${widget.episode}…',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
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
                        allDown: _allDown,
                        episode: widget.episode,
                        onRetry: _search,
                        onClose: () => Navigator.of(context).pop(),
                      )
                    // Lazy builder: 'Show all' can mean dozens of
                    // rows — build only the visible ones.
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount:
                            _visibleResults.length +
                            (_results.length > 8 ? 1 : 0),
                        itemBuilder: (BuildContext context, int index) {
                          if (index == _visibleResults.length) {
                            return Center(
                              child: TextButton(
                                onPressed: () =>
                                    setState(() => _showAll = !_showAll),
                                child: Text(
                                  _showAll
                                      ? 'Show less'
                                      : 'Show all ${_results.length} torrents',
                                ),
                              ),
                            );
                          }
                          final TorrentResult r = _visibleResults[index];
                          return Padding(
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
                          );
                        },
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
                        padding: const EdgeInsets.symmetric(vertical: 8),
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
/// or all sources down. Retry + Close, never a fake stream.
class _SheetEmpty extends StatelessWidget {
  const _SheetEmpty({
    required this.errors,
    required this.allDown,
    required this.episode,
    required this.onRetry,
    required this.onClose,
  });

  final List<String> errors;

  /// True only when every source failed (0.2.41: two down out of
  /// three is a genuine no-match when the third answered).
  final bool allDown;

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
          Icon(Icons.cloud_off_rounded, size: 32, color: secondaryText),
          const SizedBox(height: 12),
          Text(
            allDown
                ? 'Couldn\'t reach Nyaa, AnimeTosho or AniDex — '
                      'check your connection and retry.'
                : episode == null
                ? 'No torrent found for this movie.'
                : 'No torrent found for EP $episode.',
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
                    // 2.4.10: swarm count, labelled as such — the
                    // connected count during download is a
                    // different (smaller) number (user: list pe
                    // 200 seeder, download pe 10-13).
                    result.seedersKnown
                        ? '${result.source} · ${result.seeders} seeders in swarm · '
                              '${result.leechers} leechers · ${result.sizeLabel}'
                        : '${result.source} · seeders unknown'
                              '${result.sizeBytes > 0 ? ' · ${result.sizeLabel}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: secondaryText, fontSize: 12),
                  ),
                  if (badges.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      badges.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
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
                      padding: const EdgeInsets.all(8),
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

/// One active download for a title (0.2.41).
class _TitleDownload {
  const _TitleDownload({
    required this.label,
    required this.fraction,
    required this.speedBps,
    required this.paused,
    this.seeders,
    this.leechers,
  });

  /// 'EP 7' for series, 'Movie' for movies.
  final String label;
  final double fraction;
  final double speedBps;
  final bool paused;

  /// Connected seeders/leechers for torrent downloads (2.4.10),
  /// shown next to the live speed.
  final int? seeders;
  final int? leechers;
}

/// Find an active download for [anime] in the store, if any.
/// Regular downloads are keyed `'<animeId>:<episode>'`; torrent
/// downloads are keyed `'torrent:<hash>'` with the anime id in their
/// record. The active torrent session is excluded — it already has
/// its own card above. Prefers a downloading entry over a paused
/// one; null when nothing is active (no placeholder is shown).
_TitleDownload? _findActiveTitleDownload({
  required Anime anime,
  required SettingsStore store,
  required TorrentService torrents,
}) {
  final String? activeKey = torrents.activeSession.value?.storeKey;
  _TitleDownload? best;
  void consider(String key, String label) {
    if (key == activeKey) return;
    final String status = store.downloadStatus[key] ?? '';
    if (status != 'downloading' && status != 'paused') return;
    final double fraction = store.downloadProgress[key] ?? 0;
    if (fraction >= 1.0) return;
    final bool paused = status == 'paused';
    if (best == null || (best!.paused && !paused)) {
      best = _TitleDownload(
        label: label,
        fraction: fraction,
        speedBps: store.downloadSpeedBps[key] ?? 0,
        paused: paused,
        seeders: store.downloadSeeders[key],
        leechers: store.downloadLeechers[key],
      );
    }
  }

  for (final MapEntry<String, double> e in store.downloadProgress.entries) {
    final String key = e.key;
    if (!key.startsWith('${anime.id}:')) continue;
    final String ep = key.substring(anime.id.length + 1);
    consider(key, anime.isMovie ? 'Movie' : 'EP $ep');
  }
  for (final MapEntry<String, Map<String, dynamic>> e
      in store.downloadRecords.entries) {
    final Map<String, dynamic> record = e.value;
    if (record['kind'] != 'torrent') continue;
    if (record['animeId'] != anime.id) continue;
    final int ep = (record['episode'] as num?)?.toInt() ?? 0;
    consider(e.key, anime.isMovie || ep <= 0 ? 'Movie' : 'EP $ep');
  }
  return best;
}

/// Live download % for this title (0.2.41): "Downloading — EP 7 ·
/// 42%" + a thin progress bar (+ speed when known), above the
/// "Find torrent links" entry (movies) / above the episode grid
/// (series). Shows only while a download is active; nothing when
/// idle. The row owns its store listener, so a progress tick
/// rebuilds only this row — never the episode grid below it.
class _TitleDownloadProgress extends StatelessWidget {
  const _TitleDownloadProgress({
    required this.anime,
    required this.store,
    required this.torrents,
    required this.padding,
    required this.cardColor,
    required this.primaryText,
    required this.secondaryText,
    required this.accent,
  });

  final Anime anime;
  final SettingsStore store;
  final TorrentService torrents;
  final EdgeInsetsGeometry padding;
  final Color cardColor;
  final Color primaryText;
  final Color secondaryText;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[store, torrents.activeSession]),
      builder: (BuildContext context, Widget? _) {
        final _TitleDownload? dl = _findActiveTitleDownload(
          anime: anime,
          store: store,
          torrents: torrents,
        );
        if (dl == null) return const SizedBox.shrink();
        final String title = dl.label == 'Movie'
            ? 'Downloading'
            : 'Downloading — ${dl.label}';
        final String sub = dl.paused
            ? 'Paused'
            : <String>[
                if (dl.seeders != null)
                  '${dl.seeders} seeders · ${dl.leechers ?? 0} leechers',
                dl.speedBps > 0
                    ? '${formatSize(dl.speedBps.round())}/s'
                    : 'Downloading…',
              ].join(' · ');
        return Padding(
          padding: padding,
          child: RepaintBoundary(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: accent.withValues(alpha: 0.4)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(Icons.download_rounded, size: 16, color: accent),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: primaryText,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Text(
                        '${(dl.fraction * 100).round()}%',
                        style: TextStyle(
                          color: accent,
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: TweenAnimationBuilder<double>(
                      tween: Tween<double>(end: dl.fraction.clamp(0.0, 1.0)),
                      duration: const Duration(milliseconds: 500),
                      curve: Curves.linear,
                      builder: (BuildContext context, double value, Widget? _) {
                        return LinearProgressIndicator(
                          value: value,
                          minHeight: 4,
                          backgroundColor:
                              Theme.of(context).brightness == Brightness.dark
                              ? AppTheme.trackDark
                              : AppTheme.trackLight,
                          valueColor: AlwaysStoppedAnimation<Color>(accent),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: secondaryText, fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
        );
      },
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
    // RepaintBoundary + progress-only ValueListenableBuilder: the
    // 500 ms progress poll repaints ONLY this card, never the
    // episode grid below it.
    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(14),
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
                      onTap: p.complete
                          ? null
                          : (p.paused ? onResume : onPause),
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.all(8),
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
                        final bool? remove = await showAppDialog<bool>(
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
                                onPressed: () =>
                                    Navigator.of(context).pop(false),
                                child: const Text('Cancel'),
                              ),
                              TextButton(
                                onPressed: () =>
                                    Navigator.of(context).pop(true),
                                child: const Text('Remove'),
                              ),
                            ],
                          ),
                        );
                        if (remove == true) onRemove();
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.all(8),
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
                  // Tween between 500 ms polls so the bar glides
                  // instead of stepping.
                  child: TweenAnimationBuilder<double>(
                    tween: Tween<double>(end: p.displayFraction),
                    duration: const Duration(milliseconds: 500),
                    curve: Curves.linear,
                    builder: (BuildContext context, double value, Widget? _) {
                      return LinearProgressIndicator(
                        value: value,
                        minHeight: 4,
                        backgroundColor:
                            Theme.of(context).brightness == Brightness.dark
                            ? AppTheme.trackDark
                            : AppTheme.trackLight,
                        valueColor: AlwaysStoppedAnimation<Color>(accent),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  p.complete
                      ? '100% · ${session.result.sizeLabel}'
                      : '${p.percentLabel} · '
                            '${p.seedersConnected} seeders · '
                            '${p.leechersConnected} leechers · '
                            '${p.speedLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: secondaryText, fontSize: 12),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
