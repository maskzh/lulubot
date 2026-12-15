package transport

import (
	"context"
	"fmt"
	"net"
	"path/filepath"
	"strconv"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
)

// 本机 Streamable HTTP MCP 监听默认常量。
const (
	// DefaultMCPPort 本机 Streamable HTTP MCP 服务的默认监听端口（与 Swift 端约定 7789 一致）。
	DefaultMCPPort = mcp.DefaultHTTPPort
	// mcpShutdownTimeout 本机 MCP HTTP 服务优雅停机等待上限。
	mcpShutdownTimeout = 2 * time.Second
)

// StartMCPListener 按指定端口和运行时目录挂载本机 Streamable HTTP MCP 监听（127.0.0.1:<port>）。
// port 为 0 时由系统分配随机空闲端口；同时读取或生成 <runDir>/mcp-token。
func (s *Server) StartMCPListener(port int, runDir string, handler mcp.HTTPRequestHandler, opts ...mcp.HTTPHandlerOption) (*adapter.MCPHTTPAccess, error) {
	if handler == nil {
		return nil, fmt.Errorf("MCPHandler 不能为空")
	}
	if runDir == "" && s.cfg.SocketPath != "" {
		runDir = filepath.Dir(s.cfg.SocketPath)
	}
	token, err := mcp.LoadOrCreateToken(runDir)
	if err != nil {
		return nil, err
	}
	hs, err := mcp.StartHTTPServer(port, token, handler, opts...)
	if err != nil {
		return nil, err
	}

	s.mu.Lock()
	old := s.mcpServer
	s.mcpServer = hs
	s.mu.Unlock()
	if old != nil {
		ctx, cancel := context.WithTimeout(context.Background(), mcpShutdownTimeout)
		_ = old.Close(ctx)
		cancel()
	}

	return &adapter.MCPHTTPAccess{
		Port:  hs.Port(),
		Token: hs.Token(),
	}, nil
}

// MCPPort 返回已挂载的本机 MCP HTTP 服务端口，未挂载时返回 0。
func (s *Server) MCPPort() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.mcpServer == nil {
		return 0
	}
	return s.mcpServer.Port()
}

// MCPToken 返回已挂载的本机 MCP HTTP 访问令牌，未挂载时返回空字符串。
func (s *Server) MCPToken() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.mcpServer == nil {
		return ""
	}
	return s.mcpServer.Token()
}

// MCPAddr 返回已挂载的本机 MCP HTTP 监听地址（127.0.0.1:<port>），未挂载时返回空字符串。
func (s *Server) MCPAddr() string {
	port := s.MCPPort()
	if port <= 0 {
		return ""
	}
	return net.JoinHostPort(mcp.HTTPLoopbackHost, strconv.Itoa(port))
}

// MCPHTTPAccess 返回可用于注入 Bot 工作区的本机 HTTP MCP 接入信息，未挂载时返回 nil。
func (s *Server) MCPHTTPAccess() *adapter.MCPHTTPAccess {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.mcpServer == nil {
		return nil
	}
	return &adapter.MCPHTTPAccess{
		Port:  s.mcpServer.Port(),
		Token: s.mcpServer.Token(),
	}
}

func (s *Server) closeMCPListener() {
	s.mu.Lock()
	hs := s.mcpServer
	s.mcpServer = nil
	s.mu.Unlock()
	if hs != nil {
		ctx, cancel := context.WithTimeout(context.Background(), mcpShutdownTimeout)
		_ = hs.Close(ctx)
		cancel()
	}
}
