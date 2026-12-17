package mcp

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Stdio 代理与调用方进程链识别常量。
const (
	// MaxAncestorDepth 沿父进程链向上收集工作目录的最大层数（与 Swift BotIdentity 一致）。
	MaxAncestorDepth = 8
	// DefaultConnectTimeout Stdio 代理连接本机 server Unix Socket 的默认超时时间。
	DefaultConnectTimeout = 5 * time.Second
	// stdioClientBuild Stdio 工具客户端握手时上报的构建标识。
	stdioClientBuild = "lulubot-mcp"
	// stdioReaderBufferSize Stdio 与 Unix Socket 读缓冲初始大小（64 KiB）。
	stdioReaderBufferSize = 64 * 1024
)

// AncestorDirectories 沿父进程链向上最多收集 MaxAncestorDepth 层祖先进程的工作目录，
// 交给 server 匹配调用方 Bot 工作区（等价 Swift BotIdentity.ancestorDirectories）。
func AncestorDirectories() []string {
	dirs := make([]string, 0, MaxAncestorDepth)
	pid := os.Getppid()
	for i := 0; i < MaxAncestorDepth && pid > 1; i++ {
		if cwd := ancestorWorkingDirectory(pid); cwd != "" {
			dirs = append(dirs, cwd)
		}
		next := ancestorParentPID(pid)
		if next <= 1 || next == pid {
			break
		}
		pid = next
	}
	return dirs
}

// ServerClient 抽象 StdioBridge 与 lulubot-server 之间的 MCP 会话与调用 RPC 接口。
type ServerClient interface {
	MCPSession(ctx context.Context, botID string, cwds []string, sessionKey string) (*protocol.MCPSession, error)
	MCPCall(ctx context.Context, botID, sessionKey, tool, arguments string) (string, error)
}

// MCPSessionParams Protocol v10 mcpSession 请求参数（与 Swift EngineProtocol+Codable 一致）。
type MCPSessionParams struct {
	BotID      *string  `json:"botId,omitempty"`
	CWDs       []string `json:"cwds"`
	SessionKey *string  `json:"sessionKey,omitempty"`
}

// MCPCallParams Protocol v10 mcpCall 请求参数（与 Swift EngineProtocol+Codable 一致）。
type MCPCallParams struct {
	BotID      string  `json:"botId"`
	SessionKey *string `json:"sessionKey,omitempty"`
	Tool       string  `json:"tool"`
	Arguments  string  `json:"arguments"`
}

// SocketClient 通过本机 Unix Socket 使用 Protocol v10 NDJSON 帧与 lulubot-server 通信。
type SocketClient struct {
	mu         sync.Mutex
	conn       net.Conn
	reader     *bufio.Reader
	nextID     int
	socketPath string
	timeout    time.Duration
}

// DialSocketClient 连接本机 server.sock 并完成 Protocol v10 工具客户端（tool）握手。
func DialSocketClient(ctx context.Context, socketPath string, timeout time.Duration) (*SocketClient, error) {
	if timeout <= 0 {
		timeout = DefaultConnectTimeout
	}
	dialer := net.Dialer{Timeout: timeout}
	conn, err := dialer.DialContext(ctx, "unix", socketPath)
	if err != nil {
		return nil, fmt.Errorf("无法连接 lulubot-server：%w", err)
	}
	c := &SocketClient{
		conn:       conn,
		reader:     bufio.NewReaderSize(conn, stdioReaderBufferSize),
		nextID:     1,
		socketPath: socketPath,
		timeout:    timeout,
	}
	helloCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	reply, err := c.request(helloCtx, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           stdioClientBuild,
		Client:          protocol.ClientKindTool,
	})
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	if reply.Kind == protocol.ReplyKindFailure && reply.Error != nil {
		_ = conn.Close()
		return nil, reply.Error
	}
	return c, nil
}

// Close 关闭底层 Unix Socket 连接。
func (c *SocketClient) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn == nil {
		return nil
	}
	return c.conn.Close()
}

