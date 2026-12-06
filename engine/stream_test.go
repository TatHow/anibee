package engine

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	g "github.com/anacrolix/generics"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/time/rate"
)

// 2.4.6 frontier regression tests.
//
// User report (Two Heroes, [DB] torrent stalled at 4%, 0 seeders):
// "jitna download huwa utna chalta, pixel break hota aur ending
// chalajata" — playback consumed the downloaded portion, then at
// the download frontier the picture broke into corrupt blocks and
// jumped straight to the ending instead of buffering.
//
// Root mechanism: handleStream used reader.SetResponsive(), which
// serves chunks from pieces that have NOT been hash-verified yet
// ("Don't wait for pieces to complete and be verified"). At the
// frontier the player is fed unverified bytes; a bad chunk (or a
// piece that later fails its hash) reaches the decoder as
// corruption, and the demuxer resyncs/EOFs to the tail. The reader
// must only ever serve verified bytes and block at the frontier.

// patternByte is the deterministic content pattern: every offset
// has a known non-zero-ish value, so hole/zero/corrupt bytes are
// detectable by comparison.
func patternBytes(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte((i*31 + i>>8 + 7) % 251)
	}
	return b
}

type testSeeder struct {
	client *torrent.Client
	hash   string
	magnet string
	data   []byte
}

// startSeeder seeds one .mkv file of fileSize pattern bytes on
// loopback, optionally upload-rate-limited so the download
// frontier moves slowly enough to observe.
func startSeeder(t *testing.T, fileSize int, pieceLength int64, uploadBps int64) *testSeeder {
	t.Helper()
	contentDir := filepath.Join(t.TempDir(), "TestAnime")
	if err := os.MkdirAll(contentDir, 0o755); err != nil {
		t.Fatal(err)
	}
	data := patternBytes(fileSize)
	if err := os.WriteFile(filepath.Join(contentDir, "episode.mkv"), data, 0o644); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{PieceLength: pieceLength}
	if err := info.BuildFromFilePath(contentDir); err != nil {
		t.Fatal(err)
	}
	infoBytes, err := bencode.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	mi := metainfo.MetaInfo{InfoBytes: infoBytes}
	mi.SetDefaults()
	hash := mi.HashInfoBytes().HexString()

	stateDir := t.TempDir()
	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = stateDir
	cfg.ListenPort = 0
	cfg.NoDHT = true
	cfg.NoDefaultPortForwarding = true
	cfg.LocalServiceDiscovery = nil
	cfg.Seed = true
	// Real seeders keep the connection; mutually-complete drop
	// would strand the 2.4.9 seek-back re-download test.
	cfg.DropMutuallyCompletePeers = false
	cfg.Slogger = slog.New(slog.DiscardHandler)
	if uploadBps > 0 {
		// Small burst: a 1 MiB burst would let the whole first
		// piece through instantly and hide the frontier.
		cfg.UploadRateLimiter = rate.NewLimiter(rate.Limit(uploadBps), 64<<10)
	}
	client, err := torrent.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	completion, err := storage.NewBoltPieceCompletion(filepath.Join(stateDir, "completion"))
	if err != nil {
		t.Fatal(err)
	}
	spec, err := torrent.TorrentSpecFromMetaInfoErr(&mi)
	if err != nil {
		t.Fatal(err)
	}
	spec.Storage = storage.NewFileOpts(storage.NewFileClientOpts{
		ClientBaseDir:   filepath.Dir(contentDir),
		PieceCompletion: completion,
		UsePartFiles:    g.Some(false),
		DisableMmap:     true,
	})
	tt, _, err := client.AddTorrentSpec(spec)
	if err != nil {
		t.Fatal(err)
	}
	<-tt.GotInfo()
	tt.DownloadAll()
	if err := tt.VerifyData(); err != nil {
		t.Fatal(err)
	}
	if tt.BytesCompleted() != int64(fileSize) {
		t.Fatalf("seeder completed %d of %d", tt.BytesCompleted(), fileSize)
	}
	port := client.LocalPort()
	return &testSeeder{
		client: client,
		hash:   hash,
		magnet: fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=127.0.0.1:%d", hash, port),
		data:   data,
	}
}

func addTorrent(t *testing.T, base string, s *testSeeder, mode string) {
	t.Helper()
	body := fmt.Sprintf(`{"magnet":%q,"downloadDir":%q,"mode":%q}`,
		s.magnet, t.TempDir(), mode)
	resp, err := http.Post(base+"/torrents", "application/json", bytes.NewReader([]byte(body)))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("add status %d: %s", resp.StatusCode, b)
	}
}

