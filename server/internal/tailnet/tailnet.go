package tailnet

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 内嵌 Tailscale（tsnet）节点相关常量。
const (
	// Tag Lulu Bot 节点在 tailnet 中声明的 ACL 标签，访问控制统一收敛在该标签上。
	Tag = "tag:lulubot"
	// HostnameSuffix 节点名统一追加的后缀（格式：<设备名>-lulubot）。
	HostnameSuffix = "lulubot"
	// MagicDNSSuffix tailnet MagicDNS 域名后缀。
	MagicDNSSuffix = ".ts.net"
	// DefaultStateDirName 节点状态目录在数据根目录下的默认子目录名。
	DefaultStateDirName = "tailnet"
	// DefaultListenAddr 内嵌 tsnet 对外提供 HTTPS/WSS 服务的默认监听地址。
	DefaultListenAddr = ":443"
	// DefaultStatusInterval 运行态周期性刷新连接详情（中继、设备数、密钥过期时间等）的默认间隔。
	DefaultStatusInterval = 30 * time.Second
	// NoLogsEnvName 关闭 Tailscale 遥测日志上传的环境变量名。
	NoLogsEnvName = "TS_NO_LOGS_NO_SUPPORT"
	// NoLogsEnvValue 关闭 Tailscale 遥测日志上传的环境变量取值。
	NoLogsEnvValue = "1"
	// AuthKeyEnvName Linux 无交互加入 tailnet 使用的授权密钥环境变量名。
	AuthKeyEnvName = "TS_AUTHKEY"
	// localHostSuffix macOS 本机主机名常见的 .local 后缀。
	localHostSuffix = ".local"
	// stateDirPerm 节点状态目录创建权限（仅当前用户可读写进入）。
	stateDirPerm os.FileMode = 0o700
	// httpShutdownTimeout 停止内嵌 HTTP/WSS 服务时的优雅停机等待上限。
	httpShutdownTimeout = 2 * time.Second
	// whoIsTimeout 查询连入来源设备信息（WhoIs）的超时上限。
	whoIsTimeout = 2 * time.Second
	// logoutTimeout 执行节点登出（Logout）的超时上限。
	logoutTimeout = 10 * time.Second
)

// Controller 内嵌 Tailscale 节点的生命周期管理接口（生产实现为 TSNetController，单测可注入假实现）。
type Controller interface {
	// Start 按指定节点名启动（或切换节点名重启）内嵌节点；已按相同节点名运行时幂等返回。
	Start(hostname string) error
	// Stop 优雅停止内嵌节点与 HTTPS 服务，状态回到 disabled。
	Stop() error
	// Status 返回节点当前状态快照。
	Status() protocol.TailnetStatus
	// Peers 返回 tailnet 上其他设备列表（未运行时为空切片）。
	Peers(ctx context.Context) []protocol.TailnetPeer
	// Logout 注销当前节点登录态并自动重新拉起等待重新登录。
	Logout() error
}

// NodeConfig 构造底层 tsnet 节点实例所需的配置。
type NodeConfig struct {
	StateDir      string
	Hostname      string
	AuthKey       string
	AdvertiseTags []string
}

// Node 底层 tsnet 节点的最小抽象（默认由 realTSNetNode 实现，供单测注入假节点而绝不连真实网络）。
type Node interface {
	Start() error
	Up(ctx context.Context) error
	ListenTLS(network, addr string) (net.Listener, error)
	WatchLogin(ctx context.Context, onAuthURL func(string))
	RunningStatus(ctx context.Context) (protocol.TailnetStatus, bool)
	Peers(ctx context.Context) []protocol.TailnetPeer
	WhoIs(ctx context.Context, remoteAddr string) (string, bool)
	Logout(ctx context.Context) error
	Close() error
}

