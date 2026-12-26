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
)

// 验 1.10.48/99 那条真因：预热超时不能把任务扔掉。
//
// 场景就是真机日志里那部 ed8b574b：预热 20 秒没等到元数据，但人已经连上（peers=1 seeds=1）。
// 旧代码超时 t.Drop() → 用户点开同一部片从零 announce，再等 20~60 秒。
// 现在要验两件事：
//  1. 超时之后 client 里这个任务还在（没被 Drop）
//  2. 同一部片第二次 Add 直接接着等，能拿到元数据并读出字节（不是从头再来）
func TestAddReusesTorrentAfterMetadataTimeout(t *testing.T) {
	sd := t.TempDir()
	name := "reuse.bin"
	data := make([]byte, 4<<20)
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
	scl, err := torrent.NewClient(scfg)
	if err != nil {
		t.Fatal(err)
	}
	defer scl.Close()
	st, _, err := scl.AddTorrentSpec(torrent.TorrentSpecFromMetaInfo(mi))
	if err != nil {
		t.Fatal(err)
	}
	<-st.GotInfo()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) && st.BytesMissing() > 0 {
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

	c := NewClient(t.TempDir())
	if c == nil {
		t.Fatalf("引擎起不来：%s", LastInitError())
	}
	// 第一次：故意给一个没人监听的端口 → 1 秒元数据超时（等价于预热没等到）
	bad := fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=127.0.0.1:1", ih)
	if _, err := c.Add(bad, 1); err == nil {
		t.Fatal("第一次应该超时")
	}
	if _, ok := client.Torrent(st.InfoHash()); !ok {
		t.Fatal("超时后任务被扔掉了 —— 预热白做，用户点开要重新 announce")
	}
	// 第二次：同 infohash，正确地址 → 必须复用同一任务并拿到元数据
	good := fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=%s:%s", ih, host, port)
	s, err := c.Add(good, 30)
	if err != nil {
		t.Fatalf("复用后仍然拿不到元数据：%v · stat=%s", err, c.Stat())
	}
	if s.Size() != int64(len(data)) {
		t.Fatalf("大小不对：%d", s.Size())
	}
	head := s.Read(0, 256<<10)
	if len(head) != 256<<10 {
		t.Fatalf("首段读不到：%d · err=%s", len(head), s.LastError())
	}
	if string(head[:64]) != string(data[:64]) {
		t.Fatal("首段内容不一致")
	}
	t.Logf("OK · 超时未被丢弃 · 复用后 peers=%s", s.Peers())
	s.Close()
}
