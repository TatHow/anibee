# AniBee torrent engine

Go module wrapping [anacrolix/torrent](https://github.com/anacrolix/torrent)
(the Seanime-class engine), bound into iOS with gomobile and controlled from
Dart over loopback HTTP. Replaces the pure-Dart `dtorrent_task_v2`, which
could discover peers but never connect to them on the phone.

## gomobile surface

Only three exported functions, basic types only:

```go
func Start(dataDir string) (int64, error) // returns HTTP port; idempotent
func Stop()
func Version() string
```

Build the xcframework with:

```
gomobile bind -target=ios -tags "nosqlite nowebtorrent purego_utp" \
  -o Engine.xcframework github.com/sezkc16/anibee/engine
```

The tags matter:

- `nosqlite` — anacrolix's sqlite piece-completion is compiled only with
  cgo, and gomobile iOS builds have cgo on; without the tag the huge
  platform-generated modernc sqlite gets linked in. This engine uses bolt
  piece completion (`go.etcd.io/bbolt`, plain pure Go) instead.
- `nowebtorrent` — drops pion/WebRTC peers and ws trackers (unused here);
  TCP/uTP peers, DHT, PEX and HTTP/UDP trackers remain.
- `purego_utp` — pure-Go µTP instead of the C++ libutp cgo binding. With
  all three tags the iOS/arm64 dependency graph contains zero cgo
  packages (verified with `go list -deps`), so gomobile only needs cgo
  for its own binding layer.

Requires Go ≥ 1.27 (anacrolix/torrent v1.64.0's `go` directive).

## HTTP API (127.0.0.1, JSON)

| Route | Notes |
|---|---|
| `GET /health` | `{"ok":true,"version":"..."}` |
| `POST /torrents` | `{magnet \| torrentPath, downloadDir, extraTrackers[]}`. Registers immediately, then waits ≤90s for metadata. `504` on timeout but the torrent stays registered. Returns `{infoHash,name,fileName,fileSize,files[]}`. |
| `GET /torrents/{infoHash}/status` | Works during the metadata wait: pre-metadata `hasMetadata:false`, zeros, live `peersFound`/`peersConnected`. After: fraction/downloaded/total for the selected file, `speedBps`, `headBytes` (contiguous bytes from file start), `complete`, `paused`. |
| `POST /torrents/{infoHash}/pause` | Drop + keep files/state (anacrolix has no true pause). |
| `POST /torrents/{infoHash}/resume` | Re-add; body may repeat add fields, or re-register an unknown torrent after engine restart. Returns the add response. |
| `POST /torrents/{infoHash}/remove` | `{deleteFiles:bool}`. |
| `GET /stream/{infoHash}` | Selected file, Range/206, responsive reader + 16MiB readahead. `409` while paused or pre-metadata. |

Errors are `{"error":"..."}` with a proper status code.

## Storage layout

- Selected file (largest video file, else largest file) downloads to
  `downloadDir/<fileName>`; `fileName` is the relative path Dart joins.
  Multi-file torrents are flattened (no `<torrent name>/` prefix).
  Non-selected files are priority-none and not downloaded.
- `downloadDir` must be unique per torrent: piece completion lives in a
  bolt DB at `downloadDir/.anibee/` (exclusively locked while active) and
  is what makes pause/resume and engine-restart resume skip completed
  pieces. No `.part` files: data is written at the final path (sparse
  until pieces land).
- Metainfo is cached at `dataDir/metainfo/<infoHash>.torrent` when
  metadata arrives, so magnet re-adds skip the BEP9 fetch.

## Discovery config

DHT, PEX, HTTP+UDP trackers on; `extraTrackers` added to every torrent.
BEP14 LSD is **off** and UPnP port forwarding is **off**: both use
multicast, which on iOS needs the restricted
`com.apple.developer.networking.multicast` entitlement this sideloaded app
does not have. Peer limits: 50 established / 25 half-open per torrent,
100 total half-open. Upload while downloading; no seeding obligation
after completion.

## Live proof harness

```
go run -tags "nosqlite nowebtorrent purego_utp" ./cmd/harness \
  -magnet 'magnet:?xt=urn:btih:<hash>&tr=...' -hash <hash> -seconds 60
```

Adds a real torrent, polls status during metadata wait, downloads,
range-checks `/stream` against disk bytes, pause/resume, engine restart
resume, and remove with/without file deletion.
