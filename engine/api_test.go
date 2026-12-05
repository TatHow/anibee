package engine

import (
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
)

// startTestEngine starts the real engine on a temp data dir. No torrent is
// added, so no network beyond loopback is used.
func startTestEngine(t *testing.T) string {
	t.Helper()
	port, err := Start(t.TempDir())
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	t.Cleanup(Stop)
	return "http://127.0.0.1:" + strconv.FormatInt(port, 10)
}

func TestHealth(t *testing.T) {
	base := startTestEngine(t)
	resp, err := http.Get(base + "/health")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	var body map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		t.Fatal(err)
	}
	if body["ok"] != true {
		t.Fatalf("ok = %v", body["ok"])
	}
	if body["version"] != Version() {
		t.Fatalf("version = %v, want %v", body["version"], Version())
	}
}

func TestStartIdempotent(t *testing.T) {
	base := startTestEngine(t)
	port, err := Start(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if "http://127.0.0.1:"+strconv.FormatInt(port, 10) != base {
		t.Fatalf("second Start returned different port %d (base %s)", port, base)
	}
}

func TestBadInput(t *testing.T) {
	base := startTestEngine(t)
	cases := []struct {
		name string
		body string
	}{
		{"empty", `{}`},
		{"no downloadDir", `{"magnet":"magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"}`},
		{"bad magnet", `{"magnet":"not a magnet","downloadDir":"/tmp/x"}`},
		{"both magnet and path", `{"magnet":"magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567","torrentPath":"/tmp/x.torrent","downloadDir":"/tmp/x"}`},
		{"missing torrent file", `{"torrentPath":"/nonexistent/x.torrent","downloadDir":"/tmp/x"}`},
		{"invalid json", `{nope`},
	}
	for _, tc := range cases {
		resp, err := http.Post(base+"/torrents", "application/json", strings.NewReader(tc.body))
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("%s: status %d body %s", tc.name, resp.StatusCode, b)
		}
		var e map[string]string
		if err := json.Unmarshal(b, &e); err != nil || e["error"] == "" {
			t.Fatalf("%s: expected {\"error\":...}, got %s", tc.name, b)
		}
	}
}

func TestUnknownHash(t *testing.T) {
	base := startTestEngine(t)
	unknown := "0123456789abcdef0123456789abcdef01234567"
	for _, tc := range []struct{ method, path string }{
		{"GET", "/torrents/" + unknown + "/status"},
		{"POST", "/torrents/" + unknown + "/pause"},
		{"POST", "/torrents/" + unknown + "/resume"},
		{"POST", "/torrents/" + unknown + "/remove"},
		{"GET", "/stream/" + unknown},
	} {
		req, _ := http.NewRequest(tc.method, base+tc.path, strings.NewReader(`{}`))
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s: %v", tc.method, tc.path, err)
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Fatalf("%s %s: status %d, want 404", tc.method, tc.path, resp.StatusCode)
		}
	}
	// Malformed hash is a 400, not a 404.
	resp, err := http.Get(base + "/torrents/notahash/status")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("malformed hash: status %d, want 400", resp.StatusCode)
	}
}

func TestSelectFile(t *testing.T) {
	// selectFile needs *torrent.File values, which need a live torrent;
	// the extension table is the part worth pinning down here.
	for _, ext := range []string{".mkv", ".mp4", ".m4v", ".webm", ".avi"} {
		if !videoExts[ext] {
			t.Fatalf("videoExts missing %s", ext)
		}
	}
	if videoExts[".srt"] || videoExts[".txt"] {
		t.Fatal("non-video ext in videoExts")
	}
}

// 2.4.4: inside a batch pack the requested episode's file must be
// selected, not the largest file (SPY x FAMILY EP 1 pack).
func TestEpisodeFileScore(t *testing.T) {
	cases := []struct {
		path           string
		season, episode int
		want           int
	}{
		{"Spy x Family S01E01.mkv", 1, 1, 3},
		{"Spy x Family S01E02.mkv", 1, 1, 0},
		{"[Group] Show - S02E01 [1080p].mkv", 1, 1, 1},
		{"[Group] Show - S02E01 [1080p].mkv", 2, 1, 3},
		{"[SubsPlease] Dandadan - 01 (1080p).mkv", 1, 1, 2},
		{"[SubsPlease] Dandadan - 12 (1080p).mkv", 1, 1, 0},
		{"Show EP01 [XviD].avi", 0, 1, 2},
		{"Show - 01v2 [1080p].mkv", 1, 1, 2},
		{"Show E12.mkv", 1, 12, 2},
		{"extras/NCOP.mkv", 1, 1, 0},
		{"Show - 01 ~ 12 [Batch].mkv", 1, 1, 2},
	}
	for _, tc := range cases {
		if got := episodeFileScore(tc.path, tc.season, tc.episode); got != tc.want {
			t.Fatalf("episodeFileScore(%q, %d, %d) = %d, want %d",
				tc.path, tc.season, tc.episode, got, tc.want)
		}
	}
}

func TestNormalizeHash(t *testing.T) {
	h, err := normalizeHash("0123456789ABCDEF0123456789abcdef01234567")
	if err != nil || h != "0123456789abcdef0123456789abcdef01234567" {
		t.Fatalf("got %q, %v", h, err)
	}
	for _, bad := range []string{"", "abc", strings.Repeat("g", 40), strings.Repeat("a", 41)} {
		if _, err := normalizeHash(bad); err == nil {
			t.Fatalf("normalizeHash(%q) should fail", bad)
		}
	}
}
