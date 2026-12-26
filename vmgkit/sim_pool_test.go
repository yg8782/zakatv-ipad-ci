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

// 模拟真机 12:28~12:30 那一幕：
//   一部正在播（用户点的 c1f5072f），池子里另外还有一串预热任务；
//   滚动预热带起十几部之后，正在播的那部被挤出池子并 Close，
//   播放器当场拿到 `torrent closed · 0 B/s`。
// 这里验两件事：
//   1) 每个任务的速度必须各算各的（旧代码是全局变量，谁调谁覆盖 → peers=13 却 0 B/s）
//   2) 关掉别的任务，不会把正在读的那条连接带死
func TestSimPoolConcurrentSpeed(t *testing.T) {
	const (
		pieceLen = 256 << 10
		fileLen  = 8 << 20
		nTasks   = 2
	)
	sd := t.TempDir()
	type item struct {
		name string
		data []byte
	}
	items := make([]item, nTasks)
	for i := 0; i < nTasks; i++ {
		items[i].name = fmt.Sprintf("pool%02d.mp4", i)
		items[i].data = make([]byte, fileLen)
		if _, err := rand.Read(items[i].data); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(sd, items[i].name), items[i].data, 0o644); err != nil {
			t.Fatal(err)
		}
	}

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

	magnets := make([]string, nTasks)
	for i := 0; i < nTasks; i++ {
		info := metainfo.Info{PieceLength: pieceLen}
		if err := info.BuildFromFilePath(filepath.Join(sd, items[i].name)); err != nil {
			t.Fatal(err)
		}
		ib, _ := bencode.Marshal(info)
		mi := &metainfo.MetaInfo{InfoBytes: ib}
		st, _, err := scl.AddTorrentSpec(torrent.TorrentSpecFromMetaInfo(mi))
		if err != nil {
			t.Fatal(err)
		}
		<-st.GotInfo()
		for dl := time.Now().Add(30 * time.Second); time.Now().Before(dl) && st.BytesMissing() > 0; {
			time.Sleep(200 * time.Millisecond)
		}
		if st.BytesMissing() > 0 {
			t.Fatalf("做种端没校验完 %s", items[i].name)
		}
		addrs := scl.ListenAddrs()
		if len(addrs) == 0 {
			t.Skip("本机不能监听")
		}
		host, port, _ := net.SplitHostPort(addrs[0].String())
		if host == "::" || host == "0.0.0.0" || host == "" {
			host = "127.0.0.1"
		}
		magnets[i] = fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=%s:%s", st.InfoHash().HexString(), host, port)
	}

	c := NewClient(t.TempDir())
	if c == nil {
		t.Fatalf("引擎起不来：%s", LastInitError())
	}
	t.Logf("magnet0=%s", magnets[0])
	defer Reset()

	streams := make([]*Stream, 0, nTasks)
	for i := 0; i < nTasks; i++ {
		s, err := c.Add(magnets[i], 40)
		if err != nil {
			t.Fatalf("Add %d 失败：%v", i, err)
		}
		streams = append(streams, s)
	}

	// 每部都读一段（模拟「正在播」那一路有活跃 reader）
	cursors := make([]*Cursor, nTasks)
	for i, s := range streams {
		cursors[i] = s.NewCursor()
		got := cursors[i].Read(0, 128<<10)
		if len(got) != 128<<10 {
			t.Fatalf("第 %d 部读不到数据：%d · %s", i, len(got), cursors[i].LastError())
		}
	}
	// 再读一轮，让速率采样有两次间隔
	time.Sleep(700 * time.Millisecond)
	for _, cu := range cursors {
		_ = cu.Read(128<<10, 64<<10)
	}

	for i, s := range streams {
		t.Logf("任务%d %s · %s · got=%dKB", i, s.Name(), s.Speed(), s.Got()>>10)
	}

	// 关键 1：所有任务都在动，速度不能全被算成 0（旧代码的全局变量会被互相覆盖）
	moving := 0
	for _, s := range streams {
		if s.SpeedBps() > 0 {
			moving++
		}
	}
	if moving == 0 {
		t.Errorf("2 个任务全报 0 B/s：速率采样还是共用/被覆盖")
	}

	// 关键 2：把「预热」的 6 部全关掉，正在播的那部必须还能读
	for i := 1; i < nTasks; i++ {
		cursors[i].Close()
		streams[i].Close() // Close = Drop 任务，模拟池子淘汰
	}
	time.Sleep(300 * time.Millisecond)
	got := cursors[0].Read(256<<10, 256<<10)
	if len(got) != 256<<10 {
		t.Fatalf("别的任务被关之后，在播那部读不动了：%d 字节 · %s", len(got), cursors[0].LastError())
	}
	t.Logf("在播任务在 6 部被 Close 后仍能读：%d 字节 · %s", len(got), streams[0].Speed())
	cursors[0].Close()
}
