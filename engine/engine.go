// Package engine is AniBee's torrent engine: an anacrolix/torrent client
// (the same class of engine Seanime uses) controlled over loopback HTTP.
//
// It is built for gomobile bind: the only exported symbols are Start, Stop
// and Version, using only basic types (string, int64, error). Everything
// else is unexported and reached through the HTTP API on 127.0.0.1.
//
// Build tags for the iOS xcframework: -tags "nosqlite nowebtorrent purego_utp"
//   - nosqlite: anacrolix's sqlite piece-completion (modernc.org/sqlite via
//     go-llsqlite) is only compiled with cgo; gomobile iOS builds have cgo
//     on, so without this tag that huge pure-Go-but-platform-generated
//     sqlite would be linked in. We use bolt piece completion instead
//     (go.etcd.io/bbolt, plain pure Go).
//   - nowebtorrent: drops pion/WebRTC peers and ws trackers, which AniBee
//     does not use; TCP/uTP peers, DHT, PEX and HTTP/UDP trackers remain.
package engine

import (
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	g "github.com/anacrolix/generics"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/time/rate"
)

const version = "anibee-engine/1.3.0 (anacrolix/torrent v1.64.0)"

// Version returns the engine version string.
func Version() string { return version }

// metadataTimeout bounds how long POST /torrents (and resume) wait for
// torrent metadata before responding with an error. The torrent stays
// registered either way, so Dart can keep polling status and re-POST.
const metadataTimeout = 90 * time.Second

// headPriorityBytes is the minimum amount of the selected file's head
// that gets raised piece priority on add, so playback can start before
// the reader's own readahead priorities take over. headPieceCount
// widens it for large-piece torrents (see there).
const headPriorityBytes = 16 << 20

// streamReadahead is the reader readahead for /stream. 32 MiB (2.4.2,
// was 16): a wider playhead window keeps more pieces in flight from
// the connected seeders instead of collapsing throughput onto the
// few pieces immediately ahead of the player.
const streamReadahead = 64 << 20

// Torrent modes (2.4.6). The mode decides the selected file's base
// piece priority:
//
//   - modeStream: playback. Base priority None — only the head
//     pieces (Now), the last pieces (High, for moov/cues) and the
//     /stream reader's sequential window (Now at the playhead,
//     Readahead ahead of it, following seeks) are requested. A
//     slow swarm's whole bandwidth goes to the frontier the
//     player is about to consume instead of spreading over the
//     entire file (whole-file Normal was part of the frontier
//     lag/corrupt/jump reports: at 4% downloaded the pieces were
//     scattered everywhere except contiguously ahead of the
//     playhead).
//   - modeDownload / modePrefetch: fetch the whole file. Base
//     priority Normal (head/tail still raised), so an explicit
//     Download completes and a prefetched next episode keeps
//     downloading past its head while the current one plays.
//
// Switching modes on a live torrent (prefetch promotion to
// playback, stream upgraded to Download) is POST
// /torrents/{hash}/mode. Empty mode in an add/resume body keeps
// the entry's current mode, defaulting to download (the pre-2.4.6
// behaviour) for callers that do not send one.
const (
	modeStream   = "stream"
	modeDownload = "download"
	modePrefetch = "prefetch"
)

func validMode(mode string) bool {
	switch mode {
	case modeStream, modeDownload, modePrefetch:
		return true
	}
	return false
}

var global struct {
	sync.Mutex
	srv *server
}

type server struct {
	client  *torrent.Client
	httpSrv *http.Server
	port    int64
	dataDir string

	mu      sync.Mutex
	entries map[string]*entry // key: lowercase hex infohash
}

