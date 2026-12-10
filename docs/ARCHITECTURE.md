# AniBee architecture

How the app is put together, as of **2.4.10** (`pubspec.yaml` `2.4.10+56`).
If you change something described here, update this file in the same PR.
Rules and commands are in [`../AGENTS.md`](../AGENTS.md); the running log of
changes is [`../HANDOFF.md`](../HANDOFF.md).

```
┌──────────────────────── Flutter app (lib/) ────────────────────────┐
│ main.dart → SettingsStore.load, ProviderConfigService.load,        │
│             AppServices.create  →  AniBeeApp → _RootGate           │
│               (splash, LockScreen if PIN set) → AppShell (5 tabs)  │
│                                                                    │
│ screens/  Home · Search · Collection · Downloads · Settings        │
│           Detail (pushed) → FullPlayerScreen (pushed)              │
│                                                                    │
│ services/ (one AppServices instance, passed down)                  │
│   metadata: AniListService · KitsuSearch · KitsuEpisodes ·         │
│             AiringService · AniSkipService                         │
│   streams:  MiruroResolver (+AniKoto chain) · AnisugeResolver ·    │
│             AnikageResolver · AnimeSamaResolver ·                  │
│             AnimeSaltResolver · DebridService                      │
│   torrent:  TorrentSearchService · torrent_matching ·              │
│             TorrentService ──MethodChannel + loopback HTTP──┐      │
│   other:    DownloadService · CastService/CastRelay ·       │      │
│             OAuthService · BackupService · PosterCache ·    │      │
│             UpdateService · ErrorLog · SecureStore          │      │
└─────────────────────────────────────────────────────────────┼──────┘
                    libmpv (media_kit, forked media_kit_video)│
                    + anibee_mpv_pip (iOS PiP)                │
┌─────────────────────────────────────────────────────────────▼──────┐
│ ios/Runner/AppDelegate.swift: "anibee/torrent_engine" channel      │
│   start(dataDir) → EngineStart → port · stop · version ·           │
│   memoryPressure (forwarded from iOS memory warnings)              │
│ engine/ (Go, anacrolix/torrent, gomobile → Engine.xcframework)     │
│   HTTP on 127.0.0.1:<port>: /torrents, /stream/{hash}, …           │
└────────────────────────────────────────────────────────────────────┘
```

## Boot sequence (`lib/main.dart`)

1. Install error capture: `FlutterError.onError`, `PlatformDispatcher.onError`
   and a custom `ErrorWidget.builder` all feed `ErrorLog` (shown under
   Settings → About → Last app error). Release builds never show the grey
   error box.
2. `MediaKit.ensureInitialized()`.
3. `SettingsStore.load()` — reads SharedPreferences, runs migrations, moves
   any legacy plaintext secrets into `SecureStore`.
4. `ProviderConfigService.load()` — **bundled `assets/providers.json` only**
   (remote config disabled since 0.2.29, `_remoteConfigEnabled = false`).
5. `AppServices.create(configService:)`.
6. Best-effort, never blocking: airing notifications init,
   `downloads.pruneStale`, `torrents.attachStore` + `purgeStreamCache`.
7. `runApp(AniBeeApp)`. Only accent/theme changes rebuild `MaterialApp`
   (0.2.39 jank fix); tab screens are cached instances in `AppShell`.

## State

- **`SettingsStore`** (`lib/settings_store.dart`, ~2k lines) is the single
  `ChangeNotifier` for everything persisted: appearance, player settings,
  server/source order, preferred server, sub/dub, debrid choice, watch
  history (`WatchEntry`, capped), resume positions, Collection lists
  (`listStatus`, `removedFromLists`), synced anime, downloads records,
  recent searches, app-lock PIN, etc. Persistence is SharedPreferences.
- **`SecureStore`** holds secrets: TorBox / Real-Debrid API keys,
  AniList / MAL tokens.
- **`BackupService`** exports/imports a versioned JSON of lists, progress,
  history, resume positions and settings. Secrets, PIN and downloaded files
  are deliberately excluded.
- Anime identity: canonical key is `al:<anilistId>` when known, else
  `id:<catalogue id>` (see `WatchEntry.key`, `list_status_canonical_test`).

## Metadata

