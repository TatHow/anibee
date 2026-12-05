package engine

import (
	"encoding/json"

	"fmt"
	"github.com/anacrolix/torrent"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func (s *server) routes(mux *http.ServeMux) {
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.HandleFunc("POST /torrents", s.handleAdd)
	mux.HandleFunc("GET /torrents/{hash}/status", s.handleStatus)
	mux.HandleFunc("POST /torrents/{hash}/pause", s.handlePause)
	mux.HandleFunc("POST /torrents/{hash}/resume", s.handleResume)
	mux.HandleFunc("POST /torrents/{hash}/mode", s.handleMode)
	mux.HandleFunc("POST /torrents/{hash}/remove", s.handleRemove)
	mux.HandleFunc("GET /stream/{hash}", s.handleStream)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		writeError(w, http.StatusNotFound, fmt.Errorf("no such route: %s %s", r.Method, r.URL.Path))
	})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, code int, err error) {
	writeJSON(w, code, map[string]string{"error": err.Error()})
}

func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "version": version})
}

// normalizeHash validates a {hash} path value: 40 hex chars, lowercased.
func normalizeHash(raw string) (string, error) {
	h := strings.ToLower(strings.TrimSpace(raw))
	if len(h) != 40 {
		return "", fmt.Errorf("invalid infohash %q", raw)
	}
	for _, c := range h {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return "", fmt.Errorf("invalid infohash %q", raw)
		}
	}
	return h, nil
}

func (s *server) lookup(hash string) *entry {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.entries[hash]
}

func decodeAddRequest(r *http.Request) (addRequest, error) {
	var req addRequest
	if r.Body != nil {
		dec := json.NewDecoder(r.Body)
		if err := dec.Decode(&req); err != nil && err.Error() != "EOF" {
			return req, fmt.Errorf("invalid JSON body: %w", err)
		}
	}
	if req.DownloadDir != "" {
		abs, err := filepath.Abs(req.DownloadDir)
		if err != nil {
			return req, err
		}
		req.DownloadDir = abs
	}
	return req, nil
}