// Start creates the torrent client and the loopback HTTP server and returns
// the HTTP port. dataDir holds engine state (cached metainfo); torrent data
// itself goes to each torrent's downloadDir. Calling Start again while
// running returns the existing port.
func Start(dataDir string) (int64, error) {
	global.Lock()
	defer global.Unlock()
	if global.srv != nil {
		return global.srv.port, nil
	}
	if strings.TrimSpace(dataDir) == "" {
		return 0, fmt.Errorf("dataDir is required")
	}
	abs, err := filepath.Abs(dataDir)
	if err != nil {
		return 0, err
	}
	if err := os.MkdirAll(abs, 0o755); err != nil {
		return 0, err
	}
	if err := os.MkdirAll(filepath.Join(abs, "metainfo"), 0o755); err != nil {
		return 0, err
	}

	cfg := newClientConfig(abs)

	client, err := torrent.NewClient(cfg)
	if err != nil {
		return 0, err
	}

	s := &server{
		client:  client,
		dataDir: abs,
		entries: make(map[string]*entry),
	}
	mux := http.NewServeMux()
	s.routes(mux)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		client.Close()
		return 0, err
	}
	s.port = int64(ln.Addr().(*net.TCPAddr).Port)
	s.httpSrv = &http.Server{Handler: mux}
	go s.httpSrv.Serve(ln)
	global.srv = s
	return s.port, nil
}

// newClientConfig builds the anacrolix client config. Split out of
// Start so the tuning is unit-testable (config_test.go).
//
// Speed history:
//   - 0.2.41 ("22 peers hein lekin 2,8kb hein"): that swarm was
//     mostly leechers (~1 seeder), so connection limits were raised
//     to find the few seeders faster.
//   - 2.4.2 ("39 seeders hein" but 33 KB/s with 32 seeders connected,
//     Princess Mononoke 1080p BluRay): peer count was NOT the
//     bottleneck — 32 actual seeders were connected and throughput
//     still collapsed. The same phone/network streams at 12 MiB/s
//     in Seanime and AniBee itself once hit 11.9 MB/s, so the
//     network is not it either. This aligns the remaining knobs
//     with Seanime's iOS client (internal/torrentstream/client.go)
//     and removes request-pipeline stalls:
//   - DisableIPv6: Seanime forces this on iOS/Android. With IPv6
//     on, DHT/trackers hand us IPv6 peer addresses; on networks
//     with broken/black-holed IPv6 those dials hang in half-open
//     slots and "connected" IPv6 peers can trickle, while the
//     fast IPv4 seeders never get slots.
//   - DialRateLimiter 20/s (Seanime acceleratedStartup; anacrolix
//     default is 10/s): reach the good seeders sooner.
//   - StealRequestGrace 1s (anacrolix default 0): with zero grace
//     a request can migrate between peers several times inside
//     one round-trip; each migration is a Cancel that usually
//     arrives too late, so the chunk lands anyway and is thrown
//     away as wasted while the stealer re-requests it. Across 32
//     seeders on a high-latency path that thrash burns the very
//     throughput it is trying to win. 1s gives each holder one
//     uninterrupted attempt; a genuinely slow peer still loses
//     its requests after the grace.
//   - MaxUnverifiedBytes 64→128 MiB and PieceHashersPerTorrent
//     2→4: large-piece BluRay torrents must not pause requesting
//     while a backlog of downloaded pieces waits to be hashed.
//   - No download/upload rate limiters (defaults stay unlimited):
//     upload while downloading is tit-for-tat fuel; capping it
//     gets us choked. Seed stays false (no seeding obligation
//     after completion — Dart drops/purges streamed torrents).
func newClientConfig(dataDir string) *torrent.ClientConfig {
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = dataDir
	cfg.ListenPort = 0 // random free port for peer connections
	// BEP14 LSD stays OFF: cfg.LocalServiceDiscovery is nil, which disables
	// it. LSD uses multicast, which on iOS needs the restricted
	// com.apple.developer.networking.multicast entitlement that this
	// sideloaded app does not have; multicast socket failures crashed the
	// previous engine on the phone. DHT + trackers + PEX carry discovery.
	cfg.LocalServiceDiscovery = nil
	// UPnP port forwarding also discovers via SSDP multicast: same iOS
	// entitlement problem, and a phone behind NAT gains little from it.
	cfg.NoDefaultPortForwarding = true
	cfg.DisablePEX = false
	cfg.NoDHT = false
	cfg.DisableWebtorrent = true
	// Seanime forces DisableIPv6 on iOS/Android; see the 2.4.2 note
	// above. IPv4 DHT/trackers/PEX carry discovery on the phone.
	cfg.DisableIPv6 = true
	// One active torrent at a time, so the extra sockets stay
	// bounded; a phone handles 80 established conns fine.
	cfg.EstablishedConnsPerTorrent = 80
	cfg.HalfOpenConnsPerTorrent = 40
	cfg.TotalHalfOpenConns = 160
	cfg.TorrentPeersHighWater = 500
	cfg.TorrentPeersLowWater = 50
	cfg.DialRateLimiter = rate.NewLimiter(20, 20)
	cfg.StealRequestGrace = time.Second
	cfg.MaxUnverifiedBytes = 128 << 20
	cfg.PieceHashersPerTorrent = 4
	// Upload while downloading (tit-for-tat, default), but no obligation to
	// keep seeding after completion: cfg.Seed stays false.
	cfg.Seed = false
	cfg.NoUpload = false
	cfg.DownloadRateLimiter = nil // unlimited
	cfg.HTTPUserAgent = "anibee-engine/1.3.0"
	// Respect HTTP_PROXY/HTTPS_PROXY env for tracker announces and web
	// seeds. Absent on iOS (direct connections there); present in dev/CI
	// environments that only allow proxied egress.
	cfg.HTTPProxy = http.ProxyFromEnvironment
	cfg.Slogger = slog.New(slog.DiscardHandler)
	return cfg
}

