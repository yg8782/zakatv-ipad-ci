package torrentkit

import (
	"bytes"
	"crypto/rand"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
)

// 1.10.47 / 98 的验收：多路连接各自读不同偏移，字节必须一路不错位。
//
// 真机 97 版日志里内核报 `Invalid NAL unit size (51176 > 32730)` / `Packet corrupt`，
// 根因是所有连接共用一个 torrent.Reader —— 每路 Read 都先 Seek，谁把别人的位置挪了，
// 那一头就收到错位的字节。这个测试就是拿四路并发去踩同一个 Stream：
//   - 两路读文件头（模拟内核起播）
//   - 一路读尾部（MP4 的 moov 索引常在末尾）
//   - 一路来回跳（模拟内核 seek）
// 每一路读回来的字节都和源文件逐字节比对；有一处不对就是没修好。
func TestCursorConcurrentReads(t *testing.T) {
	sd := t.TempDir()
	name := "sample.bin"
	const total = 8 << 20
	data := make([]byte, total)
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
		t.Fatalf("Add 失败：%v", err)
	}
	defer s.Close()

	type job struct {
		name string
		offs []int64
	}
	// 尾部的 moov、头部的 moof、中间的随机跳
	jobs := []job{
		{"头", []int64{0, 256 << 10, 3 << 20}},
		{"尾", []int64{total - (1 << 20), total - (256 << 10)}},
		{"中", []int64{4 << 20, 5 << 20}},
		{"跳", []int64{7 << 20, 1 << 20, 2 << 20}},
	}

	var wg sync.WaitGroup
	errCh := make(chan string, 16)
	for _, j := range jobs {
		wg.Add(1)
		go func(j job) {
			defer wg.Done()
			cur := s.NewCursor()
			if cur == nil {
				errCh <- j.name + "：游标建不起来"
				return
			}
			defer cur.Close()
			for _, off := range j.offs {
				// 每段读满 256KB，允许分几次凑（磁力点播本来就是慢慢来）
				var got []byte
				t0 := time.Now()
				for len(got) < 256<<10 && time.Since(t0) < 40*time.Second {
					d := cur.Read(off+int64(len(got)), 256<<10-len(got))
					if len(d) == 0 {
						time.Sleep(20 * time.Millisecond)
						continue
					}
					got = append(got, d...)
				}
				if len(got) != 256<<10 {
					errCh <- fmt.Sprintf("%s@%d：只读到 %d 字节 · err=%s", j.name, off, len(got), cur.LastError())
					return
				}
				want := data[off : off+int64(len(got))]
				if !bytes.Equal(got, want) {
					// 找出第一处不一致，日志里直接给位置
					bad := 0
					for bad < len(got) && got[bad] == want[bad] {
						bad++
					}
					errCh <- fmt.Sprintf("%s@%d：第 %d 字节起错位（收到 %#x 应为 %#x）",
						j.name, off, bad, got[bad], want[bad])
					return
				}
			}
		}(j)
	}
	wg.Wait()
	close(errCh)
	for e := range errCh {
		t.Fatal(e)
	}
	t.Logf("四路并发（头/尾/中/跳）逐字节一致 · peers=%s", s.Peers())
}
