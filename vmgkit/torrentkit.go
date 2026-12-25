package torrentkit

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/storage"
)

var (
	clientOnce sync.Once
	client     *torrent.Client
	clientErr  error
	clientDir  string
)

// 最近一次 Add 的任务：Swift 侧在等元数据的时候要能问「现在连了几个 peer、下了多少」。
var (
	lastMu sync.Mutex
	lastT  *torrent.Torrent
	lastIH string
)

func setLast(t *torrent.Torrent, ih string) {
	lastMu.Lock()
	lastT, lastIH = t, ih
	lastMu.Unlock()
}

func clearLast(t *torrent.Torrent) {
	lastMu.Lock()
	if lastT == t {
		lastT, lastIH = nil, ""
	}
	lastMu.Unlock()
}

func initClient(dir string) (*torrent.Client, error) {
	clientOnce.Do(func() {
		_ = os.MkdirAll(dir, 0o755)
		cfg := torrent.NewDefaultClientConfig()
		cfg.DataDir = dir
		cfg.Seed = false
		cfg.ListenPort = 0
		cfg.NoDefaultPortForwarding = true
		cfg.DisableUTP = true
		cfg.DisableTCP = false
		// 4K 片种子上做种的人不多，默认只连十几路时经常一个 peer 都抓不到；
		// 放宽到 80 路半开 40，找人的速度明显快一档。
		cfg.EstablishedConnsPerTorrent = 80
		cfg.HalfOpenConnsPerTorrent = 40
		// **必须显式指定存储，别用默认的 mmap**
		//
		// 真机日志（1.10.42(93)，07:37:28）：
		//   磁力读流出错 2fabfd12 off=0：torrent data downloading disabled
		// 这句不是网络错误。anacrolix 在「往磁盘写一个 piece 失败」时会调用
		// disallowDataDownloadLocked()，把整个任务标成「禁止下载」，
		// 之后 Reader 每次等数据都会直接返回这个错误 —— 一个字节都进不来。
		// 默认存储给文件建 mmap，4K 片是 7GB 稀疏文件：ftruncate 先成功、
		// 真写页的时候空间不够才失败，于是「能拿到元数据、能做种、但永远读不出字节」。
		// 换成普通 read/write（DisableMmap），写失败至少是一个明确错误，不会连带废掉整个任务。
		cfg.DefaultStorage = storage.NewFileOpts(storage.NewFileClientOpts{
			ClientBaseDir: dir,
			DisableMmap:   true,
		})
		// 上次退出的残留文件一律清掉：我们从不续传，留着只占空间。
		// 一部 4K 7GB，看两三部不删就把 iPad 塞满了，塞满之后就是上面那条「下载被禁用」。
		pruneCache(dir)
		clientDir = dir
		client, clientErr = torrent.NewClient(cfg)
	})
	return client, clientErr
}

// pruneCache 清空缓存目录里的残留（只在启动时调，此时没有任何活动任务）。
func pruneCache(dir string) {
	ents, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, e := range ents {
		_ = os.RemoveAll(filepath.Join(dir, e.Name()))
	}
}

// freeBytes 当前缓存目录所在的剩余空间（字节）。拿不到就返回 -1。
func freeBytes(dir string) int64 {
	var st syscall.Statfs_t
	if err := syscall.Statfs(dir, &st); err != nil {
		return -1
	}
	return int64(st.Bavail) * int64(st.Bsize)
}

// human 把字节数说成人话（1.2GB / 780MB）。
func human(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1fGB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.0fMB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.0fKB", float64(n)/(1<<10))
	default:
		return fmt.Sprintf("%d B", n)
	}
}

// FreeDisk 缓存目录可用空间，自检页显示用。
func (c *Client) FreeDisk() string {
	if clientDir == "" {
		return "未知"
	}
	f := freeBytes(clientDir)
	if f < 0 {
		return "未知"
	}
	return human(f)
}

// Client 让 Swift 侧启动一次磁力引擎。
type Client struct{}

// 初始化失败原因（NewClient 返回 nil 时用 LastInitError 取）
var initErrMsg string

func NewClient(dir string) *Client {
	if _, err := initClient(dir); err != nil {
		initErrMsg = err.Error()
		return nil
	}
	return &Client{}
}

// LastInitError 返回上一次 NewClient 失败的原因。
func LastInitError() string { return initErrMsg }

// Stat 返回当前任务的一句话状态：peers=<连着的人> seeds=<做种的人> got=<已下> info=<元数据到没到>
// Swift 侧在等的时候每秒问一次，用户就能看见「正在连片源 · 3 个 peer」而不是干等。
func (c *Client) Stat() string {
	lastMu.Lock()
	t := lastT
	lastMu.Unlock()
	if t == nil {
		return "task=none"
	}
	st := t.Stats()
	got := float64(t.BytesCompleted()) / 1048576.0
	var pct float64
	if ti := t.Info(); ti != nil && ti.TotalLength() > 0 {
		pct = got * 1048576.0 / float64(ti.TotalLength()) * 100.0
	}
	return fmt.Sprintf("peers=%d seeds=%d half=%d pending=%d got=%.1fMB pct=%.1f%% info=%v",
		st.ActivePeers, st.ConnectedSeeders, st.HalfOpenPeers, st.PendingPeers, got, pct, t.Info() != nil)
}

// InfoReady 元数据到了没（= 能不能开始播）。
func (c *Client) InfoReady() bool {
	lastMu.Lock()
	t := lastT
	lastMu.Unlock()
	return t != nil && t.Info() != nil
}

