// Command localseed creates a multi-file torrent from a content directory
// and seeds it on loopback with a stock anacrolix client (Seed=true).
//
// It exists for the harness proof in environments where WAN peer TCP is
// blocked (this VM intercepts direct TCP and its egress proxy only allows
// CONNECT to port 443, so real swarm peers are unreachable): the engine
// under test downloads from this seeder via a magnet with x.pe pointing at
// 127.0.0.1, exercising BEP9 metadata, peer connection, piece download,
// streaming, pause/resume and restart-resume end to end.
//
// Usage:
//
//	localseed -content /path/to/TestAnime -state /path/to/state
//
// Prints one line: SEEDER hash=<hex> port=<port> magnet=<magnet with x.pe>
// then serves until killed.
package main

import (
	"flag"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"

	g "github.com/anacrolix/generics"
	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/time/rate"
)

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "localseed: "+format+"\n", args...)
	os.Exit(1)
}

func main() {
	content := flag.String("content", "", "torrent content directory (its base name becomes the torrent name)")
	state := flag.String("state", "", "state dir for piece completion")
	pieceLength := flag.Int64("pieceLength", 1<<20, "piece length")
	uploadBps := flag.Int64("uploadBps", 0, "upload rate limit bytes/sec (0 = unlimited)")
	flag.Parse()
	if *content == "" || *state == "" {
		fatal("-content and -state required")
	}
	absContent, err := filepath.Abs(*content)
	if err != nil {
		fatal("%v", err)
	}

	info := metainfo.Info{PieceLength: *pieceLength}
	if err := info.BuildFromFilePath(absContent); err != nil {
		fatal("building torrent: %v", err)
	}
	infoBytes, err := bencode.Marshal(info)
	if err != nil {
		fatal("%v", err)
	}
	mi := metainfo.MetaInfo{InfoBytes: infoBytes}
	mi.SetDefaults()
	hash := mi.HashInfoBytes().HexString()

	// Also write the .torrent next to the state dir for torrentPath tests.
	if err := os.MkdirAll(*state, 0o755); err != nil {
		fatal("%v", err)
	}
	tf, err := os.Create(filepath.Join(*state, hash+".torrent"))
	if err != nil {
		fatal("%v", err)
	}
	if err := mi.Write(tf); err != nil {
		fatal("%v", err)
	}
	tf.Close()

	cfg := torrent.NewDefaultClientConfig()
	cfg.DataDir = *state
	cfg.ListenPort = 0
	cfg.NoDHT = true
	cfg.NoDefaultPortForwarding = true
	cfg.LocalServiceDiscovery = nil
	cfg.Seed = true
	cfg.Slogger = slog.New(slog.DiscardHandler)
	if *uploadBps > 0 {
		cfg.UploadRateLimiter = rate.NewLimiter(rate.Limit(*uploadBps), 1<<20)
	}
	client, err := torrent.NewClient(cfg)
	if err != nil {
		fatal("client: %v", err)
	}

	completion, err := storage.NewBoltPieceCompletion(filepath.Join(*state, "completion"))
	if err != nil {
		fatal("%v", err)
	}
	spec, err := torrent.TorrentSpecFromMetaInfoErr(&mi)
	if err != nil {
		fatal("%v", err)
	}
	// Default file layout: <parent>/<torrent name>/<file path> = the
	// content directory as it already exists on disk.
	spec.Storage = storage.NewFileOpts(storage.NewFileClientOpts{
		ClientBaseDir:   filepath.Dir(absContent),
		PieceCompletion: completion,
		UsePartFiles:    g.Some(false),
		DisableMmap:     true,
	})
	t, _, err := client.AddTorrentSpec(spec)
	if err != nil {
		fatal("add: %v", err)
	}
	<-t.GotInfo()
	t.DownloadAll()
	if err := t.VerifyData(); err != nil {
		fatal("verify: %v", err)
	}
	completed := t.BytesCompleted()
	fmt.Printf("SEEDER hash=%s port=%d bytesCompleted=%d length=%d magnet=magnet:?xt=urn:btih:%s&x.pe=127.0.0.1:%d\n",
		hash, client.LocalPort(), completed, t.Length(), hash, client.LocalPort())
	if completed != t.Length() {
		fatal("seeder not complete: %d/%d", completed, t.Length())
	}
	select {} // serve until killed
}
