// Command harness is a live-swarm proof driver for the engine: it adds a
// real torrent by magnet, polls status during the metadata wait, downloads
// for a while, checks /stream Range serving against the bytes on disk,
// pauses/resumes, then restarts the engine and re-adds the same
// magnet+downloadDir to prove resume reuses completed pieces.
//
// Usage:
//
//	go run -tags "nosqlite nowebtorrent purego_utp" ./cmd/harness \
//	  -magnet 'magnet:?xt=urn:btih:...' -seconds 60
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/sezkc16/anibee/engine"
)

var base string

func fatal(format string, args ...any) {
	fmt.Printf("FAIL: "+format+"\n", args...)
	os.Exit(1)
}

func doJSON(method, path string, body any, out any) (int, time.Duration) {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, base+path, rd)
	if err != nil {
		fatal("%v", err)
	}
	start := time.Now()
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		fatal("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if out != nil && resp.StatusCode < 300 {
		if err := json.Unmarshal(b, out); err != nil {
			fatal("%s %s: bad JSON %s: %v", method, path, b, err)
		}
	} else if resp.StatusCode >= 300 {
		fmt.Printf("  %s %s -> %d %s\n", method, path, resp.StatusCode, strings.TrimSpace(string(b)))
	}
	return resp.StatusCode, time.Since(start)
}

type status struct {
	Fraction          float64 `json:"fraction"`
	DownloadedBytes   int64   `json:"downloadedBytes"`
	TotalBytes        int64   `json:"totalBytes"`
	SpeedBps          int64   `json:"speedBps"`
	PeersConnected    int     `json:"peersConnected"`
	PeersFound        int     `json:"peersFound"`
	SeedersConnected  int     `json:"seedersConnected"`
	LeechersConnected int     `json:"leechersConnected"`
	Complete          bool    `json:"complete"`
	Paused            bool    `json:"paused"`
	HeadBytes         int64   `json:"headBytes"`
	HasMetadata       bool    `json:"hasMetadata"`
}

type addResp struct {
	InfoHash string `json:"infoHash"`
	Name     string `json:"name"`
	FileName string `json:"fileName"`
	FileSize int64  `json:"fileSize"`
	Files    []struct {
		Path   string `json:"path"`
		Length int64  `json:"length"`
	} `json:"files"`
}

func getStatus(hash string) status {
	var st status
	code, _ := doJSON("GET", "/torrents/"+hash+"/status", nil, &st)
	if code != 200 {
		fatal("status -> %d", code)
	}
	return st
}

func printStatus(tag string, st status) {
	fmt.Printf("  [%s] meta=%v peers found=%d connected=%d (seeders=%d leechers=%d) downloaded=%d/%d (%.2f%%) speed=%d B/s head=%d complete=%v paused=%v\n",
		tag, st.HasMetadata, st.PeersFound, st.PeersConnected, st.SeedersConnected, st.LeechersConnected, st.DownloadedBytes, st.TotalBytes,
		st.Fraction*100, st.SpeedBps, st.HeadBytes, st.Complete, st.Paused)
}