// Stop shuts down the HTTP server and the torrent client. Downloaded files
// and piece-completion state stay on disk, so a later Start + re-add of the
// same torrent/downloadDir resumes. Safe to call when not running.
func Stop() {
	global.Lock()
	s := global.srv
	global.srv = nil
	global.Unlock()
	if s == nil {
		return
	}
	s.httpSrv.Close()
	s.mu.Lock()
	entries := make([]*entry, 0, len(s.entries))
	for _, e := range s.entries {
		entries = append(entries, e)
	}
	s.entries = make(map[string]*entry)
	s.mu.Unlock()
	for _, e := range entries {
		e.deactivate()
	}
	s.client.Close()
}

// entry is one registered torrent. It stays registered while paused (with
// t == nil) so status keeps working and resume needs no body.
type entry struct {
	hash string // lowercase hex infohash

	mu            sync.Mutex
	t             *torrent.Torrent // nil while paused
	store         storage.ClientImplCloser
	selected      *torrent.File // valid while t != nil and hasMetadata
	paused        bool
	hasMetadata   bool
	name          string
	fileName      string // path relative to downloadDir, '/' separators
	fileSize      int64
	files         []fileJSON
	magnet        string
	torrentPath   string
	downloadDir   string
	extraTrackers []string
	episode       int           // requested episode (0 = movie/unknown)
	season        int           // requested season (0 = unknown)
	mode          string        // modeStream / modeDownload / modePrefetch
	pieceLength   int64         // set when metadata lands (mode switches)
	metaReady     chan struct{} // closed when metadata processed (per activation)
	done          chan struct{} // closed on deactivate, stops watchMetadata

	// download-speed sampling (from Stats().BytesReadData deltas)
	lastReadBytes int64
	lastSample    time.Time
	speedBps      float64

	// last status snapshot, served while paused
	snap statusJSON
}

type fileJSON struct {
	Path   string `json:"path"`
	Length int64  `json:"length"`
}

type addRequest struct {
	Magnet        string   `json:"magnet"`
	TorrentPath   string   `json:"torrentPath"`
	DownloadDir   string   `json:"downloadDir"`
	ExtraTrackers []string `json:"extraTrackers"`
	// Episode/Season identify which file inside a batch pack to
	// stream (2.4.4). 0 = movie or unknown: largest video wins.
	Episode int `json:"episode"`
	Season  int `json:"season"`
	// Mode is stream/download/prefetch (2.4.6, see the mode
	// constants). Empty keeps the entry's current mode.
	Mode string `json:"mode"`
}

type addResponse struct {
	InfoHash string     `json:"infoHash"`
	Name     string     `json:"name"`
	FileName string     `json:"fileName"`
	FileSize int64      `json:"fileSize"`
	Files    []fileJSON `json:"files"`
}

