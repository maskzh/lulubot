package tailnet

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
)

type fakeTSNetNode struct {
	mu            sync.Mutex
	cfg           NodeConfig
	started       bool
	closed        bool
	loggedOut     bool
	authURL       string
	upGate        chan struct{}
	upErr         error
	runningStatus protocol.TailnetStatus
	peerName      string
	peers         []protocol.TailnetPeer
	ln            net.Listener
	addrCh        chan string
}

func newFakeTSNetNode(cfg NodeConfig, authURL string, dnsName string, peerName string) *fakeTSNetNode {
	dns := dnsName
	addr := "100.64.0.10"
	relay := "hkg"
	peers := 2
	return &fakeTSNetNode{
		cfg:     cfg,
		authURL: authURL,
		upGate:  make(chan struct{}),
		runningStatus: protocol.TailnetStatus{
			State:     protocol.TailnetStateRunning,
			DNSName:   &dns,
			Address:   &addr,
			Relay:     &relay,
			PeerCount: &peers,
		},
		peerName: peerName,
		addrCh:   make(chan string, 1),
	}
}

func (f *fakeTSNetNode) Start() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.started = true
	return nil
}

func (f *fakeTSNetNode) Up(ctx context.Context) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-f.upGate:
		return f.upErr
	}
}

func (f *fakeTSNetNode) ListenTLS(_, _ string) (net.Listener, error) {
	f.mu.Lock()
	preset := f.ln
	f.mu.Unlock()
	if preset != nil {
		return preset, nil
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	f.mu.Lock()
	f.ln = ln
	f.mu.Unlock()
	select {
	case f.addrCh <- ln.Addr().String():
	default:
	}
	return ln, nil
}

func (f *fakeTSNetNode) WatchLogin(ctx context.Context, onAuthURL func(string)) {
	if f.authURL != "" && onAuthURL != nil {
		onAuthURL(f.authURL)
	}
	select {
	case <-ctx.Done():
	case <-f.upGate:
	}
}

func (f *fakeTSNetNode) RunningStatus(_ context.Context) (protocol.TailnetStatus, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.runningStatus, true
}

func (f *fakeTSNetNode) Peers(_ context.Context) []protocol.TailnetPeer {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.peers == nil {
		return []protocol.TailnetPeer{}
	}
	return append([]protocol.TailnetPeer(nil), f.peers...)
}

func (f *fakeTSNetNode) WhoIs(_ context.Context, _ string) (string, bool) {
	return f.peerName, f.peerName != ""
}

func (f *fakeTSNetNode) Logout(_ context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.loggedOut = true
	return nil
}

func (f *fakeTSNetNode) Close() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.closed = true
	if f.ln != nil {
		_ = f.ln.Close()
	}
	return nil
}

func TestTailnetHostname(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{in: "", want: "lulubot"},
		{in: "MacBook Pro", want: "macbook-pro-lulubot"},
		{in: "Zhang's MacBook’s Air", want: "zhangs-macbooks-air-lulubot"},
		{in: "my-lulubot", want: "my-lulubot"},
		{in: "LuluBot Dev Server 01", want: "dev-server-01-lulubot"},
		{in: "圆葱的 Mac mini", want: "mac-mini-lulubot"},
		{in: "prod_host.example.com", want: "prod-host-example-com-lulubot"},
	}
	for _, tc := range cases {
		if got := TailnetHostname(tc.in); got != tc.want {
			t.Errorf("TailnetHostname(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestStatusFromIPNStatus(t *testing.T) {
	if _, ok := StatusFromIPNStatus(nil); ok {
		t.Fatalf("nil 状态应返回 false")
	}
	exp := time.Date(2027, 1, 2, 3, 4, 5, 0, time.UTC)
	st := &ipnstate.Status{
		Self: &ipnstate.PeerStatus{
			DNSName:      "dev-lulubot.tail1234.ts.net.",
			Relay:        "sin",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("fd7a::1"), netip.MustParseAddr("100.88.1.2")},
			KeyExpiry:    &exp,
		},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			{}: {},
		},
	}
	got, ok := StatusFromIPNStatus(st)
	if !ok {
		t.Fatalf("应成功转换运行状态")
	}
	if got.State != protocol.TailnetStateRunning || got.DNSName == nil || *got.DNSName != "dev-lulubot.tail1234.ts.net" {
		t.Fatalf("DNSName 不符: %+v", got)
	}
	if got.Address == nil || *got.Address != "100.88.1.2" {
		t.Fatalf("IPv4 地址不符: %+v", got)
	}
	if got.Relay == nil || *got.Relay != "sin" || got.PeerCount == nil || *got.PeerCount != 1 {
		t.Fatalf("中继或设备数不符: %+v", got)
	}
	if got.KeyExpiry == nil || !got.KeyExpiry.Time.Equal(exp) {
		t.Fatalf("过期时间不符: %+v", got)
	}
}

