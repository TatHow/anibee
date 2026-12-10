# AGENTS.md — AniBee

This is the **canonical guide for every AI coding agent** (Claude Code, Codex,
Gemini CLI, Cursor, Copilot, Aider, …) working in this repo. `CLAUDE.md`,
`GEMINI.md`, `.cursor/rules/anibee.mdc` and `.github/copilot-instructions.md`
only point here. Edit this file, not those.

Read in this order before touching code:

1. This file (rules, commands, conventions).
2. [`HANDOFF.md`](HANDOFF.md) — the **latest entry** tells you where the last
   agent stopped, what is half-done, and what is broken.
3. [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — how the pieces fit.

After every change you make, **add an entry to `HANDOFF.md`** (see
[Handoff protocol](#handoff-protocol)). A change without a handoff entry is
not finished.

---

## What AniBee is

A personal, **iOS-only** anime streaming app (Flutter + a Go torrent engine).
It is sideloaded as an **unsigned IPA** (signed on-device with ESign); there
is no App Store build, no Android build, and no simulator build.

- Metadata: AniList GraphQL (primary), Kitsu (search + per-episode metadata
  fallback), AniSkip (intro/outro/recap skip times).
- Streams: on-device scrapers/resolvers for several sites (Miruro/JustAnime,
  AniKoto, AniSuge, AniKage, Anime-Sama, AnimeSalt), debrid (TorBox,
  Real-Debrid), and P2P torrent streaming (Nyaa / AnimeTosho / AniDex search
  → embedded anacrolix/torrent engine).
- Player: libmpv via `media_kit`, with a forked `media_kit_video` for iOS
  Picture-in-Picture, plus Chromecast via a local relay.
- Accounts/sync: AniList + MyAnimeList OAuth, Collection lists, Continue
  Watching, backup/restore.

The owner is a single user who tests every build **on their phone**. Many
code comments quote their bug reports (sometimes in Hinglish) — treat those
quotes as the requirement that the code exists to satisfy.

## Stack and versions

| Piece | Version / where |
|---|---|
| Flutter | 3.47.7 stable (pinned in `.github/workflows/ios.yml`) |
| Dart SDK | `^3.13.5` (`pubspec.yaml`) |
| App version | `pubspec.yaml` `version:` (e.g. `2.4.10+56`) — drives the release tag |
| iOS deployment target | 15.6 (do **not** raise without the owner's say-so; see `flutter_chrome_cast` note in `pubspec.yaml`) |
| Go (engine) | `go 1.27.0` in `engine/go.mod`; module path `github.com/sezkc16/anibee/engine` |
| Torrent lib | `github.com/anacrolix/torrent` (via gomobile → `Engine.xcframework`) |
| Lints | `flutter_lints` via `analysis_options.yaml` |

## Repo map

```
lib/
  main.dart                 app bootstrap: error capture, SettingsStore, ProviderConfig, AppServices
  app_shell.dart            5-tab shell (Home, Search, Collection, Downloads, Settings) under the glass nav pill
  models.dart               Anime, Episode, ProviderSource
  settings_store.dart       ALL persisted state (SharedPreferences) + migrations; ChangeNotifier
  theme.dart                AppTheme light/dark, accent options
  screens/                  one file per screen; full_player_screen.dart is ~5.6k lines
  services/                 network + platform services (resolvers, AniList, torrents, downloads, cast…)
  widgets/                  shared widgets (episode list, server sheet, torrent section, glass nav…)
  player/                   trailer player + subtitle styling
engine/                     Go torrent engine (own README.md), gomobile-bound for iOS
ios/                        Runner (AppDelegate hosts the torrent engine MethodChannel), EnginePackage (SPM wrapper)
packages/                   vendored/forked plugins — each fork has a FORK.md describing the diff
  media_kit_video/          fork: iOS frame tap for PiP + renderer swap
  anibee_mpv_pip/           native PiP plugin fed by that frame tap
  liquid_glass_bottom_nav/  fork: GLES Y-flip guard + one lint fix
assets/providers.json       bundled provider config (the only one used; remote config is OFF)
test/                       ~120 flutter_test files + test/fixtures/ (recorded real responses)
.github/workflows/ios.yml   the only CI: go test → gomobile bind → flutter analyze → build IPA → Release
```

## Commands

There is no Makefile; these are the real commands.

```bash
# Dart / Flutter (from repo root)
flutter pub get
flutter analyze                 # CI gate — must print "No issues found!" (info lints fail CI too)
flutter test                    # full suite (NOT run in CI — run it yourself)
flutter test test/<name>_test.dart            # one file
flutter test --plain-name '<test name>'       # one test
dart format lib test                          # formatting (keep diffs formatted)

# Go engine (from engine/) — the build tags are REQUIRED, same as CI
cd engine
go test -tags "nosqlite nowebtorrent purego_utp" ./...
go run -tags "nosqlite nowebtorrent purego_utp" ./cmd/harness -magnet '<magnet>' -hash <hash> -seconds 60   # live swarm proof
```

- **Building the IPA requires macOS + Xcode + gomobile.** The engine
  `Engine.xcframework` is a CI build product (gitignored); a fresh checkout
  cannot build iOS until `gomobile bind` has run (exact command in
  `.github/workflows/ios.yml`). On Linux agents you can run `flutter analyze`,
  `flutter test` and `go test`, not the iOS build.
- `flutter build ios` without the xcframework fails at Swift package
  resolution — that is expected, not a bug you introduced.
- Go ≥ 1.27 is required for the engine. If the local toolchain is older, Go's
  `GOTOOLCHAIN=auto` will try to download it; if it cannot, say so in your
  handoff instead of skipping silently.

## Release / CI — read before pushing to `main`

- **Every push to `main` builds and publishes.** `ios.yml` runs on every push
  to `main` (no path filter): Go tests → gomobile bind → `flutter analyze` →
  unsigned IPA → GitHub Release tagged `v<pubspec version>` (an existing tag
  has its IPA overwritten with `--clobber`).
- So: **work on a branch and open a PR.** Never push to `main` directly unless
  the owner explicitly asks.
- **CI does not run `flutter test`.** You must run the relevant tests (and
  ideally the full suite) yourself and record the result in `HANDOFF.md`.
- `flutter analyze` must be **completely clean** — CI fails on info-level
  lints (see commit "0.2.41: drop redundant rendering import").
- User-facing change → bump `version:` in `pubspec.yaml` (patch for fixes,
  increment the `+build` number every time). Docs-only / test-only changes
  need no bump.
- Commit subject style: `AniBee <version>: <comma-separated summary>`
  (e.g. `AniBee 2.4.10: recent searches back, seeders+speed together, …`).

## Conventions (follow what the code already does)

**Comments carry the history.** Non-obvious code is annotated with the
version that introduced it and *why*: `// 2.4.9: torrent streaming holds a
capped RAM window; …`. Keep doing this: prefix new rationale comments with
the version you are shipping, explain the bug/requirement, and mention what
was proven on the phone vs. only in tests. Do not delete old rationale
comments unless the code they explain is gone.

**Services are created once.** `AppServices` (`lib/services/app_services.dart`)
is built in `main()` and passed down through `AppShell`. Screens never
construct their own HTTP clients or services. New services go into
`AppServices` with an optional constructor parameter so tests can inject a
fake.

**Everything network-facing is injectable.** Services take an optional
`http.Client` (`MiruroResolver({http.Client? client, …})`). Tests use
`package:http/testing.dart` `MockClient` that replays **real recorded
responses** from `test/fixtures/`. When you add or change a scraper, record
the real response into a fixture and test the parser against it — do not
hand-write fake HTML.

**State lives in `SettingsStore`.** It is the single `ChangeNotifier` for
persisted settings, watch history, Collection, downloads, etc., backed by
`SharedPreferences`. New persisted fields: add the field, load it in
`SettingsStore.load`, write it in its setter, and add it to
`BackupService` if it should survive backup/restore. Schema changes need an
in-place migration in `load` (see the `0.2.25 migration` / `0.2.32 migration`
blocks that append new providers to existing users' source lists).

**Secrets go in `SecureStore`** (flutter_secure_storage): debrid API keys,
OAuth tokens. Never SharedPreferences, never hardcoded, never in backups.
OAuth *client IDs* are not secrets and live in `assets/providers.json`.

**Failures are best-effort, never fatal.** Launch-path work (notifications
init, torrent purge, config load) is wrapped so it cannot block startup.
Resolvers return `null` and set `lastError` with a human-readable message
rather than throwing to the UI. The player must never show a blank screen —
show an error with Retry.

**UI strings are English** (2.4.1 rule), even when the owner writes in
Hinglish.

**Design constraints** (from the README and owner feedback): dark mode
default, solid dark cards (no glassy panels) in dark mode, liquid glass
**only** on the bottom nav pill, which is `Positioned` directly on the
`Stack` (never wrapped in `Transform`/`Padding`).

**Vendored forks**: if you touch anything under `packages/*`, update that
package's `FORK.md` describing the diff from upstream. Keep the three copies
of the `media_kit_video` darwin renderer in sync as `FORK.md` describes.

**Engine ↔ Dart contract**: the Go engine is controlled over loopback HTTP
(`engine/api.go` routes) and started via the `anibee/torrent_engine`
MethodChannel in `ios/Runner/AppDelegate.swift`. If you change a route or
JSON field, change `lib/services/torrent_service.dart` in the same PR and
update `engine/README.md`.

## Gotchas / things that are not what they look like

- `README.md` is **partly stale** (it still describes "Milestone 1" mock data
  and `lib/services/stubs.dart`, which no longer exists). Trust the code and
  `docs/ARCHITECTURE.md`.
- `engine/README.md` documents the original API; the code also has
  `POST /torrents/{hash}/mode` and `POST /memory-pressure`, and stream /
  prefetch data now lives in RAM (`engine/memstore.go`), not on disk.
- Several URLs and the Go module path say `sezkc16/anibee` (update check,
  remote config, logo, `engine/go.mod`), while this repo is `TatHow/anibee`.
  Don't "fix" these without asking the owner — the update check and module
  path depend on them.
- The remote provider config is **disabled** (`_remoteConfigEnabled = false`
  in `provider_config.dart`, personal build since 0.2.29). Only the bundled
  `assets/providers.json` is used, and most resolvers hardcode their domains
  in Dart anyway.
- `flutter_chrome_cast` is pinned **exactly** to `1.2.9` (no caret). Newer
  versions need iOS 16. Read the comment in `pubspec.yaml` before touching it.
- Multicast-based features (LSD, UPnP) are off in the engine because the
  sideloaded app lacks the multicast entitlement.
- Many scrapers are blocked from datacenter IPs (Cloudflare). A live request
  failing from your VM does **not** mean the phone fails. Say what you could
  and could not verify live.
- `full_player_screen.dart` is very large; make targeted edits and run the
  `player_*` tests.

## Ground rules for agents

1. Branch + PR. Never force-push or rewrite someone else's branch.
2. Keep the diff focused on the task. No drive-by reformatting of files you
   didn't otherwise change.
3. Run `flutter analyze` and the relevant `flutter test` files (and
   `go test` with tags if you touched `engine/`) before you hand off. Record
   exactly what you ran and the result.
4. Never commit secrets, API keys, tokens or `Engine.xcframework`.
5. Don't raise the iOS deployment target, swap the torrent engine, re-enable
   the remote config, or change distribution (repo visibility, releases)
   without the owner's explicit approval.
6. If something can only be verified on the phone, say so in the handoff as an
   open item rather than claiming it works.
7. Update docs you made stale: this file, `docs/ARCHITECTURE.md`,
   `engine/README.md`, any `FORK.md`.

## Handoff protocol

After **each** change (each PR, or each meaningful commit when several agents
share a branch):

1. Add a new entry at the **top** of the *Log* section in `HANDOFF.md`, using
   the template there. Newest first.
2. Update the *Current state* block at the top of `HANDOFF.md` if the overall
   picture changed (version, what's in flight, what's broken).
3. Commit `HANDOFF.md` in the same commit/PR as the change it describes.

A good entry lets the next agent continue **without reading your
conversation**: what changed and why, files touched, how it was verified,
what is left, and any trap you hit.