// TSNetOptions 构造 TSNetController 的配置项。
type TSNetOptions struct {
	// StateDir 节点状态持久化目录（默认 ~/.lulubot/tailnet）。
	StateDir string
	// Handler 直接挂载到 tsnet :443 TLS 监听上的主 HTTP 处理器（服务 /v1 WebSocket 与 /generated-content/ 生成内容）。
	Handler http.Handler
	// AuthKey 可选预授权密钥（为空时自动读取 TS_AUTHKEY 环境变量）。
	AuthKey string
	// StatusInterval 运行中刷新状态详情的间隔（默认 30 秒）。
	StatusInterval time.Duration
	// OnStatusChange 节点状态发生变更时的可选回调。
	OnStatusChange func(protocol.TailnetStatus)
	// Logf 可选日志输出回调（用于记录 authURL、dnsName 与 WhoIs 连入设备）。
	Logf func(format string, args ...any)
	// NewNode 可选节点构造函数（默认使用真实 tsnet.Server，单测可注入假节点）。
	NewNode func(cfg NodeConfig) (Node, error)
}

// TSNetController 进程内嵌 tsnet 控制器：直接在 :443 TLS 上托管主 HTTP/WSS 处理器，无需独立转发子进程。
type TSNetController struct {
	opts TSNetOptions

	mu       sync.Mutex
	handler  http.Handler
	status   protocol.TailnetStatus
	running  bool
	hostname string
	gen      uint64
	cancel   context.CancelFunc
	node     Node
	ln       net.Listener
	httpSrv  *http.Server
	wg       sync.WaitGroup
}

// NewTSNetController 构造进程内嵌 Tailscale 控制器。
func NewTSNetController(opts TSNetOptions) *TSNetController {
	if opts.StatusInterval <= 0 {
		opts.StatusInterval = DefaultStatusInterval
	}
	if opts.NewNode == nil {
		opts.NewNode = newRealTSNetNode
	}
	return &TSNetController{
		opts:    opts,
		handler: opts.Handler,
		status:  StatusDisabled(),
	}
}

// SetHandler 更新挂载到 :443 TLS 监听上的主 HTTP 处理器。
func (c *TSNetController) SetHandler(h http.Handler) {
	c.mu.Lock()
	c.handler = h
	c.mu.Unlock()
}

// Start 按给定节点名启动内嵌 tsnet 节点（空节点名回退为 DefaultHostname；同名运行中时幂等跳过）。
func (c *TSNetController) Start(hostname string) error {
	resolved := strings.TrimSpace(hostname)
	if resolved == "" {
		resolved = DefaultHostname()
	}

	c.mu.Lock()
	if c.running && c.hostname == resolved {
		c.mu.Unlock()
		return nil
	}
	needStop := c.running
	c.mu.Unlock()

	if needStop {
		_ = c.Stop()
	}

	// 关闭 Tailscale 遥测日志上报
	_ = os.Setenv(NoLogsEnvName, NoLogsEnvValue)

	if c.opts.StateDir != "" {
		if err := os.MkdirAll(c.opts.StateDir, stateDirPerm); err != nil {
			c.setStatus(StatusFailed(err.Error()))
			return err
		}
	}

	authKey := strings.TrimSpace(c.opts.AuthKey)
	if authKey == "" {
		authKey = strings.TrimSpace(os.Getenv(AuthKeyEnvName))
	}

	node, err := c.opts.NewNode(NodeConfig{
		StateDir:      c.opts.StateDir,
		Hostname:      resolved,
		AuthKey:       authKey,
		AdvertiseTags: []string{Tag},
	})
	if err != nil {
		c.setStatus(StatusFailed(err.Error()))
		return err
	}
	if err := node.Start(); err != nil {
		_ = node.Close()
		c.setStatus(StatusFailed(err.Error()))
		return err
	}

	ctx, cancel := context.WithCancel(context.Background())

	c.mu.Lock()
	c.gen++
	gen := c.gen
	c.running = true
	c.hostname = resolved
	c.node = node
	c.cancel = cancel
	c.ln = nil
	c.httpSrv = nil
	c.wg.Add(1)
	c.mu.Unlock()

	c.setStatusForGen(gen, StatusStarting())
	go c.runSession(ctx, gen, node)
	return nil
}

// Stop 优雅停止内嵌 tsnet 节点与 HTTPS 服务，并等待后台协程退出。
func (c *TSNetController) Stop() error {
	return c.stopInternal(true)
}

