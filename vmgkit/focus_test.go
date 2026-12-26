package torrentkit

import (
	"crypto/rand"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
	"golang.org/x/time/rate"
)

// 真机现象复现：整条磁力在 4MB/s 地下，但播放器要的第 0 字节 20 秒都不出来。
// 这里把做种端的**上传**限速（模拟真实 swarm 的慢），然后立刻读首 256KB，看等多久。
func TestHeadReadLatencyUnderSlowSwarm(t *testing.T) {
	sd := t.TempDir()
	name := "slow.bin"
	const size = 96 << 20
	data := make([]byte, size)
	if _, err := rand.Read(data); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sd, name), data, 0o644); err != nil {
		t.Fatal(err)
	}

	info := metainfo.Info{PieceLength: 256 << 10}
	if err := info.BuildFromFilePath(filepath.Join(sd, name)); err != nil {
		t.Fatal(err)
	}
	ib, err := bencode.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	mi := &metainfo.MetaInfo{InfoBytes: ib}

	scfg := torrent.NewDefaultClientConfig()
	scfg.DataDir = sd
	scfg.Seed = true
	scfg.ListenPort = 0
	scfg.NoDefaultPortForwarding = true
	scfg.DisableUTP = true
	// 慢 swarm：上传 1.5MB/s，整部下完要一分多钟，跟真机 4MB/s 拉 4GB 的比例接近。
	scfg.UploadRateLimiter = rate.NewLimiter(rate.Limit(1.5*1024*1024), 1<<20)
	scl, err := torrent.NewClient(scfg)
	if err != nil {
		t.Fatal(err)
	}
	defer scl.Close()

	spec := torrent.TorrentSpecFromMetaInfo(mi)
	st, _, err := scl.AddTorrentSpec(spec)
	if err != nil {
		t.Fatal(err)
	}
	<-st.GotInfo()
	dl := time.Now().Add(20 * time.Second)
	for time.Now().Before(dl) && st.BytesMissing() > 0 {
		time.Sleep(200 * time.Millisecond)
	}

	addrs := scl.ListenAddrs()
	if len(addrs) == 0 {
		t.Skip("做种端没起监听")
	}
	host, port, err := net.SplitHostPort(addrs[0].String())
	if err != nil {
		t.Fatal(err)
	}
	if host == "::" || host == "0.0.0.0" {
		host = "127.0.0.1"
	}

	ih := st.InfoHash().HexString()
	magnet := fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=%s:%s", ih, host, port)

	c := NewClient(t.TempDir())
	if c == nil {
		t.Fatalf("引擎起不来：%s", LastInitError())
	}
	s, err := c.Add(magnet, 30)
	if err != nil {
		t.Fatalf("Add 失败：%v", err)
	}
	defer s.Close()

	t0 := time.Now()
	head := s.Read(0, 256<<10)
	d := time.Since(t0)
	t.Logf("首 256KB：%d 字节 · 用时 %.1f 秒 · %s · %s", len(head), d.Seconds(), s.Peers(), s.Speed())
	if d > 5*time.Second {
		t.Errorf("首字节太慢：%.1f 秒（这正是播放器 20 秒超时的根）", d.Seconds())
	}
}