- **`AniListService`** — GraphQL (`graphql.anilist.co`): home rows
  (trending, airing, movies), search, detail, seasons/relations chain,
  ID resolution by title (`resolveIdDetailed` distinguishes "lookup failed"
  from "not found"), list sync for the connected account.
- **`KitsuSearch`** — fallback search when AniList returns nothing; Kitsu
  responses carry AniList mappings so results stay playable.
- **`KitsuEpisodes`** — per-episode titles/synopses/air dates/thumbnails.
- **`AiringService` + `AiringNotifications`** — upcoming episodes and local
  notifications (only when AniList is connected and the toggle is on).
- **`AniSkipService`** — `api.aniskip.com/v2` skip-times by MAL id; no data
  means no skip button.

## Stream resolution

Entry point: `AppServices.resolveEpisode(anime, episode, subDub, store,
debrid?, server?, onProgress, isCancelled)`, called from
`DetailScreen._resolveForEpisode` and from the player when switching
servers/episodes. Routing by server name (`store.preferredServer` unless
overridden):

| Server name | Resolver | Notes |
|---|---|---|
| (debrid selected) | `DebridService` | Nyaa RSS finds the torrent → TorBox or Real-Debrid returns a direct link |
| `Miruro` (default) | `MiruroResolver.resolve` | JustAnime chain (megaplay HLS, then animegg) by AniList id; falls back to AniKoto when `store.fallbackProviders` |
| `AniKoto` | `MiruroResolver.resolve(server: 'AniKoto')` | anikoto.cz → megaplay embed (AES-CBC decrypt); fallback to Miruro |
| `AniSuge` | `AnisugeResolver` | AnimeWave-clone, shares the megaplay chain |
| `AniKage` | `AnikageResolver` | SvelteKit JSON API → megaplay embed |
| `Anime-Sama` | `AnimeSamaResolver` | French: VOSTFR = "Sub", VF = "Dub"; Vidmoly/Uqload HLS; segments are preflighted |
| `AnimeSalt` | `AnimeSaltResolver` | Hindi: Sub = Japanese audio, Dub = Hindi; abyss `.mp4` |

All resolvers return `ResolvedStream?` (`lib/services/miruro_resolver.dart`:
URL, headers/referer, variants, subtitles) and set `lastError` on failure.
Legacy server names (AllAnime, ReAnime, AniZone, AnimeKai, AniPM) are migrated
back to `Miruro` in `SettingsStore.load`. New providers are appended to
existing users' source lists by migrations in the same place.

Most CDNs require a `Referer`; the player passes the stream headers to mpv,
and Cast goes through `CastRelay` (below) for the same reason.

## Torrent streaming

1. **Search** — `TorrentSearchService` queries Nyaa RSS, AnimeTosho and
   AniDex, then `torrent_matching.dart` filters results to the exact
   episode/movie (strict title + episode/season parsing, quality, flags).
   The UI never re-filters. UI lives in `widgets/torrent_section.dart`.
2. **Engine** — `TorrentService` starts the Go engine once via the
   `anibee/torrent_engine` MethodChannel (gets a port), then drives it over
   `http://127.0.0.1:<port>`:
   - `POST /torrents` (add, waits ≤90 s for metadata), `GET
     /torrents/{h}/status`, `POST .../pause|resume|remove`,
     `POST .../mode` (`stream` | `prefetch` | `download`),
     `POST /memory-pressure`, `GET /stream/{h}` (Range/206, fed to mpv).
3. **Modes** — `stream` and `prefetch` keep pieces **in RAM only**
   (`engine/memstore.go`, rolling window around the playhead / file head;
   caps 256 MiB / 192 MiB, halved on memory pressure). `download` writes to
   disk and persists; switching a live stream to download spills the RAM
   window to disk.
4. **Prefetch** — while an episode plays, the next episode's top-seeded
   match downloads its head in the background so autoplay starts instantly.
5. **Cleanup** — streamed caches are purged at launch (iOS can't guarantee
   kill-time code); explicit Downloads are never purged.

Engine build tags `nosqlite nowebtorrent purego_utp` are mandatory (no cgo
deps on iOS). LSD/UPnP are off (no multicast entitlement). Details:
[`../engine/README.md`](../engine/README.md) (partly stale — the code is the
truth for routes and storage).