type statusJSON struct {
	Fraction        float64 `json:"fraction"`
	DownloadedBytes int64   `json:"downloadedBytes"`
	TotalBytes      int64   `json:"totalBytes"`
	SpeedBps        int64   `json:"speedBps"`
	PeersConnected  int     `json:"peersConnected"`
	PeersFound      int     `json:"peersFound"`
	// 0.2.41: connected seeders vs leechers, split out. The old
	// status only reported "22 peers connected", which hid the
	// real picture — 22 connected peers at 2.8 KB/s are almost
	// all leechers (or choking us). anacrolix already counts
	// connected seeders (TorrentStats.ConnectedSeeders: peers
	// whose bitfield has every piece); the UI shows
	// "N seeders · M leechers connected" from these two fields.
	// LeechersConnected = PeersConnected - SeedersConnected.
	SeedersConnected  int    `json:"seedersConnected"`
	LeechersConnected int    `json:"leechersConnected"`
	Complete          bool   `json:"complete"`
	Paused            bool   `json:"paused"`
	HeadBytes         int64  `json:"headBytes"`
	HasMetadata       bool   `json:"hasMetadata"`
	Mode              string `json:"mode"`
}

// buildSpec turns an add request into a TorrentSpec + infohash. For magnets
// it first checks the metainfo cache (dataDir/metainfo/<hash>.torrent,
// written whenever metadata arrives), so re-adding after an engine restart
// or a pause does not need a fresh BEP9 metadata fetch from peers.
func (s *server) buildSpec(req addRequest) (*torrent.TorrentSpec, string, error) {
	var spec *torrent.TorrentSpec
	var magnetTrackers []string

	switch {
	case req.TorrentPath != "" && req.Magnet != "":
		return nil, "", fmt.Errorf("give magnet or torrentPath, not both")
	case req.TorrentPath != "":
		mi, err := metainfo.LoadFromFile(req.TorrentPath)
		if err != nil {
			return nil, "", fmt.Errorf("loading torrent file: %w", err)
		}
		var err2 error
		spec, err2 = torrent.TorrentSpecFromMetaInfoErr(mi)
		if err2 != nil {
			return nil, "", fmt.Errorf("parsing torrent file: %w", err2)
		}
	case req.Magnet != "":
		m, err := metainfo.ParseMagnetUri(req.Magnet)
		if err != nil {
			return nil, "", fmt.Errorf("parsing magnet: %w", err)
		}
		magnetTrackers = m.Trackers
		magnetSpec, err := torrent.TorrentSpecFromMagnetUri(req.Magnet)
		if err != nil {
			return nil, "", fmt.Errorf("parsing magnet: %w", err)
		}
		spec = magnetSpec
		cachePath := filepath.Join(s.dataDir, "metainfo", m.InfoHash.HexString()+".torrent")
		if mi, err := metainfo.LoadFromFile(cachePath); err == nil {
			if cached, err := torrent.TorrentSpecFromMetaInfoErr(mi); err == nil &&
				cached.InfoHash == m.InfoHash {
				// Cached metainfo gives instant metadata, but keep the
				// magnet's peer addresses / webseeds / sources: they are
				// not in the metainfo and may be the only way back to
				// peers (e.g. x.pe) after a pause or restart.
				cached.PeerAddrs = append(cached.PeerAddrs, magnetSpec.PeerAddrs...)
				cached.Webseeds = append(cached.Webseeds, magnetSpec.Webseeds...)
				cached.Sources = append(cached.Sources, magnetSpec.Sources...)
				spec = cached
			}
		}
	default:
		return nil, "", fmt.Errorf("magnet or torrentPath is required")
	}

	if spec.InfoHash.IsZero() {
		return nil, "", fmt.Errorf("torrent has no v1 infohash (v2-only torrents are not supported)")
	}
	// Merge trackers: metainfo/magnet tiers first, then magnet trackers not
	// already present, then caller-supplied extra trackers. Each extra
	// tracker gets its own tier so all of them get announced to.
	seen := make(map[string]bool)
	for _, tier := range spec.Trackers {
		for _, tr := range tier {
			seen[tr] = true
		}
	}
	for _, tr := range append(magnetTrackers, req.ExtraTrackers...) {
		tr = strings.TrimSpace(tr)
		if tr == "" || seen[tr] {
			continue
		}
		seen[tr] = true
		spec.Trackers = append(spec.Trackers, []string{tr})
	}
	return spec, spec.InfoHash.HexString(), nil
}