// MCPSession 向服务端请求识别当前调用方 Bot 并获取工具清单。
func (c *SocketClient) MCPSession(ctx context.Context, botID string, cwds []string, sessionKey string) (*protocol.MCPSession, error) {
	if cwds == nil {
		cwds = []string{}
	}
	params := MCPSessionParams{CWDs: cwds}
	if trimmed := strings.TrimSpace(botID); trimmed != "" {
		params.BotID = &trimmed
	}
	if trimmed := strings.TrimSpace(sessionKey); trimmed != "" {
		params.SessionKey = &trimmed
	}
	reply, err := c.request(ctx, protocol.MethodMCPSession, params)
	if err != nil {
		return nil, err
	}
	if reply.Kind == protocol.ReplyKindFailure && reply.Error != nil {
		return nil, reply.Error
	}
	if reply.Kind != protocol.ReplyKindMCPSession {
		return nil, nil
	}
	return reply.MCPSession, nil
}

// MCPCall 向服务端转发一次 MCP 工具执行请求。
// 每次调用优先使用独立短连接，避免 subagent_wait / blocking render 阻塞其他并发工具，
// 且 ctx 取消时可立即关闭连接以通知服务端中止执行。
func (c *SocketClient) MCPCall(ctx context.Context, botID, sessionKey, tool, arguments string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	params := MCPCallParams{
		BotID:     botID,
		Tool:      tool,
		Arguments: arguments,
	}
	if trimmed := strings.TrimSpace(sessionKey); trimmed != "" {
		params.SessionKey = &trimmed
	}
	var (
		reply protocol.EngineReply
		err   error
	)
	if c.socketPath != "" {
		callClient, dialErr := DialSocketClient(ctx, c.socketPath, c.timeout)
		if dialErr != nil {
			return "", dialErr
		}
		defer callClient.Close()
		reply, err = callClient.request(ctx, protocol.MethodMCPCall, params)
	} else {
		reply, err = c.request(ctx, protocol.MethodMCPCall, params)
	}
	if err != nil {
		return "", err
	}
	if reply.Kind == protocol.ReplyKindFailure && reply.Error != nil {
		return "", ToolError{Message: reply.Error.Message}
	}
	if reply.Kind == protocol.ReplyKindText && reply.Text != nil {
		return *reply.Text, nil
	}
	return "", nil
}

func (c *SocketClient) request(ctx context.Context, method string, params any) (protocol.EngineReply, error) {
	if err := ctx.Err(); err != nil {
		return protocol.EngineReply{}, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return protocol.EngineReply{}, err
	}

	if deadline, ok := ctx.Deadline(); ok {
		_ = c.conn.SetDeadline(deadline)
		defer func() { _ = c.conn.SetDeadline(time.Time{}) }()
	}
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			_ = c.conn.SetDeadline(time.Now())
		case <-done:
		}
	}()

	reqID := c.nextID
	c.nextID++
	frame, err := protocol.NewClientFrame(reqID, method, params)
	if err != nil {
		return protocol.EngineReply{}, err
	}
	encoded, err := json.Marshal(frame)
	if err != nil {
		return protocol.EngineReply{}, err
	}
	encoded = append(encoded, '\n')
	if _, err := c.conn.Write(encoded); err != nil {
		return protocol.EngineReply{}, err
	}

	// 读取服务端应答帧，跳过无关事件帧直到匹配 reqID。
	for {
		line, err := readLineUnbounded(c.reader)
		if err != nil {
			return protocol.EngineReply{}, err
		}
		trimmed := bytes.TrimSpace(line)
		if len(trimmed) == 0 {
			continue
		}
		inbound, err := protocol.DecodeServerFrame(trimmed)
		if err != nil {
			return protocol.EngineReply{}, err
		}
		if inbound.Frame == nil || inbound.Frame.Kind != protocol.ServerFrameReply {
			continue
		}
		if inbound.Frame.ReplyID != reqID {
			continue
		}
		if inbound.Frame.Reply == nil {
			return protocol.OKReply(), nil
		}
		return *inbound.Frame.Reply, nil
	}
}

