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
	if cfg.DialRateLimiter == nil || cfg.DialRateLimiter.Limit() != 20 {
		t.Errorf("DialRateLimiter = %v, want 20/s", cfg.DialRateLimiter)
	}
	if cfg.StealRequestGrace != time.Second {
		t.Errorf("StealRequestGrace = %v, want 1s", cfg.StealRequestGrace)
	}
	if cfg.EstablishedConnsPerTorrent != 80 {
		t.Errorf("EstablishedConnsPerTorrent = %d, want 80", cfg.EstablishedConnsPerTorrent)
	}
	if cfg.HalfOpenConnsPerTorrent != 40 || cfg.TotalHalfOpenConns != 160 {
		t.Errorf("half-open = %d/%d, want 40/160",
			cfg.HalfOpenConnsPerTorrent, cfg.TotalHalfOpenConns)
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
// large-piece torrents: 16 MiB on a 4 MiB-piece BluRay torrent is
// only 4 pieces, which starves a 32-seeder swarm.
func TestHeadPieceCount(t *testing.T) {
	cases := []struct {
		pieceLength int64
		total       int
		want        int
	}{
		{4 << 20, 1000, 16},  // BluRay: min piece count wins over 16 MiB
		{1 << 20, 1000, 16},  // 16 MiB = 16 pieces
		{256 << 10, 1000, 64}, // small pieces: 16 MiB window
		{16 << 20, 1000, 4},  // huge pieces: 64 MiB cap
		{4 << 20, 5, 5},      // never more than the file has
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
