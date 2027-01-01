// iOS 内置 tailnet：编成静态库（c-archive）供 iOS App 调用，App 不装 Tailscale、不开 VPN 也能连 tailnet 上的 server。
// App 连 tailnet 地址时先向这里要一个本机回环转发口，再明文连它；需要 HTTPS 的由这里完成 TLS。
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/maskzh/lulubot/tools/tailnet/node"
	"tailscale.com/net/netmon"
	"tailscale.com/tsnet"
)

var (
	mu       sync.Mutex
	srv      *tsnet.Server
	dir      string
	hostname string
	status   = map[string]any{"state": "disabled"}
	// proxies 按「目标:是否 TLS」复用回环转发口
	proxies node.LoopbackProxies
)

func main() {}

// LuluTailnetStart 启动节点（已按同样配置运行时不动，配置变了先停再启）
//
//export LuluTailnetStart
func LuluTailnetStart(stateDir, name *C.char) {
	mu.Lock()
	defer mu.Unlock()
	nextDir, nextName := C.GoString(stateDir), C.GoString(name)
	if srv != nil && dir == nextDir && hostname == nextName {
		return
	}
	stopLocked()
	dir, hostname = nextDir, nextName
	startLocked()
}

// LuluTailnetStop 停止节点并关闭全部转发口
//
//export LuluTailnetStop
func LuluTailnetStop() {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()
	status = map[string]any{"state": "disabled"}
}

// LuluTailnetLogout 退出登录（节点从 tailnet 移除），随后重新启动等待登录
//
//export LuluTailnetLogout
func LuluTailnetLogout() {
	mu.Lock()
	s := srv
	mu.Unlock()
	if s == nil {
		return
	}
	if lc, err := s.LocalClient(); err == nil {
		lc.Logout(context.Background())
	}
	mu.Lock()
	defer mu.Unlock()
	if srv == s {
		stopLocked()
		startLocked()
	}
}

// LuluTailnetStatus 返回状态 JSON（与 Mac 辅助进程的状态行格式一致），调用方用 LuluTailnetFree 释放
//
//export LuluTailnetStatus
func LuluTailnetStatus() *C.char {
	mu.Lock()
	defer mu.Unlock()
	data, _ := json.Marshal(status)
	return C.CString(string(data))
}

// LuluTailnetFree 释放本库返回的字符串
//
//export LuluTailnetFree
func LuluTailnetFree(p *C.char) {
	C.free(unsafe.Pointer(p))
}

// LuluTailnetProxy 返回到 host:port 的本机回环转发口端口（useTLS 时由这里完成 TLS），节点未启动或失败时返回 0
//
//export LuluTailnetProxy
func LuluTailnetProxy(host *C.char, port C.int, useTLS C.int) C.int {
	mu.Lock()
	defer mu.Unlock()
	if srv == nil {
		return 0
	}
	target := net.JoinHostPort(C.GoString(host), fmt.Sprint(int(port)))
	localPort, err := proxies.Port(srv.Dial, target, useTLS != 0)
	if err != nil {
		return 0
	}
	return C.int(localPort)
}

// LuluTailnetResetProxies 关闭全部回环转发口：锁屏挂起后系统会让监听失效，App 回到前台时调用，下次连接按需重开
//
//export LuluTailnetResetProxies
func LuluTailnetResetProxies() {
	proxies.Reset()
}

// LuluTailnetNetworkChanged 系统网络路径变化（默认网卡切换或断网恢复）时调用：通知节点重绑网卡，并关掉建在旧网络上的回环转发口
//
//export LuluTailnetNetworkChanged
func LuluTailnetNetworkChanged(ifName *C.char) {
	name := C.GoString(ifName)
	mu.Lock()
	s := srv
	// 节点上线后 Sys 才就绪，启动中读取会与 Start 竞争
	running := s != nil && status["state"] == "running"
	mu.Unlock()
	proxies.Reset()
	var mon *netmon.Monitor
	if running {
		mon, _ = s.Sys().NetMon.GetOK()
	}
	node.NotifyNetworkChange(mon, name)
}

// LuluTailnetPeers 返回 tailnet 里其他设备的 JSON 数组（name、dnsName、address、online、os、direct、relay），节点未运行时为空数组；调用方用 LuluTailnetFree 释放
//
//export LuluTailnetPeers
func LuluTailnetPeers() *C.char {
	mu.Lock()
	s := srv
	mu.Unlock()
	peers := []map[string]any{}
	if s != nil {
		if lc, err := s.LocalClient(); err == nil {
			if status, err := lc.Status(context.Background()); err == nil {
				for _, peer := range status.Peer {
					item := map[string]any{
						"name": peer.HostName, "dnsName": strings.TrimSuffix(peer.DNSName, "."), "online": peer.Online,
						// 系统、是否点对点直连、所在中继区域，供列表第二行展示
						"os": peer.OS, "direct": peer.CurAddr != "", "relay": peer.Relay,
					}
					for _, ip := range peer.TailscaleIPs {
						if ip.Is4() {
							item["address"] = ip.String()
						}
					}
					peers = append(peers, item)
				}
			}
		}
	}
	data, _ := json.Marshal(peers)
	return C.CString(string(data))
}

func startLocked() {
	// 不把运行日志上传到 log.tailscale.com
	os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
	s := &tsnet.Server{Dir: dir, Hostname: hostname, AdvertiseTags: []string{node.Tag}, Logf: func(string, ...any) {}}
	srv = s
	status = map[string]any{"state": "starting"}
	go run(s)
}

func stopLocked() {
	proxies.Reset()
	if srv != nil {
		srv.Close()
		srv = nil
	}
}

// setStatus 只接受当前节点的状态，停掉的旧节点迟到的状态丢弃
func setStatus(s *tsnet.Server, fields map[string]any) {
	mu.Lock()
	defer mu.Unlock()
	if srv == s {
		status = fields
	}
}

func run(s *tsnet.Server) {
	ctx := context.Background()
	fail := func(err error) { setStatus(s, map[string]any{"state": "error", "message": err.Error()}) }
	if err := s.Start(); err != nil {
		fail(err)
		return
	}
	lc, err := s.LocalClient()
	if err != nil {
		fail(err)
		return
	}
	go node.WatchLogin(ctx, lc, func(url string) {
		setStatus(s, map[string]any{"state": "needsLogin", "authURL": url})
	})
	if _, err := s.Up(ctx); err != nil {
		fail(err)
		return
	}
	for {
		mu.Lock()
		current := srv == s
		mu.Unlock()
		if !current {
			return
		}
		if fields, ok := node.RunningFields(ctx, lc); ok {
			setStatus(s, fields)
		}
		time.Sleep(node.StatusInterval)
	}
}
