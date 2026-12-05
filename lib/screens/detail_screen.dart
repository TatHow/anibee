import 'dart:async';

import '../widgets/motion.dart';
import '../widgets/polish.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:reicon_flutter/reicon_flutter.dart';

import '../models.dart';
import '../player/trailer_player.dart';
import '../services/anilist_service.dart';
import '../services/app_services.dart';
import '../services/kitsu_episodes.dart';
import '../services/miruro_resolver.dart';
import '../services/torrent_search.dart';
import '../services/torrent_service.dart';
import '../settings_store.dart';
import '../theme.dart';
import '../widgets/episode_list.dart';
import '../widgets/page_route.dart';
import '../widgets/poster.dart';
import '../widgets/premium_picker.dart';
import '../widgets/reicon_icon.dart';
import '../widgets/server_sheet.dart';
import '../widgets/top_notification.dart';
import '../widgets/torrent_section.dart';
import 'full_player_screen.dart';

/// Detail screen.
/// Layout: banner -> title -> My List -> synopsis -> server row
/// (Anilili-style dropdown + SUB/DUB + status) -> episodes. The banner
/// is the poster image only (0.2.5: the YouTube trailer embed failed
/// on the phone with Error 153, so trailers are gone entirely).
class DetailScreen extends StatefulWidget {
  const DetailScreen({
    super.key,
    required this.anime,
    required this.store,
    required this.services,
    this.autoPlay = false,
    this.player,
  });

  final Anime anime;
  final SettingsStore store;
  final AppServices services;

  /// Home "Watch Now" opens straight into the full player.
  final bool autoPlay;

  /// Player engine, injected by tests (constructed in runAsync —
  /// Player()'s initializer handshake stalls in the fake-time zone).
  /// Production passes null and Detail creates its own.
  final TrailerPlayer? player;

  @override
  State<DetailScreen> createState() => _DetailScreenState();
}

class _DetailScreenState extends State<DetailScreen> {
  late final TrailerPlayer _trailer;
  late List<Episode> _episodes;

  /// The anime shown on this screen. Starts as the opened anime;
  /// the season selector (0.2.8) swaps it for another season's entry
  /// (same title family, own episodes) via mediaById.
  late Anime _anime;

  String _subDub = 'Sub';
  bool _connecting = false;
  Timer? _connectTimer;

  /// Two-tab Detail layout (0.2.37, design approved by the user):
  /// 0 = Online Streaming (sources/seasons/episodes),
  /// 1 = Torrent Stream (Nyaa/AnimeTosho rows + session card).
  int _detailTab = 0;

  /// Season chain (0.2.8): AniList SEQUEL/PREQUEL relations. Empty =
  /// single season → no selector is shown.
  List<SeasonInfo> _seasons = <SeasonInfo>[];
  bool _selectingSeason = false;
  // 2.4: season load state — the pills used to appear only when
  // the chain landed, with nothing shown while loading and nothing
  // at all when the fetch failed (rate limit), so the page silently
  // showed a flat episode list and the pills came and went between
  // opens ("kavi dikhrha kavi nahi"). Now the section shows a
  // loading row while fetching and a retry row on failure.
  bool _seasonsLoading = false;
  bool _seasonsFailed = false;

  /// In-flight season-chain load (0.2.30): autoPlay waits for it
  /// so the season number is attached before resolving.
  Future<void>? _seasonsFuture;

  /// Debrid source selected in the server sheet ('torbox' |
  /// 'realdebrid'), or null for a normal Miruro/Anikoto server.
  String? _selectedDebrid;

  /// True while the player is open on a torrent stream (0.2.36):
  /// in-player episode switches then resolve through torrents,
  /// not the server chain. Cleared when the user picks another
  /// server in the player (which stops the torrent session) or
  /// when the player closes.
  bool _torrentMode = false;

  /// Bumped to invalidate an in-flight next-episode prefetch
  /// search (season change / leaving the page / new play).
  int _prefetchToken = 0;

  SettingsStore get _store => widget.store;
  AppServices get _services => widget.services;

