package transport

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/artifact"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 服务端传输层权限、超时与停机常量。
const (
	// socketPerm Unix Domain Socket 文件权限（仅当前用户可连接）。
	socketPerm os.FileMode = 0o600
	// lockPerm 单实例锁文件权限（仅当前用户可读写）。
	lockPerm os.FileMode = 0o600
	// runDirPerm run 目录创建权限。
	runDirPerm os.FileMode = 0o755
	// probeDialTimeout 探测已有实例是否存活的连接超时。
	probeDialTimeout = 300 * time.Millisecond
	// httpShutdownTimeout HTTP/WebSocket 服务优雅停机等待上限。
	httpShutdownTimeout = 2 * time.Second
	// httpReadHeaderTimeout HTTP 服务端读取请求头的超时上限（防止慢连接占用连接槽）。
	httpReadHeaderTimeout = 10 * time.Second
	// headerUpgradeWebSocket WebSocket 协议升级头值。
	headerUpgradeWebSocket = "websocket"
	// errMsgNotHandshaked 远程客户端未先握手时的标准错误描述。
	errMsgNotHandshaked = "未握手"
	// errMsgInvalidToken 远程客户端鉴权令牌不匹配时的错误描述。
	errMsgInvalidToken = "访问令牌无效"
)

// ErrAlreadyRunning 相同 Unix Socket 路径上已有存活服务端实例。
var ErrAlreadyRunning = errors.New("已有 lulubot server 在运行")

// StopReason 标识服务端退出原因（仅退出服务端进程或彻底关停）。
type StopReason int

// 服务端退出原因常量。
const (
	// StopReasonNone 尚未触发停止。
	StopReasonNone StopReason = iota
	// StopReasonSignal 收到操作系统信号退出。
	StopReasonSignal
	// StopReasonStopServer 收到 stopServer RPC 仅退出服务端进程。
	StopReasonStopServer
	// StopReasonShutdown 收到 shutdown RPC 彻底关停。
	StopReasonShutdown
)

// RequestHandler 由业务引擎实现的请求处理与连接生命周期回调接口。
type RequestHandler interface {
	HandleHello(conn *Conn, frameID int, params protocol.HelloParams) protocol.EngineReply
	HandleRequest(conn *Conn, frame protocol.ClientFrame) (reply *protocol.EngineReply, stopReason StopReason)
	HandleDisconnect(connID uint64)
}

// ServerConfig 启动传输层服务端所需参数。
type ServerConfig struct {
	SocketPath        string
	ListenAddr        string
	Token             string
	Build             string
	ArtifactStore     *store.ArtifactStore
	ArchiveHandler    ArchiveHandler
	Handler           RequestHandler
	OnStop            func(reason StopReason)
	MCPPort           *int
	MCPRunDir         string
	MCPHandler        mcp.SessionResolver
	MCPHandlerOptions []mcp.HTTPHandlerOption
	MacInvokeTimeout  time.Duration
	Logf              func(format string, args ...any)
	// InstanceLock 调用方预获取的单实例锁文件；Start 成功后才由 Server 接管，失败时仍由调用方释放。
	InstanceLock *os.File
}

// Server 同时托管本机 Unix Domain Socket、可选远程 WebSocket + 制品 HTTP 与本机 MCP HTTP 服务。
type Server struct {
	cfg             ServerConfig
	lockFile        *os.File
	unixLn          net.Listener
	httpLn          net.Listener
	httpServer      *http.Server
	httpHandlerOnce sync.Once
	httpHandler     http.Handler
	nextConnID      atomic.Uint64

	mu              sync.Mutex
	conns           map[uint64]*Conn
	handshaked      map[uint64]protocol.ClientKind
	macProviders    []uint64
	pendingMacCalls map[string]*pendingMacCall
	mcpServer       *mcp.HTTPServer
	onStopOnce      sync.Once
	stopOnce        sync.Once
	doneCh          chan struct{}
	stopReason      StopReason
}

