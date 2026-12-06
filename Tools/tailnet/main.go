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
	"net"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/tools/tailnet/node"
	"tailscale.com/client/local"
	"tailscale.com/tsnet"
)

var emitMu sync.Mutex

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
	flag.Parse()

	// 不把运行日志上传到 log.tailscale.com
	os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
	srv := &tsnet.Server{Dir: *stateDir, Hostname: *hostname, AdvertiseTags: []string{node.Tag}, Logf: func(string, ...any) {}}
	ctx := context.Background()
	if err := srv.Start(); err != nil {
		fail(err)
	}
	lc, err := srv.LocalClient()
	if err != nil {
		fail(err)
	}
	go readCommands(ctx, lc)
	go node.WatchLogin(ctx, lc, func(url string) {
		emit(map[string]any{"state": "needsLogin", "authURL": url})
	})
	if _, err := srv.Up(ctx); err != nil {
		fail(err)
	}
	ln, err := srv.ListenTLS("tcp", ":443")
	if err != nil {
		fail(err)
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
		if fields, ok := node.RunningFields(ctx, lc); ok {
			emit(fields)
		}
		time.Sleep(node.StatusInterval)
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

// forward 把一条连接原样转给目标
func forward(conn net.Conn, target string) {
	upstream, err := net.Dial("tcp", target)
	if err != nil {
		conn.Close()
		return
	}
	node.Pipe(conn, upstream)
}