// newStorage builds per-torrent file storage rooted at downloadDir.
//
// Layout contract: the selected file ends up at downloadDir/<fileName>,
// where fileName is File.DisplayPath() — the torrent name for single-file
// torrents, the relative path for multi-file ones. anacrolix's default
// would nest multi-file torrents under downloadDir/<torrent name>/, so a
// custom FilePathMaker drops that prefix.
//
// Part files are disabled: with them on (the anacrolix default in this
// version) incomplete files live at "<name>.part" and only get their real
// name at 100%, which breaks the path Dart is told. Instead data is
// written directly at the final path (sparse until pieces land) and piece
// completion persists in a bolt DB under downloadDir/.anibee, which is
// what makes resume-after-restart skip completed pieces. downloadDir must
// be unique per torrent (the bolt DB is exclusively locked while active).
//
// Mmap file IO is disabled: a mapped file that is truncated/replaced
// underneath faults the whole process with SIGBUS instead of erroring,
// which on a phone is an unrecoverable crash. Classic read/write is fine.
func newStorage(downloadDir string) (storage.ClientImplCloser, error) {
	if err := os.MkdirAll(downloadDir, 0o755); err != nil {
		return nil, err
	}
	completion, err := storage.NewBoltPieceCompletion(filepath.Join(downloadDir, ".anibee"))
	if err != nil {
		return nil, fmt.Errorf("opening piece completion store: %w", err)
	}
	return storage.NewFileOpts(storage.NewFileClientOpts{
		ClientBaseDir:   downloadDir,
		PieceCompletion: completion,
		UsePartFiles:    g.Some(false),
		DisableMmap:     true,
		FilePathMaker: func(opts storage.FilePathMakerOpts) string {
			if opts.Info.IsDir() {
				return filepath.Join(opts.File.BestPath()...)
			}
			return opts.Info.BestName()
		},
	}), nil
}

// activate adds the entry's torrent to the client (or re-adds after pause)
// and starts the metadata watcher. Caller must not hold e.mu.
func (s *server) activate(e *entry, req addRequest) error {
	spec, hash, err := s.buildSpec(req)
	if err != nil {
		return err
	}
	if hash != e.hash {
		return fmt.Errorf("request is for torrent %s, not %s", hash, e.hash)
	}
	store, err := newStorage(req.DownloadDir)
	if err != nil {
		return err
	}
	spec.Storage = store
	t, _, err := s.client.AddTorrentSpec(spec)
	if err != nil {
		store.Close()
		return err
	}
	e.mu.Lock()
	e.t = t
	e.store = store
	e.paused = false
	e.magnet = req.Magnet
	e.torrentPath = req.TorrentPath
	e.downloadDir = req.DownloadDir
	e.extraTrackers = req.ExtraTrackers
	e.episode = req.Episode
	e.season = req.Season
	if req.Mode != "" {
		e.mode = req.Mode
	} else if e.mode == "" {
		e.mode = modeDownload
	}
	e.metaReady = make(chan struct{})
	e.done = make(chan struct{})
	e.lastReadBytes = 0
	e.lastSample = time.Time{}
	e.speedBps = 0
	metaReady, done := e.metaReady, e.done
	e.mu.Unlock()
	go s.watchMetadata(e, t, metaReady, done)
	return nil
}

// watchMetadata waits for metadata, then selects the file to download,
// sets priorities and caches the metainfo. It runs in its own goroutine so
// metadata is processed even if the POST that added the torrent timed out
// or its caller disconnected.
func (s *server) watchMetadata(e *entry, t *torrent.Torrent, metaReady, done chan struct{}) {
	select {
	case <-t.GotInfo():
	case <-done:
		return
	}
	info := t.Info()
	files := t.Files()
	selected := selectFile(files, e.season, e.episode)

	e.mu.Lock()
	mode := e.mode
	e.pieceLength = info.PieceLength
	e.mu.Unlock()
	applyPriorities(files, selected, mode, info.PieceLength)

	fileList := make([]fileJSON, 0, len(files))
	for _, f := range files {
		fileList = append(fileList, fileJSON{Path: f.DisplayPath(), Length: f.Length()})
	}

	e.mu.Lock()
	if e.t == t { // still the live activation
		e.selected = selected
		e.hasMetadata = true
		e.name = t.Name()
		e.fileName = selected.DisplayPath()
		e.fileSize = selected.Length()
		e.files = fileList
	}
	e.mu.Unlock()

	s.cacheMetainfo(e.hash, t)
	close(metaReady)
}

