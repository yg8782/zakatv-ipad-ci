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

// 本机自测：造一个 8MB 的假片 + 一个做种端，让引擎真去连、真拿元数据、真按偏移读字节。
// 不依赖外网（BT 出口被封也能跑），验的是 Add/GotInfo/Reader 这条路本身通不通。
func TestLocalMagnetStream(t *testing.T) {
	sd := t.TempDir()
	name := "sample.bin"
	data := make([]byte, 8<<20)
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

	spec := torrent.TorrentSpecFromMetaInfo(mi)
	st, _, err := scl.AddTorrentSpec(spec)
	if err != nil {
		t.Fatal(err)
	}
	<-st.GotInfo()

	// 等做种端把已有数据校验完
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) && st.BytesMissing() > 0 {
		time.Sleep(200 * time.Millisecond)
	}
	if st.BytesMissing() > 0 {
		t.Fatalf("做种端没校验完，还缺 %d 字节", st.BytesMissing())
	}

	addrs := scl.ListenAddrs()
	if len(addrs) == 0 {
		t.Skip("做种端没起监听（本机环境不允许监听端口）")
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
		t.Fatalf("Add 失败：%v · stat=%s", err, c.Stat())
	}
	if s.Size() != int64(len(data)) {
		t.Fatalf("大小不对：%d vs %d", s.Size(), len(data))
	}
	head := s.Read(0, 256<<10)
	if len(head) != 256<<10 {
		t.Fatalf("首段读不到：%d 字节 · err=%s", len(head), s.LastError())
	}
	tailOff := s.Size() - int64(1<<20)
	tail := s.Read(tailOff, 256<<10)
	if len(tail) != 256<<10 {
		t.Fatalf("尾段读不到：%d 字节 · err=%s", len(tail), s.LastError())
	}
	// 内容对不对
	if string(head[:64]) != string(data[:64]) {
		t.Fatal("首段内容和源文件不一致")
	}
	if string(tail[:64]) != string(data[int(tailOff):int(tailOff)+64]) {
		t.Fatal("尾段内容和源文件不一致")
	}
	t.Logf("OK · %s · peers=%s · stat=%s", s.Name(), s.Peers(), c.Stat())
	s.Close()
}
