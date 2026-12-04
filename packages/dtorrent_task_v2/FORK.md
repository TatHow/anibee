# Vendored fork of dtorrent_task_v2 0.6.0

Stock pub.dev 0.6.0, trimmed (example/test/bin removed), with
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
   errors swallowed (0.2.37; superseded by patch 4 disabling LSD
   entirely); DHT bootstrap bounded by a 10 s timeout so slow DNS
   cannot delay the tracker announce that follows it.
3. `lib/src/task.dart` — incoming-peer dedup by remote address
   (stock code deduped by the local endpoint 0.0.0.0, dropping
   every incoming peer after the first) and self-connection guard
   narrowed to same address + same port.
4. (0.2.38, user phone report on 0.2.37) Tapping a torrent died
   with "Torrent engine crashed while starting (SocketException:
   Send failed (OS Error: No route to host, errno = 65),
   address = 0.0.0.0, port = 0)". Proven crash site — NOT LSD
   (its socket binds port 6771 and its listen already had
   onError): Dart's `RawDatagramSocket.send()` never throws for
   OS errors; it returns 0 and schedules the SocketException into
   the socket's stream via `addError`. A listen() without onError
   turns that into an uncaught zone error. The port-0 ephemeral
   socket was UPnP SSDP discovery (`nat/upnp_client.dart`, bind
   anyIPv4:0, listen without onError, multicast send →
   EHOSTUNREACH on iOS). Same landmine in NAT-PMP (3 listens) and
   the UDP scrape client (2 listens). Fixes: onError guards on
   all of them (failure = "no gateway / no stats", logged only),
   LSD disabled entirely in `task.dart` (LAN-only, can only fail
   on iOS — peer discovery is trackers + DHT), `_sendMessage`
   throw-guard in `lsd.dart`, onError on the incoming-peer
   ServerSocket and the streaming HttpServer. DHT, UDP/HTTP
   trackers and peer sockets already had onError.

Everything else is byte-identical to pub.dev 0.6.0. If upstream
fixes the LSD hang, drop this fork and the dependency_override.

## 0.2.38 peer discovery/connect (phone: 152 seeders, found 7, connected 0)

- HTTP announce had NO timeouts: a filtered tracker port hung the
  announce past the whole 60s search window (no peers/error/retry).
  Now 10s connect + 15s overall, User-Agent set, leading-& query fixed.
- numwant 50 -> 200; peer TCP connect timeout 30s -> 12s (parallel
  attempts already; dead peers cycle faster).
- Tracker._announcing guard: restart() never stacks announces.
- task.trackerDiagnostics (host -> 'n peers'/'error: timeout'/
  'announcing…') + task.reannounceTrackers(); app re-announces every
  25s while 0 connected and shows per-tracker lines in the dialog.
- MSE/protocol encryption stays OFF (library layer is not proven
  interop MSE; qBittorrent-default peers accept unencrypted).
