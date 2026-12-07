import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../models.dart';
import '../services/anilist_service.dart';
import '../settings_store.dart';
import '../theme.dart';
import '../widgets/poster.dart';
import '../widgets/polish.dart';
import '../widgets/premium_picker.dart';

/// Search: field + genre chips + poster grid.
///
/// M2: live AniList GraphQL search (debounced 400 ms) + the local
/// 39-title catalogue as instant fallback. Local results show
/// immediately on every keystroke; remote results merge in below
/// (deduped by title). When AniList is unreachable the local results
/// stay and a note says so — search never shows a dead empty state.
///
/// 2.4: suggestions appear ONLY while typing. 2.4.10: recent
/// searches are back on the empty-query state (user: "pehela
/// search liya huwa nahi dikhrha search section pe") — the 2.4
/// redesign dropped the section while the store kept recording
/// submitted searches, so the history existed but never showed.
class SearchScreen extends StatefulWidget {
  const SearchScreen({
    super.key,
    required this.onOpenAnime,
    required this.anilist,
    required this.store,
  });

  final ValueChanged<Anime> onOpenAnime;
  final AniListService anilist;

  /// Owns the recent-searches list (0.2.25).
  final SettingsStore store;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _controller = TextEditingController();
  String _query = '';
  String _genre = 'All';
  // 0.2.11 filters: genre (chips) + year / status / format (pickers).
  // They apply to the live AniList search; locally only genre + year
  // can filter (the bundled catalogue carries no airing status or
  // format field).
  int? _year;
  String _status = 'All';
  String _format = 'All';
  Timer? _debounce;
  List<Anime> _remote = <Anime>[];
  bool _searching = false;
  bool _remoteFailed = false;
  // 2.4 (approved design): the compact suggestions box shows
  // only the Top 3 until its footer is tapped; each Netflix row
  // shows its first 4 cards + a "+N aur" card until that is
  // tapped. A new query collapses everything back.
  bool _suggestionsExpanded = false;
  bool _seriesExpanded = false;
  bool _moviesExpanded = false;
  // 2.4.10: last rendered recent-searches snapshot, so store
  // notifies (download ticks etc.) only rebuild this screen
  // when the history actually changed.
  String _recentsSnapshot = '';

  @override
  void initState() {
    super.initState();
    _recentsSnapshot = widget.store.recentSearches.join('\n');
    widget.store.addListener(_onStoreChanged);
  }

  void _onStoreChanged() {
    final String snapshot = widget.store.recentSearches.join('\n');
    if (snapshot == _recentsSnapshot || !mounted) return;
    _recentsSnapshot = snapshot;
    setState(() {});
  }

  static const List<String> _genres = <String>[
    'All',
    'Action',
    'Romance',
    'Sci-Fi',
    'Fantasy',
    'Horror',
    'Adventure',
  ];

  static const List<String> _statuses = <String>[
    'All',
    'Airing',
    'Finished',
    'Not Yet Aired',
  ];

  static const List<String> _formats = <String>['All', 'TV', 'Movie'];

  bool get _filtersActive =>
      _genre != 'All' || _year != null || _status != 'All' || _format != 'All';

  String? get _statusFilter => switch (_status) {
    'Airing' => 'RELEASING',
    'Finished' => 'FINISHED',
    'Not Yet Aired' => 'NOT_YET_RELEASED',
    _ => null,
  };

