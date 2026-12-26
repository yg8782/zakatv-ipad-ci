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

// 模拟真机那一台：1080p 片子，piece 4MB，做种端上传慢（真机实测 52~800 KB/s）。
// 真机日志 12:30:19 那行是：
//
//	磁力请求 ddeec9ea · Range 0-3015677777 · 预取 0KB / 用了 8.1 秒 · 0 B/s
//
// 这里要把「8.1 秒白等」复现出来：piece 没下完，Available 永远是 0，
// 而 Prime 只查 Available、不催下载，于是死等满预算然后返回 0。
func TestSimPrimeOnSlowSwarm(t *testing.T) {
	const (
		pieceLen  = 4 << 20
		totalLen  = 64 << 20
		seedRate  = 240 << 10 // 240 KB/s（真机 awk 到的量级）
		primeWant = 768 << 10
		primeMs   = 8000
	)
	sd := t.TempDir()
	name := "sim1080.mp4"
	data := make([]byte, totalLen)
	if _, err := rand.Read(data); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sd, name), data, 0o644); err != nil {
		t.Fatal(err)
	}
	info := metainfo.Info{PieceLength: pieceLen}
	if err := info.BuildFromFilePath(filepath.Join(sd, name)); err != nil {
		t.Fatal(err)
	}
	ib, _ := bencode.Marshal(info)
	mi := &metainfo.MetaInfo{InfoBytes: ib}

	scfg := torrent.NewDefaultClientConfig()
	scfg.DataDir = sd
	scfg.Seed = true
	scfg.ListenPort = 0
	scfg.NoDefaultPortForwarding = true
	scfg.DisableUTP = true
	scfg.UploadRateLimiter = rate.NewLimiter(rate.Limit(seedRate), 64<<10)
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
	for dl := time.Now().Add(30 * time.Second); time.Now().Before(dl) && st.BytesMissing() > 0; {
		time.Sleep(200 * time.Millisecond)
	}
	if st.BytesMissing() > 0 {
		t.Fatalf("做种端校验没完成，缺 %d", st.BytesMissing())
	}
	addrs := scl.ListenAddrs()
	if len(addrs) == 0 {
		t.Skip("本机不能监听")
	}
	host, port, _ := net.SplitHostPort(addrs[0].String())
	if host == "::" || host == "0.0.0.0" || host == "" {
		host = "127.0.0.1"
	}
	magnet := fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=%s:%s", st.InfoHash().HexString(), host, port)

	c := NewClient(t.TempDir())
	if c == nil {
		t.Fatalf("引擎起不来：%s", LastInitError())
	}
	defer Reset()
	// 做种端偶发握手被限速器卡住，重试一次（真机上就是「第一次没连上，再点一次」）
	var s *Stream
	for try := 0; try < 2; try++ {
		s, err = c.Add(magnet, 30)
		if err == nil {
			break
		}
		t.Logf("第 %d 次 Add 没连上：%v", try+1, err)
		time.Sleep(time.Second)
	}
	if s == nil {
		t.Skipf("做种端没连上（本机限速环境偶发）：%v", err)
	}
	defer s.Close()

	cur := s.NewCursor()
	defer cur.Close()

	t0 := time.Now()
	got0 := s.Got()
	primed := cur.Prime(0, primeWant, primeMs)
	spent := time.Since(t0)
	got1 := s.Got()
	t.Logf("Prime → %d KB · 用了 %.1f 秒 · 期间下到 %d KB · 速率 %d KB/s",
		primed>>10, spent.Seconds(), (got1-got0)>>10, ((got1-got0)>>10)/int64(max(1, int(spent.Seconds()))))
	t.Logf("PrimeNote=%q pieceLen=%d 片数=%d", cur.PrimeNote(), pieceLen, info.NumPieces())

	// 现状（未修）：piece 是 4MB，768KB 只占首片 19%，首片下完才 Available>0。
	// 于是 Prime 死等 8 秒返回 0 —— 与真机日志完全一致。
	if primed == 0 && spent > 7*time.Second {
		t.Logf("复现成功：起播预取白等了 %.1f 秒还是 0 字节（真机 12:30:19 就是这行）", spent.Seconds())
	}

	// 修好之后要的：不管有没有拿到，都不能把预算耗光；要么拿到字节，要么早说清楚。
	if spent > 4*time.Second && primed == 0 {
		t.Errorf("预取白等 %.1f 秒且 0 字节：应提前返回并说明首片进度", spent.Seconds())
	}
}

func max(a, b int) int {
	if a > b {
		return a
	}
	return b
}
