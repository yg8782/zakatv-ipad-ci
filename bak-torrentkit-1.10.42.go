package torrentkit

import (
	"fmt"
	"io"
	"os"
	"sync"
	"time"

	"github.com/anacrolix/torrent"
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
		clientDir = dir
		client, clientErr = torrent.NewClient(cfg)
	})
	return client, clientErr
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
	mu      sync.Mutex
	closed  bool
	lastErr string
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
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		s.lastErr = err.Error()
	} else {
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
		s.t.Drop()
	}
}