// headPieceCount is how many of the selected file's first pieces get
// PiecePriorityNow: at least headPriorityBytes worth, but also at
// least 16 pieces (capped at 64 MiB worth). A fixed 16 MiB window on
// a 4 MiB-piece BluRay torrent is only 4 pieces — every connected
// seeder's requests concentrate on those few pieces and throughput
// collapses to whatever they deliver, however many seeders are
// connected (2.4.2: 32 seeders, 33 KB/s). A minimum piece count
// keeps enough distinct pieces in flight to use the swarm.
func headPieceCount(pieceLength int64, totalPieces int) int {
	if pieceLength <= 0 || totalPieces <= 0 {
		return 0
	}
	byBytes := int((headPriorityBytes + pieceLength - 1) / pieceLength)
	n := byBytes
	if n < 16 {
		n = 16
	}
	if maxByCap := int((64 << 20) / pieceLength); maxByCap >= 1 && n > maxByCap {
		n = maxByCap
	}
	if n > totalPieces {
		n = totalPieces
	}
	if n < 1 {
		n = 1
	}
	return n
}

// prioritizeHead raises priority on the selected file's head pieces
// (PiecePriorityNow, see headPieceCount) and its last couple of pieces
// (PiecePriorityHigh, for mp4 moov-at-end / mkv cues), so playback can
// start and seek metadata is present early. These explicit piece
// priorities sit above the file's base priority in every mode; the
// /stream reader's sequential window handles the playhead from
// there.
func prioritizeHead(f *torrent.File, pieceLength int64) {
	if pieceLength <= 0 {
		return
	}
	total := f.EndPieceIndex() - f.BeginPieceIndex()
	headPieces := headPieceCount(pieceLength, total)
	i := 0
	for p := range f.Pieces() {
		switch {
		case i < headPieces:
			p.SetPriority(torrent.PiecePriorityNow)
		case i >= total-2:
			p.SetPriority(torrent.PiecePriorityHigh)
		}
		i++
	}
}

// applyPriorities sets file priorities for [mode] (2.4.6, see the
// mode constants): only the selected file ever downloads; in
// stream mode its base priority is None so requests concentrate
// in the head/tail explicit pieces + the reader's sequential
// window, while download/prefetch keep the whole file Normal.
// (Pieces shared with neighbouring files still arrive as part of
// the selected file's edge pieces.)
func applyPriorities(files []*torrent.File, selected *torrent.File, mode string, pieceLength int64) {
	for _, f := range files {
		if f != selected {
			f.SetPriority(torrent.PiecePriorityNone)
		}
	}
	if selected == nil {
		return
	}
	if mode == modeStream {
		selected.SetPriority(torrent.PiecePriorityNone)
	} else {
		selected.SetPriority(torrent.PiecePriorityNormal)
	}
	prioritizeHead(selected, pieceLength)
}

// setMode switches a live entry's mode and re-applies priorities
// when metadata (and thus the selected file) is already known.
// Before metadata it only records the mode; watchMetadata applies
// it when the file is selected.
func (e *entry) setMode(mode string) {
	e.mu.Lock()
	e.mode = mode
	t, selected, pieceLength := e.t, e.selected, e.pieceLength
	e.mu.Unlock()
	if t != nil && selected != nil {
		applyPriorities(t.Files(), selected, mode, pieceLength)
	}
}

var videoExts = map[string]bool{
	".mkv": true, ".mp4": true, ".m4v": true, ".webm": true, ".avi": true,
}