func TestTSNetControllerLifecycleAndHandlerRouting(t *testing.T) {
	t.Setenv(AuthKeyEnvName, "tskey-auth-test-123")

	var mu sync.Mutex
	var nodes []*fakeTSNetNode
	var statusHistory []string
	var logs []string

	mux := http.NewServeMux()
	mux.HandleFunc("/v1", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, "ws-endpoint-ok")
	})
	mux.HandleFunc("/a/demo/", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, "artifact-ok")
	})

	ctrl := NewTSNetController(TSNetOptions{
		StateDir:       t.TempDir(),
		Handler:        mux,
		StatusInterval: 50 * time.Millisecond,
		OnStatusChange: func(s protocol.TailnetStatus) {
			mu.Lock()
			statusHistory = append(statusHistory, s.State)
			mu.Unlock()
		},
		Logf: func(format string, args ...any) {
			mu.Lock()
			logs = append(logs, fmt.Sprintf(format, args...))
			mu.Unlock()
		},
		NewNode: func(cfg NodeConfig) (Node, error) {
			mu.Lock()
			idx := len(nodes)
			authURL := fmt.Sprintf("https://login.tailscale.com/a/mock-%d", idx+1)
			n := newFakeTSNetNode(cfg, authURL, cfg.Hostname+".tailnet.ts.net", "iphone-16")
			nodes = append(nodes, n)
			mu.Unlock()
			return n, nil
		},
	})

	if st := ctrl.Status(); st.State != protocol.TailnetStateDisabled {
		t.Fatalf("初始状态应为 disabled, got %+v", st)
	}

	if err := ctrl.Start("linux-box-lulubot"); err != nil {
		t.Fatalf("Start 失败: %v", err)
	}
	if got := os.Getenv(NoLogsEnvName); got != NoLogsEnvValue {
		t.Fatalf("应设置 %s=%s, got %q", NoLogsEnvName, NoLogsEnvValue, got)
	}

	// 同名重复 Start 幂等，不重复创建节点
	if err := ctrl.Start("linux-box-lulubot"); err != nil {
		t.Fatalf("幂等 Start 失败: %v", err)
	}
	mu.Lock()
	if len(nodes) != 1 {
		mu.Unlock()
		t.Fatalf("幂等 Start 不应重复建节点, got %d", len(nodes))
	}
	first := nodes[0]
	mu.Unlock()

	if first.cfg.AuthKey != "tskey-auth-test-123" || len(first.cfg.AdvertiseTags) != 1 || first.cfg.AdvertiseTags[0] != Tag {
		t.Fatalf("节点配置异常: %+v", first.cfg)
	}

	// 等待进入 needsLogin 状态
	waitCond(t, 2*time.Second, "needsLogin", func() bool {
		st := ctrl.Status()
		return st.State == protocol.TailnetStateNeedsLogin && st.AuthURL != nil && strings.Contains(*st.AuthURL, "mock-1")
	})

	// 放行登录，进入 running 并对外服务 HTTP Handler
	close(first.upGate)
	var listenAddr string
	select {
	case listenAddr = <-first.addrCh:
	case <-time.After(2 * time.Second):
		t.Fatalf("等待监听器地址超时")
	}

	waitCond(t, 2*time.Second, "running", func() bool {
		st := ctrl.Status()
		return st.State == protocol.TailnetStateRunning && st.DNSName != nil && *st.DNSName == "linux-box-lulubot.tailnet.ts.net"
	})

	// 验证 HTTP Handler 路由与 WhoIs 来源设备日志
	client := &http.Client{Timeout: 2 * time.Second}
	resp1, err := client.Get("http://" + listenAddr + "/v1")
	if err != nil {
		t.Fatalf("请求 /v1 失败: %v", err)
	}
	body1, _ := io.ReadAll(resp1.Body)
	_ = resp1.Body.Close()
	if string(body1) != "ws-endpoint-ok" {
		t.Fatalf("/v1 响应不符: %q", body1)
	}

	resp2, err := client.Get("http://" + listenAddr + "/a/demo/")
	if err != nil {
		t.Fatalf("请求 /a/demo/ 失败: %v", err)
	}
	body2, _ := io.ReadAll(resp2.Body)
	_ = resp2.Body.Close()
	if string(body2) != "artifact-ok" {
		t.Fatalf("/a/demo/ 响应不符: %q", body2)
	}

	waitCond(t, 2*time.Second, "WhoIs 来源设备日志", func() bool {
		mu.Lock()
		defer mu.Unlock()
		for _, line := range logs {
			if strings.Contains(line, "iphone-16") && strings.Contains(line, "连入") {
				return true
			}
		}
		return false
	})

	// Logout 应注销旧节点并自动拉起新节点等待登录
	if err := ctrl.Logout(); err != nil {
		t.Fatalf("Logout 失败: %v", err)
	}
	first.mu.Lock()
	wasLoggedOut := first.loggedOut
	first.mu.Unlock()
	if !wasLoggedOut {
		t.Fatalf("旧节点应收到 Logout 调用")
	}
	waitCond(t, 2*time.Second, "登出后重新进入 needsLogin", func() bool {
		st := ctrl.Status()
		return st.State == protocol.TailnetStateNeedsLogin && st.AuthURL != nil && strings.Contains(*st.AuthURL, "mock-2")
	})

	// Stop 优雅停机并回到 disabled
	if err := ctrl.Stop(); err != nil {
		t.Fatalf("Stop 失败: %v", err)
	}
	if st := ctrl.Status(); st.State != protocol.TailnetStateDisabled {
		t.Fatalf("Stop 后状态应为 disabled, got %+v", st)
	}
}

