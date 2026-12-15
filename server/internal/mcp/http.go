package mcp

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/util"
)

// 本机 MCP Streamable HTTP 服务与令牌持久化常量。
const (
	// DefaultHTTPPort 本机 MCP Streamable HTTP 默认监听端口（远程访问端口 7788 的下一个）。
	DefaultHTTPPort = 7789
	// HTTPLoopbackHost 本机 MCP HTTP 严格绑定的回环地址，禁止暴露到非本机网卡。
	HTTPLoopbackHost = "127.0.0.1"
	// HTTPPathPrefix MCP HTTP 路由路径前缀，后接 Bot ID。
	HTTPPathPrefix = "/mcp/"
	// SessionHeaderName 传递会话终端名的自定义 HTTP 请求头名。
	SessionHeaderName = "X-LuluBot-Session"
	// TokenFileName 持久化访问令牌的文件名（存于 $LULUBOT_HOME/run/ 下）。
	TokenFileName = "mcp-token"
	// TokenByteCount 生成随机访问令牌使用的熵字节数（32 字节 = 64 位十六进制）。
	TokenByteCount = 32
	// TokenFilePerm 令牌文件权限（仅当前用户可读写）。
	TokenFilePerm os.FileMode = 0o600
	// MaxBodyBytes 单个 MCP HTTP 请求体大小上限（8 MiB）。
	MaxBodyBytes = 8 << 20
	// DefaultKeepAliveInterval SSE 流式响应发送保活注释的默认时间间隔（15 秒）。
	DefaultKeepAliveInterval = 15 * time.Second
	// httpReadHeaderTimeout HTTP 服务端读取请求头超时，防慢速请求攻击。
	httpReadHeaderTimeout = 10 * time.Second
	// defaultStreamableAccept 为省略 Accept 头的简易客户端补全标准 Streamable HTTP 协商头。
	defaultStreamableAccept = "application/json, text/event-stream"
)

// MCPHTTPAccess 描述本机托管的 Streamable HTTP MCP 监听地址与鉴权令牌，供 workspace 注入与引擎读写共用。
type MCPHTTPAccess struct {
	Port  int
	Token string
}

// URL 返回指定 Bot 的本机 MCP HTTP 入口地址。
func (a MCPHTTPAccess) URL(botID string) string {
	return fmt.Sprintf("http://%s:%d%s%s", HTTPLoopbackHost, a.Port, HTTPPathPrefix, botID)
}

// Authorization 返回 HTTP Authorization Bearer 请求头值。
func (a MCPHTTPAccess) Authorization() string {
	return "Bearer " + a.Token
}

// LoadOrCreateToken 读取 runDir/mcp-token 中的访问令牌；不存在或为空时生成并按 0600 原子持久化。
func LoadOrCreateToken(runDir string) (string, error) {
	tokenPath := filepath.Join(runDir, TokenFileName)
	if data, err := os.ReadFile(tokenPath); err == nil {
		if existing := strings.TrimSpace(string(data)); existing != "" {
			return existing, nil
		}
	}
	var raw [TokenByteCount]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("生成 MCP 访问令牌失败：%w", err)
	}
	token := hex.EncodeToString(raw[:])
	if err := util.WriteFileAtomic(tokenPath, []byte(token), TokenFilePerm); err != nil {
		return "", fmt.Errorf("写入 MCP 访问令牌失败：%w", err)
	}
	return token, nil
}

// resolvedServerCtxKey 在 HTTP 请求上下文中传递预解析的 *sdkmcp.Server，避免重复查询引擎状态。
type resolvedServerCtxKey struct{}

// HTTPHandler 实现 LuluBot 本机 Streamable HTTP MCP 入口（POST /mcp/<botId>）：
// 严格拒绝带 Origin 的浏览器请求，校验 Bearer 令牌，底层由官方 modelcontextprotocol/go-sdk StreamableHTTPHandler 处理协议与 SSE 保活。
type HTTPHandler struct {
	token             string
	resolve           SessionResolver
	keepAliveInterval time.Duration
	streamable        *sdkmcp.StreamableHTTPHandler
}

// HTTPHandlerOption 配置 HTTPHandler 的可选项（测试中可缩短保活间隔）。
type HTTPHandlerOption func(*HTTPHandler)

// WithKeepAliveInterval 覆盖 SSE 保活注释发送间隔。
func WithKeepAliveInterval(d time.Duration) HTTPHandlerOption {
	return func(h *HTTPHandler) {
		if d > 0 {
			h.keepAliveInterval = d
		}
	}
}

// NewHTTPHandler 构造本机 MCP Streamable HTTP 处理器。
func NewHTTPHandler(token string, resolve SessionResolver, opts ...HTTPHandlerOption) *HTTPHandler {
	h := &HTTPHandler{
		token:             token,
		resolve:           resolve,
		keepAliveInterval: DefaultKeepAliveInterval,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(h)
		}
	}
	h.streamable = sdkmcp.NewStreamableHTTPHandler(
		func(r *http.Request) *sdkmcp.Server {
			srv, _ := r.Context().Value(resolvedServerCtxKey{}).(*sdkmcp.Server)
			return srv
		},
		&sdkmcp.StreamableHTTPOptions{
			Stateless:           true,
			MaxRequestBodyBytes: MaxBodyBytes,
			StreamKeepAlive:     h.keepAliveInterval,
		},
	)
	return h
}

