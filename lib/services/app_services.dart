import 'dart:async';

import '../models.dart';
import '../settings_store.dart';
import 'airing_notifications.dart';
import 'airing_service.dart';
import 'anilist_service.dart';
import 'anikage_resolver.dart';
import 'animesalt_resolver.dart';
import 'animesama_resolver.dart';
import 'anisuge_resolver.dart';
import 'debrid_service.dart';
import 'download_service.dart';
import 'json_api_resolver.dart';
import 'kitsu_episodes.dart';
import 'maccms_resolver.dart';
import 'miruro_resolver.dart';
import 'oauth_service.dart';
import 'provider_config.dart';
import 'source_manager.dart';
import 'torrent_search.dart';
import 'torrent_service.dart';

/// All M2 services, created once in main() and passed down through
/// AppShell so screens never construct their own clients.
class AppServices {
  AppServices({
    required this.anilist,
    required this.miruro,
    AnisugeResolver? anisuge,
    AnikageResolver? anikage,
    AnimeSamaResolver? animesama,
    AnimeSaltResolver? animesalt,
    required this.debrid,
    required this.oauth,
    required this.downloads,
    required this.airing,
    required this.airingNotifications,
    this.configService,
    this.sourceManager,
    KitsuEpisodes? kitsuEpisodes,
    TorrentSearchService? torrentSearch,
    TorrentService? torrents,
  })  : anisuge = anisuge ?? AnisugeResolver(anilist: anilist),
        anikage = anikage ?? AnikageResolver(anilist: anilist),
        kitsuEpisodes = kitsuEpisodes ?? KitsuEpisodes(),
        torrentSearch = torrentSearch ?? TorrentSearchService(),
        torrents = torrents ?? TorrentService(),
        animesama = animesama ??
            AnimeSamaResolver(
              anilist: anilist,
              // Canonical mirror only (not the rotated list):
              // anime-sama.tv/.si 301 to .to, and a POST that
              // redirects risks losing its body — always use .to
              // unless the config's first mirror changes.
              baseUrl: configService
                  ?.config
                  .provider('animesama')
                  ?.mirrors
                  .firstOrNull,
            ),
        animesalt = animesalt ?? AnimeSaltResolver(anilist: anilist) {
    sourceManager?.onAddressesChanged = applySourceAddresses;
    applySourceAddresses();
  }

  factory AppServices.create({
    ProviderConfigService? configService,
    SourceManager? sourceManager,
  }) {
    final AniListService anilist = AniListService();
    return AppServices(
      anilist: anilist,
      miruro: MiruroResolver(anilist: anilist),
      anisuge: AnisugeResolver(anilist: anilist),
      anikage: AnikageResolver(anilist: anilist),
      animesama: AnimeSamaResolver(
        anilist: anilist,
        baseUrl: configService
            ?.config
            .provider('animesama')
            ?.mirrors
            .firstOrNull,
      ),
      animesalt: AnimeSaltResolver(anilist: anilist),
      debrid: DebridService(),
      oauth: OAuthService(),
      downloads: DownloadService(),
      airing: AiringService(anilist: anilist),
      airingNotifications: AiringNotifications(),
      configService: configService,
      sourceManager: sourceManager,
    );
  }

  /// Configurable sources (2.5.0): domain overrides, custom sources,
  /// health, recommendations. Null in tests that do not need it.
  final SourceManager? sourceManager;

  /// Push the Sources screen's effective addresses into the built-in
  /// resolvers (manual override > feed mirror > bundled default).
  void applySourceAddresses() {
    final SourceManager? m = sourceManager;
    if (m == null) return;
    miruro.anikotoUrl = m.effectiveBase('AniKoto');
    anisuge.baseUrl = m.effectiveBase('AniSuge');
    anikage.baseUrl = m.effectiveBase('AniKage');
    animesalt.baseUrl = m.effectiveBase('AnimeSalt');
    // Anime-Sama keeps the provider-config mirror unless the user
    // (or the feed) set one.
    if (m.baseOrigin('Anime-Sama') != 'default') {
      animesama.baseUrl = m.effectiveBase('Anime-Sama');
    }
    _customErrors.clear();
  }

  final Map<String, String?> _customErrors = <String, String?>{};

