// Package node 是 Mac 辅助进程与 iOS 内置节点共用的 tsnet 逻辑：状态上报、登录监听与双向转发。
package node

import (
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
)

// Tag 是 Lulu Bot 节点（Mac 独立节点与 iOS 内置节点）默认声明的 tag，需在 ACL 的 tagOwners 中声明；
// 访问规则写在这个 tag 上，与设备归属哪个用户无关
const Tag = "tag:lulubot"

// StatusInterval 运行中刷新连接详情（中继、设备数等）的间隔
const StatusInterval = 30 * time.Second

// DialTimeout 回环转发口经 tailnet 建连与 TLS 握手的超时上限，防止半开/僵死连接永不返回
const DialTimeout = 8 * time.Second

// RunningFields 生成运行中状态与连接详情（与 server 解析的状态 JSON 一致），节点尚未就绪时返回 false
func RunningFields(ctx context.Context, lc *local.Client) (map[string]any, bool) {
	status, err := lc.Status(ctx)
	if err != nil || status.Self == nil || status.Self.DNSName == "" {
		return nil, false
	}
	fields := map[string]any{
		"state":   "running",
		"dnsName": strings.TrimSuffix(status.Self.DNSName, "."),
		"relay":   status.Self.Relay,
		"peers":   len(status.Peer),
	}
	for _, ip := range status.Self.TailscaleIPs {
		if ip.Is4() {
			fields["address"] = ip.String()
		}
	}
	if expiry := status.Self.KeyExpiry; expiry != nil {
		fields["keyExpiry"] = expiry.UTC().Format(time.RFC3339)
	}
	return fields, true
}

// WatchLogin 在需要登录时回调授权链接，节点进入运行状态后结束
func WatchLogin(ctx context.Context, lc *local.Client, onAuthURL func(string)) {
	watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		return
	}
	defer watcher.Close()
	for {
		notify, err := watcher.Next()
		if err != nil {
			return
		}
		if url := notify.BrowseToURL; url != nil && *url != "" {
			onAuthURL(*url)
		}
		if notify.State != nil && *notify.State == ipn.Running {
			return
		}
	}
}

// Pipe 在两条连接间双向转发；任一方向结束即关闭两端，避免对端留下幽灵连接
func Pipe(a, b net.Conn) {
	defer a.Close()
	defer b.Close()
	done := make(chan struct{}, 2)
	go func() {
		io.Copy(b, a)
		done <- struct{}{}
	}()
	go func() {
		io.Copy(a, b)
		done <- struct{}{}
	}()
	<-done
}

// Dialer 经 tailnet 建立连接（tsnet.Server.Dial）
type Dialer func(ctx context.Context, network, address string) (net.Conn, error)

// ServeLoopback 在本机回环上开一个转发口：每条连进来的连接经 dial 连到 target；useTLS 时由这里完成 TLS（按域名校验证书），
// 让 App 里只会明文连接的客户端也能连 tailnet 上的 HTTPS 节点。返回的监听由调用方关闭
func ServeLoopback(dial Dialer, target string, useTLS bool) (net.Listener, error) {
	return serveLoopbackWithTimeout(dial, target, useTLS, DialTimeout)
}

func serveLoopbackWithTimeout(dial Dialer, target string, useTLS bool, dialTimeout time.Duration) (net.Listener, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	host, _, _ := net.SplitHostPort(target)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), dialTimeout)
				upstream, err := dial(ctx, "tcp", target)
				cancel()
				if err != nil {
					conn.Close()
					return
				}
				if useTLS {
					tlsConn := tls.Client(upstream, &tls.Config{ServerName: host})
					hsCtx, hsCancel := context.WithTimeout(context.Background(), dialTimeout)
					err = tlsConn.HandshakeContext(hsCtx)
					hsCancel()
					if err != nil {
						tlsConn.Close()
						conn.Close()
						return
					}
					upstream = tlsConn
				}
				Pipe(conn, upstream)
			}()
		}
	}()
	return ln, nil
}

// LoopbackProxies 按「目标 + 是否 TLS」复用回环转发口；iOS 锁屏挂起后系统会让监听失效，回到前台时 Reset 全部关掉，下次按需重开
type LoopbackProxies struct {
	mu        sync.Mutex
	listeners map[string]net.Listener
}

// Port 返回到 target 的转发口端口，没有时新开一个
func (p *LoopbackProxies) Port(dial Dialer, target string, useTLS bool) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	key := fmt.Sprintf("%s:%t", target, useTLS)
	if ln, ok := p.listeners[key]; ok {
		return ln.Addr().(*net.TCPAddr).Port, nil
	}
	ln, err := ServeLoopback(dial, target, useTLS)
	if err != nil {
		return 0, err
	}
	if p.listeners == nil {
		p.listeners = map[string]net.Listener{}
	}
	p.listeners[key] = ln
	return ln.Addr().(*net.TCPAddr).Port, nil
}

// Reset 关闭全部转发口
func (p *LoopbackProxies) Reset() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for key, ln := range p.listeners {
		ln.Close()
		delete(p.listeners, key)
	}
}