func main() {
	magnet := flag.String("magnet", "", "magnet URI")
	hash := flag.String("hash", "", "infohash hex (for status polling during add)")
	seconds := flag.Int("seconds", 60, "download observation seconds")
	work := flag.String("work", "", "work dir (default: temp)")
	useTrackers := flag.Bool("trackers", true, "send extra WAN trackers")
	expectComplete := flag.Bool("expectComplete", false, "wait for download completion; pause/resume mid-download")
	torrentPath := flag.String("torrentPath", "", "add via .torrent file instead of magnet")
	observeOnly := flag.Bool("observeOnly", false, "only observe metadata + peer discovery, then stop")
	flag.Parse()
	if (*magnet == "" && *torrentPath == "") || *hash == "" {
		fatal("-magnet or -torrentPath, and -hash required")
	}
	workDir := *work
	if workDir == "" {
		var err error
		workDir, err = os.MkdirTemp("", "anibee-engine-harness-")
		if err != nil {
			fatal("%v", err)
		}
	}
	dataDir := filepath.Join(workDir, "data")
	downloadDir := filepath.Join(workDir, "download")
	fmt.Printf("work=%s\nversion=%s\n", workDir, engine.Version())

	var extraTrackers []string
	if *useTrackers {
		extraTrackers = []string{
			"http://nyaa.tracker.wf:7777/announce",
			"https://tracker.opentrackr.org:1337/announce",
			"udp://tracker.opentrackr.org:1337/announce",
			"udp://open.stealth.si:80/announce",
			"udp://tracker.torrent.eu.org:451/announce",
		}
	}
	addBody := map[string]any{
		"downloadDir": downloadDir, "extraTrackers": extraTrackers,
	}
	if *torrentPath != "" {
		addBody["torrentPath"] = *torrentPath
	} else {
		addBody["magnet"] = *magnet
	}

	startEngine := func() {
		port, err := engine.Start(dataDir)
		if err != nil {
			fatal("Start: %v", err)
		}
		base = fmt.Sprintf("http://127.0.0.1:%d", port)
		var health map[string]any
		code, _ := doJSON("GET", "/health", nil, &health)
		fmt.Printf("engine on %s health=%d %v\n", base, code, health)
	}
	startEngine()

	// --- Add, polling status during the metadata wait ---
	fmt.Println("== POST /torrents (polling status while it waits for metadata)")
	type addResult struct {
		code int
		resp addResp
		dur  time.Duration
	}
	addCh := make(chan addResult, 1)
	go func() {
		var resp addResp
		code, dur := doJSON("POST", "/torrents", addBody, &resp)
		addCh <- addResult{code, resp, dur}
	}()
	preMetaPolls := 0
	var added addResult
pollLoop:
	for {
		select {
		case added = <-addCh:
			break pollLoop
		case <-time.After(1 * time.Second):
			var st status
			code, _ := doJSON("GET", "/torrents/"+*hash+"/status", nil, &st)
			if code == 200 {
				if !st.HasMetadata {
					preMetaPolls++
				}
				printStatus("during-add", st)
			} else {
				fmt.Printf("  [during-add] status -> %d\n", code)
			}
		}
	}
	if added.code != 200 {
		fatal("POST /torrents -> %d", added.code)
	}
	fmt.Printf("added in %s: hash=%s name=%q fileName=%q fileSize=%d files=%d preMetadataStatusPolls=%d\n",
		added.dur.Round(time.Millisecond), added.resp.InfoHash, added.resp.Name,
		added.resp.FileName, added.resp.FileSize, len(added.resp.Files), preMetaPolls)
	for _, f := range added.resp.Files {
		fmt.Printf("  file %q %d bytes\n", f.Path, f.Length)
	}
	if added.resp.InfoHash != *hash {
		fatal("infohash mismatch: %s vs %s", added.resp.InfoHash, *hash)
	}

	// --- Download observation ---
	fmt.Printf("== downloading %ds\n", *seconds)
	var peakSpeed int64
	var peakPeers int
	deadline := time.Now().Add(time.Duration(*seconds) * time.Second)
	var st status
	midPauseDone := false
	for time.Now().Before(deadline) {
		time.Sleep(2 * time.Second)
		st = getStatus(*hash)
		printStatus("download", st)
		if st.SpeedBps > peakSpeed {
			peakSpeed = st.SpeedBps
		}
		if st.PeersConnected > peakPeers {
			peakPeers = st.PeersConnected
		}
		if *expectComplete && !midPauseDone && st.Fraction > 0.25 && !st.Complete {
			midPauseDone = true
			fmt.Println("== mid-download pause/resume")
			code, _ := doJSON("POST", "/torrents/"+*hash+"/pause", map[string]any{}, nil)
			if code != 200 {
				fatal("mid-download pause -> %d", code)
			}
			time.Sleep(3 * time.Second)
			stP := getStatus(*hash)
			printStatus("mid-paused", stP)
			if !stP.Paused || stP.DownloadedBytes != st.DownloadedBytes && stP.DownloadedBytes < st.DownloadedBytes {
				fatal("mid-download pause not stable: %d -> %d paused=%v", st.DownloadedBytes, stP.DownloadedBytes, stP.Paused)
			}
			var rr addResp
			code, _ = doJSON("POST", "/torrents/"+*hash+"/resume", map[string]any{}, &rr)
			if code != 200 {
				fatal("mid-download resume -> %d", code)
			}
			fmt.Printf("  mid-download resume ok at %d bytes\n", stP.DownloadedBytes)
		}
		if st.Complete {
			break
		}
	}
	if *expectComplete && !st.Complete {
		fatal("expected completion within %ds, at %.2f%%", *seconds, st.Fraction*100)
	}
	fmt.Printf("download phase: downloaded=%d peakSpeedBps=%d peakPeersConnected=%d head=%d\n",
		st.DownloadedBytes, peakSpeed, peakPeers, st.HeadBytes)
	if *observeOnly {
		engine.Stop()
		fmt.Println("HARNESS OBSERVE DONE")
		return
	}
	if st.PeersConnected == 0 && peakPeers == 0 {
		fatal("never connected to any peer")
	}
	if st.DownloadedBytes == 0 {
		fatal("downloaded 0 bytes")
	}

	// --- Stream range check against disk bytes ---
	fmt.Println("== GET /stream range check")
	rangeLen := int64(1 << 20)
	if st.HeadBytes < rangeLen {
		rangeLen = st.HeadBytes
	}
	if rangeLen == 0 {
		fatal("headBytes is 0, cannot range-check stream")
	}
	req, _ := http.NewRequest("GET", base+"/stream/"+*hash, nil)
	req.Header.Set("Range", fmt.Sprintf("bytes=0-%d", rangeLen-1))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		fatal("stream: %v", err)
	}
	streamBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	fmt.Printf("  stream status=%d contentType=%q contentRange=%q bytes=%d\n",
		resp.StatusCode, resp.Header.Get("Content-Type"), resp.Header.Get("Content-Range"), len(streamBytes))
	if resp.StatusCode != http.StatusPartialContent {
		fatal("stream status %d, want 206", resp.StatusCode)
	}
	diskPath := filepath.Join(downloadDir, filepath.FromSlash(added.resp.FileName))
	disk, err := os.Open(diskPath)
	if err != nil {
		fatal("opening downloaded file %s: %v", diskPath, err)
	}
	diskBytes := make([]byte, rangeLen)
	if _, err := io.ReadFull(disk, diskBytes); err != nil {
		fatal("reading disk bytes: %v", err)
	}
	disk.Close()
	if !bytes.Equal(streamBytes, diskBytes) {
		fatal("stream bytes != disk bytes")
	}
	fmt.Printf("  stream bytes == disk bytes at %s (first %d bytes)\n", diskPath, rangeLen)

	// --- Pause / resume ---
	fmt.Println("== pause")
	code, _ := doJSON("POST", "/torrents/"+*hash+"/pause", map[string]any{}, nil)
	stPaused := getStatus(*hash)
	printStatus("paused", stPaused)
	if code != 200 || !stPaused.Paused {
		fatal("pause failed code=%d paused=%v", code, stPaused.Paused)
	}
	time.Sleep(3 * time.Second)
	stPaused2 := getStatus(*hash)
	if stPaused2.DownloadedBytes != stPaused.DownloadedBytes {
		fatal("downloaded grew while paused: %d -> %d", stPaused.DownloadedBytes, stPaused2.DownloadedBytes)
	}
	fmt.Printf("  paused stable at %d bytes\n", stPaused2.DownloadedBytes)

	fmt.Println("== resume (empty body)")
	var resumeResp addResp
	code, dur := doJSON("POST", "/torrents/"+*hash+"/resume", map[string]any{}, &resumeResp)
	fmt.Printf("  resume -> %d in %s fileName=%q\n", code, dur.Round(time.Millisecond), resumeResp.FileName)
	if code != 200 {
		fatal("resume -> %d", code)
	}
	for i := 0; i < 3; i++ {
		time.Sleep(5 * time.Second)
		st = getStatus(*hash)
		printStatus("resumed", st)
	}
	beforeRestart := st.DownloadedBytes
	fmt.Printf("before restart: downloaded=%d\n", beforeRestart)

	// --- Engine restart + re-add: resume must reuse completed pieces ---
	fmt.Println("== Stop + Start + re-add same magnet/downloadDir")
	engine.Stop()
	startEngine()
	var reResp addResp
	code, dur = doJSON("POST", "/torrents", addBody, &reResp)
	fmt.Printf("  re-add -> %d in %s fileName=%q fileSize=%d\n", code, dur.Round(time.Millisecond), reResp.FileName, reResp.FileSize)
	if code != 200 {
		fatal("re-add -> %d", code)
	}
	st = getStatus(*hash)
	printStatus("after-restart-immediate", st)
	if st.DownloadedBytes < beforeRestart {
		fatal("resume lost progress: before=%d after=%d (completed pieces re-downloaded?)",
			beforeRestart, st.DownloadedBytes)
	}
	fmt.Printf("  resume preserved progress: %d -> %d bytes immediately after re-add\n",
		beforeRestart, st.DownloadedBytes)
	for i := 0; i < 2; i++ {
		time.Sleep(5 * time.Second)
		st = getStatus(*hash)
		printStatus("after-restart", st)
	}

	// --- Remove without deleting, then with deleting ---
	fmt.Println("== remove (deleteFiles=false), re-add, remove (deleteFiles=true)")
	code, _ = doJSON("POST", "/torrents/"+*hash+"/remove", map[string]any{"deleteFiles": false}, nil)
	if code != 200 {
		fatal("remove -> %d", code)
	}
	if _, err := os.Stat(diskPath); err != nil {
		fatal("file gone after remove deleteFiles=false: %v", err)
	}
	var re2 addResp
	code, _ = doJSON("POST", "/torrents", addBody, &re2)
	if code != 200 {
		fatal("re-add after remove -> %d", code)
	}
	st = getStatus(*hash)
	printStatus("after-remove-readd", st)
	code, _ = doJSON("POST", "/torrents/"+*hash+"/remove", map[string]any{"deleteFiles": true}, nil)
	if code != 200 {
		fatal("remove deleteFiles=true -> %d", code)
	}
	if _, err := os.Stat(diskPath); !os.IsNotExist(err) {
		fatal("file still exists after deleteFiles=true (err=%v)", err)
	}
	fmt.Println("  deleteFiles=true removed downloaded file")
	engine.Stop()
	fmt.Println("HARNESS PASS")
}