// ServeHTTP 执行路径/Origin/Bearer/POST 安全校验并动态解析目标 Bot 的 MCP Server，再委托官方 StreamableHTTPHandler 处理。
func (h *HTTPHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	if !strings.HasPrefix(path, HTTPPathPrefix) {
		writeEmptyStatus(w, http.StatusNotFound)
		return
	}
	botID := strings.TrimPrefix(path, HTTPPathPrefix)
	if botID == "" || strings.Contains(botID, "/") {
		writeEmptyStatus(w, http.StatusNotFound)
		return
	}

	// 拒绝浏览器跨源发起的请求（带有任意 Origin 头即 403）。
	if len(r.Header.Values("Origin")) > 0 {
		writeEmptyStatus(w, http.StatusForbidden)
		return
	}

	// 严格校验 Bearer 令牌。
	expectedAuth := "Bearer " + h.token
	actualAuth := r.Header.Get("Authorization")
	if subtle.ConstantTimeCompare([]byte(actualAuth), []byte(expectedAuth)) != 1 {
		writeEmptyStatus(w, http.StatusUnauthorized)
		return
	}

	// 仅支持 POST，不提供 server 主动推送 GET 流或会话删除。
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeEmptyStatus(w, http.StatusMethodNotAllowed)
		return
	}

	sessionKey := r.Header.Get(SessionHeaderName)
	var spec *ServerSpec
	if h.resolve != nil {
		spec = h.resolve(r.Context(), botID, sessionKey)
	}
	if spec == nil {
		writeEmptyStatus(w, http.StatusNotFound)
		return
	}

	req := r.Clone(context.WithValue(r.Context(), resolvedServerCtxKey{}, NewSDKServer(*spec)))
	// 兼容未显式设置完整 Accept 头的本机轻量调用方（官方 SDK 按规范要求同时声明 json 与 event-stream）。
	if !acceptsBothStreamableTypes(req.Header.Values("Accept")) {
		req.Header.Set("Accept", defaultStreamableAccept)
	}
	if strings.TrimSpace(req.Header.Get("Content-Type")) == "" {
		req.Header.Set("Content-Type", "application/json")
	}

	h.streamable.ServeHTTP(w, req)
}

func acceptsBothStreamableTypes(values []string) bool {
	var hasJSON, hasSSE bool
	for _, v := range values {
		lower := strings.ToLower(v)
		if strings.Contains(lower, "application/json") {
			hasJSON = true
		}
		if strings.Contains(lower, "text/event-stream") {
			hasSSE = true
		}
	}
	return hasJSON && hasSSE
}

func writeEmptyStatus(w http.ResponseWriter, status int) {
	w.Header().Set("Content-Length", "0")
	w.WriteHeader(status)
}

// HTTPServer 托管仅监听 127.0.0.1 的本机 MCP Streamable HTTP 服务实例。
type HTTPServer struct {
	listener net.Listener
	server   *http.Server
	port     int
	token    string
}

// StartHTTPServer 仅绑定 127.0.0.1:<port> 启动本机 MCP HTTP 服务（port=0 时由系统分配空闲端口）。
func StartHTTPServer(port int, token string, resolve SessionResolver, opts ...HTTPHandlerOption) (*HTTPServer, error) {
	if strings.TrimSpace(token) == "" {
		return nil, fmt.Errorf("MCP HTTP 访问令牌不能为空")
	}
	addr := net.JoinHostPort(HTTPLoopbackHost, strconv.Itoa(port))
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("监听本机 MCP HTTP 地址 %s 失败：%w", addr, err)
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return nil, fmt.Errorf("无法解析本机 MCP HTTP 监听端口")
	}
	handler := NewHTTPHandler(token, resolve, opts...)
	srv := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: httpReadHeaderTimeout,
	}
	go func() {
		_ = srv.Serve(ln)
	}()
	return &HTTPServer{
		listener: ln,
		server:   srv,
		port:     tcpAddr.Port,
		token:    token,
	}, nil
}

// Port 返回实际绑定的监听端口。
func (s *HTTPServer) Port() int {
	return s.port
}

// Token 返回当前服务使用的 Bearer 令牌。
func (s *HTTPServer) Token() string {
	return s.token
}

// URL 返回指定 Bot 的本机 MCP HTTP 入口地址。
func (s *HTTPServer) URL(botID string) string {
	return fmt.Sprintf("http://%s:%d%s%s", HTTPLoopbackHost, s.port, HTTPPathPrefix, botID)
}

// Authorization 返回 HTTP Authorization 头值。
func (s *HTTPServer) Authorization() string {
	return "Bearer " + s.token
}

// Close 优雅停止本机 MCP HTTP 服务。
func (s *HTTPServer) Close(ctx context.Context) error {
	if s == nil || s.server == nil {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	return s.server.Shutdown(ctx)
}