  String? get _formatFilter => switch (_format) {
    'TV' => 'TV',
    'Movie' => 'MOVIE',
    _ => null,
  };

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    setState(() {
      _query = value;
      // A new query means new results — collapse the Top-3 box
      // and both rows back to their compact state.
      _suggestionsExpanded = false;
      _seriesExpanded = false;
      _moviesExpanded = false;
    });
    _debounce?.cancel();
    if (value.trim().length < 2) {
      setState(() {
        _remote = <Anime>[];
        _searching = false;
        _remoteFailed = false;
      });
      return;
    }
    setState(() => _searching = true);
    _debounce = Timer(
      const Duration(milliseconds: 400),
      () => unawaited(_runRemoteSearch()),
    );
  }

  /// Live AniList search with the current filters. Re-runs when a
  /// filter changes while a query is active.
  ///
  /// 0.2.12: uses [searchAnimeDetailed] so a dead AniList (network
  /// / rate limit) shows "Couldn't reach AniList" instead of a
  /// bare "No anime found" — the old swallowing search made a
  /// failed remote lookup indistinguishable from no results, which
  /// is why movies (local-catalogue has almost none) seemed to
  /// vanish from search whenever the remote call failed.
  Future<void> _runRemoteSearch() async {
    final String q = _controller.text.trim();
    if (q.length < 2) return;
    try {
      final ({List<Anime> results, bool lookupFailed}) r = await widget.anilist
          .searchAnimeDetailed(
            q,
            genre: _genre == 'All' ? null : _genre,
            year: _year,
            status: _statusFilter,
            format: _formatFilter,
          );
      if (!mounted || _controller.text.trim() != q) return;
      setState(() {
        _remote = r.results;
        _searching = false;
        _remoteFailed = r.lookupFailed;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _remoteFailed = true;
      });
    }
  }

  /// 0.2.17: clear (X) button — one tap clears the whole query
  /// and resets results to the empty/search-home state. Cancels
  /// any pending debounce + remote search first.
  void _clearQuery() {
    _debounce?.cancel();
    _controller.clear();
    setState(() {
      _query = '';
      _remote = <Anime>[];
      _searching = false;
      _remoteFailed = false;
      _suggestionsExpanded = false;
      _seriesExpanded = false;
      _moviesExpanded = false;
    });
  }

  /// 0.2.25: a SUBMITTED search (keyboard Search key) records
  /// the term in recent searches. Typing never records anything —
  /// the debounced live search is not a submission. Runs the
  /// remote search immediately instead of waiting for the
  /// debounce.
  void _submitSearch(String value) {
    final String term = value.trim();
    if (term.length < 2) return;
    unawaited(widget.store.addRecentSearch(term));
    _debounce?.cancel();
    setState(() => _searching = true);
    unawaited(_runRemoteSearch());
  }

  /// 0.2.41: tapping a suggestion opens the anime directly (same
  /// as tapping its poster card) and records the search when the
  /// user typed a query to get there.
  void _openSuggestion(Anime anime) {
    if (_query.trim().length >= 2) {
      unawaited(widget.store.addRecentSearch(_query.trim()));
    }
    widget.onOpenAnime(anime);
  }

  /// 2.4.10: tapping a recent search re-runs it — fills the
  /// field, shows results/suggestions for it, and records it
  /// again (moves it to the top of the history).
  void _runRecentSearch(String term) {
    _controller.value = TextEditingValue(
      text: term,
      selection: TextSelection.collapsed(offset: term.length),
    );
    _onQueryChanged(term);
    _submitSearch(term);
  }

  void _onFilterChanged() {
    if (_controller.text.trim().length >= 2) {
      setState(() => _searching = true);
      unawaited(_runRemoteSearch());
    } else {
      setState(() {});
    }
  }

  List<Anime> _localResults() {
    final String q = _query.toLowerCase();
    // 0.2.12: match the season-stripped query too — "Black Clover
    // S2" must find the local "Black Clover" entry (the raw
    // `contains` never matches a suffixed query).
    final String stripped = AniListService.stripSeasonSuffix(_query)
        .toLowerCase();
    return mockCatalogue().where((Anime a) {
      final String title = a.title.toLowerCase();
      final bool matchesQuery =
          _query.isEmpty ||
          title.contains(q) ||
          (stripped != q && title.contains(stripped)) ||
          a.genres.any((String g) => g.toLowerCase().contains(q));
      final bool matchesGenre = _genre == 'All' || a.genres.contains(_genre);
      final bool matchesYear = _year == null || a.year == _year;
      return matchesQuery && matchesGenre && matchesYear;
    }).toList();
  }

  List<Anime> _mergedResults(List<Anime> local) {
    if (_query.trim().length < 2) return local;
    final Set<String> seen = local
        .map((Anime a) => a.title.toLowerCase())
        .toSet();
    final List<Anime> merged = List<Anime>.of(local);
    for (final Anime a in _remote) {
      if (seen.add(a.title.toLowerCase())) merged.add(a);
    }
    return merged;
  }

  Future<void> _pickYear(BuildContext context) async {
    final int nowYear = DateTime.now().year;
    final int? picked = await showPremiumPicker<int>(
      context: context,
      title: 'Year',
      selected: _year ?? 0,
      options: <PremiumPickerOption<int>>[
        const PremiumPickerOption<int>(value: 0, label: 'All years'),
        for (int y = nowYear; y >= 2000; y--)
          PremiumPickerOption<int>(value: y, label: '$y'),
      ],
    );
    if (picked == null) return;
    setState(() => _year = picked == 0 ? null : picked);
    _onFilterChanged();
  }

  Future<void> _pickStatus(BuildContext context) async {
    final String? picked = await showPremiumPicker<String>(
      context: context,
      title: 'Status',
      selected: _status,
      options: <PremiumPickerOption<String>>[
        for (final String s in _statuses)
          PremiumPickerOption<String>(value: s, label: s),
      ],
    );
    if (picked == null) return;
    setState(() => _status = picked);
    _onFilterChanged();
  }

  Future<void> _pickFormat(BuildContext context) async {
    final String? picked = await showPremiumPicker<String>(
      context: context,
      title: 'Format',
      selected: _format,
      options: <PremiumPickerOption<String>>[
        for (final String f in _formats)
          PremiumPickerOption<String>(value: f, label: f),
      ],
    );
    if (picked == null) return;
    setState(() => _format = picked);
    _onFilterChanged();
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

    final List<Anime> results = _mergedResults(_localResults());
    // 0.2.41 sections: Series vs Movies by AniList format
    // (Anime.isMovie). Local catalogue entries are all series;
    // remote MOVIE-format results land in Movies.
    final List<Anime> series = results.where((Anime a) => !a.isMovie).toList();
    final List<Anime> movies = results.where((Anime a) => a.isMovie).toList();

    return ListView(
      scrollCacheExtent: const ScrollCacheExtent.pixels(900),
      padding: const EdgeInsets.only(bottom: 110),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 56, 16, 12),
          child: Text(
            'Search',
            style: TextStyle(
              color: primaryText,
              fontSize: 20,
              fontWeight: FontWeight.w900,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            controller: _controller,
            onChanged: _onQueryChanged,
            onSubmitted: _submitSearch,
            textInputAction: TextInputAction.search,
            style: TextStyle(color: primaryText),
            decoration: InputDecoration(
              hintText: 'Search anime...',
              hintStyle: TextStyle(color: secondaryText),
              prefixIcon: Icon(
                Icons.search_rounded,
                color: secondaryText,
                size: 20,
              ),
              suffixIcon: _searching
                  ? Padding(
                      padding: const EdgeInsets.all(12),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: accent,
                        ),
                      ),
                    )
                  // 0.2.17: clear (X) button, only while the field
                  // is non-empty (the spinner owns the slot while
                  // a search is in flight).
                  : _query.isNotEmpty
                  ? IconButton(
                      tooltip: 'Clear search',
                      onPressed: _clearQuery,
                      icon: Icon(
                        Icons.clear_rounded,
                        color: secondaryText,
                        size: 20,
                      ),
                    )
                  : null,
              filled: true,
              fillColor: isDark ? AppTheme.cardDark : AppTheme.cardLight,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 14,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 40,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: _genres.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (BuildContext context, int index) {
              final String genre = _genres[index];
              final bool selected = genre == _genre;
              // Same pill as Home's genre chips (0.2.39 polish):
              // ChoiceChip's white selected label vanished on a
              // white accent and its checkmark made the pill jump
              // wider on select.
              return InkWell(
                onTap: () {
                  setState(() => _genre = genre);
                  _onFilterChanged();
                },
                borderRadius: BorderRadius.circular(20),
                child: AnimatedContainer(
                  duration: AppMotion.enter,
                  curve: AppMotion.enterCurve,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: selected
                        ? accent
                        : (isDark ? AppTheme.cardDark : AppTheme.cardLight),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    genre,
                    style: TextStyle(
                      color: selected
                          ? AppTheme.onAccent(accent)
                          : secondaryText,
                      fontSize: 13,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        // 0.2.11 filters: year / status / format pickers. Each opens
        // the premium picker; 'All' clears that filter.
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: <Widget>[
              _FilterButton(
                label: 'Year',
                value: _year == null ? 'All' : '$_year',
                active: _year != null,
                accent: accent,
                onTap: () => _pickYear(context),
              ),
              const SizedBox(width: 8),
              _FilterButton(
                label: 'Status',
                value: _status,
                active: _status != 'All',
                accent: accent,
                onTap: () => _pickStatus(context),
              ),
              const SizedBox(width: 8),
              _FilterButton(
                label: 'Format',
                value: _format,
                active: _format != 'All',
                accent: accent,
                onTap: () => _pickFormat(context),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        // 2.4.10: recent searches on the empty-query state
        // (restored — the 2.4 redesign dropped the section while
        // the store kept recording). Tap a term to re-run it,
        // X removes one, Clear all empties the history.
        if (_query.trim().isEmpty && widget.store.recentSearches.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Container(
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF13131B) : AppTheme.cardLight,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: isDark
                      ? const Color(0xFF22222C)
                      : const Color(0xFFE4E4DC),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(11, 0, 11, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 8, bottom: 2),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: <Widget>[
                        Text(
                          'RECENT SEARCHES',
                          style: TextStyle(
                            color: secondaryText,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.12,
                          ),
                        ),
                        InkWell(
                          onTap: () =>
                              unawaited(widget.store.clearRecentSearches()),
                          borderRadius: BorderRadius.circular(6),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 2,
                            ),
                            child: Text(
                              'Clear all',
                              style: TextStyle(
                                color: accent,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (final String term in widget.store.recentSearches)
                    InkWell(
                      key: ValueKey<String>('recent-$term'),
                      onTap: () => _runRecentSearch(term),
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 7),
                        child: Row(
                          children: <Widget>[
                            Icon(
                              Icons.history_rounded,
                              size: 18,
                              color: secondaryText,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                term,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: primaryText,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            InkWell(
                              onTap: () => unawaited(
                                widget.store.removeRecentSearch(term),
                              ),
                              borderRadius: BorderRadius.circular(8),
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 16,
                                  color: secondaryText,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        // 2.4 (approved design): compact suggestions box while
        // typing — Top 3 rows only, small thumbs, title on one
        // line, in a bordered box; the footer expands to all
        // suggestions. Tap a row to open it directly.
        if (_query.trim().length >= 2 && results.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Container(
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF13131B) : AppTheme.cardLight,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: isDark
                      ? const Color(0xFF22222C)
                      : const Color(0xFFE4E4DC),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(11, 0, 11, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 8, bottom: 2),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: <Widget>[
                        Text(
                          'SUGGESTIONS',
                          style: TextStyle(
                            color: secondaryText,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.12,
                          ),
                        ),
                        Text(
                          _suggestionsExpanded ? 'All' : 'Top 3',
                          style: TextStyle(
                            color: accent,
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                  for (final Anime anime
                      in _suggestionsExpanded ? results : results.take(3))
                    _SuggestionRow(
                      anime: anime,
                      onTap: () => _openSuggestion(anime),
                    ),
                  if (results.length > 3)
                    InkWell(
                      onTap: () => setState(
                        () => _suggestionsExpanded = !_suggestionsExpanded,
                      ),
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border(
                            top: BorderSide(
                              color: isDark
                                  ? const Color(0xFF20202A)
                                  : const Color(0xFFE4E4DC),
                            ),
                          ),
                        ),
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        alignment: Alignment.center,
                        child: Text(
                          _suggestionsExpanded
                              ? '↑ Show less'
                              : '+${results.length - 3} more suggestions — '
                                    'tap to view',
                          style: TextStyle(
                            color: accent,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        if (_query.isNotEmpty || _filtersActive)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text.rich(
              TextSpan(
                children: <InlineSpan>[
                  TextSpan(
                    text:
                        '${results.length} result${results.length == 1 ? '' : 's'}',
                    style: TextStyle(
                      color: primaryText,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  TextSpan(
                    text:
                        '${_query.isNotEmpty ? " for '$_query'" : ''}'
                        '${_searching ? ' • searching AniList…' : ''}',
                  ),
                ],
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: secondaryText, fontSize: 13),
            ),
          ),
        if (_remoteFailed && _query.trim().length >= 2)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'Couldn\'t reach AniList — showing local results.',
              style: TextStyle(color: secondaryText, fontSize: 12),
            ),
          ),
        // 2.4: the search diagnostic (AniList ok/failed, source,
        // counts) lives in AniListService.lastSearchDiagnostic
        // for logs/tests only — it is NEVER shown on screen.
        if (_searching && results.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: PosterGridSkeleton(),
          )
        else ...<Widget>[
          // 2.4 (approved design): Netflix-style horizontal poster
          // rows — Series upar, Movies neeche, each with its header
          // (label + green count pill + hint) and a divider. A
          // search with only one type shows only that section.
          if (series.isNotEmpty)
            _NetflixSection(
              title: 'Series',
              hint: 'Swipe →',
              items: series,
              expanded: _seriesExpanded,
              onToggleExpanded: () =>
                  setState(() => _seriesExpanded = !_seriesExpanded),
              onOpen: _openSuggestion,
            ),
          if (movies.isNotEmpty)
            _NetflixSection(
              title: 'Movies',
              hint: 'Movies only',
              items: movies,
              expanded: _moviesExpanded,
              onToggleExpanded: () =>
                  setState(() => _moviesExpanded = !_moviesExpanded),
              onOpen: _openSuggestion,
            ),
        ],
        if (results.isEmpty && !_searching)
          const AppEmptyState(
            icon: Icons.search_off_rounded,
            title: 'No anime found. Try another search.',
            body: 'Check the spelling, or clear the genre filter.',
          ),
      ],
    );
  }
}

/// One search-results section (2.4, approved design):
/// Netflix-style horizontal poster row — header (green square
/// bullet + uppercase label + green count pill + hint) + divider
/// with a green segment, then the posters side by side, swipe to
/// see more. Collapsed it shows the first 4 cards + a "+N aur"
/// card; tapping that expands the row to all items.
class _NetflixSection extends StatelessWidget {
  const _NetflixSection({
    required this.title,
    required this.hint,
    required this.items,
    required this.expanded,
    required this.onToggleExpanded,
    required this.onOpen,
  });

  final String title;
  final String hint;
  final List<Anime> items;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final ValueChanged<Anime> onOpen;

  /// Cards shown before the "+N aur" card (approved preview).
  static const int _collapsedCount = 4;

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
    final Color dividerColor = isDark
        ? const Color(0xFF262632)
        : const Color(0xFFE4E4DC);
    final List<Anime> visible = expanded
        ? items
        : items.take(_collapsedCount).toList();
    final int remaining = items.length - visible.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 0, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Row(
              children: <Widget>[
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: accent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  title.toUpperCase(),
                  style: TextStyle(
                    color: primaryText,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.16,
                  ),
                ),
                const SizedBox(width: 9),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: accent.withValues(alpha: 0.38)),
                  ),
                  child: Text(
                    '${items.length}',
                    key: ValueKey<String>('section-count-$title'),
                    style: TextStyle(
                      color: accent,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      height: 1,
                    ),
                  ),
                ),
                const Spacer(),
                Text(
                  hint,
                  style: TextStyle(
                    color: secondaryText,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Row(
              children: <Widget>[
                Container(width: 52, height: 1, color: accent),
                Expanded(child: Container(height: 1, color: dividerColor)),
              ],
            ),
          ),
          // Row height = card content (poster 162 + 7 gap + title
          // up to 2 lines + 3 gap + meta) + the ListView's own
          // 12 top / 8 bottom padding.
          SizedBox(
            height: 240,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(0, 12, 16, 8),
              itemCount: visible.length + (remaining > 0 ? 1 : 0),
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (BuildContext context, int index) {
                if (index < visible.length) {
                  final Anime anime = visible[index];
                  return _NetflixCard(anime: anime, onTap: () => onOpen(anime));
                }
                return _MoreCard(
                  remaining: remaining,
                  label: title.toLowerCase(),
                  onTap: onToggleExpanded,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// One Netflix-row poster card (2.4, approved design): 108 px
/// portrait poster (2:3) + title (max 2 lines, never cut with
/// "…") + year · rating below. Movies carry the green MOVIE
/// badge on the poster — a movie is never labelled TV.
class _NetflixCard extends StatelessWidget {
  const _NetflixCard({required this.anime, required this.onTap});

  final Anime anime;
  final VoidCallback onTap;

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
    final String meta = <String>[
      if (anime.year > 0) '${anime.year}',
      if (anime.rating > 0) '★ ${anime.rating.toStringAsFixed(1)}',
    ].join(' · ');
    return SizedBox(
      width: 108,
      child: GestureDetector(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 108,
              height: 162,
              child: Stack(
                children: <Widget>[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: PosterArt(
                      anime: anime,
                      borderRadius: 10,
                      showTitle: false,
                    ),
                  ),
                  if (anime.isMovie)
                    Positioned(
                      top: 6,
                      left: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: accent,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'MOVIE',
                          style: TextStyle(
                            color: AppTheme.onAccent(accent),
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.07,
                            height: 1,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 7),
            Text(
              anime.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: primaryText,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                height: 1.3,
              ),
            ),
            if (meta.isNotEmpty) ...<Widget>[
              const SizedBox(height: 3),
              Text(
                meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: secondaryText, fontSize: 11),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The "+N aur" tail card (2.4, approved design): a dashed card
/// at the end of a collapsed row — tap it to expand the row to
/// all items.
class _MoreCard extends StatelessWidget {
  const _MoreCard({
    required this.remaining,
    required this.label,
    required this.onTap,
  });

  final int remaining;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color accent = Theme.of(context).colorScheme.primary;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    return SizedBox(
      width: 108,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 108,
          height: 162,
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF12121A) : AppTheme.cardLight,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isDark ? const Color(0xFF33333F) : const Color(0xFFD8D8CE),
              width: 1.5,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Text(
                '+$remaining',
                style: TextStyle(
                  color: accent,
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'and $label',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: secondaryText,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One suggestion row (2.4, approved design): compact — 30×40
/// thumb + title on ONE line (ellipsis, never wrapped) +
/// year · type · rating. Lives inside the bordered suggestions
/// box, separated from the row above by a hairline. Tap opens
/// the anime directly. Live suggestions while typing only.
class _SuggestionRow extends StatelessWidget {
  const _SuggestionRow({required this.anime, required this.onTap});

  final Anime anime;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color primaryText = isDark
        ? AppTheme.textPrimaryDark
        : AppTheme.textPrimaryLight;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    final String meta = <String>[
      if (anime.year > 0) '${anime.year}',
      if (anime.isMovie) 'Movie' else 'TV',
      if (anime.rating > 0) '★ ${anime.rating.toStringAsFixed(1)}',
    ].join(' · ');
    return InkWell(
      key: ValueKey<String>('suggestion-${anime.id}'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: isDark ? const Color(0xFF20202A) : const Color(0xFFE4E4DC),
            ),
          ),
        ),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            SizedBox(
              width: 30,
              height: 40,
              child: PosterArt(anime: anime, borderRadius: 6, showTitle: false),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    anime.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: primaryText,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      height: 1.3,
                    ),
                  ),
                  if (meta.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 1),
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: secondaryText, fontSize: 11),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.north_west_rounded, color: secondaryText, size: 14),
          ],
        ),
      ),
    );
  }
}

/// One filter pill (0.2.11): "Year · 2024" — tap opens the picker.
/// Active filters (not 'All') carry the accent border.
class _FilterButton extends StatelessWidget {
  const _FilterButton({
    required this.label,
    required this.value,
    required this.active,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final String value;
  final bool active;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color card = isDark ? AppTheme.cardDark : AppTheme.cardLight;
    final Color primaryText = isDark
        ? AppTheme.textPrimaryDark
        : AppTheme.textPrimaryLight;
    final Color secondaryText = isDark
        ? AppTheme.textSecondaryDark
        : AppTheme.textSecondaryLight;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: AnimatedContainer(
          duration: AppMotion.enter,
          curve: AppMotion.enterCurve,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            color: card,
            borderRadius: BorderRadius.circular(10),
            border: active ? Border.all(color: accent, width: 1.5) : null,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '$label · $value',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: active ? accent : primaryText,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Icon(
                Icons.keyboard_arrow_down_rounded,
                color: secondaryText,
                size: 16,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