  /// The last failure reason for [server] (built-in or custom).
  String? lastErrorFor(String server) {
    if (_customErrors.containsKey(server)) return _customErrors[server];
    return switch (server) {
      'AnimeSalt' => animesalt.lastError,
      'Anime-Sama' => animesama.lastError,
      'AniSuge' => anisuge.lastError,
      'AniKage' => anikage.lastError,
      _ => miruro.lastError,
    };
  }

  /// Resolve through a user-added source's engine.
  Future<ResolvedStream?> _resolveCustom(
    CustomSourceDef def, {
    required Anime anime,
    required int episode,
    required String subDub,
  }) async {
    ResolvedStream? out;
    String? error;
    switch (def.kind) {
      case SourceKind.maccms:
        final MacCmsResolver r = MacCmsResolver(
          name: def.name,
          apiBase: def.baseUrl,
          preferFrom: def.options['preferFrom'],
          anilist: anilist,
          titles: _chineseTitles,
        );
        out = await r.resolve(
          anime: anime,
          episodeNumber: episode,
          subDub: subDub,
        );
        error = r.lastError;
      case SourceKind.jsonApi:
        final JsonApiResolver r = JsonApiResolver(
          name: def.name,
          urlTemplate: def.options['urlTemplate'] ?? '',
          streamPath: (def.options['streamPath'] ?? '').isEmpty
              ? 'url'
              : def.options['streamPath']!,
          subtitlesPath: (def.options['subtitlesPath'] ?? '').isEmpty
              ? null
              : def.options['subtitlesPath'],
          referer: def.options['referer'],
          anilist: anilist,
        );
        out = await r.resolve(
          anime: anime,
          episodeNumber: episode,
          subDub: subDub,
        );
        error = r.lastError;
      case SourceKind.anisuge:
        final AnisugeResolver r = AnisugeResolver(
          anilist: anilist,
          megaplay: miruro,
        )..baseUrl = def.baseUrl;
        out = _relabel(
          await r.resolve(anime: anime, episodeNumber: episode, subDub: subDub),
          'AniSuge',
          def.name,
        );
        error = r.lastError?.replaceAll('AniSuge', def.name);
      case SourceKind.anikage:
        final AnikageResolver r = AnikageResolver(anilist: anilist)
          ..baseUrl = def.baseUrl;
        out = _relabel(
          await r.resolve(anime: anime, episodeNumber: episode, subDub: subDub),
          'AniKage',
          def.name,
        );
        error = r.lastError?.replaceAll('AniKage', def.name);
      case SourceKind.anikoto:
        final MiruroResolver r = MiruroResolver(anilist: anilist)
          ..anikotoUrl = def.baseUrl;
        out = _relabel(
          await r.resolve(
            anime: anime,
            episodeNumber: episode,
            subDub: subDub,
            server: 'AniKoto',
            fallback: false,
          ),
          'Anikoto',
          def.name,
        );
        error = r.lastError?.replaceAll('AniKoto', def.name);
      case SourceKind.animesama:
        final AnimeSamaResolver r = AnimeSamaResolver(
          anilist: anilist,
          baseUrl: def.baseUrl,
        );
        out = _relabel(
          await r.resolve(anime: anime, episodeNumber: episode, subDub: subDub),
          'Anime-Sama',
          def.name,
        );
        error = r.lastError?.replaceAll('Anime-Sama', def.name);
    }
    _customErrors[def.name] = out == null
        ? (error ?? '${def.name} found nothing for episode $episode.')
        : null;
    return out;
  }

  final ChineseTitleLookup _chineseTitles = ChineseTitleLookup();

  static ResolvedStream? _relabel(ResolvedStream? s, String from, String to) {
    if (s == null) return null;
    return ResolvedStream(
      url: s.url,
      label: s.label.replaceAll(from, to),
      source: to,
      headers: s.headers,
      variants: s.variants,
      subtitles: s.subtitles,
    );
  }

  final AniListService anilist;
  final MiruroResolver miruro;

  /// AniSuge (0.2.24): anisuge.tv, AnimeWave clone — same backend
  /// as AniKoto, shared chain in MiruroResolver.
  final AnisugeResolver anisuge;

  /// AniKage (0.2.24): anikage.cc SvelteKit JSON API (browse ->
  /// episodes -> servers -> sources -> megaplay embed).
  final AnikageResolver anikage;

  /// Anime-Sama (0.2.25): anime-sama.to — French site, search ->
  /// series page -> saison page -> /api/lien.php -> Vidmoly embed
  /// -> signed HLS. Sub = VOSTFR (Japanese audio + French
  /// hardsubs), Dub = VF (French dub); no English audio or
  /// subtitles on this source. Base URL from the remote provider
  /// config (`animesama` mirrors) with a bundled fallback.
  final AnimeSamaResolver animesama;