// NewServer 创建传输层 Server。
func NewServer(cfg ServerConfig) *Server {
	return &Server{
		cfg:             cfg,
		conns:           make(map[uint64]*Conn),
		handshaked:      make(map[uint64]protocol.ClientKind),
		pendingMacCalls: make(map[string]*pendingMacCall),
		doneCh:          make(chan struct{}),
	}
}

// Start 抢占单实例锁并启动 Unix Socket 及可选远程 WebSocket/HTTP 监听。
// AcquireInstanceLock 获取指定 socket 对应的 server 单实例进程锁（须在打开 SQLite 存储前调用）。
func AcquireInstanceLock(socketPath string) (*os.File, error) {
	if strings.TrimSpace(socketPath) == "" {
		return nil, fmt.Errorf("SocketPath 不能为空")
	}
	if err := os.MkdirAll(filepath.Dir(socketPath), runDirPerm); err != nil {
		return nil, err
	}
	lockFile, err := os.OpenFile(socketPath+".lock", os.O_CREATE|os.O_RDWR, lockPerm)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = lockFile.Close()
		return nil, fmt.Errorf("%w：%s", ErrAlreadyRunning, socketPath)
	}
	return lockFile, nil
}

func (s *Server) Start() error {
	if s.cfg.SocketPath == "" {
		return fmt.Errorf("SocketPath 不能为空")
	}
	if err := os.MkdirAll(filepath.Dir(s.cfg.SocketPath), runDirPerm); err != nil {
		return err
	}
	preLock := s.cfg.InstanceLock
	var ownedLock *os.File
	if preLock == nil {
		if isUnixServing(s.cfg.SocketPath) {
			return fmt.Errorf("%w：%s", ErrAlreadyRunning, s.cfg.SocketPath)
		}
		lockFile, err := AcquireInstanceLock(s.cfg.SocketPath)
		if err != nil {
			return err
		}
		ownedLock = lockFile
	}
	releaseOwned := func() {
		if ownedLock != nil {
			releaseLockFile(ownedLock)
			ownedLock = nil
		}
	}

	_ = os.Remove(s.cfg.SocketPath)
	unixLn, err := net.Listen("unix", s.cfg.SocketPath)
	if err != nil {
		releaseOwned()
		return err
	}
	if err := os.Chmod(s.cfg.SocketPath, socketPerm); err != nil {
		_ = unixLn.Close()
		releaseOwned()
		return err
	}
	s.unixLn = unixLn

	if s.cfg.ListenAddr != "" {
		httpLn, err := net.Listen("tcp", s.cfg.ListenAddr)
		if err != nil {
			_ = unixLn.Close()
			_ = os.Remove(s.cfg.SocketPath)
			releaseOwned()
			return err
		}
		s.httpLn = httpLn
		s.httpServer = &http.Server{
			Handler:           s.HTTPHandler(),
			ReadHeaderTimeout: httpReadHeaderTimeout,
		}
		go func() {
			_ = s.httpServer.Serve(httpLn)
		}()
	}

	if s.cfg.MCPPort != nil && *s.cfg.MCPPort >= 0 && s.cfg.MCPHandler != nil {
		if _, err := s.StartMCPListener(*s.cfg.MCPPort, s.cfg.MCPRunDir, s.cfg.MCPHandler, s.cfg.MCPHandlerOptions...); err != nil {
			if s.httpServer != nil {
				ctx, cancel := context.WithTimeout(context.Background(), httpShutdownTimeout)
				_ = s.httpServer.Shutdown(ctx)
				cancel()
			}
			_ = unixLn.Close()
			_ = os.Remove(s.cfg.SocketPath)
			releaseOwned()
			return err
		}
	}

	if preLock != nil {
		s.lockFile = preLock
	} else {
		s.lockFile = ownedLock
	}
	s.cfg.InstanceLock = nil
	go s.acceptUnixLoop()
	return nil
}

