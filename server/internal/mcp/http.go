package mcp

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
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
	// tokenDirPerm 创建 run 目录使用的默认权限。
	tokenDirPerm os.FileMode = 0o755
	// MaxBodyBytes 单个 MCP HTTP 请求体大小上限（8 MiB）。
	MaxBodyBytes = 8 << 20
	// DefaultKeepAliveInterval SSE 流式响应发送保活注释的默认时间间隔（15 秒）。
	DefaultKeepAliveInterval = 15 * time.Second
	// sseKeepAliveFrame SSE 保活注释帧文本。
	sseKeepAliveFrame = ": keep-alive\n\n"
	// httpReadHeaderTimeout HTTP 服务端读取请求头超时，防慢速请求攻击。
	httpReadHeaderTimeout = 15 * time.Second
)

// HTTPRequestHandler 处理单条已通过鉴权的 MCP JSON-RPC 请求。
// 返回 nil 或空字节表示目标 Bot 不存在（非 SSE 路径返回 404）。
type HTTPRequestHandler func(ctx context.Context, botID, sessionKey string, body []byte) []byte

// MCPHTTPAccess 描述本机共享 Streamable HTTP MCP 入口。
type MCPHTTPAccess struct {
	Port  int
	Token string
}

// URL 返回指定 Bot 的本机 MCP HTTP 地址。
func (a MCPHTTPAccess) URL(botID string) string {
	return fmt.Sprintf("http://%s:%d%s%s", HTTPLoopbackHost, a.Port, HTTPPathPrefix, botID)
}

// Authorization 返回 HTTP Authorization 请求头值。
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
	if err := os.MkdirAll(runDir, tokenDirPerm); err != nil {
		return "", fmt.Errorf("创建运行时目录失败：%w", err)
	}
	tmp, err := os.CreateTemp(runDir, ".mcp-token-*")
	if err != nil {
		return "", fmt.Errorf("创建临时令牌文件失败：%w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(TokenFilePerm); err != nil {
		_ = tmp.Close()
		return "", err
	}
	if _, err := tmp.WriteString(token); err != nil {
		_ = tmp.Close()
		return "", err
	}
	if err := tmp.Close(); err != nil {
		return "", err
	}
	if err := os.Rename(tmpPath, tokenPath); err != nil {
		return "", err
	}
	if err := os.Chmod(tokenPath, TokenFilePerm); err != nil {
		return "", err
	}
	cleanup = false
	return token, nil
}

// HTTPHandler 实现 LuluBot 本机 Streamable HTTP MCP 入口（POST /mcp/<botId>）：
// 严格拒绝带 Origin 的浏览器请求，校验 Bearer 令牌，支持 tools/call 的 SSE 流式响应与 15s 保活。
type HTTPHandler struct {
	token             string
	handle            HTTPRequestHandler
	keepAliveInterval time.Duration
}

// HTTPHandlerOption 配置 HTTPHandler 的可选项。
type HTTPHandlerOption func(*HTTPHandler)

// WithKeepAliveInterval 自定义 SSE 保活注释发送间隔（主要用于单元测试加速验证）。
func WithKeepAliveInterval(d time.Duration) HTTPHandlerOption {
	return func(h *HTTPHandler) {
		if d > 0 {
			h.keepAliveInterval = d
		}
	}
}

// NewHTTPHandler 构造本机 MCP Streamable HTTP 处理器。
func NewHTTPHandler(token string, handle HTTPRequestHandler, opts ...HTTPHandlerOption) *HTTPHandler {
	h := &HTTPHandler{
		token:             token,
		handle:            handle,
		keepAliveInterval: DefaultKeepAliveInterval,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(h)
		}
	}
	return h
}

