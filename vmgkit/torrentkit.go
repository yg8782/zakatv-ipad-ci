package torrentkit

import (
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/dialer"
	"github.com/anacrolix/torrent/metainfo"
	"github.com/anacrolix/torrent/storage"
)

var (
	clientOnce sync.Once
	client     *torrent.Client
	clientErr  error
	clientDir  string
	clientMode string // "direct" / "socks"
	clientSock string
)

// 补挂的公共 tracker。
//
// 真机自检（1.10.43/94，08:3x）：
//
//	peer：peers=1 seeds=1 half=40 pending=141
//	peers=0 seeds=0 half=40 pending=6      ← 第二条片
//
// half=40 = 手上有一堆地址在试，基本连不上。说明「不是没找到人，是连不上」——
// 磁力站给的种子只带一两条 tracker，那几条挂了就只剩 DHT；国内 DHT 的 UDP 常被掐。
// 这里补一批进去，而且**每条各占一个 tier**（BEP12 里同 tier 是备份关系，
// 分 tier 才会全部并发 announce）。HTTP(S) 那几条尤其重要：UDP 全灭时它们是唯一通路。
var extraTrackers = [][]string{
	{"http://tracker.opentrackr.org:1337/announce"},
	{"https://tracker.tamersunion.org:443/announce"},
	{"http://tracker.openbittorrent.com:80/announce"},
	{"https://tr.bangumi.moe:9696/announce"},
	{"https://tracker.gbitt.info:443/announce"},
	{"https://tracker.torrent.eu.org:443/announce"},
	{"https://open.acgtracker.com:1096/announce"},
	{"https://tracker.nanoha.org:443/announce"},
	{"udp://tracker.opentrackr.org:1337/announce"},
	{"udp://open.stealth.si:80/announce"},
	{"udp://tracker.torrent.eu.org:451/announce"},
	{"udp://exodus.desync.com:6969/announce"},
	{"udp://tracker.openbittorrent.com:6969/announce"},
	{"udp://opentracker.io:6969/announce"},
	{"udp://tracker.tiny-vps.com:6969/announce"},
	{"udp://explodie.org:6969/announce"},
	{"udp://tracker.dler.org:6969/announce"},
	{"udp://open.demonii.com:1337/announce"},
	{"udp://tracker1.bt.moack.co.kr:80/announce"},
	{"udp://tracker.0x7c0.com:6969/announce"},
	{"udp://bt1.archive.org:6969/announce"},
	{"udp://tracker.qu.ax:6969/announce"},
}

// 速率采样：Stat() 每 1.5 秒被 Swift 侧问一次，顺手算出「这一刻的真实下载速率」。
// 用户最需要的就是这个数——「peers=1 got=12MB」看不出能不能播，
// 「131 KB/s / 需要 2500 KB/s」一眼就知道播不动。
//
// **1.10.49 起按任务各算各的**。1.10.48 真机日志里「磁力实时 0 B/s」和
// 「peers=13 seeds=11 half=21 pending=173」同时出现 —— 不是没下，是速度那三个
// 全局变量被池子里别的任务（预热）反复覆盖：谁进来调一次就把基准换成它的
// BytesCompleted，另一个任务再调一次差值是负的 → 直接算成 0。
// 一部片要说自己多快，只能按自己算。
type speedSample struct {
	mu   sync.Mutex
	last int64
	at   time.Time
	bps  int64
}

func (s *speedSample) sample(bytes int64) int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	if s.at.IsZero() {
		s.last, s.at = bytes, now
		return s.bps
	}
	dt := now.Sub(s.at).Seconds()
	if dt < 0.2 {
		return s.bps
	}
	d := bytes - s.last
	if d < 0 {
		d = 0
	}
	s.bps = int64(float64(d) / dt)
	s.last, s.at = bytes, now
	return s.bps
}

func (s *speedSample) reset() {
	s.mu.Lock()
	s.last, s.at, s.bps = 0, time.Time{}, 0
	s.mu.Unlock()
}

var (
	spMu  sync.Mutex
	spMap = map[*torrent.Torrent]*speedSample{}
)