func TestTSNetControllerUpFailure(t *testing.T) {
	ctrl := NewTSNetController(TSNetOptions{
		StateDir: t.TempDir(),
		NewNode: func(cfg NodeConfig) (Node, error) {
			n := newFakeTSNetNode(cfg, "", "x.ts.net", "")
			n.upErr = errors.New("boom-up")
			close(n.upGate)
			return n, nil
		},
	})
	if err := ctrl.Start("fail-lulubot"); err != nil {
		t.Fatalf("Start 不应同步报错: %v", err)
	}
	defer func() { _ = ctrl.Stop() }()

	waitCond(t, 2*time.Second, "failed 状态", func() bool {
		st := ctrl.Status()
		return st.State == protocol.TailnetStateFailed && st.Message != nil && *st.Message == "boom-up"
	})
}

func TestTSNetControllerRecoverableAfterUpFailureAndLogoutNoDisabledFlicker(t *testing.T) {
	var mu sync.Mutex
	var nodes []*fakeTSNetNode
	var statuses []string

	ctrl := NewTSNetController(TSNetOptions{
		StateDir:       t.TempDir(),
		StatusInterval: 50 * time.Millisecond,
		OnStatusChange: func(s protocol.TailnetStatus) {
			mu.Lock()
			statuses = append(statuses, s.State)
			mu.Unlock()
		},
		NewNode: func(cfg NodeConfig) (Node, error) {
			mu.Lock()
			idx := len(nodes)
			n := newFakeTSNetNode(cfg, fmt.Sprintf("https://login.example/%d", idx+1), cfg.Hostname+".ts.net", "mac")
			if idx == 0 {
				n.upErr = errors.New("transient-up-err")
				close(n.upGate)
			}
			nodes = append(nodes, n)
			mu.Unlock()
			return n, nil
		},
	})
	defer func() { _ = ctrl.Stop() }()

	// 1. 首次启动 Up 失败后，应复位 running 并关闭泄漏节点
	if err := ctrl.Start("recover-lulubot"); err != nil {
		t.Fatalf("首次 Start 失败: %v", err)
	}
	waitCond(t, 2*time.Second, "首次失败且旧节点已关闭", func() bool {
		mu.Lock()
		defer mu.Unlock()
		if len(nodes) == 0 {
			return false
		}
		nodes[0].mu.Lock()
		closed := nodes[0].closed
		nodes[0].mu.Unlock()
		return ctrl.Status().State == protocol.TailnetStateFailed && closed
	})

	// 2. 同名再次 Start 不得被旧 running=true 吞掉，应成功拉起第 2 个节点并上线
	if err := ctrl.Start("recover-lulubot"); err != nil {
		t.Fatalf("失败后重连 Start 失败: %v", err)
	}
	waitCond(t, 2*time.Second, "第 2 个节点进入 needsLogin", func() bool {
		st := ctrl.Status()
		return st.State == protocol.TailnetStateNeedsLogin && st.AuthURL != nil && strings.Contains(*st.AuthURL, "/2")
	})
	mu.Lock()
	second := nodes[1]
	mu.Unlock()
	close(second.upGate)
	waitCond(t, 2*time.Second, "第 2 个节点进入 running", func() bool {
		return ctrl.Status().State == protocol.TailnetStateRunning
	})

	// 3. Logout 期间不得经过 disabled 闪烁
	mu.Lock()
	statuses = nil
	mu.Unlock()
	if err := ctrl.Logout(); err != nil {
		t.Fatalf("Logout 失败: %v", err)
	}
	waitCond(t, 2*time.Second, "登出后进入 needsLogin", func() bool {
		st := ctrl.Status()
		return st.State == protocol.TailnetStateNeedsLogin && st.AuthURL != nil && strings.Contains(*st.AuthURL, "/3")
	})
	mu.Lock()
	historyCopy := append([]string(nil), statuses...)
	mu.Unlock()
	for _, st := range historyCopy {
		if st == protocol.TailnetStateDisabled {
			t.Fatalf("Logout 过程不应闪烁 disabled 状态: %v", historyCopy)
		}
	}
}