// StdioBridgeConfig 配置 StdioBridge（供 lulubot mcp serve 使用，全部依赖可测试注入）。
type StdioBridgeConfig struct {
	Client       ServerClient
	BotID        string
	SessionKey   string
	CWDs         []string
	CWDResolver  func() []string
	In           io.Reader
	Out          io.Writer
	Err          io.Writer
	LookupEnv    func(string) string
}

// StdioBridge 最小 stdio MCP 代理：通过 ServerClient 识别调用方与工具清单，
// 逐行读取 stdin JSON-RPC 交给共用的 Protocol 处理并将响应逐行写回 stdout。
type StdioBridge struct {
	cfg StdioBridgeConfig
}

// NewStdioBridge 构造 StdioBridge 实例。
func NewStdioBridge(cfg StdioBridgeConfig) *StdioBridge {
	return &StdioBridge{cfg: cfg}
}

// Run 执行 stdio MCP 代理主循环直至输入 EOF 或 ctx 取消。
func (b *StdioBridge) Run(ctx context.Context) error {
	lookupEnv := b.cfg.LookupEnv
	if lookupEnv == nil {
		lookupEnv = os.Getenv
	}
	in := b.cfg.In
	if in == nil {
		in = os.Stdin
	}
	out := b.cfg.Out
	if out == nil {
		out = os.Stdout
	}
	errOut := b.cfg.Err
	if errOut == nil {
		errOut = os.Stderr
	}

	botID := strings.TrimSpace(b.cfg.BotID)
	if botID == "" {
		botID = strings.TrimSpace(lookupEnv(BotIDEnvName))
	}
	sessionKey := strings.TrimSpace(b.cfg.SessionKey)
	if sessionKey == "" {
		sessionKey = strings.TrimSpace(lookupEnv(SessionKeyEnvName))
	}
	cwds := b.cfg.CWDs
	if cwds == nil {
		if b.cfg.CWDResolver != nil {
			cwds = b.cfg.CWDResolver()
		} else if botID == "" {
			// 仅未显式提供 botID 时回溯父进程链，避免 macOS 上无谓派生 lsof/ps 子进程。
			cwds = AncestorDirectories()
		} else {
			cwds = []string{}
		}
	}

	spec := ServerSpec{
		Name:      ServerName,
		ToolsJSON: "[]",
		Call: func(_ context.Context, name, _ string) (string, error) {
			return "", ToolError{Message: fmt.Sprintf("未知工具：%s", name)}
		},
	}
	if b.cfg.Client != nil {
		sessionCtx, cancel := context.WithTimeout(ctx, DefaultConnectTimeout)
		session, err := b.cfg.Client.MCPSession(sessionCtx, botID, cwds, sessionKey)
		cancel()
		if err != nil {
			_, _ = fmt.Fprintf(errOut, "无法获取 MCP 会话：%v\n", err)
		}
		if session != nil {
			callerID := session.Caller.ID
			spec = ServerSpec{
				Name:         ServerName,
				Instructions: session.Instructions,
				ToolsJSON:    session.Tools,
				Call: func(callCtx context.Context, name, argumentsJSON string) (string, error) {
					return b.cfg.Client.MCPCall(callCtx, callerID, sessionKey, name, argumentsJSON)
				},
			}
		}
	}

	srv := NewSDKServer(spec)
	transport := &sdkmcp.IOTransport{
		Reader:        io.NopCloser(in),
		Writer:        nopWriteCloser{Writer: out},
		MaxLineLength: -1,
	}
	err := srv.Run(ctx, transport)
	if err != nil && (errors.Is(err, io.EOF) || errors.Is(err, sdkmcp.ErrConnectionClosed)) {
		return nil
	}
	return err
}

type nopWriteCloser struct {
	io.Writer
}

func (nopWriteCloser) Close() error { return nil }

// readLineUnbounded 从 bufio.Reader 读取完整一行（不受 bufio.Scanner 64KB 单行上限限制）。
func readLineUnbounded(r *bufio.Reader) ([]byte, error) {
	var buf []byte
	for {
		part, err := r.ReadSlice('\n')
		buf = append(buf, part...)
		if err == nil {
			return buf, nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) {
			if len(buf) > 0 {
				return buf, nil
			}
			return nil, io.EOF
		}
		return nil, err
	}
}
