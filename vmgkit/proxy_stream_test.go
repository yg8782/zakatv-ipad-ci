package torrentkit

import (
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/anacrolix/torrent"
	"github.com/anacrolix/torrent/bencode"
	"github.com/anacrolix/torrent/metainfo"
)

// minimalSocks 起一个最小的 SOCKS5 服务（无认证、只支持 CONNECT），
// 只用来在测试里验证「连 peer 的 TCP 有没有真的从这条路出去」。
// 不做域名解析：BT 的 peer 地址本来就是 IP，客户端发来的也是 IP 形态。
func minimalSocks(t *testing.T) (string, *int32) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var accepted int32
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 2)
				if _, err := io.ReadFull(c, buf); err != nil {
					return
				}
				nm := int(buf[1])
				if _, err := io.ReadFull(c, make([]byte, nm)); err != nil {
					return
				}
				if _, err := c.Write([]byte{5, 0}); err != nil { // 不需要认证
					return
				}
				hdr := make([]byte, 4)
				if _, err := io.ReadFull(c, hdr); err != nil {
					return
				}
				var host string
				switch hdr[3] {
				case 1:
					b := make([]byte, 4)
					if _, err := io.ReadFull(c, b); err != nil {
						return
					}
					host = net.IP(b).String()
				case 3:
					lb := make([]byte, 1)
					if _, err := io.ReadFull(c, lb); err != nil {
						return
					}
					b := make([]byte, int(lb[0]))
					if _, err := io.ReadFull(c, b); err != nil {
						return
					}
					host = string(b)
				case 4:
					b := make([]byte, 16)
					if _, err := io.ReadFull(c, b); err != nil {
						return
					}
					host = net.IP(b).String()
				default:
					return
				}
				pb := make([]byte, 2)
				if _, err := io.ReadFull(c, pb); err != nil {
					return
				}
				port := binary.BigEndian.Uint16(pb)
				dst, err := net.DialTimeout("tcp", net.JoinHostPort(host, fmt.Sprint(port)), 5*time.Second)
				if err != nil {
					_, _ = c.Write([]byte{5, 5, 0, 1, 0, 0, 0, 0, 0, 0})
					return
				}
				defer dst.Close()
				accepted++
				_, _ = c.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0})
				done := make(chan struct{}, 2)
				go func() { _, _ = io.Copy(dst, c); done <- struct{}{} }()
				go func() { _, _ = io.Copy(c, dst); done <- struct{}{} }()
				<-done
			}(c)
		}
	}()
	return ln.Addr().String(), &accepted
}

// 造一个 8MB 假片 + 本机做种端，再让引擎经 SOCKS5 去连 —— 验的是
// 「磁力走节点」这条新路：AddDialer 有没有真接上、字节能不能真读出来。
func TestProxiedMagnetStream(t *testing.T) {
	Reset() // 全局 client 换成走节点模式前必须先关掉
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
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) && st.BytesMissing() > 0 {
		time.Sleep(200 * time.Millisecond)
	}
	if st.BytesMissing() > 0 {
		t.Skip("做种端没校验完，跳过")
	}
	addrs := scl.ListenAddrs()
	if len(addrs) == 0 {
		t.Skip("本机不允许监听端口")
	}
	_, sport, err := net.SplitHostPort(addrs[0].String())
	if err != nil {
		t.Fatal(err)
	}

	socksAddr, accepted := minimalSocks(t)
	c := NewClientProxied(t.TempDir(), socksAddr)
	if c == nil {
		t.Fatalf("引擎起不来：%s", LastInitError())
	}
	if c.Mode() != "走节点 "+socksAddr {
		t.Fatalf("模式不对：%s", c.Mode())
	}

	ih := st.InfoHash().HexString()
	magnet := fmt.Sprintf("magnet:?xt=urn:btih:%s&x.pe=127.0.0.1:%s", ih, sport)
	s, err := c.Add(magnet, 30)
	if err != nil {
		t.Fatalf("Add 失败：%v · stat=%s", err, c.Stat())
	}
	if s.Size() != int64(len(data)) {
		t.Fatalf("大小不对：%d", s.Size())
	}
	head := s.Read(0, 256<<10)
	if len(head) != 256<<10 {
		t.Fatalf("经 SOCKS 读不到首段：%d 字节 · err=%s · stat=%s", len(head), s.LastError(), c.Stat())
	}
	if string(head[:64]) != string(data[:64]) {
		t.Fatal("首段内容和源文件不一致")
	}
	if *accepted == 0 {
		t.Fatal("SOCKS 一次连接都没被用过 —— peer 连接没走节点")
	}
	t.Logf("OK · 经 SOCKS 走通 · socks 连接数=%d · %s", *accepted, c.Stat())
	s.Close()
}