// handleAdd registers the torrent immediately (so status polling by
// infohash works during the metadata wait, with live peer counts), then
// waits up to metadataTimeout for metadata before responding. On timeout
// it responds 504 but the torrent stays registered and keeps fetching
// metadata; Dart can poll status and re-POST to get the file info.
func (s *server) handleAdd(w http.ResponseWriter, r *http.Request) {
	req, err := decodeAddRequest(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	if req.DownloadDir == "" {
		writeError(w, http.StatusBadRequest, fmt.Errorf("downloadDir is required"))
		return
	}
	if req.Mode != "" && !validMode(req.Mode) {
		writeError(w, http.StatusBadRequest, fmt.Errorf("invalid mode %q", req.Mode))
		return
	}
	// Resolve the infohash up front so the entry can be registered before
	// the torrent is added / metadata arrives.
	_, hash, err := s.buildSpec(req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}

	s.mu.Lock()
	e := s.entries[hash]
	if e == nil {
		e = &entry{hash: hash}
		s.entries[hash] = e
	}
	s.mu.Unlock()

	e.mu.Lock()
	active := e.t != nil
	sameDir := e.downloadDir == "" || e.downloadDir == req.DownloadDir
	e.mu.Unlock()
	if active && !sameDir {
		writeError(w, http.StatusConflict,
			fmt.Errorf("torrent %s already active with a different downloadDir; remove it first", hash))
		return
	}
	if !active {
		if err := s.activate(e, req); err != nil {
			writeError(w, http.StatusBadRequest, err)
			return
		}
	} else if req.Mode != "" {
		// Re-adding a live torrent with a mode (e.g. a stream
		// upgraded to Download) switches its priorities.
		e.setMode(req.Mode)
	}
	s.waitMetadata(w, r, e)
}

// waitMetadata blocks until metadata is processed or the timeout hits,
// then writes the add response (or a 504 error; torrent stays registered).
func (s *server) waitMetadata(w http.ResponseWriter, r *http.Request, e *entry) {
	e.mu.Lock()
	ready := e.hasMetadata
	metaReady := e.metaReady
	e.mu.Unlock()
	if !ready {
		timer := time.NewTimer(metadataTimeout)
		defer timer.Stop()
		select {
		case <-metaReady:
		case <-timer.C:
			writeError(w, http.StatusGatewayTimeout,
				fmt.Errorf("timed out waiting for torrent metadata; torrent stays registered, poll status"))
			return
		case <-r.Context().Done():
			return
		}
	}
	writeJSON(w, http.StatusOK, e.infoResponse())
}

func (s *server) handleStatus(w http.ResponseWriter, r *http.Request) {
	hash, err := normalizeHash(r.PathValue("hash"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	e := s.lookup(hash)
	if e == nil {
		writeError(w, http.StatusNotFound, fmt.Errorf("unknown torrent %s", hash))
		return
	}
	writeJSON(w, http.StatusOK, e.status())
}

// status computes the live status. Pre-metadata it reports zeros with live
// peer counts and hasMetadata=false, so Dart's connecting dialog can show
// found/connected while BEP9 metadata is still being fetched.
func (e *entry) status() statusJSON {
	e.mu.Lock()
	t, selected, paused, hasMetadata := e.t, e.selected, e.paused, e.hasMetadata
	fileSize, snap, mode := e.fileSize, e.snap, e.mode
	e.mu.Unlock()

	if t == nil {
		// Paused (or mid-activation): serve the snapshot, no peers/speed.
		snap.Paused = paused
		snap.HasMetadata = hasMetadata
		snap.Mode = mode
		snap.PeersConnected = 0
		snap.PeersFound = 0
		snap.SeedersConnected = 0
		snap.LeechersConnected = 0
		snap.SpeedBps = 0
		return snap
	}

	stats := t.Stats()
	st := statusJSON{
		PeersConnected:   stats.ActivePeers,
		PeersFound:       stats.TotalPeers,
		SeedersConnected: stats.ConnectedSeeders,
		Paused:           false,
		HasMetadata:      hasMetadata,
		Mode:             mode,
	}
	st.LeechersConnected = st.PeersConnected - st.SeedersConnected
	if st.LeechersConnected < 0 {
		st.LeechersConnected = 0
	}
	if st.PeersFound < st.PeersConnected {
		st.PeersFound = st.PeersConnected
	}
	st.SpeedBps = e.sampleSpeed(stats.BytesReadData.Int64())

	if !hasMetadata || selected == nil {
		return st
	}
	st.TotalBytes = fileSize
	st.DownloadedBytes = selected.BytesCompleted()
	if st.DownloadedBytes > st.TotalBytes {
		st.DownloadedBytes = st.TotalBytes
	}
	if st.TotalBytes > 0 {
		st.Fraction = float64(st.DownloadedBytes) / float64(st.TotalBytes)
	}
	st.Complete = st.TotalBytes > 0 && st.DownloadedBytes >= st.TotalBytes
	st.HeadBytes = headBytes(selected)

	e.mu.Lock()
	e.snap = st
	e.mu.Unlock()
	return st
}

// sampleSpeed derives current download speed from BytesReadData deltas
// between status polls, lightly smoothed. First sample after activation
// reports 0.
func (e *entry) sampleSpeed(readBytes int64) int64 {
	now := time.Now()
	e.mu.Lock()
	defer e.mu.Unlock()
	if !e.lastSample.IsZero() {
		if dt := now.Sub(e.lastSample).Seconds(); dt >= 0.2 {
			inst := float64(readBytes-e.lastReadBytes) / dt
			if inst < 0 {
				inst = 0
			}
			if e.speedBps == 0 {
				e.speedBps = inst
			} else {
				e.speedBps = 0.5*e.speedBps + 0.5*inst
			}
			e.lastReadBytes = readBytes
			e.lastSample = now
		}
	} else {
		e.lastReadBytes = readBytes
		e.lastSample = now
	}
	return int64(e.speedBps)
}

// headBytes is the contiguous bytes available from the start of the file:
// complete pieces from the beginning, stopping at the first incomplete
// one. Piece-granular, which matches what the reader can serve without
// waiting.
func headBytes(f *torrent.File) int64 {
	var n int64
	for _, ps := range f.State() {
		if !ps.Complete {
			break
		}
		n += ps.Bytes
	}
	return n
}

func (s *server) handlePause(w http.ResponseWriter, r *http.Request) {
	hash, err := normalizeHash(r.PathValue("hash"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	e := s.lookup(hash)
	if e == nil {
		writeError(w, http.StatusNotFound, fmt.Errorf("unknown torrent %s", hash))
		return
	}
	// Snapshot first so status-while-paused reports real progress.
	_ = e.status()
	e.mu.Lock()
	already := e.paused
	e.paused = true
	e.mu.Unlock()
	if !already {
		e.deactivate()
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "paused": true})
}

// handleResume re-adds a paused torrent (completion state on disk makes it
// continue, not restart). The body may repeat the add fields; if the
// torrent is unknown (e.g. engine restarted) a full body re-registers it.
func (s *server) handleResume(w http.ResponseWriter, r *http.Request) {
	hash, err := normalizeHash(r.PathValue("hash"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	req, err := decodeAddRequest(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	if req.Mode != "" && !validMode(req.Mode) {
		writeError(w, http.StatusBadRequest, fmt.Errorf("invalid mode %q", req.Mode))
		return
	}
	e := s.lookup(hash)
	if e == nil {
		if req.DownloadDir == "" || (req.Magnet == "" && req.TorrentPath == "") {
			writeError(w, http.StatusNotFound,
				fmt.Errorf("unknown torrent %s; resume with magnet/torrentPath and downloadDir to re-register", hash))
			return
		}
		e = &entry{hash: hash}
		s.mu.Lock()
		if existing := s.entries[hash]; existing != nil {
			e = existing
		} else {
			s.entries[hash] = e
		}
		s.mu.Unlock()
	}

	e.mu.Lock()
	active := e.t != nil
	if req.Magnet == "" {
		req.Magnet = e.magnet
	}
	if req.TorrentPath == "" {
		req.TorrentPath = e.torrentPath
	}
	if req.DownloadDir == "" {
		req.DownloadDir = e.downloadDir
	}
	if len(req.ExtraTrackers) == 0 {
		req.ExtraTrackers = e.extraTrackers
	}
	e.mu.Unlock()

	if !active {
		if req.DownloadDir == "" || (req.Magnet == "" && req.TorrentPath == "") {
			writeError(w, http.StatusBadRequest,
				fmt.Errorf("nothing to resume from; provide magnet/torrentPath and downloadDir"))
			return
		}
		if err := s.activate(e, req); err != nil {
			writeError(w, http.StatusBadRequest, err)
			return
		}
	} else if req.Mode != "" {
		e.setMode(req.Mode)
	}
	s.waitMetadata(w, r, e)
}

// handleMode switches a torrent's mode (stream/download/prefetch,
// 2.4.6) on a live or paused entry — prefetch promotion to
// playback and stream-to-Download upgrades use it. Priorities
// re-apply immediately when metadata is known.
func (s *server) handleMode(w http.ResponseWriter, r *http.Request) {
	hash, err := normalizeHash(r.PathValue("hash"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	var body struct {
		Mode string `json:"mode"`
	}
	if r.Body != nil {
		json.NewDecoder(r.Body).Decode(&body)
	}
	if !validMode(body.Mode) {
		writeError(w, http.StatusBadRequest, fmt.Errorf("invalid mode %q", body.Mode))
		return
	}
	e := s.lookup(hash)
	if e == nil {
		writeError(w, http.StatusNotFound, fmt.Errorf("unknown torrent %s", hash))
		return
	}
	e.setMode(body.Mode)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "mode": body.Mode})
}

func (s *server) handleRemove(w http.ResponseWriter, r *http.Request) {
	hash, err := normalizeHash(r.PathValue("hash"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	var body struct {
		DeleteFiles bool `json:"deleteFiles"`
	}
	if r.Body != nil {
		json.NewDecoder(r.Body).Decode(&body) // empty body is fine
	}
	e := s.lookup(hash)
	if e == nil {
		writeError(w, http.StatusNotFound, fmt.Errorf("unknown torrent %s", hash))
		return
	}
	e.mu.Lock()
	downloadDir := e.downloadDir
	e.mu.Unlock()

	e.deactivate()
	s.mu.Lock()
	delete(s.entries, hash)
	s.mu.Unlock()

	if body.DeleteFiles {
		if err := s.deleteDownloadContents(downloadDir); err != nil {
			writeError(w, http.StatusInternalServerError, err)
			return
		}
		os.Remove(filepath.Join(s.dataDir, "metainfo", hash+".torrent"))
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// deleteDownloadContents removes everything inside downloadDir (the dir
// itself stays). Refuses obviously dangerous targets.
func (s *server) deleteDownloadContents(downloadDir string) error {
	if downloadDir == "" {
		return nil
	}
	clean := filepath.Clean(downloadDir)
	if clean == "/" || clean == s.dataDir || len(clean) < 4 {
		return fmt.Errorf("refusing to delete contents of %q", downloadDir)
	}
	entries, err := os.ReadDir(clean)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	for _, en := range entries {
		if err := os.RemoveAll(filepath.Join(clean, en.Name())); err != nil {
			return err
		}
	}
	return nil
}

var contentTypes = map[string]string{
	".mkv":  "video/x-matroska",
	".mp4":  "video/mp4",
	".m4v":  "video/x-m4v",
	".webm": "video/webm",
	".avi":  "video/x-msvideo",
}

// handleStream serves the selected file with Range support. The
// anacrolix reader prioritizes pieces at the read head (readahead
// window) and blocks until the needed pieces arrive; request-context
// cancellation unblocks it when the player disconnects or seeks away.
//
// The reader is deliberately NOT responsive (2.4.6). Responsive
// mode serves chunks from pieces that have not been hash-verified
// yet ("Don't wait for pieces to complete and be verified"). At
// the download frontier — exactly where the playhead sits on a
// slow swarm — that fed the decoder unverified bytes: corrupt
// grey/magenta blocks, then the demuxer resyncing/EOFing to the
// tail ("jitna download huwa utna chalta, pixel break hota aur
// ending chalajata", Two Heroes stalled at 4% with 0 seeders).
// Non-responsive reads only ever return verified bytes and block
// at the frontier, so a slow swarm means buffering, never
// corruption or a jump to the ending. Regression test:
// TestStreamServesOnlyVerifiedBytes.
func (s *server) handleStream(w http.ResponseWriter, r *http.Request) {
	hash, err := normalizeHash(r.PathValue("hash"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err)
		return
	}
	e := s.lookup(hash)
	if e == nil {
		writeError(w, http.StatusNotFound, fmt.Errorf("unknown torrent %s", hash))
		return
	}
	e.mu.Lock()
	selected, paused, hasMetadata, fileName := e.selected, e.paused, e.hasMetadata, e.fileName
	e.mu.Unlock()
	if paused {
		writeError(w, http.StatusConflict, fmt.Errorf("torrent %s is paused", hash))
		return
	}
	if !hasMetadata || selected == nil {
		writeError(w, http.StatusConflict, fmt.Errorf("torrent %s has no metadata yet", hash))
		return
	}
	reader := selected.NewReader()
	defer reader.Close()
	// No SetResponsive: verified bytes only (see above).
	reader.SetReadahead(streamReadahead)
	reader.SetContext(r.Context())

	ext := strings.ToLower(filepath.Ext(fileName))
	ct := contentTypes[ext]
	if ct == "" {
		ct = "application/octet-stream"
	}
	w.Header().Set("Content-Type", ct)
	http.ServeContent(w, r, filepath.Base(fileName), time.Time{}, reader)
}