func statusHeadBytes(t *testing.T, base, hash string) int64 {
	t.Helper()
	resp, err := http.Get(base + "/torrents/" + hash + "/status")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var st struct {
		HeadBytes int64 `json:"headBytes"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		t.Fatal(err)
	}
	return st.HeadBytes
}

// The stream must never serve a byte before its piece is verified:
// with a slow seeder the first piece takes seconds to verify, and
// the first stream byte must wait for it (buffering), not arrive
// early as unverified chunk data (corruption at the frontier).
func TestStreamServesOnlyVerifiedBytes(t *testing.T) {
	// 8 MiB file, 1 MiB pieces, seeder capped at 1 MiB/s: the
	// first piece cannot verify for ~1 s after connecting.
	seeder := startSeeder(t, 8<<20, 1<<20, 1<<20)
	base := startTestEngine(t)
	addTorrent(t, base, seeder, "stream")

	resp, err := http.Get(base + "/stream/" + seeder.hash)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("stream status %d", resp.StatusCode)
	}
	if resp.ContentLength != int64(len(seeder.data)) {
		t.Fatalf("Content-Length %d, want %d", resp.ContentLength, len(seeder.data))
	}
	buf := make([]byte, 64<<10)
	n, err := resp.Body.Read(buf)
	if err != nil && n == 0 {
		t.Fatalf("first read: %v", err)
	}
	if n == 0 {
		t.Fatal("first read returned 0 bytes without error")
	}
	// The byte(s) just served must belong to a verified piece:
	// the verified contiguous head (headBytes) must be > 0.
	// Responsive mode fails this: it serves the first chunk
	// ~instantly while no piece has verified yet (headBytes=0).
	// (downloadedBytes cannot be used here — it counts
	// unverified chunk bytes too.)
	if got := statusHeadBytes(t, base, seeder.hash); got == 0 {
		t.Fatalf("stream served %d bytes before any piece was verified "+
			"(headBytes=0) — unverified frontier bytes reach the player", n)
	}
	if !bytes.Equal(buf[:n], seeder.data[:n]) {
		t.Fatal("first stream bytes do not match source data")
	}
}

// Full sequential read + tail range read (matroska cues seek) must
// be byte-exact with correct Content-Length/Range semantics — no
// holes, no short body, no premature EOF.
func TestStreamByteExactAndRange(t *testing.T) {
	seeder := startSeeder(t, 8<<20, 256<<10, 0)
	base := startTestEngine(t)
	addTorrent(t, base, seeder, "stream")

	// Tail range first (demuxer seeking to cues at the end).
	req, _ := http.NewRequest("GET", base+"/stream/"+seeder.hash, nil)
	tailStart := int64(len(seeder.data)) - (1 << 20)
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-", tailStart))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	tail, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("tail range status %d, want 206", resp.StatusCode)
	}
	if !bytes.Equal(tail, seeder.data[tailStart:]) {
		t.Fatalf("tail range bytes mismatch: got %d bytes", len(tail))
	}

	// Full read from the start.
	resp2, err := http.Get(base + "/stream/" + seeder.hash)
	if err != nil {
		t.Fatal(err)
	}
	full, err := io.ReadAll(resp2.Body)
	resp2.Body.Close()
	if err != nil {
		t.Fatal(err)
	}
	if resp2.ContentLength != int64(len(seeder.data)) {
		t.Fatalf("Content-Length %d, want %d", resp2.ContentLength, len(seeder.data))
	}
	if !bytes.Equal(full, seeder.data) {
		t.Fatalf("full stream mismatch: got %d bytes, want %d exact",
			len(full), len(seeder.data))
	}
}

// Stream mode concentrates requests in the sequential window: the
// selected file's base priority is None (head/tail explicit +
// reader window drive downloading), so a slow swarm's bandwidth
// goes to the playhead instead of spreading over the whole file.
// Download mode keeps the whole file Normal. The mode endpoint
// switches a live torrent (prefetch promotion, stream<->download).
func TestStreamModePriorities(t *testing.T) {
	seeder := startSeeder(t, 8<<20, 256<<10, 0)
	base := startTestEngine(t)
	addTorrent(t, base, seeder, "stream")

	selectedPriority := func() torrent.PiecePriority {
		global.Lock()
		srv := global.srv
		global.Unlock()
		e := srv.lookup(seeder.hash)
		if e == nil {
			t.Fatal("entry missing")
		}
		e.mu.Lock()
		defer e.mu.Unlock()
		if e.selected == nil {
			t.Fatal("no selected file")
		}
		return e.selected.Priority()
	}
	if got := selectedPriority(); got != torrent.PiecePriorityNone {
		t.Fatalf("stream mode file priority = %v, want None (sequential window)", got)
	}

	postMode := func(mode string) {
		body := fmt.Sprintf(`{"mode":%q}`, mode)
		resp, err := http.Post(base+"/torrents/"+seeder.hash+"/mode",
			"application/json", bytes.NewReader([]byte(body)))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			b, _ := io.ReadAll(resp.Body)
			t.Fatalf("mode %s status %d: %s", mode, resp.StatusCode, b)
		}
	}
	postMode("download")
	if got := selectedPriority(); got != torrent.PiecePriorityNormal {
		t.Fatalf("download mode file priority = %v, want Normal", got)
	}
	postMode("stream")
	if got := selectedPriority(); got != torrent.PiecePriorityNone {
		t.Fatalf("back to stream mode file priority = %v, want None", got)
	}

	// Unknown mode is a 400, never silently accepted.
	resp, err := http.Post(base+"/torrents/"+seeder.hash+"/mode",
		"application/json", bytes.NewReader([]byte(`{"mode":"bogus"}`)))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("bogus mode status %d, want 400", resp.StatusCode)
	}

	// Give the swarm a moment so cleanup does not race a dial.
	time.Sleep(50 * time.Millisecond)
}