// Done 返回服务端退出信号通道（stopServer/shutdown/Close 触发后关闭）。
func (s *Server) Done() <-chan struct{} {
	return s.doneCh
}

// StopReason 返回触发服务端退出的原因。
func (s *Server) StopReason() StopReason {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.stopReason
}

// WebSocketAddr 返回实际绑定的远程/回环 TCP 地址（如 127.0.0.1:7788），未开启 HTTP 监听时为空。
func (s *Server) WebSocketAddr() string {
	s.mu.Lock()
	ln := s.httpLn
	s.mu.Unlock()
	if ln == nil {
		return ""
	}
	return ln.Addr().String()
}

// StartHTTPListener 在尚未通过 --listen 绑定 HTTP 监听时，额外启动 HTTP/WebSocket 监听。
func (s *Server) StartHTTPListener(addr string) (string, error) {
	return s.startTCPListener(addr, s.HTTPHandler())
}

// StartArtifactHTTPListener 启动仅挂载制品 /artifacts/ 服务的本机回环 HTTP 监听（不暴露 /v1 WebSocket RPC）。
func (s *Server) StartArtifactHTTPListener(addr string) (string, error) {
	return s.startTCPListener(addr, artifact.NewHandler(s.cfg.ArtifactStore))
}

func (s *Server) startTCPListener(addr string, handler http.Handler) (string, error) {
	if strings.TrimSpace(addr) == "" {
		return "", fmt.Errorf("监听地址不能为空")
	}
	s.mu.Lock()
	if s.httpLn != nil {
		existing := s.httpLn.Addr().String()
		s.mu.Unlock()
		return existing, nil
	}
	s.mu.Unlock()

	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return "", err
	}
	hs := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: httpReadHeaderTimeout,
	}

	s.mu.Lock()
	if s.httpLn != nil {
		existing := s.httpLn.Addr().String()
		s.mu.Unlock()
		_ = ln.Close()
		return existing, nil
	}
	s.httpLn = ln
	s.httpServer = hs
	s.mu.Unlock()

	go func() {
		_ = hs.Serve(ln)
	}()
	return ln.Addr().String(), nil
}

// Close 优雅关闭所有监听与活跃连接，移除 socket 文件并释放单实例锁。
func (s *Server) Close() {
	s.stopWithReason(StopReasonSignal)
}

func (s *Server) runOnStopOnce(reason StopReason) {
	if s.cfg.OnStop == nil {
		return
	}
	s.onStopOnce.Do(func() {
		s.cfg.OnStop(reason)
	})
}

func (s *Server) stopWithReason(reason StopReason) {
	s.stopOnce.Do(func() {
		s.mu.Lock()
		s.stopReason = reason
		httpSrv := s.httpServer
		failedCalls := s.failAllPendingMacCallsLocked()
		s.mu.Unlock()

		notifyMacCallsError(failedCalls, ErrMacProviderDisconnected)
		// 1. 先停接入层监听，不再接受新连接
		s.closeMCPListener()
		if s.unixLn != nil {
			_ = s.unixLn.Close()
		}
		if httpSrv != nil {
			ctx, cancel := context.WithTimeout(context.Background(), httpShutdownTimeout)
			_ = httpSrv.Shutdown(ctx)
			cancel()
		}

		// 2. 在仍持有单实例锁且尚未断开现有客户端时完成引擎停机，避免新实例抢锁后与旧实例产生双写/误杀 herdr-core 竞态
		s.runOnStopOnce(reason)

		// 3. 移除 socket 文件并释放单实例锁
		if s.cfg.SocketPath != "" {
			_ = os.Remove(s.cfg.SocketPath)
		}
		s.releaseLock()

		// 4. 最后断开所有活跃客户端：客户端观察到 EOF 并拉起新实例时，锁与旧引擎资源均已完全释放
		s.mu.Lock()
		active := make([]*Conn, 0, len(s.conns))
		for _, c := range s.conns {
			active = append(active, c)
		}
		s.mu.Unlock()
		for _, c := range active {
			c.Close()
		}
		close(s.doneCh)
	})
}

