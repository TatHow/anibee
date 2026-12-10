# HANDOFF.md — agent handoff log

Shared log so any agent (Claude, Codex, Gemini, Cursor, Copilot, or a human)
can pick up where the last one stopped. Rules for using it are in
[`AGENTS.md`](AGENTS.md#handoff-protocol).

**How to use**

1. Before you start: read *Current state* and the newest *Log* entry.
2. After each change: add a new entry at the **top** of *Log* (newest first)
   using the template, and update *Current state* if it changed.
3. Commit this file in the same commit/PR as the change.
4. Be concrete: file paths, test names, commands, PR links. Write
   "not verified" rather than implying something works.

---

## Current state

_Update this block whenever the overall picture changes._

- **Version on `main`:** 2.4.10+56 (`pubspec.yaml`)
- **In flight:** nothing besides this docs PR.
- **Known broken / risky:** none recorded yet. See *Open issues*.
- **Last verified on device:** unknown — record it when the owner confirms a
  build on the phone.

### Open issues / tech debt (keep this list current)

- `README.md` is stale (Milestone 1 description, references a removed
  `lib/services/stubs.dart`). Needs a rewrite from `docs/ARCHITECTURE.md`.
- `engine/README.md` does not document `POST /torrents/{hash}/mode`,
  `POST /memory-pressure`, or the in-RAM stream/prefetch storage
  (`engine/memstore.go`, 2.4.9).
- CI (`.github/workflows/ios.yml`) does not run `flutter test`; only
  `go test` and `flutter analyze`. Agents must run tests locally.
- Repo identity mismatch: code references `sezkc16/anibee` (update check,
  remote config, logo URL, Go module path) while the repo is
  `TatHow/anibee`. Owner decision needed before changing.

---

## Entry template

Copy this block to the top of *Log* and fill it in. Delete lines that don't
apply rather than leaving them empty.

```markdown
### YYYY-MM-DD — <short title> (<version or "no bump">)

- **Agent:** <tool + model, e.g. Claude Code (Opus), Codex, Gemini CLI, Cursor>
- **Branch / PR:** <branch> · <PR link>
- **Asked for:** <the owner's request in one or two lines; quote it if useful>

**What changed**
- <change> — `path/to/file.dart`
- <change> — `path/to/other.go`

**Why**
<the bug / requirement / root cause in a few sentences>

**Verification**
- `flutter analyze`: <clean / N issues>
- `flutter test <files or "full suite">`: <N passed, M failed — names>
- `go test -tags "nosqlite nowebtorrent purego_utp" ./...`: <result or "n/a">
- Live / device: <what was checked live, what only the phone can prove>

**State**
<done / partially done / blocked — what works right now>

**Next steps**
1. <most important thing the next agent should do>
2. <…>

**Open issues / gotchas**
- <traps you hit, flaky tests, things that look wrong but are intentional>
```

---

## Log

### 2026-12-10 — Add agent collaboration + handoff docs (no bump)

- **Agent:** Claude Code (Claude Opus 5.5)
- **Branch / PR:** `docs/agent-handoff` · PR linked from the branch
- **Asked for:** "Understand this project and create md files needed to
  collaborate with other LLMs and hand off after each change."

**What changed**
- `AGENTS.md` — canonical agent guide: purpose, stack, repo map, real
  build/test commands, CI/release behaviour, code conventions, gotchas,
  ground rules, handoff protocol.
- `docs/ARCHITECTURE.md` — boot sequence, state, metadata, stream routing
  table, torrent engine, player/PiP/Cast, downloads, sync, UI, tests, CI.
- `HANDOFF.md` — this log, with template and current-state block.
- `CLAUDE.md`, `GEMINI.md` (import `@AGENTS.md`),
  `.cursor/rules/anibee.mdc`, `.github/copilot-instructions.md` — pointers
  to `AGENTS.md` so every tool loads the same rules. Codex reads `AGENTS.md`
  natively.

**Why**
The repo had no agent-facing docs, the README is out of date, and several
important facts (CI publishes on every push to `main`, CI doesn't run
`flutter test`, required Go build tags, pinned Cast plugin, remote config
off) were only discoverable by reading code comments.

**Verification**
- Docs only; no code changed. Facts were checked against the code at
  `678e075` (2.4.10). `flutter analyze` / `flutter test` not run (no Flutter
  SDK in this environment, and no Dart files changed).

**State**
Done, pending the owner's review of the PR.

**Next steps**
1. Rewrite `README.md` from `docs/ARCHITECTURE.md`.
2. Update `engine/README.md` for the `mode` and `memory-pressure` routes and
   in-RAM storage.
3. Consider adding `flutter test` to CI (it would add time to a macOS run;
   an `ubuntu-latest` job is enough for tests).

**Open issues / gotchas**
- Merging this PR to `main` triggers the iOS build and re-uploads the
  `v2.4.10` IPA (same code, harmless).