  /// AnimeSalt (0.2.32): animesalt.cx — Hindi-dubbed anime +
  /// movies, WordPress + Torofilm. Search -> series page ->
  /// admin-ajax season episodes -> episode page -> Plyr
  /// language links -> abyssplayer -> dec-abyss .mp4.
  /// Sub = Japanese audio (original), Dub = Hindi audio (user
  /// rule); no subtitles on this source. Server 1 (FirePlayer
  /// HLS) is NOT used — its language is unverifiable.
  final AnimeSaltResolver animesalt;

  /// Real per-season episode metadata from Kitsu (0.2.31): titles,
  /// synopses, air dates, thumbnails, lengths for the episode list.
  final KitsuEpisodes kitsuEpisodes;

  final DebridService debrid;
  final OAuthService oauth;

  /// Upcoming airing episodes (0.2.10) + their local alerts.
  final AiringService airing;
  final AiringNotifications airingNotifications;

  /// Schedule airing alerts for [entries] — only when AniList is
  /// connected AND the toggle is on. Best-effort, never throws.
  Future<void> scheduleAiringNotifications({
    required SettingsStore store,
    required List<AiringEntry> entries,
  }) async {
    if (!store.anilistConnected || !store.airingNotifications) return;
    await airingNotifications.scheduleAiring(entries);
  }

  /// Real offline downloads (0.2.5): app-lifetime service, never
  /// tied to a screen — leaving Detail can't stall a download.
  final DownloadService downloads;

  /// P2P torrent search (Nyaa + AnimeTosho) + streaming engine
  /// (0.2.36): app-lifetime like downloads — a torrent keeps
  /// downloading while the player is open, and pausing/resuming
  /// survives leaving the Detail screen. No debrid involved.
  final TorrentSearchService torrentSearch;
  final TorrentService torrents;

  /// Remote config (OAuth client IDs live here in 0.2.3).
  final ProviderConfigService? configService;