func releaseLockFile(f *os.File) {
	if f != nil {
		_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		_ = f.Close()
	}
}

func (s *Server) releaseLock() {
	if s.lockFile != nil {
		releaseLockFile(s.lockFile)
		s.lockFile = nil
	}
}

func (s *Server) acceptUnixLoop() {
	for {
		nc, err := s.unixLn.Accept()
		if err != nil {
			return
		}
		go s.serveUnixConn(nc)
	}
}

func (s *Server) serveUnixConn(nc net.Conn) {
	id := s.nextConnID.Add(1)
	conn := newUnixConn(id, nc)
	s.registerConn(conn)
	defer s.unregisterConn(conn)

	reader := bufio.NewReaderSize(nc, unixReaderBufferSize)
	for {
		raw, err := readNDJSONFrame(reader, protocol.MaxFrameSize)
		if err != nil {
			return
		}
		if shouldClose := s.dispatchRawFrame(conn, raw); shouldClose {
			return
		}
	}
}

// HTTPHandler 返回复用的主 HTTP 处理器，同时支持 WebSocket /v1 升级与制品 /artifacts/ 服务
// （供 --listen TCP 监听与内嵌 tsnet :443 TLS 监听直接复用）。
func (s *Server) HTTPHandler() http.Handler {
	s.httpHandlerOnce.Do(func() {
		s.httpHandler = s.buildHTTPHandler()
	})
	return s.httpHandler
}

func (s *Server) buildHTTPHandler() http.Handler {
	artifactHandler := artifact.NewHandler(s.cfg.ArtifactStore)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rawPath := r.URL.Path
		if rawPath == protocol.WebSocketPath && strings.EqualFold(r.Header.Get("Upgrade"), headerUpgradeWebSocket) {
			// 原生 Mac/iOS/CLI 客户端不发送浏览器 Origin；携带 Origin 一律视为跨站网页请求并拒绝。
			if origin := strings.TrimSpace(r.Header.Get("Origin")); origin != "" {
				s.logf("远程 WebSocket 拒绝浏览器跨来源连接（Origin=%s），来自 %s", origin, r.RemoteAddr)
				http.Error(w, "forbidden origin", http.StatusForbidden)
				return
			}
			ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
				InsecureSkipVerify: true,
				CompressionMode:    websocket.CompressionNoContextTakeover,
			})
			if err != nil {
				return
			}
			ws.SetReadLimit(protocol.MaxFrameSize)
			s.serveWebSocketConn(r.Context(), ws, r.RemoteAddr)
			return
		}
		if strings.HasPrefix(rawPath, ArchiveBotsAPIPrefix) {
			s.serveArchiveHTTP(w, r)
			return
		}
		artifactHandler.ServeHTTP(w, r)
	})
}

func (s *Server) serveWebSocketConn(ctx context.Context, ws *websocket.Conn, peer string) {
	id := s.nextConnID.Add(1)
	conn := newWebSocketConn(id, ws, peer, func(payloadBytes int, err error) {
		s.logf("远程客户端写入失败：%s（%d 字节）：%v", peer, payloadBytes, err)
	})
	s.registerConn(conn)
	defer s.unregisterConn(conn)

	for {
		msgType, raw, err := ws.Read(ctx)
		if err != nil {
			return
		}
		if msgType != websocket.MessageText && msgType != websocket.MessageBinary {
			continue
		}
		if shouldClose := s.dispatchRawFrame(conn, raw); shouldClose {
			return
		}
	}
}

func (s *Server) registerConn(conn *Conn) {
	s.mu.Lock()
	s.conns[conn.ID()] = conn
	s.mu.Unlock()
}