func spOf(t *torrent.Torrent) *speedSample {
	if t == nil {
		return &speedSample{}
	}
	spMu.Lock()
	defer spMu.Unlock()
	if len(spMap) > 64 { // 防长期运行攒一堆已经 Drop 的指针
		spMap = map[*torrent.Torrent]*speedSample{}
	}
	s, ok := spMap[t]
	if !ok {
		s = &speedSample{}
		spMap[t] = s
	}
	return s
}

func sampleSpeed(t *torrent.Torrent, bytes int64) int64 {
	return spOf(t).sample(bytes)
}

// speedText 给人看的速率（131 KB/s / 2.4 MB/s）。
func speedText(bps int64) string {
	switch {
	case bps >= 1<<20:
		return fmt.Sprintf("%.1f MB/s", float64(bps)/(1<<20))
	case bps >= 1<<10:
		return fmt.Sprintf("%.0f KB/s", float64(bps)/(1<<10))
	default:
		return fmt.Sprintf("%d B/s", bps)
	}
}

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

func initClient(dir string, socksAddr string) (*torrent.Client, error) {
	clientOnce.Do(func() {
		_ = os.MkdirAll(dir, 0o755)
		cfg := torrent.NewDefaultClientConfig()
		cfg.DataDir = dir
		cfg.Seed = false
		cfg.ListenPort = 0
		cfg.NoDefaultPortForwarding = true
		cfg.DisableTCP = false
		// 4K 片种子上做种的人不多，默认只连十几路时经常一个 peer 都抓不到；
		// 放宽到 150 路半开 80，找人的速度明显快一档。
		// 真机自检里 half=40 一直顶着上限（说明还有地址想试但排不进去），所以再加一档。
		cfg.EstablishedConnsPerTorrent = 150
		cfg.HalfOpenConnsPerTorrent = 80
		// 默认 64MiB 的「未校验数据」上限会在高延迟链路上压住吞吐爬升，
		// 4K 一部 7GB，放宽到 256MiB（内存里只是记着哪些片待校验，不是缓存整个文件）。
		cfg.MaxUnverifiedBytes = 256 << 20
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

		clientMode = "direct"
		clientSock = ""
		if socksAddr != "" {
			// 走用户自己的节点：真机日志里「peers=0 half=40」说明这台网络把 BT 的对外
			// 连接基本掐死了 —— 换出口是唯一能把 peer 找回来的办法。
			//
			// 做法：把「连 peer 的 TCP」全部交给本地 SOCKS5（App 里的隧道），
			// 不再用自己那条直连。uTP 和 DHT 都是 UDP，走不了 SOCKS，
			// 所以这个模式下把它们关掉：留着也只会把我们的真实 IP 抖出去。
			cfg.DisableUTP = true
			cfg.NoDHT = true
			cfg.DialForPeerConns = false
			// 入站连接不经节点，会把我方真实 IP 直接暴露给做种端，关掉。
			cfg.AcceptPeerConnections = false
			d := dialer.NewSocks5(socksAddr, nil)
			cfg.TrackerDialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
				return d.Dial(ctx, addr)
			}
			clientMode = "socks"
			clientSock = socksAddr
        } else {
            // 直连：**uTP 关掉，只走 TCP。**
            //
            // 真机 102 日志把这笔账算清了：peers=12 seeds=11 half=21 pending=173，
            // 速度却是 0 B/s，连着十几秒颗粒无收；而之前 uTP 关着的 94 版
            // 同一部片能真读到字节（首 512KB / 31.9 秒）。差别就在这里：
            // 国内运营商对 UDP 大流量普遍 QoS，anacrolix 的 uTP 会把一堆
            // 「握手成功但一个字节都过不来」的死连接挂在 peer 列表上，
            // peers 数字很好看，实际吞吐是 0，还占着连接槽把 TCP peer 挤掉。
            // TCP peer 只要连上就能出数，宁可少一半 peer，也不要一堆假 peer。
            cfg.DisableUTP = true
            cfg.NoDHT = false
        }
		// 上次退出的残留文件一律清掉：我们从不续传，留着只占空间。
		// 一部 4K 7GB，看两三部不删就把 iPad 塞满了，塞满之后就是上面那条「下载被禁用」。
		pruneCache(dir)
		clientDir = dir
		c, err := torrent.NewClient(cfg)
		client, clientErr = c, err
		if err == nil && socksAddr != "" {
			// DialForPeerConns=false 只关掉默认拨号器，还得把 SOCKS 拨号器挂上去，
			// 否则这个任务一个 peer 都连不了（不是「走直连」，是「谁都不连」）。
			c.AddDialer(dialer.NewSocks5(socksAddr, nil))
		}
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
	return NewClientProxied(dir, "")
}

// NewClientProxied 起引擎；socksAddr 非空时「连 peer 的 TCP」全部经这个本地 SOCKS5 出去
// （形如 127.0.0.1:1080，就是 App 里那条隧道）。真机日志里 peers=0 / half=40 是
// 网络把 BT 对外连接掐了，换出口是唯一能把做种的人找回来的办法。
func NewClientProxied(dir string, socksAddr string) *Client {
	if _, err := initClient(dir, socksAddr); err != nil {
		initErrMsg = err.Error()
		return nil
	}
	return &Client{}
}

// Mode 当前是直连还是走节点（自检里显示）。
func (c *Client) Mode() string {
	if clientMode == "socks" {
		return "走节点 " + clientSock
	}
	return "直连"
}

// Reset 把引擎整个关掉，下次 NewClient 重新按新设置初始化。
// 切换「磁力走节点」时用：一个进程里只能有一个 client，模式换了必须重建。
func Reset() {
	clientOnce = sync.Once{}
	if client != nil {
		client.Close()
		client = nil
	}
	clientErr = nil
	clientDir = ""
	clientMode = ""
	clientSock = ""
	spMu.Lock()
	spMap = map[*torrent.Torrent]*speedSample{}
	spMu.Unlock()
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
	bps := sampleSpeed(t, t.BytesCompleted())
	return fmt.Sprintf("peers=%d seeds=%d half=%d pending=%d got=%.1fMB pct=%.1f%% info=%v spd=%s",
		st.ActivePeers, st.ConnectedSeeders, st.HalfOpenPeers, st.PendingPeers, got, pct, t.Info() != nil, speedText(bps))
}

// Speed 当前任务的实时下载速率（人话）。
func (c *Client) Speed() string {
	lastMu.Lock()
	t := lastT
	lastMu.Unlock()
	if t == nil {
		return "0 B/s"
	}
	return speedText(sampleSpeed(t, t.BytesCompleted()))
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
	t         *torrent.Torrent
	f         *torrent.File
	r         torrent.Reader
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

// 同一条片的任务复用，绝不超时 Drop 重来（1.10.48/99 真因）。
//
// 1.10.47 真机日志：预热到 20 秒超时那部 ed8b574b 是 peers=1 seeds=1 half=44 ——
// 人已经连上了，只是元数据还没到手。旧代码超时就 t.Drop()，把连着的 peer、已下的
// 半分片一起扔掉；用户点开同一部片，等于从零重新 announce，又要再等一轮 20~60 秒。
// 预热做得越多，白扔的越多 —— 这正是「预热过了还是不秒开」的原因。
// DropOrphans 清掉落单的空白任务（预热失败留下的那些）。
//
// 1.10.48 起元数据超时不再 Drop（为了「预热没到位，用户点开能接着等」），
// 代价是这些任务会留在 client 里继续 announce。它们没有 Stream 引用，
// 切台 / 停止都关不掉，堆多了白占 socket 和内存。
// Swift 侧在正式关片时把「真正在用的 infohash」传进来，其余空任务一次清掉。
// keepCSV 用逗号分隔（gomobile 对 []string 的 Swift 桥接签名不好把握，用字符串最稳）。
func (c *Client) DropOrphans(keepCSV string) int {
	if client == nil {
		return 0
	}
	ks := map[string]bool{}
	for _, k := range strings.Split(keepCSV, ",") {
		if k = strings.TrimSpace(strings.ToLower(k)); k != "" {
			ks[k] = true
		}
	}
	n := 0
	for _, t := range client.Torrents() {
		if t == nil {
			continue
		}
		if ks[t.InfoHash().HexString()] {
			continue
		}
		// 只清还没拿到元数据的：已经下过数据的任务由 Stream.Close 负责 Drop + 删文件。
		if t.Info() == nil {
			t.Drop()
			n++
		}
	}
	return n
}

func (c *Client) Add(magnet string, timeoutSec int) (*Stream, error) {
	if client == nil {
		return nil, fmt.Errorf("torrent client not initialized")
	}
	var t *torrent.Torrent
	if m, err := metainfo.ParseMagnetUri(magnet); err == nil {
		if old, ok := client.Torrent(m.InfoHash); ok {
			t = old
			// 复用时也要把这条 magnet 自带的 tracker / 直连地址补上去，
			// 否则「上一次没连上的人」这一次还是连不上。
			for _, tr := range m.Trackers {
				if tr != "" {
					t.AddTrackers([][]string{{tr}})
				}
			}
			for _, pe := range m.Params["x.pe"] {
				if addr, err := net.ResolveTCPAddr("tcp", pe); err == nil {
					t.AddPeers([]torrent.PeerInfo{{Addr: addr}})
				}
			}
		}
	}
	if t == nil {
		var err error
		t, err = client.AddMagnet(magnet)
		if err != nil {
			return nil, err
		}
		// 补挂公共 tracker：磁力站给的种子常只带一两条，挂了就只剩 DHT。
		// 每条各占一个 tier —— BEP12 里同 tier 是「备份」，分 tier 才会全部并发 announce。
		t.AddTrackers(extraTrackers)
	}
	// 速率采样归零：只归这一部（别的任务各算各的，互不影响）。
	spOf(t).reset()
	setLast(t, magnet)
	if timeoutSec <= 0 || timeoutSec > 180 {
		timeoutSec = 60
	}
	select {
	case <-t.GotInfo():
	case <-time.After(time.Duration(timeoutSec) * time.Second):
		st := t.Stats()
		// **不 Drop**：任务留着继续连人、继续下已排队的片。
		// 下一次 Add（用户真点开这一部）直接接着等，不从头 announce。
		//
		// 文案分两种（1.10.50）：昨晚真机里 seeds=1 half=44 明明是「人连上了、
		// 只是还没等到」，却一律报「没人做种」，把排查方向带偏过一次。
		if st.ActivePeers == 0 {
			return nil, fmt.Errorf("一个 peer 都没连上（%d 秒）：这台机器的网络可能封了 BT，或者这个种子现在真没人做种",
				timeoutSec)
		}
		return nil, fmt.Errorf("连上 %d 人、%d 个做种，但 %d 秒没拿到片源信息（tracker 慢或对方没给元数据）",
			st.ActivePeers, st.ConnectedSeeders, timeoutSec)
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

	// **边下边播不需要整部片的空间**（以前这里要求 free >= 片长 + 1GB，
	// 结果 7GB 的 4K 在只剩 5GB 的 iPad 上直接被拒播 —— 用户要的是「只播不下」）。
	// 真正需要的只是「看过的时长 × 码率」那点缓冲，加上一点余量。
	// 但也不能一点余量都不留：写盘失败会让库把整个任务标成「禁止下载」（1.10.42(93) 的真因）。
	// 所以按「3GB 或片长 40%（取小的）」留缓冲。
	need := bestLen * 2 / 5
	if need > int64(3<<30) {
		need = 3 << 30
	}
	if need < int64(800<<20) {
		need = 800 << 20
	}
	if free := freeBytes(clientDir); free > 0 && free < need {
		t.Drop()
		clearLast(t)
		return nil, fmt.Errorf("iPad 空间不够：边下边播要留 %s 缓冲，现在只剩 %s —— 清点空间再试", human(need), human(free))
	}

	r := best.NewReader()
	// 预读窗口给到 16MB：1080p 一段 6 秒的片子约 3~5MB，一次读窗口盖住几秒，
	// 播放器就不会每几秒回头等一次。以前 8MB 在 4MB/s 的 swarm 上刚够一轮。
	r.SetReadahead(16 << 20)

	// **只下正在看的那一段（用户明确要求「只播不下」）。**
	// 以前文件整体优先级是 Normal，客户端会满速把整部 4GB 摊在所有片上下载：
	// 带宽全花在暂时不看的部分，磁盘也一路涨。现在文件整体设 None，
	// 只靠读窗口（播放器正在读的位置）和首尾几片把需要的片抬起来。
	best.SetPriority(torrent.PiecePriorityNone)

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
	return fmt.Sprintf("peers=%d seeds=%d half=%d pending=%d",
		st.ActivePeers, st.ConnectedSeeders, st.HalfOpenPeers, st.PendingPeers)
}

// Speed 这部片此刻的下载速率（人话）。读流过程中会不断刷新采样，
// 播放时看门狗和日志都用这个数：卡不卡一眼能看出来，不用猜。
func (s *Stream) Speed() string {
	return speedText(s.SpeedBps())
}

// SpeedKBps 当前速率（KB/s，整数）。状态栏要拿它和「需要多少」比，别在 Swift 侧解析字符串。
func (s *Stream) SpeedKBps() int {
	return int(s.SpeedBps() / 1024)
}

// SpeedBps 这一部此刻的下载速率（字节/秒）——**按这部自己的 BytesCompleted 算**。
// 以前读的是全局变量，池子里几部片一起跑时谁进来调一次就覆盖一次，日志里
// 「peers=13 seeds=11 却 0 B/s」就是这么来的（真机 1.10.48 日志 12:28:20）。
func (s *Stream) SpeedBps() int64 {
	if s == nil || s.t == nil {
		return 0
	}
	return spOf(s.t).sample(s.t.BytesCompleted())
}

// DiskBytes 这个任务此刻在缓存盘上真占了多少字节（只算它自己那个目录）。
// 用户要看「这部片下了多少、删了多少、现在占多少」——数字必须是真的，不能按码率估。
func (s *Stream) DiskBytes() int64 {
	if s.f == nil || clientDir == "" {
		return 0
	}
	root := filepath.Join(clientDir, filepath.Dir(s.f.Path()))
	var total int64
	_ = filepath.Walk(root, func(p string, info os.FileInfo, err error) error {
		if err != nil || info == nil || info.IsDir() {
			return nil
		}
		total += info.Size()
		return nil
	})
	return total
}

// Got 已经下到本地的字节数。起播前用它判断「到底有没有数据进来」：
// 真机日志里 peers=1 卡了 20 秒、一个字节没进，用户只看到「报错 loading failed」。
func (s *Stream) Got() int64 {
	return s.t.BytesCompleted()
}

// Focus 把「正在读的位置」告诉引擎：读窗口挪到 off，优先级随之抬起来。
// 播放器每次按 Range 来要数据时都先调一次，保证要的那段是全网优先在下的一段。
func (s *Stream) Focus(off int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.r == nil {
		return
	}
	_, _ = s.r.Seek(off, io.SeekStart)
}

// Available 从 off 开始、本地已经完整、可连续读出来的字节数（最多 max）。
// 起播前用它判断「第一段到底下到了没有」，别让播放器等满 20 秒才判死。
func (s *Stream) Available(off int64, max int64) int64 {
	if s.f == nil || s.t == nil {
		return 0
	}
	ti := s.t.Info()
	if ti == nil {
		return 0
	}
	pl := ti.PieceLength
	if pl <= 0 {
		return 0
	}
	flen := s.f.Length()
	end := off + max
	if end > flen {
		end = flen
	}
	base := s.f.Offset()
	pos := off
	for pos < end {
		abs := base + pos
		pi := int(abs / pl)
		st := s.t.Piece(pi).State()
		if st.Complete && !st.Partial {
			// 这一片完整：跳到本片末尾（相对文件）
			pieceEnd := (abs/pl+1)*pl - base
			if pieceEnd > end {
				pieceEnd = end
			}
			if pieceEnd <= pos {
				break
			}
			pos = pieceEnd
			continue
		}
		break
	}
	return pos - off
}

// Prime 起播前预取：盯着 [off, off+want) 这段，最多等 timeout，返回本地已有的连续字节数。
// 等待期间反复 Focus，保证引擎一直在抢这一段；不抢的话它可能先去下别的片。
func (s *Stream) Prime(off int64, want int64, timeoutMs int64) int64 {
	if timeoutMs <= 0 || timeoutMs > 60000 {
		timeoutMs = 8000
	}
	deadline := time.Now().Add(time.Duration(timeoutMs) * time.Millisecond)
	for {
		s.Focus(off)
		have := s.Available(off, want)
		if have >= want {
			return have
		}
		if time.Now().After(deadline) {
			return have
		}
		time.Sleep(120 * time.Millisecond)
	}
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
	// **有多少给多少**：以前这里是 io.ReadFull，非要凑满 256/512KB 才返回。
	// 真机 10:23 那次就是卡在这里：整条磁力在 4MB/s 地下，但这一块迟迟凑不齐，
	// 中继一个字节都发不出去，播放器 20 秒后判「读响应超时」。
	// 现在读到多少就交多少，流一直往前走，播放器不会干等。
	got, err := s.r.Read(buf)
	// 读的过程中顺手刷一次速率采样：播放时没有 Stat 轮询，靠这里保持数字新鲜。
	sampleSpeed(s.t, s.t.BytesCompleted())
	// 「torrent data downloading disabled」= 库因为一次写盘失败把整个任务标成禁止下载。
	// 以前遇到这个就一路死到底（真机日志 07:37:28 就是这句），用户看到的是永远转圈。
	// 现在打开下载许可、把首尾片重新提优先级，原地再读一次。
	if err != nil && strings.Contains(err.Error(), "downloading disabled") {
		s.t.AllowDataDownload()
		primePieces(s.t)
		if _, e2 := s.r.Seek(off, io.SeekStart); e2 == nil {
			got, err = s.r.Read(buf)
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

// ─────────────────────────────────────────────────────────────────────────────
// Cursor：一条播放连接自己的读游标（1.10.47 / 98 的真因修复）
//
// 以前所有连接共用 Stream 里那一个 torrent.Reader —— `Read(off,n)` 每次先 Seek 再读。
// 真机 1.10.46(97) 的日志把两个后果都抖出来了：
//
//  1. mpv 起播时会同时开两路 Range（读文件头 + 读尾部 moov），重连时旧连接也还没断气。
//     两路各自 Seek 同一个 Reader，谁刚把 readahead 铺开就被另一路 Seek 打断 ——
//     两路都慢，用户看到的就是「磁力实时 4MB/s，画面却停住不动」。
//
//  2. Seek 落在 Read 之间，把别人的读取位置打乱，内核收到错位的字节，直接报
//     `Invalid NAL unit size (51176 > 32730)` / `Packet corrupt` —— 97 版日志里这两行。
//
// 现在每条连接一个独立 Reader：各自的位置、各自的 readahead，互不干扰。
type Cursor struct {
	st      *Stream
	r       torrent.Reader
	mu      sync.Mutex
	pos     int64 // 已经连续读到的位置；-1 = 下一次必须重新 Seek
	closed  bool
	lastErr string
	// primeNote 上一次起播预取为什么没齐（1.10.50）：有值就在日志里带上，
	// 用户看到「预取 0KB」时能知道是人慢还是没人给数据。
	primeNote string
}

// NewCursor 给一条新连接开一个独立读游标（用完必须 Close，否则一直在抢片）。
func (s *Stream) NewCursor() *Cursor {
	if s == nil || s.f == nil || s.t == nil {
		return nil
	}
	r := s.f.NewReader()
	// 每路自己的预读窗口 8MB ≈ 1080p 十几秒。几路各 8MB 内存完全吃得下，
	// 却比原来几路共用一个 16MB 强得多：不会互相踩位置。
	r.SetReadahead(8 << 20)
	return &Cursor{st: s, r: r, pos: -1}
}

// Read 从文件偏移 off 读 n 字节（最多 4MiB）。
//
// **不再「读不到就返回空」**：磁力点播里某一块还没下到是常态。空返回会让中继误判成
// 「流出错」直接断连接 → 播放器从头 Range 0 重下 → 越重连越慢。真机 10:50:30 那次重连，
// 预取 768KB 花了 17.4 秒、只有 175KB/s，就是这么滚起来的。
// demand 把覆盖 [off, off+n) 的片提到最高优先级。
//
// 只靠 reader 的 readahead 不够：真机 12:28:20 那行
// `磁力实时 0 B/s · peers=13 seeds=11 half=21 pending=173`
// —— peers 一堆、连接都在，就是一个字节不下。原因是文件整体优先级被设成 None
// （只播不下），而播放器等的那一片没被任何地方抬起来，引擎于是"没需求可下"。
// 播放器在读哪里，哪里就该是 NOW。
func (s *Stream) demand(off, n int64) {
	if s == nil || s.t == nil || s.f == nil || n <= 0 {
		return
	}
	ti := s.t.Info()
	if ti == nil || ti.PieceLength <= 0 {
		return
	}
	pl := ti.PieceLength
	base := s.f.Offset()
	first := (base + off) / pl
	last := (base + off + n - 1) / pl
	num := int64(s.t.NumPieces())
	if last >= num {
		last = num - 1
	}
	for i := first; i <= last; i++ {
		if i >= 0 {
			s.t.Piece(int(i)).SetPriority(torrent.PiecePriorityNow)
		}
	}
}

// 这里最多等 2 秒，等到多少给多少；真没数据才返回空，让上层按「真卡」处理。
func (c *Cursor) Read(off int64, n int) []byte {
	if c == nil || n <= 0 {
		return []byte{}
	}
	if int64(n) > 4<<20 {
		n = 4 << 20
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		c.lastErr = "closed"
		return []byte{}
	}
	buf := make([]byte, n)
	// 请求一到就把这一段设成 NOW：reader.Read 在没数据时会阻塞，
	// 等它返回再催就已经晚了两秒（真机那些「出画面后 0 B/s」就是这么来的）。
	c.st.demand(off, int64(n))
	deadline := time.Now().Add(2 * time.Second)
	for {
		if c.pos != off {
			if _, err := c.r.Seek(off, io.SeekStart); err != nil {
				c.lastErr = err.Error()
				return []byte{}
			}
			c.pos = off
		}
		got, err := c.r.Read(buf)
		if got > 0 {
			c.pos = off + int64(got)
			sampleSpeed(c.st.t, c.st.t.BytesCompleted())
			if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
				c.lastErr = err.Error()
			} else {
				c.lastErr = ""
			}
			return buf[:got]
		}
		// 库因为一次写盘失败把整个任务标成「禁止下载」：重开许可、把首尾片再提优先级，原地重试。
		if err != nil && strings.Contains(err.Error(), "downloading disabled") {
			c.st.t.AllowDataDownload()
			primePieces(c.st.t)
			c.pos = -1
			continue
		}
		if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
			c.lastErr = err.Error()
		}
		// 读不到就催一次：把这一片设成 NOW（1.10.50）。
		c.st.demand(off, int64(n))
		if time.Now().After(deadline) {
			if c.lastErr == "" {
				c.lastErr = "这一块还没下到（做种的人在给，就是慢）"
			}
			return []byte{}
		}
		time.Sleep(60 * time.Millisecond)
	}
}

// Prime 起播前抢这一段：最多等 timeoutMs，返回本地已有的连续字节数。
// 盯着 [off, off+want)，等的时候把窗口摆在这一段上，引擎才会优先抢它。
//
// **1.10.50：不再死等到预算耗尽（真机 12:30:19 的真因）。**
// 真机那行是 `磁力请求 ddeec9ea · Range 0-… · 预取 0KB / 用了 8.1 秒 · 0 B/s`。
// 复现出来才知道为什么：1080p 种子的分片是 4MB，而起播只要 768KB。
// Available 只认「整片已校验完」的数据，所以首片没下完之前它永远是 0 ——
// 哪怕这 8 秒里已经下回来 2MB。旧 Prime 只看 Available，于是既不推进、也不放弃，
// 干等满 8 秒返回 0，播放器那 8 秒白站着。
//
// 现在按实测速率算一笔账：照这个速度在预算内根本补不齐，就立刻把控制权交回去
// （播放器先拿到响应头、读流慢慢等），并把「首片下到百分之几、还要几秒」留在
// LastError 里，日志里能直接看到是人慢还是没人给。
func (c *Cursor) Prime(off int64, want int64, timeoutMs int64) int64 {
	if c == nil {
		return 0
	}
	if timeoutMs <= 0 || timeoutMs > 60000 {
		timeoutMs = 8000
	}
	t0 := time.Now()
	deadline := t0.Add(time.Duration(timeoutMs) * time.Millisecond)
	got0 := c.st.Got()
	var pl int64
	if ti := c.st.t.Info(); ti != nil {
		pl = ti.PieceLength
	}
	for {
		have := c.st.Available(off, want)
		if have >= want {
			c.setPrimeNote("")
			return have
		}
		now := time.Now()
		if now.After(deadline) {
			c.setPrimeNote(c.st.stallNote(have, want, pl, t0, got0))
			return have
		}
		// 速率够不够：按「补齐这一片」的实际字节数估算还要多久。
		if el := now.Sub(t0).Seconds(); el >= 0.6 {
			if moved := c.st.Got() - got0; moved > 0 {
				bps := float64(moved) / el
				needBytes := want - have
				if pl > 0 {
					// want 落在哪一片，就得把那一整片下完
					lastEnd := ((want + pl - 1) / pl) * pl
					if lastEnd > have {
						needBytes = lastEnd - have
					}
				}
				eta := time.Duration(float64(needBytes) / bps * float64(time.Second))
				if eta > time.Until(deadline) {
					c.setPrimeNote(c.st.stallNote(have, want, pl, t0, got0))
					return have
				}
			}
		}
		c.mu.Lock()
		if !c.closed {
			// 每轮都摆回来：光是 Seek 不算「在读」，引擎的前瞻窗口要靠读才会铺开，
			// 所以这里顺手把窗口压在 off 上，等真开始读就能立刻接上。
			if c.pos != off {
				if _, err := c.r.Seek(off, io.SeekStart); err == nil {
					c.pos = off
				}
			}
		}
		c.mu.Unlock()
		// 别指望 reader 自己会去要：直接这几片设成 NOW（见 demand 的注释）。
		c.st.demand(off, want)
		time.Sleep(100 * time.Millisecond)
	}
}

// stallNote 说清「首片为什么还没齐」：按当前速率还差多少、大概还要几秒。
func (s *Stream) stallNote(have, want, pl int64, t0 time.Time, got0 int64) string {
	el := time.Since(t0).Seconds()
	moved := s.Got() - got0
	if pl <= 0 {
		pl = want
	}
	pieceEnd := ((want + pl - 1) / pl) * pl
	if moved <= 0 {
		return fmt.Sprintf("首片还没下到一块（%s 一片，做种的人还没给数据）", human(pl))
	}
	bps := float64(moved) / el
	need := pieceEnd - have
	eta := float64(need) / bps
	pct := float64(have) / float64(pieceEnd) * 100
	if pct > 99 {
		pct = 99
	}
	return fmt.Sprintf("首片 %s 还没齐（下到 %.0f%%，按 %.0f KB/s 还要 %.0f 秒）",
		human(pl), pct, bps/1024, eta)
}

func (c *Cursor) setPrimeNote(s string) {
	c.mu.Lock()
	c.primeNote = s
	c.mu.Unlock()
}

// PrimeNote 上一次 Prime 的说明（空 = 一次就齐了）。
func (c *Cursor) PrimeNote() string {
	if c == nil {
		return ""
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.primeNote
}

// Available 从 off 开始本地已经完整、能连续读出来的字节数（最多 max）。
func (c *Cursor) Available(off int64, max int64) int64 {
	if c == nil {
		return 0
	}
	return c.st.Available(off, max)
}

// LastError 上一次读没读出数据的真实原因。
func (c *Cursor) LastError() string {
	if c == nil {
		return ""
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.lastErr
}

// Close 放掉这条连接的读游标（不动任务本体，别的连接还能继续读）。
func (c *Cursor) Close() {
	if c == nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return
	}
	c.closed = true
	c.r.Close()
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
