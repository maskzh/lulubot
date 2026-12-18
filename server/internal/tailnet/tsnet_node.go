package tailnet

import (
	"context"
	"net"
	"sort"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

// realTSNetNode 生产环境使用的真实 tsnet.Server 节点实现。
type realTSNetNode struct {
	srv *tsnet.Server
	lc  *local.Client
}

func newRealTSNetNode(cfg NodeConfig) (Node, error) {
	srv := &tsnet.Server{
		Dir:           cfg.StateDir,
		Hostname:      cfg.Hostname,
		AuthKey:       cfg.AuthKey,
		AdvertiseTags: cfg.AdvertiseTags,
		Logf:          func(string, ...any) {},
		UserLogf:      func(string, ...any) {},
	}
	return &realTSNetNode{srv: srv}, nil
}

// Start 启动底层 tsnet.Server 并初始化本地控制客户端。
func (n *realTSNetNode) Start() error {
	if err := n.srv.Start(); err != nil {
		return err
	}
	lc, err := n.srv.LocalClient()
	if err != nil {
		_ = n.srv.Close()
		return err
	}
	n.lc = lc
	return nil
}

// Up 等待节点进入运行态（已登录或使用 AuthKey 加入 tailnet）。
func (n *realTSNetNode) Up(ctx context.Context) error {
	_, err := n.srv.Up(ctx)
	return err
}

// ListenTLS 在 tailnet 上开启由 Tailscale 自动签发证书的 TLS 监听。
func (n *realTSNetNode) ListenTLS(network, addr string) (net.Listener, error) {
	return n.srv.ListenTLS(network, addr)
}

// WatchLogin 监听 IPN 事件总线，在需要浏览器登录时回调 authURL，节点上线后结束。
func (n *realTSNetNode) WatchLogin(ctx context.Context, onAuthURL func(string)) {
	if n.lc == nil {
		return
	}
	watcher, err := n.lc.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		return
	}
	defer func() { _ = watcher.Close() }()

	for {
		notify, err := watcher.Next()
		if err != nil {
			return
		}
		if notify.BrowseToURL != nil && *notify.BrowseToURL != "" && onAuthURL != nil {
			onAuthURL(*notify.BrowseToURL)
		}
		if notify.State != nil && *notify.State == ipn.Running {
			return
		}
	}
}

// RunningStatus 读取当前节点的运行态详情，尚未就绪时返回 false。
func (n *realTSNetNode) RunningStatus(ctx context.Context) (protocol.TailnetStatus, bool) {
	if n.lc == nil {
		return protocol.TailnetStatus{}, false
	}
	st, err := n.lc.Status(ctx)
	if err != nil {
		return protocol.TailnetStatus{}, false
	}
	return StatusFromIPNStatus(st)
}

// Peers 读取当前节点看到的其他 tailnet 设备列表。
func (n *realTSNetNode) Peers(ctx context.Context) []protocol.TailnetPeer {
	if n.lc == nil {
		return []protocol.TailnetPeer{}
	}
	st, err := n.lc.Status(ctx)
	if err != nil {
		return []protocol.TailnetPeer{}
	}
	return PeersFromIPNStatus(st)
}

// WhoIs 解析 tailnet 连入连接的来源设备名。
func (n *realTSNetNode) WhoIs(ctx context.Context, remoteAddr string) (string, bool) {
	if n.lc == nil || strings.TrimSpace(remoteAddr) == "" {
		return "", false
	}
	who, err := n.lc.WhoIs(ctx, remoteAddr)
	if err != nil || who == nil || who.Node == nil {
		return "", false
	}
	name := strings.TrimSuffix(strings.TrimSpace(who.Node.ComputedName), ".")
	if name == "" {
		name = strings.TrimSpace(who.Node.Hostinfo.Hostname())
	}
	if name == "" {
		return "", false
	}
	return name, true
}

// Logout 从 tailnet 注销当前节点登录态。
func (n *realTSNetNode) Logout(ctx context.Context) error {
	if n.lc == nil {
		return nil
	}
	return n.lc.Logout(ctx)
}

// Close 关闭底层 tsnet.Server。
func (n *realTSNetNode) Close() error {
	if n.srv == nil {
		return nil
	}
	return n.srv.Close()
}

// StatusFromIPNStatus 将 Tailscale ipnstate.Status 转换为 Protocol v10 TailnetStatus。
func StatusFromIPNStatus(status *ipnstate.Status) (protocol.TailnetStatus, bool) {
	if status == nil || status.Self == nil || strings.TrimSpace(status.Self.DNSName) == "" {
		return protocol.TailnetStatus{}, false
	}
	dnsName := strings.TrimSuffix(strings.TrimSpace(status.Self.DNSName), ".")
	peerCount := len(status.Peer)
	out := protocol.TailnetStatus{
		State:     protocol.TailnetStateRunning,
		DNSName:   &dnsName,
		PeerCount: &peerCount,
	}
	if relay := strings.TrimSpace(status.Self.Relay); relay != "" {
		out.Relay = &relay
	}
	for _, ip := range status.Self.TailscaleIPs {
		if ip.Is4() {
			addr := ip.String()
			out.Address = &addr
			break
		}
	}
	if status.Self.KeyExpiry != nil {
		ts := protocol.NewTimestamp(status.Self.KeyExpiry.UTC())
		out.KeyExpiry = &ts
	}
	return out, true
}

// PeersFromIPNStatus 将 Tailscale ipnstate.Status 中的其他设备转换为 TailnetPeer 列表（按 dnsName 稳定排序）。
func PeersFromIPNStatus(status *ipnstate.Status) []protocol.TailnetPeer {
	if status == nil {
		return []protocol.TailnetPeer{}
	}
	peers := make([]protocol.TailnetPeer, 0, len(status.Peer))
	for _, peer := range status.Peer {
		if peer == nil {
			continue
		}
		dnsName := strings.TrimSuffix(strings.TrimSpace(peer.DNSName), ".")
		if dnsName == "" {
			continue
		}
		item := protocol.TailnetPeer{
			Name:    peer.HostName,
			DNSName: dnsName,
			Online:  peer.Online,
		}
		for _, ip := range peer.TailscaleIPs {
			if ip.Is4() {
				addr := ip.String()
				item.Address = &addr
				break
			}
		}
		if osName := strings.TrimSpace(peer.OS); osName != "" {
			item.OS = &osName
		}
		direct := peer.CurAddr != ""
		item.Direct = &direct
		if relay := strings.TrimSpace(peer.Relay); relay != "" {
			item.Relay = &relay
		}
		peers = append(peers, item)
	}
	sort.SliceStable(peers, func(i, j int) bool {
		return peers[i].DNSName < peers[j].DNSName
	})
	return peers
}