// Stream 对应一个磁力任务，可以按位置边下边读。
type Stream struct {
	t       *torrent.Torrent
	f       *torrent.File
	r       torrent.Reader
	mu        sync.Mutex
	closed    bool
	lastErr   string
	recovered bool
}

// 把首尾各几片提到最高优先级：MP4 的 moov 索引常挂在文件尾部，
// 内核点开第一件事就是去读尾巴。不提前抢这几片，起播就卡在「等最后一兆字节」。
func primePieces(t *torrent.Torrent) {
	n := t.NumPieces()
	if n <= 0 {
		return
	}
	for i := 0; i < 3 && i < n; i++ {
		t.Piece(i).SetPriority(torrent.PiecePriorityNow)
	}
	for i := n - 3; i < n; i++ {
		if i >= 0 {
			t.Piece(i).SetPriority(torrent.PiecePriorityNow)
		}
	}
}

func (c *Client) Add(magnet string, timeoutSec int) (*Stream, error) {
	if client == nil {
		return nil, fmt.Errorf("torrent client not initialized")
	}
	t, err := client.AddMagnet(magnet)
	if err != nil {
		return nil, err
	}
	setLast(t, magnet)
	if timeoutSec <= 0 || timeoutSec > 180 {
		timeoutSec = 60
	}
	select {
	case <-t.GotInfo():
	case <-time.After(time.Duration(timeoutSec) * time.Second):
		st := t.Stats()
		t.Drop()
		clearLast(t)
		return nil, fmt.Errorf("metadata timeout: peers=%d seeds=%d half=%d 一个做种的人都没连上就把磁力链路封了，或者这个种子本身没人做种",
			st.ActivePeers, st.ConnectedSeeders, st.HalfOpenPeers)
	}

	var best *torrent.File
	var bestLen int64
	for _, f := range t.Files() {
		l := f.Length()
		if l > bestLen {
			best, bestLen = f, l
		}
	}
	if best == nil || bestLen == 0 {
		t.Drop()
		clearLast(t)
		return nil, fmt.Errorf("no file in torrent")
	}

	primePieces(t)

	// 空间不够就别开始。7GB 的 4K 在只剩 3GB 的设备上写进去会一路失败，
	// 最终表现是「元数据有了、画面永远不出来」——用户根本看不出是空间问题。
	// 留 1GB 余量给索引和碎片。
	if free := freeBytes(clientDir); free > 0 && free < bestLen+(1<<30) {
		t.Drop()
		clearLast(t)
		return nil, fmt.Errorf("iPad 空间不够：这部片 %s，缓存盘只剩 %s —— 清点空间再试", human(bestLen), human(free))
	}

	r := best.NewReader()
	r.SetReadahead(8 << 20)

	return &Stream{t: t, f: best, r: r}, nil
}

func (s *Stream) Name() string {
	return s.f.DisplayPath()
}

func (s *Stream) Size() int64 {
	return s.f.Length()
}

func (s *Stream) Progress() float64 {
	done, total := s.t.BytesCompleted(), s.t.BytesMissing()
	if done+total == 0 {
		return 0
	}
	return float64(done) / float64(done+total)
}

// Peers 当前这个任务的 peer 概况（给自检用）。
func (s *Stream) Peers() string {
	st := s.t.Stats()
	return fmt.Sprintf("peers=%d seeds=%d half=%d pending=%d", st.ActivePeers, st.ConnectedSeeders, st.HalfOpenPeers, st.PendingPeers)
}

// Read 从文件偏移 off 读 n 字节（最多 4MiB），边下边读。
// 出错时返回已读到的部分（可能为空），原因记在 LastError。
func (s *Stream) Read(off int64, n int) []byte {
	if n <= 0 {
		return []byte{}
	}
	if int64(n) > 4<<20 {
		n = 4 << 20
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		s.lastErr = "closed"
		return []byte{}
	}
	if _, err := s.r.Seek(off, io.SeekStart); err != nil {
		s.lastErr = err.Error()
		return []byte{}
	}
	buf := make([]byte, n)
	got, err := io.ReadFull(s.r, buf)
	// 「torrent data downloading disabled」= 库因为一次写盘失败把整个任务标成禁止下载。
	// 以前遇到这个就一路死到底（真机日志 07:37:28 就是这句），用户看到的是永远转圈。
	// 现在打开下载许可、把首尾片重新提优先级，原地再读一次。
	if err != nil && strings.Contains(err.Error(), "downloading disabled") {
		s.t.AllowDataDownload()
		primePieces(s.t)
		if _, e2 := s.r.Seek(off, io.SeekStart); e2 == nil {
			got, err = io.ReadFull(s.r, buf)
			s.recovered = true
			s.lastErr = "写盘失败后已自动恢复下载"
		}
	}
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		s.lastErr = err.Error()
	} else if !s.recovered {
		s.lastErr = ""
	}
	return buf[:got]
}

func (s *Stream) LastError() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.lastErr
}

func (s *Stream) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	s.closed = true
	if s.r != nil {
		s.r.Close()
	}
	if s.t != nil {
		clearLast(s.t)
		rel := ""
		if s.f != nil {
			rel = s.f.Path()
		}
		s.t.Drop()
		// 切走的片立刻删掉数据。以前 Drop 只停任务、文件全留在缓存里，
		// 4K 一部 7GB，看两三部就把 iPad 塞满，塞满之后所有磁力片都变成
		// 「torrent data downloading disabled」——一个字节都读不出来。
		if rel != "" && clientDir != "" {
			p := filepath.Join(clientDir, rel)
			_ = os.Remove(p + ".part")
			_ = os.Remove(p)
			// 顺带收掉空的种子目录（file 存储是按种子名分目录的）
			_ = os.Remove(filepath.Dir(p))
		}
	}
}