// ServeHTTP 处理单条 HTTP 请求。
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

	body, err := io.ReadAll(io.LimitReader(r.Body, MaxBodyBytes+1))
	if err != nil {
		writeEmptyStatus(w, http.StatusBadRequest)
		return
	}
	if len(body) > MaxBodyBytes {
		writeEmptyStatus(w, http.StatusRequestEntityTooLarge)
		return
	}

	var envelope struct {
		ID     json.RawMessage `json:"id"`
		Method any             `json:"method"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		writeEmptyStatus(w, http.StatusAccepted)
		return
	}
	method, hasMethod := envelope.Method.(string)
	// 通知（无 id）或客户端响应只需返回 202 Accepted。
	if !hasMethod || method == "" || isAbsentID(envelope.ID) {
		writeEmptyStatus(w, http.StatusAccepted)
		return
	}

	sessionKey := r.Header.Get(SessionHeaderName)
	streams := method == MethodToolsCall && acceptsEventStream(r.Header.Values("Accept"))
	if streams {
		h.serveSSE(w, r, botID, sessionKey, body)
		return
	}

	var resp []byte
	if h.handle != nil {
		resp = h.handle(r.Context(), botID, sessionKey, body)
	}
	if len(resp) == 0 {
		writeEmptyStatus(w, http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", strconv.Itoa(len(resp)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(resp)
}

func (h *HTTPHandler) serveSSE(w http.ResponseWriter, r *http.Request, botID, sessionKey string, body []byte) {
	flusher, _ := w.(http.Flusher)
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	if flusher != nil {
		flusher.Flush()
	}

	resultCh := make(chan []byte, 1)
	go func() {
		var resp []byte
		if h.handle != nil {
			resp = h.handle(r.Context(), botID, sessionKey, body)
		}
		resultCh <- resp
	}()

	ticker := time.NewTicker(h.keepAliveInterval)
	defer ticker.Stop()

	for {
		select {
		case resp := <-resultCh:
			if len(resp) > 0 {
				_, _ = fmt.Fprintf(w, "event: message\ndata: %s\n\n", string(resp))
				if flusher != nil {
					flusher.Flush()
				}
			}
			return
		case <-ticker.C:
			_, _ = io.WriteString(w, sseKeepAliveFrame)
			if flusher != nil {
				flusher.Flush()
			}
		case <-r.Context().Done():
			return
		}
	}
}

func acceptsEventStream(values []string) bool {
	for _, v := range values {
		if strings.Contains(strings.ToLower(v), "text/event-stream") {
			return true
		}
	}
	return false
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
func StartHTTPServer(port int, token string, handle HTTPRequestHandler, opts ...HTTPHandlerOption) (*HTTPServer, error) {
	addr := net.JoinHostPort(HTTPLoopbackHost, strconv.Itoa(port))
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("监听本机 MCP HTTP 端口 %s 失败：%w", addr, err)
	}
	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return nil, errors.New("无法解析本机 MCP HTTP 监听端口")
	}
	handler := NewHTTPHandler(token, handle, opts...)
	srv := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: httpReadHeaderTimeout,
	}
	hs := &HTTPServer{
		listener: ln,
		server:   srv,
		port:     tcpAddr.Port,
		token:    token,
	}
	go func() {
		_ = srv.Serve(ln)
	}()
	return hs, nil
}

// Port 返回实际监听的本机端口号。
func (s *HTTPServer) Port() int {
	return s.port
}

// Token 返回本服务校验使用的访问令牌。
func (s *HTTPServer) Token() string {
	return s.token
}

// Authorization 返回客户端应携带的 Authorization 请求头值。
func (s *HTTPServer) Authorization() string {
	return "Bearer " + s.token
}

// URL 返回指定 Bot ID 对应的本机 MCP HTTP 端点地址。
func (s *HTTPServer) URL(botID string) string {
	return fmt.Sprintf("http://%s:%d%s%s", HTTPLoopbackHost, s.port, HTTPPathPrefix, botID)
}

// Close 优雅关闭本机 MCP HTTP 服务。
func (s *HTTPServer) Close(ctx context.Context) error {
	return s.server.Shutdown(ctx)
}
