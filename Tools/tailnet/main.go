// lulubot-tailnet：以独立 tailnet 节点对外提供 HTTPS（443），把连接转给本机 lulubot-server 的回环 WebSocket 监听。
// 由 lulubot-server 拉起；stdout 一行一个 JSON 报告状态；stdin 收到 logout 时退出登录后退出，stdin 关闭（server 退出）时随之退出。
// 访问控制交给 tailnet ACL。
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

var emitMu sync.Mutex

// statusInterval 运行中刷新连接详情（中继、设备数等）的间隔
const statusInterval = 30 * time.Second

// emit 输出一行状态 JSON
func emit(fields map[string]any) {
	emitMu.Lock()
	defer emitMu.Unlock()
	data, _ := json.Marshal(fields)
	fmt.Println(string(data))
}

func fail(err error) {
	emit(map[string]any{"state": "error", "message": err.Error()})
	os.Exit(1)
}

func main() {
	stateDir := flag.String("state-dir", "", "节点状态目录（含登录凭据）")
	hostname := flag.String("hostname", "lulubot", "tailnet 里的机器名")
	target := flag.String("target", "127.0.0.1:7788", "转发目标：本机 lulubot-server 的回环 WebSocket 监听")
	tags := flag.String("tags", "", "节点要打的 tag，逗号分隔（需在 ACL 的 tagOwners 中声明）")
	plainPort := flag.Int("plain-port", 0, "另在该端口提供明文连接（兼容用 IP:端口 连接的旧客户端），0 为不提供")
	flag.Parse()

	// 不把运行日志上传到 log.tailscale.com
	os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
	srv := &tsnet.Server{Dir: *stateDir, Hostname: *hostname, Logf: func(string, ...any) {}}
	if *tags != "" {
		srv.AdvertiseTags = strings.Split(*tags, ",")
	}
	ctx := context.Background()
	if err := srv.Start(); err != nil {
		fail(err)
	}
	lc, err := srv.LocalClient()
	if err != nil {
		fail(err)
	}
	go readCommands(ctx, lc)
	go watchLogin(ctx, lc)
	if _, err := srv.Up(ctx); err != nil {
		fail(err)
	}
	ln, err := srv.ListenTLS("tcp", ":443")
	if err != nil {
		fail(err)
	}
	if *plainPort > 0 {
		plain, err := srv.Listen("tcp", fmt.Sprintf(":%d", *plainPort))
		if err != nil {
			fail(err)
		}
		go serve(ctx, lc, plain, *target)
	}
	go reportStatus(ctx, lc)
	serve(ctx, lc, ln, *target)
}

// serve 接收连接并逐条转给目标
func serve(ctx context.Context, lc *local.Client, ln net.Listener, target string) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			fail(err)
		}
		go func() {
			logConnection(ctx, lc, conn)
			forward(conn, target)
		}()
	}
}

// readCommands 读 server 的指令：logout 退出登录后退出；stdin 关闭（server 退出）时退出
func readCommands(ctx context.Context, lc *local.Client) {
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		if strings.TrimSpace(scanner.Text()) == "logout" {
			if err := lc.Logout(ctx); err != nil {
				fail(err)
			}
			os.Exit(0)
		}
	}
	os.Exit(0)
}

// reportStatus 报告运行中状态与连接详情，并定期刷新
func reportStatus(ctx context.Context, lc *local.Client) {
	for {
		if status, err := lc.Status(ctx); err == nil && status.Self != nil {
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
			emit(fields)
		}
		time.Sleep(statusInterval)
	}
}

// watchLogin 在需要登录时报告授权链接
func watchLogin(ctx context.Context, lc *local.Client) {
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
			emit(map[string]any{"state": "needsLogin", "authURL": *url})
		}
		if notify.State != nil && *notify.State == ipn.Running {
			return
		}
	}
}

// logConnection 报告连入的是 tailnet 里哪台设备（server 只能看到来自本机回环，靠这条分辨来源）
func logConnection(ctx context.Context, lc *local.Client, conn net.Conn) {
	fields := map[string]any{"event": "connection", "address": conn.RemoteAddr().String()}
	if who, err := lc.WhoIs(ctx, conn.RemoteAddr().String()); err == nil && who.Node != nil {
		fields["node"] = strings.TrimSuffix(who.Node.ComputedName, ".")
		if who.Node.ComputedName == "" {
			fields["node"] = who.Node.Hostinfo.Hostname()
		}
	}
	emit(fields)
}

// forward 把一条连接原样转给目标；任一方向结束即关闭两端，避免 server 上留下幽灵客户端
func forward(conn net.Conn, target string) {
	defer conn.Close()
	upstream, err := net.Dial("tcp", target)
	if err != nil {
		return
	}
	defer upstream.Close()
	done := make(chan struct{}, 2)
	go func() {
		io.Copy(upstream, conn)
		done <- struct{}{}
	}()
	go func() {
		io.Copy(conn, upstream)
		done <- struct{}{}
	}()
	<-done
}