## Player (`lib/screens/full_player_screen.dart`)

libmpv via `media_kit`. Features include: sub/dub + server switching in
place, episode sheet, autoplay next, resume, AniSkip buttons, subtitle
pipeline (external/embedded tracks, language default, styling from
`player/subtitle_style.dart`, overlay), double-tap seek, hold-to-speed,
pinch zoom, lock, gestures HUD, reconnect/retry/stale-load guards, Cast.

- **PiP**: iOS needs a sample-buffer layer; mpv has none. The forked
  `packages/media_kit_video` posts each software-rendered frame
  (`MediaKitFrameTap`), and `packages/anibee_mpv_pip` copies it into an
  `AVSampleBufferDisplayLayer`. PiP therefore uses the software renderer; the
  fork can swap hw/sw renderer in place under one mpv core
  (`_switchRendererInPlace`).
- **Cast**: `CastService` (abstract, `GoogleCastService` impl on
  `flutter_chrome_cast` 1.2.9, default receiver). `CastRelay` runs a small
  HTTP server on the phone's LAN IP that fetches the HLS with the required
  `Referer` and rewrites playlists, because the TV receiver can't send
  headers.
- Trailer preview on Detail uses `player/trailer_player.dart`.

## Downloads (`DownloadService`)

App-lifetime service (not tied to a screen). Handles HLS (parses master →
picks variant by quality setting → parallel segment fetch, key/init-map) and
direct files (ranged parallel parts), Wi-Fi-only gate via
`connectivity_plus`, pause/resume/cancel, progress persisted to
`SettingsStore`. Torrent downloads go through the engine's `download` mode
instead. Offline playback is `AppShell._playOffline`.

## Accounts and sync

`OAuthService` + `widgets/oauth_webview.dart` handle AniList and MAL OAuth
(client IDs from `assets/providers.json`). `AppServices.pushListStatus`,
`pushListRemoval`, `pullAnilistList` sync Collection lists
(`watching` / `finished` / `plan` ↔ AniList `CURRENT` / `COMPLETED` /
`PLANNING`, MAL `watching` / `completed` / `plan_to_watch`), with MAL token
refresh in `_malWithRefresh`. All best-effort.

## UI system

- `theme.dart`: `AppTheme.dark/light(accent)`, `kAccentOptions`, dark by
  default, solid cards in dark mode.
- `widgets/glass_nav.dart` + forked `liquid_glass_bottom_nav`: the only
  liquid-glass surface. The pill shrinks on vertical scroll in tab pages.
- `widgets/motion.dart`, `page_route.dart`, `polish.dart`: shared
  transitions; `top_notification.dart` for in-app banners;
  `premium_picker.dart`, `server_sheet.dart`, `episode_list.dart`
  (number grid for > 24 eps, cards otherwise).
- Settings icons: `reicon_flutter`.

## Testing

- `test/` holds ~120 `flutter_test` files, named after the feature/bug
  (`player_autoplay_test.dart`, `torrent_matching_test.dart`, …). Widget
  tests use `SharedPreferences.setMockInitialValues`, fake services injected
  through constructors, and `MockClient` replaying `test/fixtures/` (real
  recorded HTML/JSON/m3u8/RSS plus small media files).
- `engine/*_test.go`: loopback-only unit tests (config tuning, API surface,
  memstore, stream). `engine/cmd/harness` is a live-swarm proof tool;
  `engine/cmd/localseed` seeds locally for testing.
- CI runs `go test` and `flutter analyze` only, **not** `flutter test`.

## Build and delivery

`.github/workflows/ios.yml` on every push to `main`: setup Xcode/Go → `go
test` (tags) → `gomobile bind -target=ios/arm64 -iosversion=15.6` into
`ios/EnginePackage/Engine.xcframework` → `flutter pub get` → `flutter
analyze` → `flutter build ios --release --no-codesign` (asserts
`Engine.framework` is embedded) → zip `Payload/` into
`AniBee-<version>-unsigned.ipa` → GitHub Release `v<version>` (clobbers an
existing asset) → best-effort artifact upload. The owner signs with ESign.
`UpdateService` checks `api.github.com/repos/sezkc16/anibee/releases/latest`
and prompts in-app when a newer release exists.