  @override
  void initState() {
    super.initState();
    _anime = widget.anime;
    // 0.2.38 heal: titles saved before this build (from Search)
    // stored their list status but not their metadata, so
    // Collection could not render them. Re-remembering on Detail
    // open makes an already-saved title appear in Collection.
    if (_store.statusOf(_anime) != null) {
      unawaited(_store.upsertSyncedAnime(_anime));
    }
    _trailer = widget.player ?? TrailerPlayer();
    _episodes = mockEpisodes(_anime);
    unawaited(_loadDetails());
    _seasonsFuture = _loadSeasons();
    unawaited(_loadEpisodeThumbnails());
    unawaited(_loadEpisodeMetadata());
    if (widget.autoPlay) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        // 0.2.30: wait for the season chain so Continue Watching
        // resumes with the season number attached — without it the
        // title-based resolvers play S1. Bounded: a slow chain
        // must not stall playback.
        try {
          await _seasonsFuture?.timeout(const Duration(seconds: 8));
        } catch (_) {}
        if (mounted && _episodes.isNotEmpty) {
          // 0.2.40: Continue Watching remembers the source — a
          // torrent last-play resumes via torrent, not online.
          if (!await _resumeFromContinueWatching()) _openFullPlayer();
        }
      });
    }
  }

  /// 0.2.40: Continue Watching source memory (user: "continue
  /// watching se jau toh torrent last play hein toh torrent se hi
  /// chale"). When the stored entry says the last play was a
  /// torrent, resume through it: `_playTorrent` re-attaches to
  /// the running session, plays the local file when fully
  /// downloaded, or re-adds the torrent (partial pieces resume)
  /// and the player seeks to the saved position. Returns true
  /// when the torrent path took over; false (online entry,
  /// legacy entry, no identity) means the caller falls back to
  /// the normal online resolve. A torrent that fails now shows
  /// the usual error dialog, whose Retry plays online.
  Future<bool> _resumeFromContinueWatching() async {
    final WatchEntry? entry = _store.watchEntryFor(_anime);
    final TorrentResult? result = entry?.torrentResult();
    if (entry == null || result == null) return false;
    final Episode initial = _episodes.firstWhere(
      (Episode e) => e.number == entry.episode,
      orElse: () => _episodes.first,
    );
    await _playTorrent(result, initial.number);
    return true;
  }

  /// Fill in what the opener didn't know (0.2.13): airing titles
  /// opened from Home/Search often arrive with an empty synopsis
  /// and episodeCount 0 (AniList `episodes` is null while a series
  /// airs), so Detail showed a blank synopsis and the generic "No
  /// episodes available yet". Fetch the full media entry and merge
  /// the synopsis, the aired episode count (nextAiringEpisode.episode
  /// - 1, via [animeFromMedia]) and the upcoming EP + air date.
  /// Best-effort — failure leaves the opener's data as-is. Runs
  /// before the thumbnails load so the merged anime is the one the
  /// thumbnail identity guard sees.
  Future<void> _loadDetails() async {
    if (_anime.synopsis.isNotEmpty &&
        _anime.episodeCount > 0 &&
        _anime.nextEpisode != null) {
      return;
    }
    final int? anilistId =
        _anime.anilistId ?? await _services.anilist.resolveId(_anime.title);
    if (anilistId == null) return;
    // 2.4: best-effort means best-effort — mediaById throws on a
    // 429 / network failure (it uses _post, not _postSafe), and an
    // uncaught throw here used to surface as an async error on
    // every rate-limited Detail open. Swallow it: the opener's
    // data stays as-is.
    Anime? loaded;
    try {
      loaded = await _services.anilist.mediaById(anilistId);
    } catch (_) {
      return;
    }
    if (!mounted || loaded == null) return;
    final Anime full = loaded;
    final bool needsSynopsis =
        _anime.synopsis.isEmpty && full.synopsis.isNotEmpty;
    final bool needsEpisodes =
        _anime.episodeCount == 0 && full.episodeCount > 0;
    final bool needsAiring =
        _anime.nextEpisode == null && full.nextEpisode != null;
    if (!needsSynopsis && !needsEpisodes && !needsAiring) return;
    setState(() {
      _anime = _anime.copyWith(
        synopsis: needsSynopsis ? full.synopsis : null,
        episodeCount: needsEpisodes ? full.episodeCount : null,
        nextEpisode: needsAiring ? full.nextEpisode : null,
        nextEpisodeIn: needsAiring ? full.nextEpisodeIn : null,
        nextEpisodeAt: needsAiring ? full.nextEpisodeAt : null,
      );
      if (needsEpisodes) _episodes = mockEpisodes(_anime);
    });
    if (needsEpisodes) {
      unawaited(_loadEpisodeThumbnails());
      unawaited(_loadEpisodeMetadata());
    }
  }

  /// Fetch the season chain for this anime (one GraphQL query when
  /// there is no sequel/prequel — the walk stops at the first hop).
  /// 0.2.9: most catalogue titles have NO stored anilistId (My Hero
  /// Academia didn't — the 0.2.8 phone test showed no selector), so
  /// resolve by title first, exactly like the Miruro resolver does.
  /// Unresolvable = no selector, episode list as-is.
  ///
  /// 2.4: a FAILED fetch (null from [fetchSeasons] — rate limit /
  /// network, retried once per hop inside the walk) is NOT the same
  /// as a single-season anime: it sets [_seasonsFailed] so the UI
  /// offers a retry instead of silently showing the flat list.
  /// When the chain lands, the episode list is rebuilt from the
  /// current season's own episode count when it differs from the
  /// opener's count — catalogue/remote entries sometimes carry a
  /// merged franchise total (Demon Slayer opened on a flat 001-063
  /// list; S1 is 26), and the chain already knows the true count,
  /// so no extra query is needed. Thumbnails + Kitsu metadata are
  /// re-run after a rebuild, like [_selectSeason] does.
  Future<void> _loadSeasons() async {
    if (_seasonsLoading) return;
    setState(() {
      _seasonsLoading = true;
      _seasonsFailed = false;
    });
    int? anilistId = _anime.anilistId;
    anilistId ??= await _services.anilist.resolveId(_anime.title);
    if (anilistId == null) {
      if (!mounted) return;
      setState(() => _seasonsLoading = false);
      return;
    }
    // 2.4.5: progressive pills as the chain resolves + auto-retry
    // (resuming the partial walk) before ever showing the failed
    // row — MHA's 7-season walk died on rate limits and left a
    // flat 138-episode list.
    List<SeasonInfo>? seasons;
    for (int attempt = 0; attempt < 3; attempt++) {
      seasons = await _services.anilist.fetchSeasons(
        anilistId,
        onPartial: (List<SeasonInfo> partial) {
          if (!mounted || _seasons.length >= partial.length) return;
          setState(() => _seasons = partial);
        },
      );
      if (seasons != null || !mounted) break;
      if (attempt < 2) {
        await Future<void>.delayed(Duration(seconds: attempt == 0 ? 3 : 8));
        if (!mounted) return;
      }
    }
    if (!mounted) return;
    if (seasons == null) {
      // The walk failed (not "one season") — show the retry row.
      setState(() {
        _seasonsLoading = false;
        _seasonsFailed = true;
      });
      return;
    }
    final List<SeasonInfo> chain = seasons;
    if (chain.length > 1) {
      // 0.2.30: heal the season number for entries opened from
      // Search / Continue Watching, which never carried one —
      // without it the title-based resolvers play S1.
      final int? number = _anime.anilistId == null
          ? null
          : seasonNumberFor(_anime.anilistId!, chain);
      // The current season is the resolved id — NOT _anime.anilistId,
      // which is null for entries that resolved by title (the MHA
      // catalogue case); force-unwrapping it crashed _loadSeasons.
      final int currentId = anilistId;
      final SeasonInfo current = chain.firstWhere(
        (SeasonInfo s) => s.id == currentId,
        orElse: () => chain.first,
      );
      // The chain knows the current season's true episode count —
      // rebuild the flat list when the opener's count was a merged
      // franchise total (or otherwise stale).
      final bool rebuildEpisodes =
          current.episodes > 0 && current.episodes != _anime.episodeCount;
      setState(() {
        _seasons = chain;
        if (number != null && _anime.seasonNumber != number) {
          _anime = _anime.copyWith(seasonNumber: number);
        }
        if (rebuildEpisodes) {
          _anime = _anime.copyWith(episodeCount: current.episodes);
          _episodes = mockEpisodes(_anime);
        }
        _seasonsLoading = false;
      });
      if (rebuildEpisodes) {
        unawaited(_loadEpisodeThumbnails());
        unawaited(_loadEpisodeMetadata());
      }
    } else {
      setState(() => _seasonsLoading = false);
    }
  }

  /// Per-episode thumbnails from AniList `streamingEpisodes` (0.2.9):
  /// same id resolution as _loadSeasons. Best-effort — failure or
  /// no thumbnails = poster fallback per episode. The map is
  /// applied to _episodes once (cached in the episode list
  /// itself), so scrolling never re-fetches. The identity guard
  /// drops a stale response if the user switched seasons mid-fetch.
  Future<void> _loadEpisodeThumbnails() async {
    final Anime animeAtCall = _anime;
    final int? anilistId =
        _anime.anilistId ?? await _services.anilist.resolveId(_anime.title);
    if (anilistId == null) return;
    final Map<int, String> thumbs = await _services.anilist
        .fetchEpisodeThumbnails(anilistId, episodeCount: _anime.episodeCount);
    if (!mounted || thumbs.isEmpty) return;
    if (!identical(_anime, animeAtCall)) return;
    setState(() {
      _episodes = _episodes
          .map(
            (Episode ep) => thumbs.containsKey(ep.number)
                ? ep.copyWith(thumbnailUrl: thumbs[ep.number])
                : ep,
          )
          .toList();
    });
  }

  /// Real per-season episode metadata from Kitsu (0.2.31): the list
  /// was built from mockEpisodes, so every season showed the same
  /// fake titles/dates — the 0.2.30 phone test proved it (S5
  /// selected, count right at 25, cards all fake S1 data). Kitsu
  /// maps the selected season's AniList id to its own entry and
  /// returns real titles, synopses, air dates, thumbnails and
  /// lengths, merged onto the placeholder list by episode number.
  /// Best-effort — failure or no Kitsu entry = the neutral
  /// 'Episode N' placeholders stay. The id guard drops a stale
  /// response if the user switched seasons mid-fetch (same pattern
  /// as _loadEpisodeThumbnails, but by id rather than object
  /// identity — _loadSeasons rebuilds _anime with copyWith, which
  /// would fail an identity check).
  Future<void> _loadEpisodeMetadata() async {
    final int? anilistId =
        _anime.anilistId ?? await _services.anilist.resolveId(_anime.title);
    if (anilistId == null) return;
    final List<KitsuEpisodeMeta> metas = await _services.kitsuEpisodes
        .fetchForAnilistId(anilistId, episodeCount: _anime.episodeCount);
    if (!mounted || metas.isEmpty) return;
    if (_anime.anilistId != null && _anime.anilistId != anilistId) return;
    final Map<int, KitsuEpisodeMeta> byNumber = <int, KitsuEpisodeMeta>{
      for (final KitsuEpisodeMeta meta in metas) meta.number: meta,
    };
    setState(() {
      _episodes = _episodes.map((Episode ep) {
        final KitsuEpisodeMeta? meta = byNumber[ep.number];
        if (meta == null) return ep;
        return ep.copyWith(
          title: meta.title,
          synopsis: meta.synopsis,
          airDate: meta.airDate,
          duration: meta.durationString,
          thumbnailUrl: meta.thumbnailUrl,
        );
      }).toList();
    });
  }

  /// Switch the episode list to another season: load that season's
  /// own AniList entry and rebuild the episodes through the existing
  /// path (mockEpisodes + the same resolver). The banner, title,
  /// synopsis and rating follow the season's own entry.
  Future<void> _selectSeason(SeasonInfo season) async {
    if (_selectingSeason || season.id == _anime.anilistId) return;
    setState(() => _selectingSeason = true);
    final Anime? next = await _services.anilist.mediaById(season.id);
    if (!mounted) return;
    if (next == null) {
      setState(() => _selectingSeason = false);
      TopNotification.show(context, 'Season failed to load — try again.');
      return;
    }
    // 0.2.30: carry the chain position into the new entry — the
    // resolvers need it to tell S2+ from S1 (same title).
    final int at = _seasons.indexWhere((SeasonInfo s) => s.id == season.id);
    _prefetchToken++;
    unawaited(_services.torrents.dropPrefetch());
    setState(() {
      _anime = next.copyWith(
        seasonNumber: at >= 0 ? at + 1 : next.seasonNumber,
      );
      _episodes = mockEpisodes(next);
      _selectingSeason = false;
    });
    // The new season has its own episode thumbnails (0.2.9) and
    // its own real episode metadata from Kitsu (0.2.31).
    unawaited(_loadEpisodeThumbnails());
    unawaited(_loadEpisodeMetadata());
  }

  @override
  void dispose() {
    _prefetchToken++;
    // Leaving the anime: the prefetched next episode is stale.
    unawaited(_services.torrents.dropPrefetch());
    _connectTimer?.cancel();
    _trailer.dispose();
    super.dispose();
  }

  /// Opens the Anilili-style server sheet; on pick, switches the
  /// preferred server and shows "Reconnecting..." briefly. A Debrid
  /// pick stores the debrid choice instead (playback resolves
  /// through the debrid API when PLAY is tapped).
  Future<void> _showServerSheet() async {
    final ({String server, String subDub, String? debrid})? result =
        await showServerSheet(
          context: context,
          store: _store,
          currentServer: _store.preferredServer,
          subDub: _subDub,
          currentDebrid: _selectedDebrid,
        );
    if (result == null) return;
    if (result.debrid != null) {
      await _store.setPreferredServer(result.server);
      setState(() {
        _subDub = result.subDub;
        _selectedDebrid = result.debrid;
        _connecting = true;
      });
    } else {
      await _store.setPreferredServer(result.server);
      setState(() {
        _subDub = result.subDub;
        _selectedDebrid = null;
        _connecting = true;
      });
    }
    _connectTimer?.cancel();
    _connectTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _connecting = false);
    });
  }

  /// Resolve a real stream for an episode, with a progress dialog
  /// (status text + Cancel). Returns null when resolve fails or the
  /// user cancels — the caller shows the error state, never a blank
  /// player.
  Future<ResolvedStream?> _resolveForEpisode(Episode episode) async {
    bool cancelled = false;
    bool dialogOpen = true;
    final ValueNotifier<String> status = ValueNotifier<String>(
      'Finding sources…',
    );
    final Future<ResolvedStream?> work = _services.resolveEpisode(
      anime: _anime,
      episode: episode.number,
      subDub: _subDub,
      store: _store,
      debrid: _selectedDebrid,
      // 0.2.11: the chosen server is actually routed now (before,
      // every non-debrid resolve silently went to Miruro).
      server: _store.preferredServer,
      onProgress: (String s) {
        if (!cancelled) status.value = s;
      },
      isCancelled: () => cancelled,
    );
    // Close the dialog the moment the work finishes.
    unawaited(
      work.then((_) {
        if (dialogOpen && mounted) Navigator.of(context).pop();
      }),
    );
    await showAppDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return PopScope(
          canPop: false,
          child: AlertDialog(
            title: Text(
              'Episode ${episode.number}',
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            content: ValueListenableBuilder<String>(
              valueListenable: status,
              builder: (BuildContext context, String value, Widget? _) {
                return Row(
                  children: <Widget>[
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        value,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                );
              },
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () {
                  cancelled = true;
                  Navigator.of(context).pop();
                },
                child: const Text('Cancel'),
              ),
            ],
          ),
        );
      },
    );
    dialogOpen = false;
    status.dispose();
    if (cancelled) return null;
    return work;
  }

  /// Real-stream error dialog: Retry / Close. Never a blank player.
  Future<void> _showResolveError(String message, Episode episode) async {
    final String? choice = await showAppDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Couldn\'t load episode'),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop('retry'),
            child: const Text('Retry'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
    if (choice == 'retry') {
      await _openFullPlayer(episode: episode);
    }
  }

  Future<void> _openFullPlayer({
    Episode? episode,
    bool markPlayed = true,
  }) async {
    // 0.2.13: nothing to play yet (unreleased season) — PLAY is
    // hidden in that state, but guard here too: `_episodes.first`
    // would throw on an empty list.
    if (_episodes.isEmpty) return;
    final Episode initial =
        episode ??
        _episodes.firstWhere(
          (Episode e) =>
              e.number ==
              (_store.progressEpisodeFor(_anime) ?? _anime.currentEpisode ?? 1),
          orElse: () => _episodes.first,
        );
    // M2: resolve a REAL stream first — never open the player on a
    // placeholder for an episode tap.
    final ResolvedStream? stream = await _resolveForEpisode(initial);
    if (stream == null) {
      if (!mounted) return;
      // 0.2.33: the error must come from the server that just ran.
      // Every resolver resets lastError at the start of its own
      // resolve, so a stale error from another server can sit in
      // the old chain — and the chain never included AnimeSalt at
      // all, so a Dub-with-no-Hindi failure showed a generic
      // message instead of "has no Hindi audio for this episode
      // (it carries: ...) — try another server."
      final String? serverError = switch (_store.preferredServer) {
        'AnimeSalt' => _services.animesalt.lastError,
        'Anime-Sama' => _services.animesama.lastError,
        'AniSuge' => _services.anisuge.lastError,
        'AniKage' => _services.anikage.lastError,
        _ => _services.miruro.lastError,
      };
      await _showResolveError(
        serverError ??
            _services.anisuge.lastError ??
            _services.anikage.lastError ??
            _services.animesama.lastError ??
            _services.animesalt.lastError ??
            _services.miruro.lastError ??
            'No sources found for episode ${initial.number}. '
                'Check your connection or try another server.',
        initial,
      );
      return;
    }
    if (markPlayed) {
      _store.markProgress(_anime, initial.number);
      _autoStatus(initial);
    }
    await _openPlayerWithStream(stream: stream, initial: initial);
  }

  /// The player picked another server: remember the choice (Detail's
  /// resolver reads these fields on the next resolve). Leaving
  /// torrent mode stops the torrent session — the new server owns
  /// playback from here.
  Future<void> _onPlayerServerChanged(
    String server,
    String subDub,
    String? debrid,
  ) async {
    if (_torrentMode) {
      _torrentMode = false;
      await _services.torrents.stopSession();
    }
    await _store.setPreferredServer(server);
    _subDub = subDub;
    _selectedDebrid = debrid;
  }

  // ------------------------------------------------------- torrents (0.2.36)

  List<String> get _torrentTitles {
    final List<String> titles = <String>[_anime.title];
    final String? romaji = _anime.romajiTitle;
    if (romaji != null && romaji.isNotEmpty && romaji != _anime.title) {
      titles.add(romaji);
    }
    // 2.4.4: AniList synonyms last (old-anime release names);
    // strict title matching keeps wrong anime out.
    for (final String synonym in _anime.synonyms) {
      if (!titles.contains(synonym)) titles.add(synonym);
    }
    return titles;
  }

  /// Start streaming a torrent result in the full player. A
  /// fully-downloaded torrent plays its local file offline; otherwise
  /// the engine streams while downloading (progress dialog with
  /// Cancel — cancelling stops the session, never a blank player).
  Future<void> _playTorrent(TorrentResult result, int? episode) async {
    if (_episodes.isEmpty) return;
    final Episode initial = episode == null
        ? _episodes.first
        : _episodes.firstWhere(
            (Episode e) => e.number == episode,
            orElse: () => _episodes.first,
          );
    final String? local = await _services.torrents.localFileUrl(
      result.infoHash,
    );
    final ResolvedStream stream;
    if (local != null) {
      stream = ResolvedStream(
        url: local,
        label: 'Torrent • Downloaded',
        source: 'Torrent',
        torrentInfoHash: result.infoHash,
        torrentMagnet: result.magnet,
        torrentUrl: result.torrentUrl,
        torrentTitle: result.title,
        torrentSource: result.source,
        torrentSeeders: result.seeders,
        torrentSizeBytes: result.sizeBytes,
      );
    } else {
      final (TorrentResult, TorrentSession)? started =
          await _startTorrentWithDialog(result, initial);
      if (started == null || !mounted) return;
      final TorrentResult played = started.$1;
      final TorrentSession session = started.$2;
      late final String url;
      try {
        url = _services.torrents.streamUrlFor(session);
      } on TorrentException catch (e) {
        await _showResolveError(e.message, initial);
        return;
      }
      stream = ResolvedStream(
        url: url,
        label: 'Torrent ${played.qualityBadge} • ${played.title}',
        source: 'Torrent',
        torrentInfoHash: played.infoHash,
        torrentMagnet: played.magnet,
        torrentUrl: played.torrentUrl,
        torrentTitle: played.title,
        torrentSource: played.source,
        torrentSeeders: played.seeders,
        torrentSizeBytes: played.sizeBytes,
      );
    }
    _torrentMode = true;
    _store.markProgress(_anime, initial.number);
    _autoStatus(initial);
    // 2.4.5: fetch the next episode's torrent in the background
    // while this one plays, so Next needs no buffering wait.
    unawaited(_prefetchNextEpisode(initial.number));
    await _openPlayerWithStream(stream: stream, initial: initial);
    _torrentMode = false;
  }

  /// Download a torrent to keep (0.2.37): same connecting dialog
  /// as Play; once peers connect the download continues in the
  /// background and lives in the Downloads tab (progress, speed,
  /// peers, pause/resume/delete there). Already-downloaded files
  /// just point at the Downloads tab.
  Future<void> _downloadTorrent(TorrentResult result, int? episode) async {
    if (_episodes.isEmpty) return;
    final Episode initial = episode == null
        ? _episodes.first
        : _episodes.firstWhere(
            (Episode e) => e.number == episode,
            orElse: () => _episodes.first,
          );
    final TorrentSession? session = await _torrentWithDialog(
      result,
      initial,
      (void Function(String) onStatus) => _services.torrents.startDownload(
        result,
        meta: TorrentDownloadMeta(
          animeTitle: _anime.title,
          posterUrl: _anime.posterUrl,
          episodeNumber: _anime.isMovie ? null : initial.number,
          animeId: _anime.id,
          anilistId: _anime.anilistId,
          seasonNumber: _anime.seasonNumber,
        ),
        store: _store,
        onStatus: onStatus,
      ),
    );
    if (session != null && mounted) {
      TopNotification.show(
        context,
        session.progress.value.complete
            ? 'Already downloaded — see Downloads tab'
            : 'Downloading — see Downloads tab',
      );
    }
  }

  /// Start streaming [result] behind the connecting dialog,
  /// falling back to the next-best matching torrents when the
  /// picked swarm is dead (2.4.6: [DB] Two Heroes sat at 4% ·
  /// 0 KB/s · 0 seeders — tracker seeders that never connect).
  /// The dialog says "Switching to another torrent…" so the user
  /// knows why it is waiting. Returns the result that actually
  /// started (may differ from [result]) + its session.
  Future<(TorrentResult, TorrentSession)?> _startTorrentWithDialog(
    TorrentResult result,
    Episode episode,
  ) async {
    TorrentResult played = result;
    final TorrentSession? session = await _torrentWithDialog(result, episode, (
      void Function(String) onStatus,
    ) async {
      final Set<String> tried = <String>{};
      TorrentResult current = result;
      while (true) {
        tried.add(current.infoHash.toLowerCase());
        try {
          final TorrentSession s = await _services.torrents.startStreaming(
            current,
            onStatus: onStatus,
            animeId: _anime.id,
            anilistId: _anime.anilistId,
            episodeNumber: _anime.isMovie ? null : episode.number,
            seasonNumber: _anime.seasonNumber,
          );
          played = current;
          return s;
        } on TorrentException {
          if (tried.length >= 4) rethrow;
          onStatus('Switching to another torrent…');
          final TorrentResult? next = await _nextTorrentCandidate(
            episode,
            exclude: tried,
          );
          if (next == null) rethrow;
          current = next;
        }
      }
    });
    if (session == null) return null;
    return (played, session);
  }

  /// Next auto-pick candidate for [episode] not in [exclude]
  /// (lowercase infohashes), same strict matching + healthy-
  /// seeders ranking as auto-pick. Null when none remain.
  Future<TorrentResult?> _nextTorrentCandidate(
    Episode episode, {
    required Set<String> exclude,
  }) async {
    try {
      final TorrentSearchOutcome outcome = _anime.isMovie
          ? await _services.torrentSearch.searchMovie(
              titles: _torrentTitles,
              year: _anime.year > 0 ? _anime.year : null,
            )
          : await _services.torrentSearch.searchEpisode(
              titles: _torrentTitles,
              episode: episode.number,
              season: _anime.seasonNumber,
            );
      final List<TorrentResult> candidates =
          TorrentSearchService.autoPickCandidates(
            outcome.results,
            titles: _torrentTitles,
            isMovie: _anime.isMovie,
            max: 8,
          );
      for (final TorrentResult c in candidates) {
        if (!exclude.contains(c.infoHash.toLowerCase())) return c;
      }
    } catch (_) {
      // Search failure during fallback: surface the original
      // start failure instead of a search error.
    }
    return null;
  }

  /// Run a torrent start (stream or download) behind a progress
  /// dialog (status text + Cancel). Returns the session, or null
  /// when the start failed or the user cancelled — the error is
  /// shown here, never a blank player or a silent spin.
  Future<TorrentSession?> _torrentWithDialog(
    TorrentResult result,
    Episode episode,
    Future<TorrentSession> Function(void Function(String) onStatus) starter,
  ) async {
    bool cancelled = false;
    bool dialogOpen = true;
    String? failure;
    final ValueNotifier<String> status = ValueNotifier<String>(
      'Getting torrent file…',
    );
    final Future<TorrentSession?> work =
        starter((String s) {
              if (!cancelled) status.value = s;
            })
            .then<TorrentSession?>((TorrentSession s) => s)
            .catchError((Object e) {
              if (cancelled) return null;
              if (e is TorrentException) {
                failure = e.message;
                status.value = e.message;
              }
              return null;
            });
    // Close the dialog the moment the work finishes.
    unawaited(
      work.then((_) {
        if (dialogOpen && mounted) Navigator.of(context).pop();
      }),
    );
    await showAppDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return PopScope(
          canPop: false,
          child: AlertDialog(
            title: Text(
              result.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            content: ValueListenableBuilder<String>(
              valueListenable: status,
              builder: (BuildContext context, String value, Widget? _) {
                return Row(
                  children: <Widget>[
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        value,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                );
              },
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () {
                  cancelled = true;
                  unawaited(_services.torrents.stopSession());
                  Navigator.of(context).pop();
                },
                child: const Text('Cancel'),
              ),
            ],
          ),
        );
      },
    );
    dialogOpen = false;
    status.dispose();
    if (cancelled) return null;
    final TorrentSession? session = await work;
    if (session == null && mounted) {
      await _showResolveError(
        failure ??
            'Couldn\'t start this torrent — try a release with more seeders.',
        episode,
      );
    }
    return session;
  }

  ResolvedStream _torrentStreamFor(
    TorrentResult result,
    TorrentSession session,
  ) {
    return ResolvedStream(
      url: _services.torrents.streamUrlFor(session),
      label: 'Torrent ${result.qualityBadge} • ${result.title}',
      source: 'Torrent',
      torrentInfoHash: result.infoHash,
      torrentMagnet: result.magnet,
      torrentUrl: result.torrentUrl,
      torrentTitle: result.title,
      torrentSource: result.source,
      torrentSeeders: result.seeders,
      torrentSizeBytes: result.sizeBytes,
    );
  }

  /// 2.4.5: while [currentEpisode] plays via torrent, resolve
  /// the NEXT episode's top-seeded matching torrent (same strict
  /// matching + ranking as auto-pick) and prefetch it in the
  /// background. No prefetch for movies, the last episode, an
  /// already-downloaded next episode, or when no torrent
  /// matches. Silent on any failure.
  Future<void> _prefetchNextEpisode(int currentEpisode) async {
    if (_anime.isMovie) return;
    final int nextNumber = currentEpisode + 1;
    if (!_episodes.any((Episode e) => e.number == nextNumber)) return;
    final int token = ++_prefetchToken;
    try {
      final TorrentSearchOutcome outcome = await _services.torrentSearch
          .searchEpisode(
            titles: _torrentTitles,
            episode: nextNumber,
            season: _anime.seasonNumber,
          );
      if (token != _prefetchToken || !mounted) return;
      final List<TorrentResult> candidates =
          TorrentSearchService.autoPickCandidates(
            outcome.results,
            titles: _torrentTitles,
            isMovie: false,
          );
      if (candidates.isEmpty) return;
      final TorrentResult top = candidates.first;
      // Already downloaded to keep: Next plays the local file
      // instantly anyway — nothing to prefetch.
      if (await _services.torrents.localFileUrl(top.infoHash) != null) {
        return;
      }
      if (token != _prefetchToken || !mounted) return;
      await _services.torrents.startPrefetch(
        top,
        animeId: _anime.id,
        anilistId: _anime.anilistId,
        episodeNumber: nextNumber,
        seasonNumber: _anime.seasonNumber,
      );
    } catch (_) {
      // Prefetch is best-effort; Next falls back to auto-pick.
    }
  }

  /// In-player episode switch while in torrent mode (Next button,
  /// autoplay at episode end, episode picker): search torrents for
  /// the new episode and auto-play the TOP-SEEDED result (2.4.2 —
  /// highest seeders within the existing quality sort, 2160p first
  /// among healthy swarms, 0-seeders hidden), without making the
  /// user pick from the list. If the top candidate fails to start,
  /// fall through to the next candidates. Returns null when no
  /// torrent was found / none would start — the player then shows
  /// "No torrent found for episode N" and resumes the previous
  /// episode instead of getting stuck. Manual selection from the
  /// Torrent tab list is unchanged.
  Future<ResolvedStream?> _resolveTorrentEpisode(
    Episode episode, {
    String? excludeHash,
  }) async {
    // 2.4.5: the next episode was prefetched while the previous
    // one played — promote it directly (no search, head already
    // downloaded, instant play). Fall through to the normal
    // auto-pick flow when there is no usable prefetch.
    // 2.4.6: [excludeHash] is the dead swarm being switched away
    // from (in-player stall) — never re-pick it.
    if (!_anime.isMovie && excludeHash == null) {
      try {
        final TorrentSession? prefetched = await _services.torrents
            .playPrefetched(
              animeId: _anime.id,
              anilistId: _anime.anilistId,
              episodeNumber: episode.number,
              seasonNumber: _anime.seasonNumber,
            );
        if (prefetched != null) {
          unawaited(_prefetchNextEpisode(episode.number));
          return _torrentStreamFor(prefetched.result, prefetched);
        }
      } on TorrentException {
        // Prefetched swarm died — normal flow below.
      }
    }
    final TorrentSearchOutcome outcome;
    if (_anime.isMovie) {
      outcome = await _services.torrentSearch.searchMovie(
        titles: _torrentTitles,
        year: _anime.year > 0 ? _anime.year : null,
      );
    } else {
      outcome = await _services.torrentSearch.searchEpisode(
        titles: _torrentTitles,
        episode: episode.number,
        season: _anime.seasonNumber,
      );
    }
    final List<TorrentResult> candidates =
        TorrentSearchService.autoPickCandidates(
              outcome.results,
              titles: _torrentTitles,
              isMovie: _anime.isMovie,
              max: excludeHash == null ? 3 : 8,
            )
            .where(
              (TorrentResult r) =>
                  r.infoHash.toLowerCase() != excludeHash?.toLowerCase(),
            )
            .toList();
    for (final TorrentResult result in candidates) {
      final String? local = await _services.torrents.localFileUrl(
        result.infoHash,
      );
      if (local != null) {
        unawaited(_prefetchNextEpisode(episode.number));
        return ResolvedStream(
          url: local,
          label: 'Torrent • Downloaded',
          source: 'Torrent',
          torrentInfoHash: result.infoHash,
          torrentMagnet: result.magnet,
          torrentUrl: result.torrentUrl,
          torrentTitle: result.title,
          torrentSource: result.source,
          torrentSeeders: result.seeders,
          torrentSizeBytes: result.sizeBytes,
        );
      }
      try {
        final TorrentSession session = await _services.torrents.startStreaming(
          result,
          animeId: _anime.id,
          anilistId: _anime.anilistId,
          episodeNumber: _anime.isMovie ? null : episode.number,
          seasonNumber: _anime.seasonNumber,
        );
        unawaited(_prefetchNextEpisode(episode.number));
        return _torrentStreamFor(result, session);
      } on TorrentException {
        // Top candidate would not start (dead swarm despite the
        // tracker-reported seeders) — try the next one.
        continue;
      }
    }
    return null;
  }

  Future<void> _openPlayerWithStream({
    required ResolvedStream stream,
    required Episode initial,
  }) async {
    await Navigator.of(context).push(
      SmoothPageRoute<void>(
        builder: (BuildContext context) => FullPlayerScreen(
          trailer: _trailer,
          store: _store,
          anime: _anime,
          episodes: _episodes,
          initialEpisode: initial,
          stream: stream,
          onEpisodeChanged: _onPlayerEpisodeChanged,
          resolver: _services.miruro,
          anilist: _services.anilist,
          subDub: _subDub,
          currentDebrid: _selectedDebrid,
          onServerChanged: _onPlayerServerChanged,
          downloads: _services.downloads,
          // 2.4.6: live torrent progress for the buffering state
          // ("No seeders — waiting for peers…") + stall switch.
          torrentSession: _services.torrents.activeSession,
          onTorrentStalled: (Episode episode, String excludeHash) async {
            if (!_torrentMode) return null;
            return _resolveTorrentEpisode(episode, excludeHash: excludeHash);
          },
          onResolveEpisode: (Episode episode) async {
            if (_torrentMode) return _resolveTorrentEpisode(episode);
            return _services.resolveEpisode(
              anime: _anime,
              episode: episode.number,
              subDub: _subDub,
              store: _store,
              debrid: _selectedDebrid,
              server: _store.preferredServer,
            );
          },
        ),
      ),
    );
    // Back from a real stream: stop the player — the banner is a
    // poster now, nothing keeps playing here.
    await _trailer.stop();
  }

  void _onPlayerEpisodeChanged(Episode episode) {
    _store.markProgress(_anime, episode.number);
    _autoStatus(episode);
  }

  /// Playing an episode puts it in the Collection lists automatically:
  /// last episode → Finished, anything else → Watching. The status is
  /// also pushed to AniList + MAL when the user is logged in (M2).
  void _autoStatus(Episode episode) {
    final String status = episode.number >= _anime.episodeCount
        ? 'finished'
        : 'watching';
    _store.setListStatus(_anime, status);
    unawaited(
      _services.pushListStatus(store: _store, anime: _anime, status: status),
    );
  }

  String _statusLabel(String? status) {
    switch (status) {
      case 'watching':
        return 'Watching';
      case 'finished':
        return 'Finished';
      case 'plan':
        return 'To Be Watched';
      default:
        return 'Not in list';
    }
  }

  Future<void> _pickListStatus() async {
    final String? current = _store.statusOf(_anime);
    final String? picked = await showPremiumPicker<String>(
      context: context,
      title: 'My List',
      selected: current,
      options: const <PremiumPickerOption<String>>[
        PremiumPickerOption(value: 'plan', label: 'To Be Watched'),
        PremiumPickerOption(value: 'watching', label: 'Watching'),
        PremiumPickerOption(value: 'finished', label: 'Finished'),
        PremiumPickerOption(
          value: '',
          label: 'Remove from list',
          destructive: true,
        ),
      ],
    );
    if (picked == null) return;
    if (picked.isEmpty) {
      _store.setListStatus(_anime, null);
      unawaited(_services.pushListRemoval(store: _store, anime: _anime));
    } else {
      _store.setListStatus(_anime, picked);
      unawaited(
        _services.pushListStatus(store: _store, anime: _anime, status: picked),
      );
    }
  }

  /// Real download (0.2.5): resolve the episode's stream, then hand
  /// it to the app-lifetime DownloadService — a real HLS/file download
  /// with resume, not the old timer animation. Tapping again cancels
  /// (downloading) or deletes the file (downloaded).
  Future<void> _toggleDownload(Episode episode) async {
    final String key = '${_anime.id}:${episode.number}';
    final String? status = _store.downloadStatus[key];
    if (status == 'downloaded' || status == 'downloading') {
      await _services.downloads.removeDownload(key, _store);
      return;
    }
    final ResolvedStream? stream = await _resolveForEpisode(episode);
    if (stream == null || !mounted) return;
    final bool started = await _services.downloads.startDownload(
      anime: _anime,
      episode: episode,
      stream: stream,
      store: _store,
    );
    if (!mounted) return;
    if (_store.downloadStatus[key] == 'failed') {
      TopNotification.show(context, 'Download failed — tap again to retry.');
    } else if (!started && _store.downloadStatus[key] == 'paused') {
      // 0.2.11: Wi-Fi-only blocked the start on mobile data.
      TopNotification.show(
        context,
        'Wi-Fi only is on — downloads will not work on mobile data.',
        detail: 'Tap again once you are on Wi-Fi.',
      );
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

    return Scaffold(
      // 0.2.39 jank: NO whole-page ListenableBuilder on the store —
      // every download-progress tick (~400 ms) rebuilt the banner,
      // synopsis and episode grid. Only the three store-driven
      // spots listen now: hero bookmark, My List status, episode
      // section (download/watched state).
      body: ListView(
        scrollCacheExtent: const ScrollCacheExtent.pixels(900),
        padding: const EdgeInsets.only(bottom: 110),
        children: <Widget>[
          ListenableBuilder(
            listenable: _store,
            builder: (BuildContext context, Widget? _) => _PosterHero(
              anime: _anime,
              onBack: () => Navigator.of(context).pop(),
              onToggleSaved: () => _store.toggleSaved(_anime),
              saved: _store.isSaved(_anime),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Text(
              _anime.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: primaryText,
                fontSize: 20,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Row(
              children: <Widget>[
                Row(
                  children: List<Widget>.generate(
                    5,
                    (int i) => Icon(
                      Icons.star_rounded,
                      size: 18,
                      color: i < 4
                          ? const Color(0xFFFFC531)
                          : (isDark ? AppTheme.trackDark : AppTheme.trackLight),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // 0.2.17: the meta text is NOT fixed-width — on a
                // narrow screen (and in the wide test font) the
                // bare Text overflowed the row. Ellipsize it.
                Flexible(
                  child: Text(
                    // One decimal always (2.4.6: raw double showed
                    // "3.8274999999999997" on Two Heroes).
                    '${_anime.rating.toStringAsFixed(1)} • ${_anime.year} • '
                    '${_anime.episodeCount} eps • TV-13',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: secondaryText, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Row(
              children: <Widget>[
                // PLAY first (leftmost), same height as the genre
                // pills — compact, fits the row. Hidden while no
                // episodes exist (0.2.13: an unreleased season
                // must not offer a PLAY that opens nothing).
                if (_episodes.isNotEmpty)
                  InkWell(
                    onTap: () => _openFullPlayer(),
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: accent,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            Icons.play_arrow_rounded,
                            size: 18,
                            color: AppTheme.onAccent(accent),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'PLAY',
                            style: TextStyle(
                              color: AppTheme.onAccent(accent),
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (_episodes.isNotEmpty) const SizedBox(width: 8),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: <Widget>[
                        ..._anime.genres.map(
                          (String g) => Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? AppTheme.cardDark
                                    : AppTheme.cardLight,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                g,
                                style: TextStyle(
                                  color: primaryText,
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
                ),
              ],
            ),
          ),
          // MY LIST — Collection status picker (Watching / Finished /
          // To Be Watched). Bookmarking also lands here (To Be Watched).
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: InkWell(
              onTap: _pickListStatus,
              borderRadius: BorderRadius.circular(14),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: isDark ? AppTheme.cardDark : AppTheme.cardLight,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.bookmark_rounded, color: accent, size: 20),
                    const SizedBox(width: 12),
                    Text(
                      'My List',
                      style: TextStyle(
                        color: primaryText,
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ListenableBuilder(
                        listenable: _store,
                        builder: (BuildContext context, Widget? _) => Text(
                          _statusLabel(_store.statusOf(_anime)),
                          textAlign: TextAlign.end,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: secondaryText, fontSize: 13),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.chevron_right_rounded,
                      color: secondaryText,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              'SYNOPSIS',
              style: TextStyle(
                color: secondaryText,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
          ),
          // 0.2.35: collapsed to ~3 lines by default with a
          // "More" tap to expand (and "Less" to collapse) — the
          // full text used to fill the whole screen.
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _ExpandableSynopsis(
              text: _anime.synopsis,
              textStyle: TextStyle(
                color: primaryText,
                fontSize: 14,
                height: 1.5,
              ),
              accent: accent,
            ),
          ),
          // Two-tab layout (0.2.37, design approved): Online
          // Streaming | Torrent Stream, side by side below the
          // synopsis. Banner/title/PLAY/genres/synopsis stay
          // fixed above; only the tab content swaps.
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: isDark ? AppTheme.cardDark : AppTheme.cardLight,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                children: <Widget>[
                  for (int tab = 0; tab < 2; tab++)
                    Expanded(
                      child: InkWell(
                        onTap: () => setState(() => _detailTab = tab),
                        borderRadius: BorderRadius.circular(11),
                        child: AnimatedContainer(
                          duration: AppMotion.enter,
                          curve: AppMotion.enterCurve,
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          decoration: BoxDecoration(
                            color: _detailTab == tab
                                ? accent
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(11),
                          ),
                          child: Text(
                            tab == 0 ? 'Online Streaming' : 'Torrent Stream',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: _detailTab == tab
                                  ? AppTheme.onAccent(accent)
                                  : secondaryText,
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
          ),
          // Tab body crossfade (Online <-> Torrent): same
          // FadeSwap language as Home grid / season swap.
          FadeSwap(
            child: (_detailTab == 0
                ? Column(
                    key: const ValueKey<String>('online-tab'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      // Server row (Anilili style, above the episodes list):
                      // compact dropdown + SUB/DUB pill + connection status.
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
                        child: Row(
                          children: <Widget>[
                            InkWell(
                              onTap: _showServerSheet,
                              borderRadius: BorderRadius.circular(12),
                              child: Container(
                                height: 40,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                ),
                                decoration: BoxDecoration(
                                  color: isDark
                                      ? AppTheme.cardDark
                                      : AppTheme.cardLight,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    ReiconIcon(
                                      Reicon.outline.download,
                                      size: 18,
                                      color: accent,
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      _store.preferredServer,
                                      style: TextStyle(
                                        color: primaryText,
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    ReiconIcon(
                                      Reicon.outline.chevronDown,
                                      size: 16,
                                      color: secondaryText,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              height: 40,
                              decoration: BoxDecoration(
                                color: isDark
                                    ? AppTheme.cardDark
                                    : AppTheme.cardLight,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  for (final String v in <String>['Sub', 'Dub'])
                                    InkWell(
                                      onTap: () => setState(() => _subDub = v),
                                      borderRadius: BorderRadius.circular(10),
                                      child: AnimatedContainer(
                                        duration: AppMotion.enter,
                                        curve: AppMotion.enterCurve,
                                        height: 40,
                                        alignment: Alignment.center,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                        ),
                                        decoration: BoxDecoration(
                                          color: _subDub == v
                                              ? accent
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Text(
                                          v.toUpperCase(),
                                          style: TextStyle(
                                            color: _subDub == v
                                                ? AppTheme.onAccent(accent)
                                                : secondaryText,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _connecting
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: accent,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Flexible(
                                          child: Text(
                                            'Reconnecting ${_store.preferredServer}...',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: secondaryText,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                      ],
                                    )
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        Icon(
                                          Icons.check_circle_rounded,
                                          size: 16,
                                          color: AppTheme.success,
                                        ),
                                        const SizedBox(width: 6),
                                        // 0.2.17: same as the Reconnecting
                                        // branch above — the bare Text
                                        // overflowed the row on narrow
                                        // screens (wide test font).
                                        Flexible(
                                          child: Text(
                                            'Connected',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: secondaryText,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                            ),
                          ],
                        ),
                      ),
                      // Season selector (0.2.8): only when the anime has
                      // more than one season (AniList SEQUEL/PREQUEL chain).
                      // Switching loads that season's own entry and its
                      // episodes through the existing path.
                      //
                      // 2.4: the selector used to appear only when the
                      // chain had already landed — while loading there
                      // was nothing, and when the fetch failed (rate
                      // limit) there was nothing either, so the page
                      // silently showed the flat episode list and the
                      // pills came and went between opens. Now a
                      // loading row shows while fetching, and a retry
                      // row when the fetch failed — a flat list with
                      // no pills is never the silent failure state.
                      if (_seasons.length > 1)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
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
                                  if (_selectingSeason) ...<Widget>[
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
                                    for (int i = 0; i < _seasons.length; i++)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          right: 8,
                                        ),
                                        child: InkWell(
                                          onTap: () =>
                                              _selectSeason(_seasons[i]),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                          child: AnimatedContainer(
                                            duration: AppMotion.enter,
                                            curve: AppMotion.enterCurve,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 10,
                                            ),
                                            decoration: BoxDecoration(
                                              color:
                                                  _seasons[i].id ==
                                                      _anime.anilistId
                                                  ? accent
                                                  : (isDark
                                                        ? AppTheme.cardDark
                                                        : AppTheme.cardLight),
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            child: Text(
                                              'Season ${i + 1}',
                                              style: TextStyle(
                                                color:
                                                    _seasons[i].id ==
                                                        _anime.anilistId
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
                        )
                      else if (_seasonsFailed)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  'Seasons failed to load — try again.',
                                  style: TextStyle(
                                    color: secondaryText,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: () {
                                  unawaited(_loadSeasons());
                                },
                                child: Text(
                                  'Retry',
                                  style: TextStyle(
                                    color: accent,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      else if (_seasonsLoading)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
                          child: Row(
                            children: <Widget>[
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: accent,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                'Loading seasons…',
                                style: TextStyle(
                                  color: secondaryText,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        ),
                      // Store listener scoped to the episode section
                      // (download/watched ticks) + FadeSwap so a season
                      // switch fades the new episodes in.
                      FadeSwap(
                        child: ListenableBuilder(
                          key: ValueKey<String>('eps-${_anime.id}'),
                          listenable: _store,
                          builder: (BuildContext context, Widget? _) =>
                              EpisodeSection(
                                key: ValueKey<String>(_anime.id),
                                anime: _anime,
                                episodes: _episodes,
                                store: _store,
                                audioFilter: _subDub,
                                onAudioFilterChanged: (String v) {
                                  if (v == 'Sub' || v == 'Dub') {
                                    setState(() => _subDub = v);
                                  }
                                },
                                onPlay: (Episode ep) {
                                  _openFullPlayer(episode: ep);
                                },
                                onToggleDownload: _toggleDownload,
                              ),
                        ),
                      ),
                    ],
                  )
                : (_episodes.isEmpty
                      ? const AppEmptyState(
                          key: ValueKey<String>('torrent-empty'),
                          compact: true,
                          icon: Icons.schedule_rounded,
                          title: 'No episodes yet',
                          body: 'Torrent links will appear here once episodes are available.',
                        )
                      : TorrentSection(
                          // Torrent Stream tab (0.2.37): the 0.2.36 torrent
                          // section moved into its own tab — never in the
                          // server picker / Sources list. P2P only, no debrid.
                          // Mounted only while the tab is open, so the search
                          // runs on first open (session lives in the service).
                          key: ValueKey<String>('torrents-${_anime.id}'),
                          anime: _anime,
                          // 0.2.38: default box = next unwatched episode
                          // (progress + 1, clamped), else EP 1.
                          initialEpisode:
                              ((_store.progressEpisodeFor(_anime) ??
                                          _anime.currentEpisode ??
                                          0) +
                                      1)
                                  .clamp(
                                    1,
                                    _anime.episodeCount < 1
                                        ? 1
                                        : _anime.episodeCount,
                                  ),
                          search: _services.torrentSearch,
                          torrents: _services.torrents,
                          store: _store,
                          onPlayTorrent: _playTorrent,
                          onDownloadTorrent: _downloadTorrent,
                          // 0.2.39: Torrent tab mirrors Online — same
                          // SEASON pills, driven by the same _seasons /
                          // _selectSeason, so switching season here swaps
                          // _anime (seasonNumber set) and the torrent
                          // popup searches that season + episode. The key
                          // above ('torrents-${_anime.id}', id is
                          // 'anilist-<id>' per season entry) resets the
                          // section's state per season.
                          seasons: _seasons,
                          selectingSeason: _selectingSeason,
                          onSelectSeason: _selectSeason,
                        ))),
          ),
        ],
      ),
    );
  }
}

/// The detail banner (0.2.5): the poster image only. The YouTube
/// trailer embed is gone — it failed on the phone (Error 153) — so
/// there is no video, no TRAILER badge, no tap-to-play here.
class _PosterHero extends StatelessWidget {
  const _PosterHero({
    required this.anime,
    required this.onBack,
    required this.onToggleSaved,
    required this.saved,
  });

  final Anime anime;
  final VoidCallback onBack;
  final VoidCallback onToggleSaved;
  final bool saved;

  @override
  Widget build(BuildContext context) {
    // Safe-area aware: clear the Dynamic Island / notch on tall
    // phones, keep the old 48 on short-status-bar devices.
    final double topPad = MediaQuery.paddingOf(context).top;
    final double buttonTop = topPad > 44 ? topPad + 4 : 48;
    return SizedBox(
      height: 300,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          PosterArt(anime: anime, borderRadius: 0, showTitle: false),
          Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[
                  Colors.black.withValues(alpha: 0.35),
                  Colors.transparent,
                  Colors.transparent,
                  Colors.black.withValues(alpha: 0.55),
                ],
              ),
            ),
          ),
          Positioned(
            top: buttonTop,
            left: 12,
            child: _HeroButton(
              icon: Icons.arrow_back_ios_new_rounded,
              iconSize: 20,
              onPressed: onBack,
            ),
          ),
          Positioned(
            top: buttonTop,
            right: 12,
            child: _HeroButton(
              icon: saved
                  ? Icons.bookmark_rounded
                  : Icons.bookmark_border_rounded,
              iconSize: 22,
              onPressed: onToggleSaved,
            ),
          ),
        ],
      ),
    );
  }
}

/// Hero overlay button: white icon on a soft dark circle so it
/// stays readable over bright poster art (bare icons vanished on
/// light banners). 40 tap target, same spot as before.
class _HeroButton extends StatelessWidget {
  const _HeroButton({
    required this.icon,
    required this.iconSize,
    required this.onPressed,
  });

  final IconData icon;
  final double iconSize;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withValues(alpha: 0.35),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: IconButton(
        icon: Icon(icon, color: Colors.white, size: iconSize),
        constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
        padding: EdgeInsets.zero,
        onPressed: onPressed,
      ),
    );
  }
}

/// 0.2.35: expandable synopsis. Collapsed to 3 lines by default
/// with a clearly tappable accent "More" (chevron down) to read
/// the whole text; expanded it shows "Less" (chevron up) to
/// collapse again. The toggle only appears when the text actually
/// overflows 3 lines — short synopses show no toggle. A new
/// synopsis (season switch / details load) resets to collapsed.
class _ExpandableSynopsis extends StatefulWidget {
  const _ExpandableSynopsis({
    required this.text,
    required this.textStyle,
    required this.accent,
  });

  final String text;
  final TextStyle textStyle;
  final Color accent;

  @override
  State<_ExpandableSynopsis> createState() => _ExpandableSynopsisState();
}

class _ExpandableSynopsisState extends State<_ExpandableSynopsis> {
  bool _expanded = false;

  @override
  void didUpdateWidget(_ExpandableSynopsis oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _expanded = false;
  }

  bool _overflows(BoxConstraints constraints) {
    final TextPainter painter = TextPainter(
      text: TextSpan(text: widget.text, style: widget.textStyle),
      textDirection: TextDirection.ltr,
      maxLines: 3,
    )..layout(maxWidth: constraints.maxWidth);
    return painter.didExceedMaxLines;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool showToggle = _overflows(constraints);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            AnimatedSize(
              duration: AppMotion.enter,
              curve: AppMotion.enterCurve,
              alignment: Alignment.topCenter,
              child: Text(
                widget.text,
                style: widget.textStyle,
                maxLines: _expanded ? null : 3,
                overflow: _expanded
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
              ),
            ),
            if (showToggle) ...<Widget>[
              const SizedBox(height: 4),
              InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 8,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _expanded ? 'Less' : 'More',
                        style: TextStyle(
                          color: widget.accent,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        _expanded
                            ? Icons.keyboard_arrow_up_rounded
                            : Icons.keyboard_arrow_down_rounded,
                        color: widget.accent,
                        size: 18,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