// selectFile picks the file to stream. For an episode request
// (episode > 0) the video file whose name matches that episode
// wins — inside a batch pack the largest file is a random episode
// (2.4.4: SPY x FAMILY EP 1 auto-picked a 24 GiB pack and would
// have played whichever episode file was biggest). Ties and
// no-match fall back to the largest video file; no video file at
// all falls back to the largest file overall.
func selectFile(files []*torrent.File, season, episode int) *torrent.File {
	var best, bestVideo, bestEpisode *torrent.File
	bestScore := 0
	for _, f := range files {
		if best == nil || f.Length() > best.Length() {
			best = f
		}
		ext := strings.ToLower(filepath.Ext(f.DisplayPath()))
		if !videoExts[ext] {
			continue
		}
		if bestVideo == nil || f.Length() > bestVideo.Length() {
			bestVideo = f
		}
		if episode > 0 {
			score := episodeFileScore(f.DisplayPath(), season, episode)
			if score > bestScore ||
				(score == bestScore && score > 0 && bestEpisode != nil &&
					f.Length() > bestEpisode.Length()) {
				bestScore = score
				bestEpisode = f
			}
		}
	}
	if bestEpisode != nil {
		return bestEpisode
	}
	if bestVideo != nil {
		return bestVideo
	}
	return best
}

var (
	reFileSxxEyy = regexp.MustCompile(`(?i)s(\d+)e(\d+)`)
	reFileEp     = regexp.MustCompile(`(?i)(?:^|[\s\-_\[(])e(?:p|pisode)?[\s._-]?(\d{1,4})(?:v\d+)?(?:$|[\s\-_\]).])`)
	reFileDash   = regexp.MustCompile(`-\s*(\d{1,4})(?:v\d+)?(?:$|[\s\]_).])`)
)

// episodeFileScore rates how well a pack file name matches the
// requested episode: 3 = SxxEyy with matching season (or season
// unknown), 2 = EP/E/dash number form, 1 = SxxEyy with a
// different season (absolute-numbered packs), 0 = no match.
// Pure — unit-tested.
func episodeFileScore(path string, season, episode int) int {
	name := filepath.Base(path)
	if m := reFileSxxEyy.FindStringSubmatch(name); m != nil {
		s, _ := strconv.Atoi(m[1])
		e, _ := strconv.Atoi(m[2])
		if e != episode {
			return 0
		}
		if season <= 0 || s == season {
			return 3
		}
		return 1
	}
	if m := reFileEp.FindStringSubmatch(name); m != nil {
		if e, _ := strconv.Atoi(m[1]); e == episode {
			return 2
		}
		return 0
	}
	if m := reFileDash.FindStringSubmatch(name); m != nil {
		if e, _ := strconv.Atoi(m[1]); e == episode {
			return 2
		}
	}
	return 0
}

// cacheMetainfo persists the torrent's metainfo under dataDir so a later
// magnet re-add (resume / engine restart) skips the BEP9 metadata fetch.
func (s *server) cacheMetainfo(hash string, t *torrent.Torrent) {
	mi := t.Metainfo()
	dir := filepath.Join(s.dataDir, "metainfo")
	tmp := filepath.Join(dir, hash+".torrent.tmp")
	f, err := os.Create(tmp)
	if err != nil {
		return
	}
	if err := mi.Write(f); err != nil {
		f.Close()
		os.Remove(tmp)
		return
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return
	}
	os.Rename(tmp, filepath.Join(dir, hash+".torrent"))
}

// deactivate drops the torrent from the client and closes its storage
// (which flushes/closes the bolt piece-completion DB, releasing its file
// lock so a resume can reopen it). Files stay on disk. This is the pause
// mechanism: anacrolix has no true pause, so pause = drop + re-add on
// resume, with completion state making the re-add continue where it left
// off instead of re-downloading.
func (e *entry) deactivate() {
	e.mu.Lock()
	t, store, done := e.t, e.store, e.done
	e.t = nil
	e.store = nil
	e.selected = nil
	e.mu.Unlock()
	if done != nil {
		close(done)
	}
	if t != nil {
		t.Drop()
	}
	if store != nil {
		store.Close()
	}
}

func (e *entry) infoResponse() addResponse {
	e.mu.Lock()
	defer e.mu.Unlock()
	return addResponse{
		InfoHash: e.hash,
		Name:     e.name,
		FileName: e.fileName,
		FileSize: e.fileSize,
		Files:    e.files,
	}
}