  /// Resolve a playable stream for an episode.
  /// [debrid] is null (source resolvers) or 'torbox' / 'realdebrid'.
  /// [server] is the chosen source ('Miruro' | 'AniKoto' |
  /// 'AniSuge' | 'AniKage' | 'Anime-Sama' | 'AnimeSalt') —
  /// 0.2.11 actually routes to it now:
  /// Miruro = justanime chain, AniKoto = anikoto.cz chain,
  /// AniSuge = the anisuge.tv chain (0.2.24), AniKage = the
  /// anikage.cc chain (0.2.24),
  /// Anime-Sama = the anime-sama.to chain (0.2.25 — French site,
  /// VOSTFR/VF via Vidmoly HLS; no English subs),
  /// AnimeSalt = the animesalt.cx chain (0.2.32 — Hindi-dubbed
  /// site; Sub = Japanese audio, Dub = Hindi audio, via
  /// dec-abyss .mp4; no subtitles).
  /// Previously every non-debrid resolve silently went to Miruro
  /// and `preferredServer` was display-only. When the chosen
  /// server fails and the user's fallback setting is on, the other
  /// Miruro-family server is tried once. Returns null when nothing
  /// resolved — [miruro.lastError] / [anisuge.lastError] /
  /// [anikage.lastError] /
  /// [animesama.lastError] / [animesalt.lastError] / the debrid
  /// path carries the reason.
  Future<ResolvedStream?> resolveEpisode({
    required Anime anime,
    required int episode,
    required String subDub,
    required SettingsStore store,
    String? debrid,
    String? server,
    void Function(String status)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (debrid == 'torbox' && store.torboxApiKey != null) {
      return this.debrid.resolveEpisode(
        service: 'torbox',
        apiKey: store.torboxApiKey!,
        title: anime.title,
        episode: episode,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }
    if (debrid == 'realdebrid' && store.realDebridApiKey != null) {
      return this.debrid.resolveEpisode(
        service: 'realdebrid',
        apiKey: store.realDebridApiKey!,
        title: anime.title,
        episode: episode,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }
    final String chosen = server ?? store.preferredServer;
    final ResolvedStream? stream = await _resolveOnline(
      chosen,
      anime: anime,
      episode: episode,
      subDub: subDub,
      store: store,
    );
    // Health (2.5.0): every real outcome feeds the Sources screen's
    // "last worked" / "failing" status and its suggestions. A
    // cancelled resolve is not a failure.
    if (isCancelled?.call() != true) {
      // A stream served by the fallback server means the chosen
      // one failed.
      final bool chosenOk = stream != null &&
          stream.source.toLowerCase() == chosen.toLowerCase();
      unawaited(
        sourceManager?.recordResolve(
          chosen,
          ok: chosenOk,
          error: chosenOk
              ? null
              : (lastErrorFor(chosen) ?? 'Fell back to ${stream?.source}.'),
        ),
      );
    }
    return stream;
  }

  Future<ResolvedStream?> _resolveOnline(
    String chosen, {
    required Anime anime,
    required int episode,
    required String subDub,
    required SettingsStore store,
  }) async {
    _customErrors.remove(chosen);
    final CustomSourceDef? custom = sourceManager?.customByName(chosen);
    if (custom != null) {
      final ResolvedStream? out = await _resolveCustom(
        custom,
        anime: anime,
        episode: episode,
        subDub: subDub,
      );
      if (out != null || custom.kind != SourceKind.maccms) return out;
      // 2.5.3 (phone report: Frieren EP1 on 量子资源 — the entry is
      // listed but its 2023 file is gone, HTTP 404 on every host):
      // MacCMS libraries carry the same shows, so try the user's
      // other enabled MacCMS sources before giving up. The chosen
      // source's own error stays recorded for the Sources screen.
      final Set<String> enabled = store.sources
          .where((ProviderSource s) => s.enabled)
          .map((ProviderSource s) => s.name)
          .toSet();
      for (final CustomSourceDef other
          in sourceManager?.customSources ?? const <CustomSourceDef>[]) {
        if (other.name == custom.name ||
            other.kind != SourceKind.maccms ||
            !enabled.contains(other.name)) {
          continue;
        }
        final ResolvedStream? alt = await _resolveCustom(
          other,
          anime: anime,
          episode: episode,
          subDub: subDub,
        );
        if (alt != null) return alt;
      }
      return null;
    }
    if (chosen == 'AnimeSalt') {
      return animesalt.resolve(
        anime: anime,
        episodeNumber: episode,
        subDub: subDub,
      );
    }
    if (chosen == 'Anime-Sama') {
      return animesama.resolve(
        anime: anime,
        episodeNumber: episode,
        subDub: subDub,
      );
    }
    if (chosen == 'AniSuge') {
      return anisuge.resolve(
        anime: anime,
        episodeNumber: episode,
        subDub: subDub,
      );
    }
    if (chosen == 'AniKage') {
      return anikage.resolve(
        anime: anime,
        episodeNumber: episode,
        subDub: subDub,
      );
    }
    return miruro.resolve(
      anime: anime,
      episodeNumber: episode,
      subDub: subDub,
      server: chosen == 'AniKoto' ? 'AniKoto' : 'Miruro',
      fallback: store.fallbackProviders,
    );
  }

  /// Push a Collection status to AniList + MAL (best-effort, never
  /// throws). Resolves the MAL id via AniList when the catalogue entry
  /// doesn't carry one. Called when the user changes My List status
  /// or starts/finishes an anime. [progress] (0.2.11) is the episode
  /// number just finished — when given, AniList also gets the
  /// episode progress (e.g. 5/12), not just the status.
  Future<void> pushListStatus({
    required SettingsStore store,
    required Anime anime,
    required String status, // 'watching' | 'finished' | 'plan'
    int? progress,
  }) async {
    if (store.anilistConnected && anime.anilistId != null) {
      final String anilistStatus = switch (status) {
        'finished' => 'COMPLETED',
        'plan' => 'PLANNING',
        _ => 'CURRENT',
      };
      await anilist.saveListEntry(
        store.anilistToken!,
        anime.anilistId!,
        anilistStatus,
        progress: progress,
      );
    }
    if (store.malConnected) {
      int? malId = anime.malId;
      if (malId == null && anime.anilistId != null) {
        try {
          final Anime? detail = await anilist.mediaById(anime.anilistId!);
          malId = detail?.malId;
        } catch (_) {
          malId = null;
        }
      }
      if (malId != null) {
        final String malStatus = switch (status) {
          'finished' => 'completed',
          'plan' => 'plan_to_watch',
          _ => 'watching',
        };
        await _malWithRefresh(store, (String token) async {
          await oauth.malSaveListStatus(token, malId!, malStatus);
        });
      }
    }
  }

  /// Push a "Remove from list" to AniList (0.2.39, best-effort,
  /// never throws). Without this the next pull resurrects the
  /// title, because removal used to be local-only.
  Future<void> pushListRemoval({
    required SettingsStore store,
    required Anime anime,
  }) async {
    if (store.anilistConnected && anime.anilistId != null) {
      await anilist.deleteListEntry(store.anilistToken!, anime.anilistId!);
    }
  }

  /// Two-way AniList sync, PULL half (0.2.11): fetch the user's
  /// AniList list and merge it into the local Collection.
  ///
  /// AniList wins on first sync after login ([firstSync] — the
  /// local status for every AniList entry is overwritten). On later
  /// pulls, entries present on AniList update the local status and
  /// progress; local-only titles are left alone (never deleted by a
  /// pull). PAUSED / DROPPED are not synced at all. Synced titles
  /// are kept in the store's synced library so Collection can show
  /// titles that are not in the bundled catalogue.
  ///
  /// Returns the number of entries merged. Best-effort, never
  /// throws. When [force] is false, pulls at most once every
  /// 15 minutes (the Collection open/refresh path calls this
  /// repeatedly).
  Future<int> pullAnilistList({
    required SettingsStore store,
    bool force = false,
    bool firstSync = false,
  }) async {
    if (!store.anilistConnected) return 0;
    final String? token = store.anilistToken;
    if (token == null || token.isEmpty) return 0;
    if (!force) {
      final int last = store.lastAnilistSyncAt;
      if (last > 0 &&
          DateTime.now().millisecondsSinceEpoch - last <
              const Duration(minutes: 15).inMilliseconds) {
        return 0;
      }
    }
    final List<AnilistListEntry> entries = await anilist.fetchUserList(
      token,
    );
    if (entries.isEmpty) return 0;
    int merged = 0;
    for (final AnilistListEntry entry in entries) {
      final String localStatus = switch (entry.status) {
        'COMPLETED' => 'finished',
        'PLANNING' => 'plan',
        _ => 'watching',
      };
      // 0.2.18: list status is keyed by the CANONICAL key
      // (SettingsStore.keyFor) — a synced title carries id
      // 'anilist-<id>' from animeFromMedia while the catalogue
      // uses its own id, and both must share one list entry.
      final String? existing = store.explicitStatusOf(entry.anime);
      // First sync after login: AniList wins outright. Later pulls:
      // AniList still wins for entries it has (the user's AniList is
      // the source of truth for those titles), but a local-only
      // title is never touched — it is not in this list at all.
      if (firstSync || existing == null || existing != localStatus) {
        await store.setListStatus(entry.anime, localStatus);
      }
      if (entry.progress > 0) {
        await store.markProgress(entry.anime, entry.progress);
      }
      await store.upsertSyncedAnime(entry.anime);
      merged++;
    }
    await store.setLastAnilistSyncAt(
      DateTime.now().millisecondsSinceEpoch,
    );
    return merged;
  }

  /// Run a MAL call with a fresh token (refresh when expired).
  /// Returns false when no usable token exists.
  Future<bool> _malWithRefresh(
    SettingsStore store,
    Future<void> Function(String token) call,
  ) async {
    String? token = store.malAccessToken;
    if (token == null || token.isEmpty) return false;
    final DateTime? expiry = store.malTokenExpiry;
    if (expiry != null &&
        DateTime.now().isAfter(expiry.subtract(const Duration(minutes: 5)))) {
      final String? refresh = store.malRefreshToken;
      // 0.2.3: the MAL client ID comes from the remote config now
      // (never typed in by the user).
      final String clientId = configService?.config.malClientId ?? '';
      if (refresh == null || clientId.isEmpty) return false;
      try {
        final MalTokens tokens = await oauth.refreshMalToken(
          clientId: clientId,
          refreshToken: refresh,
        );
        if (!tokens.isValid) return false;
        await store.setMalSession(
          accessToken: tokens.accessToken,
          refreshToken: tokens.refreshToken,
          expiry: DateTime.now().add(
            Duration(seconds: tokens.expiresInSeconds),
          ),
          username: store.malUsername,
        );
        token = tokens.accessToken;
      } catch (_) {
        return false;
      }
    }
    try {
      await call(token);
      return true;
    } catch (_) {
      return false;
    }
  }
}