func (c *TSNetController) stopInternal(emitDisabled bool) error {
	c.mu.Lock()
	if !c.running && c.node == nil && c.httpSrv == nil && c.ln == nil {
		c.mu.Unlock()
		if emitDisabled {
			c.setStatus(StatusDisabled())
		}
		return nil
	}
	c.gen++
	c.running = false
	c.hostname = ""
	cancel := c.cancel
	httpSrv := c.httpSrv
	ln := c.ln
	node := c.node
	c.cancel = nil
	c.httpSrv = nil
	c.ln = nil
	c.node = nil
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if httpSrv != nil {
		shutCtx, shutCancel := context.WithTimeout(context.Background(), httpShutdownTimeout)
		_ = httpSrv.Shutdown(shutCtx)
		shutCancel()
	}
	if ln != nil {
		_ = ln.Close()
	}
	var closeErr error
	if node != nil {
		closeErr = node.Close()
	}
	c.wg.Wait()
	if emitDisabled {
		c.setStatus(StatusDisabled())
	}
	return closeErr
}

// Status 返回节点当前状态快照。
func (c *TSNetController) Status() protocol.TailnetStatus {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.status
}

// Peers 返回 tailnet 上其他设备列表，节点未运行时返回空切片。
func (c *TSNetController) Peers(ctx context.Context) []protocol.TailnetPeer {
	c.mu.Lock()
	if !c.running || c.node == nil {
		c.mu.Unlock()
		return []protocol.TailnetPeer{}
	}
	node := c.node
	c.mu.Unlock()
	if peers := node.Peers(ctx); peers != nil {
		return peers
	}
	return []protocol.TailnetPeer{}
}

// Logout 注销当前节点的 tailnet 登录态，并自动重新拉起等待重新登录。
func (c *TSNetController) Logout() error {
	c.mu.Lock()
	if !c.running || c.node == nil {
		c.mu.Unlock()
		return nil
	}
	node := c.node
	hostname := c.hostname
	gen := c.gen
	c.mu.Unlock()

	c.setStatusForGen(gen, StatusStarting())

	ctx, cancel := context.WithTimeout(context.Background(), logoutTimeout)
	err := node.Logout(ctx)
	cancel()
	if err != nil {
		c.setStatusForGen(gen, StatusFailed(err.Error()))
		return err
	}

	// 登出后保持 starting 过渡，不经过 disabled 闪烁再重新拉起等待登录
	_ = c.stopInternal(false)
	return c.Start(hostname)
}

