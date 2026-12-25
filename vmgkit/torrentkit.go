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

// Stream 对应一个磁力任务，可以按位置边下边读。
type Stream struct {
	t      *torrent.Torrent
	f      *torrent.File
	r      torrent.Reader
	mu     sync.Mutex
	closed bool
	lastErr string
}

func (c *Client) Add(magnet string, timeoutSec int) (*Stream, error) {
	if client == nil {
		return nil, fmt.Errorf("torrent client not initialized")
	}
	t, err := client.AddMagnet(magnet)
	if err != nil {
		return nil, err
	}
	if timeoutSec <= 0 || timeoutSec > 120 {
		timeoutSec = 45
	}
	select {
	case <-t.GotInfo():
	case <-time.After(time.Duration(timeoutSec) * time.Second):
		t.Drop()
		return nil, fmt.Errorf("metadata timeout")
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
		return nil, fmt.Errorf("no file in torrent")
	}

	r := best.NewReader()
	r.SetReadahead(16 << 20)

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
		s.t.Drop()
	}
}