func (s *Server) unregisterConn(conn *Conn) {
	s.mu.Lock()
	kind, wasHandshaked := s.handshaked[conn.ID()]
	delete(s.conns, conn.ID())
	delete(s.handshaked, conn.ID())
	s.removeMacProviderLocked(conn.ID())
	failedCalls := s.failMacCallsForProviderLocked(conn.ID())
	s.mu.Unlock()

	if conn.IsRemote() && wasHandshaked {
		s.logf("远程客户端断开：%s，来自 %s", kind, conn.Peer())
	}
	notifyMacCallsError(failedCalls, ErrMacProviderDisconnected)
	conn.Close()
	if s.cfg.Handler != nil {
		s.cfg.Handler.HandleDisconnect(conn.ID())
	}
}

func (s *Server) logf(format string, args ...any) {
	if s.cfg.Logf != nil {
		s.cfg.Logf(format, args...)
	}
}

func (s *Server) isHandshaked(connID uint64) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, ok := s.handshaked[connID]
	return ok
}

func (s *Server) markHandshaked(connID uint64, kind protocol.ClientKind) {
	s.mu.Lock()
	s.handshaked[connID] = kind
	if kind == protocol.ClientKindApp {
		s.registerMacProviderLocked(connID)
	}
	s.mu.Unlock()
}

// dispatchRawFrame 解析单帧并处理远程握手鉴权拦截与业务路由；返回 true 表示需立即关闭连接。
func (s *Server) dispatchRawFrame(conn *Conn, raw []byte) bool {
	var frame protocol.ClientFrame
	if err := json.Unmarshal(raw, &frame); err != nil || frame.Method == "" {
		if conn.IsRemote() {
			s.logf("远程客户端帧无法识别（可能为旧版协议），已断开，来自 %s", conn.Peer())
		}
		return conn.IsRemote()
	}

	if frame.Method == protocol.MethodHello {
		return s.handleHelloFrame(conn, frame)
	}

	// 远程连接在完成 hello 握手前发送任何其它方法请求，立即返回 unauthenticated 并断开连接
	if conn.IsRemote() && !s.isHandshaked(conn.ID()) {
		s.logf("远程客户端未握手即发送 %s，已断开，来自 %s", frame.Method, conn.Peer())
		reply := protocol.ErrorReply(protocol.ErrCodeUnauthenticated, errMsgNotHandshaked)
		_ = conn.SendFrameSync(protocol.NewReplyFrame(frame.ID, reply))
		return true
	}

	// macResult 同步唤醒等待中的反向 invoke 调用，避免阻塞在读循环外
	if frame.Method == protocol.MethodMacResult {
		var resp protocol.SystemActionResponse
		if err := frame.DecodeParams(&resp); err != nil || resp.ID == "" {
			reply := protocol.ErrorReply(protocol.ErrCodeInvalidParams, "macResult 参数不合法")
			conn.SendFrame(protocol.NewReplyFrame(frame.ID, reply))
			return false
		}
		s.CompleteMacCall(resp)
		conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.OKReply()))
		return false
	}

	if s.cfg.Handler == nil {
		conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.OKReply()))
		return false
	}

	// snapshot / resume 同步执行，保证事件订阅与首帧应答顺序不漏不乱
	if frame.Method == protocol.MethodSnapshot || frame.Method == protocol.MethodResume {
		s.runHandlerFrame(conn, frame)
		return false
	}

	// 其余方法异步派发，避免长耗时或反向 invoke RPC 阻塞同一连接的读循环导致死锁
	go s.runHandlerFrame(conn, frame)
	return false
}

func (s *Server) runHandlerFrame(conn *Conn, frame protocol.ClientFrame) {
	reply, stopReason := s.cfg.Handler.HandleRequest(conn, frame)
	if reply != nil {
		if stopReason != StopReasonNone {
			// shutdown 须在返回 .ok 之前完成引擎与 herdr-core 停机，确保调用方收到应答即可安全退出
			if stopReason == StopReasonShutdown {
				s.runOnStopOnce(stopReason)
			}
			_ = conn.SendFrameSync(protocol.NewReplyFrame(frame.ID, *reply))
			go s.stopWithReason(stopReason)
			return
		}
		conn.SendFrame(protocol.NewReplyFrame(frame.ID, *reply))
	} else if stopReason != StopReasonNone {
		go s.stopWithReason(stopReason)
	}
}