func waitCond(t *testing.T, timeout time.Duration, desc string, fn func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if fn() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("等待超时：%s", desc)
}

type failingAcceptListener struct {
	err error
}

func (l *failingAcceptListener) Accept() (net.Conn, error) { return nil, l.err }
func (l *failingAcceptListener) Close() error              { return nil }
func (l *failingAcceptListener) Addr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 443}
}

func TestTSNetServeFailureReleasesAndAllowsRestart(t *testing.T) {
	var (
		mu    sync.Mutex
		calls int
		nodes []*fakeTSNetNode
	)
	ctrl := NewTSNetController(TSNetOptions{
		StateDir:       t.TempDir(),
		StatusInterval: 20 * time.Millisecond,
		NewNode: func(cfg NodeConfig) (Node, error) {
			mu.Lock()
			calls++
			idx := calls
			mu.Unlock()
			n := newFakeTSNetNode(cfg, "", cfg.Hostname+".tailnet.ts.net", "peer-1")
			if idx == 1 {
				n.ln = &failingAcceptListener{err: errors.New("accept boom")}
			}
			close(n.upGate)
			mu.Lock()
			nodes = append(nodes, n)
			mu.Unlock()
			return n, nil
		},
	})
	defer func() { _ = ctrl.Stop() }()

	if err := ctrl.Start("serve-fail-lulubot"); err != nil {
		t.Fatalf("首次 Start 失败: %v", err)
	}
	waitCond(t, 2*time.Second, "Serve 异常后应转 failed 并释放旧节点", func() bool {
		mu.Lock()
		n := nodes[0]
		mu.Unlock()
		n.mu.Lock()
		closed := n.closed
		n.mu.Unlock()
		return ctrl.Status().State == protocol.TailnetStateFailed && closed
	})

	// 释放后应可按同名重新 Start 并进入 running
	if err := ctrl.Start("serve-fail-lulubot"); err != nil {
		t.Fatalf("失败后同名重连 Start 失败: %v", err)
	}
	waitCond(t, 2*time.Second, "同名重启后应恢复 running", func() bool {
		return ctrl.Status().State == protocol.TailnetStateRunning
	})
}

