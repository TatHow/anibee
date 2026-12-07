package engine

import (
	"testing"
	"time"
)

// 2.4.2 speed fix ("39 seeders hein" but 33 KB/s with 32 seeders
// connected): the client config must keep the Seanime-aligned iOS
// tuning — IPv6 off, faster dialling, no request-steal thrash, no
// rate limiters choking tit-for-tat.
func TestNewClientConfigSpeedTuning(t *testing.T) {
	cfg := newClientConfig(t.TempDir())
	if !cfg.DisableIPv6 {
		t.Error("DisableIPv6 = false, want true (Seanime forces it on iOS)")
	}
	if cfg.DialRateLimiter == nil || cfg.DialRateLimiter.Limit() != 40 {
		t.Errorf("DialRateLimiter = %v, want 40/s", cfg.DialRateLimiter)
	}
	if cfg.StealRequestGrace != time.Second {
		t.Errorf("StealRequestGrace = %v, want 1s", cfg.StealRequestGrace)
	}
	// 2.4.10: 200-seeder swarm, only 10-13 connected — churn
	// through more candidates, faster.
	if cfg.EstablishedConnsPerTorrent != 120 {
		t.Errorf("EstablishedConnsPerTorrent = %d, want 120", cfg.EstablishedConnsPerTorrent)
	}
	if cfg.HalfOpenConnsPerTorrent != 80 || cfg.TotalHalfOpenConns != 240 {
		t.Errorf("half-open = %d/%d, want 80/240",
			cfg.HalfOpenConnsPerTorrent, cfg.TotalHalfOpenConns)
	}
	if cfg.TorrentPeersHighWater != 1000 || cfg.TorrentPeersLowWater != 100 {
		t.Errorf("peers water = %d/%d, want 1000/100",
			cfg.TorrentPeersHighWater, cfg.TorrentPeersLowWater)
	}
	if cfg.MaxUnverifiedBytes != 128<<20 {
		t.Errorf("MaxUnverifiedBytes = %d, want %d", cfg.MaxUnverifiedBytes, 128<<20)
	}
	if cfg.PieceHashersPerTorrent != 4 {
		t.Errorf("PieceHashersPerTorrent = %d, want 4", cfg.PieceHashersPerTorrent)
	}
	if cfg.DownloadRateLimiter != nil {
		t.Error("DownloadRateLimiter set, want nil (unlimited)")
	}
	if cfg.NoUpload {
		t.Error("NoUpload = true, want false (tit-for-tat needs upload)")
	}
	if cfg.Seed {
		t.Error("Seed = true, want false (no seeding after completion)")
	}
	if cfg.LocalServiceDiscovery != nil {
		t.Error("LocalServiceDiscovery set, want nil (iOS multicast entitlement)")
	}
	if !cfg.NoDefaultPortForwarding {
		t.Error("NoDefaultPortForwarding = false, want true on iOS")
	}
	// 2.4.9: RAM-window eviction makes "complete" transient;
	// mutually-complete seeders must stay for seek-back
	// re-downloads.
	if cfg.DropMutuallyCompletePeers {
		t.Error("DropMutuallyCompletePeers = true, want false (memory streaming seek-back)")
	}
}

// The head window must keep enough distinct pieces in flight on
// large-piece torrents: 32 MiB on a 4 MiB-piece BluRay torrent is
// only 8 pieces, which starves a many-seeder swarm.
func TestHeadPieceCount(t *testing.T) {
	cases := []struct {
		pieceLength int64
		total       int
		want        int
	}{
		{4 << 20, 1000, 16},    // BluRay: min piece count wins over 32 MiB
		{1 << 20, 1000, 32},    // 32 MiB = 32 pieces
		{256 << 10, 1000, 128}, // small pieces: 32 MiB window
		{16 << 20, 1000, 4},    // huge pieces: 64 MiB cap
		{4 << 20, 5, 5},        // never more than the file has
		{0, 100, 0},
		{1 << 20, 0, 0},
	}
	for _, c := range cases {
		if got := headPieceCount(c.pieceLength, c.total); got != c.want {
			t.Errorf("headPieceCount(%d, %d) = %d, want %d",
				c.pieceLength, c.total, got, c.want)
		}
	}
}

// 2.4.10: prefetch yields bandwidth while a stream frontier is
// fetching; stream/download entries never yield.
func TestShouldYieldPrefetch(t *testing.T) {
	cases := []struct {
		mode           string
		othersFetching bool
		want           bool
	}{
		{modePrefetch, true, true},
		{modePrefetch, false, false},
		{modeStream, true, false},
		{modeDownload, true, false},
	}
	for _, c := range cases {
		if got := shouldYieldPrefetch(c.mode, c.othersFetching); got != c.want {
			t.Errorf("shouldYieldPrefetch(%q, %v) = %v, want %v",
				c.mode, c.othersFetching, got, c.want)
		}
	}
	if streamReadahead != 128<<20 {
		t.Errorf("streamReadahead = %d, want 128 MiB", streamReadahead)
	}
}