func (s *Server) handleHelloFrame(conn *Conn, frame protocol.ClientFrame) bool {
	var params protocol.HelloParams
	if err := frame.DecodeParams(&params); err != nil {
		if conn.IsRemote() {
			s.logf("远程客户端握手被拒，来自 %s：hello 参数不合法：%v", conn.Peer(), err)
		}
		reply := protocol.ErrorReply(protocol.ErrCodeInvalidParams, fmt.Sprintf("hello 参数不合法：%v", err))
		_ = conn.SendFrameSync(protocol.NewReplyFrame(frame.ID, reply))
		return conn.IsRemote()
	}

	clientLabel := string(params.Client)
	if clientLabel == "" {
		clientLabel = "unknown"
	}

	// 1. 协议版本校验
	if params.ProtocolVersion != protocol.Version {
		hint := "请升级服务端"
		if params.ProtocolVersion < protocol.Version {
			hint = "请升级客户端"
		}
		msg := fmt.Sprintf("协议版本不一致：server %d，客户端 %d，%s", protocol.Version, params.ProtocolVersion, hint)
		if conn.IsRemote() {
			s.logf("远程客户端握手被拒：%s，构建 %s，来自 %s：%s", clientLabel, params.Build, conn.Peer(), msg)
		}
		reply := protocol.ErrorReply(protocol.ErrCodeProtocolMismatch, msg)
		_ = conn.SendFrameSync(protocol.NewReplyFrame(frame.ID, reply))
		return conn.IsRemote()
	}

	// 2. 可选令牌校验（配置了 token 时远程必须匹配；本机显式传了 token 也须匹配）
	if s.cfg.Token != "" {
		if conn.IsRemote() {
			if params.Token == nil || subtle.ConstantTimeCompare([]byte(*params.Token), []byte(s.cfg.Token)) != 1 {
				s.logf("远程客户端握手被拒：%s，构建 %s，来自 %s：%s", clientLabel, params.Build, conn.Peer(), errMsgInvalidToken)
				reply := protocol.ErrorReply(protocol.ErrCodeUnauthorized, errMsgInvalidToken)
				_ = conn.SendFrameSync(protocol.NewReplyFrame(frame.ID, reply))
				return true
			}
		} else if params.Token != nil && subtle.ConstantTimeCompare([]byte(*params.Token), []byte(s.cfg.Token)) != 1 {
			reply := protocol.ErrorReply(protocol.ErrCodeUnauthorized, errMsgInvalidToken)
			_ = conn.SendFrameSync(protocol.NewReplyFrame(frame.ID, reply))
			return false
		}
	}

	if !params.Client.IsValid() {
		params.Client = protocol.ClientKindTool
	}
	s.markHandshaked(conn.ID(), params.Client)

	var reply protocol.EngineReply
	if s.cfg.Handler != nil {
		reply = s.cfg.Handler.HandleHello(conn, frame.ID, params)
	} else {
		reply = protocol.HelloReply(protocol.Version, s.cfg.Build)
	}
	if conn.IsRemote() {
		if reply.Error != nil {
			s.logf("远程客户端握手被拒：%s，构建 %s，来自 %s：%s", params.Client, params.Build, conn.Peer(), reply.Error.Message)
		} else {
			s.logf("远程客户端已连接：%s，构建 %s，来自 %s", params.Client, params.Build, conn.Peer())
		}
	}
	conn.SendFrame(protocol.NewReplyFrame(frame.ID, reply))
	return false
}

func isUnixServing(socketPath string) bool {
	nc, err := net.DialTimeout("unix", socketPath, probeDialTimeout)
	if err != nil {
		return false
	}
	_ = nc.Close()
	return true
}