func (c *TSNetController) runSession(ctx context.Context, gen uint64, node Node) {
	defer c.wg.Done()
	var ln net.Listener
	defer func() {
		// 若会话因异常退出且仍是当前代次，释放底层节点并复位 running，允许后续 Start 重新拉起
		c.mu.Lock()
		isCurrent := c.gen == gen
		if isCurrent {
			c.running = false
			c.hostname = ""
			c.cancel = nil
			c.httpSrv = nil
			c.ln = nil
			c.node = nil
		}
		c.mu.Unlock()
		if isCurrent {
			if ln != nil {
				_ = ln.Close()
			}
			_ = node.Close()
		}
	}()

	var innerWG sync.WaitGroup
	sessionCtx, sessionCancel := context.WithCancel(ctx)
	defer sessionCancel()
	loginCtx, loginCancel := context.WithCancel(sessionCtx)
	defer loginCancel()
	innerWG.Add(1)
	go func() {
		defer innerWG.Done()
		node.WatchLogin(loginCtx, func(authURL string) {
			if loginCtx.Err() != nil {
				return
			}
			c.setStatusForGen(gen, StatusNeedsLogin(authURL))
			c.logf("Tailscale 节点需要登录：%s", authURL)
		})
	}()

	if err := node.Up(ctx); err != nil {
		loginCancel()
		innerWG.Wait()
		if ctx.Err() == nil {
			c.setStatusForGen(gen, StatusFailed(err.Error()))
		}
		return
	}
	loginCancel()

	var err error
	ln, err = node.ListenTLS("tcp", DefaultListenAddr)
	if err != nil {
		innerWG.Wait()
		if ctx.Err() == nil {
			c.setStatusForGen(gen, StatusFailed(err.Error()))
		}
		return
	}

	httpSrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			c.mu.Lock()
			h := c.handler
			c.mu.Unlock()
			if h == nil {
				http.Error(w, http.StatusText(http.StatusServiceUnavailable), http.StatusServiceUnavailable)
				return
			}
			h.ServeHTTP(w, r)
		}),
	}

	c.mu.Lock()
	if c.gen != gen {
		c.mu.Unlock()
		_ = ln.Close()
		innerWG.Wait()
		return
	}
	c.ln = ln
	c.httpSrv = httpSrv
	c.mu.Unlock()

	// 上线后立即上报一次运行状态并定期刷新连接详情
	c.refreshRunningStatus(sessionCtx, gen, node, true)
	innerWG.Add(1)
	go func() {
		defer innerWG.Done()
		ticker := time.NewTicker(c.opts.StatusInterval)
		defer ticker.Stop()
		for {
			select {
			case <-sessionCtx.Done():
				return
			case <-ticker.C:
				c.refreshRunningStatus(sessionCtx, gen, node, false)
			}
		}
	}()

	wrappedLn := &whoIsListener{
		Listener: ln,
		ctx:      sessionCtx,
		node:     node,
		logf:     c.logf,
		wg:       &innerWG,
	}
	if err := httpSrv.Serve(wrappedLn); err != nil && !errors.Is(err, http.ErrServerClosed) && ctx.Err() == nil {
		c.setStatusForGen(gen, StatusFailed(err.Error()))
	}
	// Serve 退出后立即取消本会话上下文，确保状态轮询与 WhoIs 协程全部退出，避免 innerWG.Wait 永久阻塞。
	sessionCancel()
	innerWG.Wait()
}

func (c *TSNetController) refreshRunningStatus(ctx context.Context, gen uint64, node Node, logOnline bool) {
	st, ok := node.RunningStatus(ctx)
	if !ok {
		return
	}
	changed := c.setStatusForGen(gen, st)
	if (logOnline || changed) && st.DNSName != nil && *st.DNSName != "" {
		c.logf("Tailscale 节点已上线：https://%s", *st.DNSName)
	}
}

func (c *TSNetController) setStatus(next protocol.TailnetStatus) bool {
	c.mu.Lock()
	if StatusEqual(c.status, next) {
		c.mu.Unlock()
		return false
	}
	c.status = next
	cb := c.opts.OnStatusChange
	c.mu.Unlock()
	if cb != nil {
		cb(next)
	}
	return true
}

func (c *TSNetController) setStatusForGen(gen uint64, next protocol.TailnetStatus) bool {
	c.mu.Lock()
	if c.gen != gen || StatusEqual(c.status, next) {
		c.mu.Unlock()
		return false
	}
	c.status = next
	cb := c.opts.OnStatusChange
	c.mu.Unlock()
	if cb != nil {
		cb(next)
	}
	return true
}

func (c *TSNetController) logf(format string, args ...any) {
	if c.opts.Logf != nil {
		c.opts.Logf(format, args...)
	}
}

// whoIsListener 包装 tsnet TLS 监听器，在连接接入时通过 WhoIs 记录来源设备信息。
type whoIsListener struct {
	net.Listener
	ctx  context.Context
	node Node
	logf func(format string, args ...any)
	wg   *sync.WaitGroup
}

// Accept 接收连接后异步查询来源设备并记录日志。
func (l *whoIsListener) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	if l.logf != nil && l.node != nil {
		addr := ""
		if conn.RemoteAddr() != nil {
			addr = conn.RemoteAddr().String()
		}
		l.wg.Add(1)
		go func(remote string) {
			defer l.wg.Done()
			wCtx, cancel := context.WithTimeout(l.ctx, whoIsTimeout)
			defer cancel()
			peerName, ok := l.node.WhoIs(wCtx, remote)
			if !ok || peerName == "" {
				peerName = "?"
			}
			l.logf("Tailscale 节点：%s（%s）连入", peerName, remote)
		}(addr)
	}
	return conn, nil
}
