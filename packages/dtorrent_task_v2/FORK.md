# Vendored fork of dtorrent_task_v2 0.6.0

Stock pub.dev 0.6.0, trimmed (example/test/bin removed), with three
patches marked `AniBee patch` in the sources. BSD-3-Clause, see LICENSE.

Why vendored (2026-12-05, user phone report on AniBee 0.2.36):
tapping a torrent stuck on "Connecting to peers..." at 0% — neither
play nor download started. Root cause: `TorrentTask.start()` awaits
LSD (Local Service Discovery, UDP multicast 239.192.152.143:6771)
BEFORE DHT bootstrap and tracker announce, and LSD's `_sendMessage`
retried forever when `send()` returned 0. On iOS without the
multicast entitlement (sideloaded app), multicast send fails, so
start() hung and no tracker/DHT peer discovery ever ran. The same
hang reproduces anywhere UDP multicast is blocked.

Patches:
1. `lib/src/lsd/lsd.dart` — `_sendMessage` retries capped at 5.
2. `lib/src/task.dart` — LSD start bounded by a 3 s timeout and all
   errors swallowed (LSD is LAN-only, never worth blocking peers);
   DHT bootstrap bounded by a 10 s timeout so slow DNS cannot delay
   the tracker announce that follows it.
3. `lib/src/task.dart` — incoming-peer dedup by remote address
   (stock code deduped by the local endpoint 0.0.0.0, dropping
   every incoming peer after the first) and self-connection guard
   narrowed to same address + same port.

Everything else is byte-identical to pub.dev 0.6.0. If upstream
fixes the LSD hang, drop this fork and the dependency_override.