func TestPeersFromIPNStatus(t *testing.T) {
	if got := PeersFromIPNStatus(nil); got == nil || len(got) != 0 {
		t.Fatalf("nil 状态应返回空切片: %#v", got)
	}
	st := &ipnstate.Status{
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): {
				HostName:     "mac-mini",
				DNSName:      "mac-mini.tail1234.ts.net.",
				Online:       true,
				OS:           "macOS",
				Relay:        "hkg",
				CurAddr:      "",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("fd7a::2"), netip.MustParseAddr("100.88.1.3")},
			},
			key.NewNode().Public(): {
				HostName: "macbook",
				DNSName:  "macbook.tail1234.ts.net.",
				Online:   false,
				OS:       "macOS",
				CurAddr:  "1.2.3.4:41641",
				Relay:    "sin",
			},
			key.NewNode().Public(): {
				HostName: "ignored",
				DNSName:  "  .",
			},
		},
	}
	got := PeersFromIPNStatus(st)
	if len(got) != 2 {
		t.Fatalf("应跳过空 DNSName，got %d: %+v", len(got), got)
	}
	if got[0].DNSName != "mac-mini.tail1234.ts.net" || got[1].DNSName != "macbook.tail1234.ts.net" {
		t.Fatalf("应按 dnsName 升序排序: %+v", got)
	}
	first := got[0]
	if first.Name != "mac-mini" || !first.Online || first.Address == nil || *first.Address != "100.88.1.3" {
		t.Fatalf("首条设备字段不符: %+v", first)
	}
	if first.OS == nil || *first.OS != "macOS" || first.Direct == nil || *first.Direct || first.Relay == nil || *first.Relay != "hkg" {
		t.Fatalf("首条设备连接信息不符: %+v", first)
	}
	second := got[1]
	if second.Online || second.Address != nil || second.Direct == nil || !*second.Direct {
		t.Fatalf("次条设备字段不符: %+v", second)
	}
	if second.Relay == nil || *second.Relay != "sin" {
		t.Fatalf("次条设备中继不符: %+v", second)
	}
}

func TestTSNetControllerPeers(t *testing.T) {
	ctrl := NewTSNetController(TSNetOptions{StateDir: t.TempDir()})
	if got := ctrl.Peers(context.Background()); got == nil || len(got) != 0 {
		t.Fatalf("未运行时 Peers 应返回空切片: %#v", got)
	}

	peer := protocol.TailnetPeer{Name: "mac-mini", DNSName: "mac-mini.ts.net", Online: true}
	var node *fakeTSNetNode
	ctrl.opts.NewNode = func(cfg NodeConfig) (Node, error) {
		node = newFakeTSNetNode(cfg, "", cfg.Hostname+".tailnet.ts.net", "")
		node.peers = []protocol.TailnetPeer{peer}
		close(node.upGate)
		return node, nil
	}
	if err := ctrl.Start("peers-lulubot"); err != nil {
		t.Fatalf("Start 失败: %v", err)
	}
	defer func() { _ = ctrl.Stop() }()
	waitCond(t, 2*time.Second, "running", func() bool {
		return ctrl.Status().State == protocol.TailnetStateRunning
	})
	got := ctrl.Peers(context.Background())
	if len(got) != 1 || got[0] != peer {
		t.Fatalf("运行中 Peers 应返回节点 peer 列表: %+v", got)
	}
}
