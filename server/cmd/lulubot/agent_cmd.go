package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Agent 集成子命令超时与载荷限制常量。
const (
	// hookReportTimeout hook 与 statusline 上报的总超时上限，防止任何异常阻塞外部 Agent。
	hookReportTimeout = 2 * time.Second
	// maxHookPayloadBytes hook 与 statusline 单次从 stdin 读取的最大字节数（4 MiB）。
	maxHookPayloadBytes = 4 << 20
	// mcpDialTimeout stdio MCP 代理连接本机 server.sock 的最大等待时间。
	mcpDialTimeout = 5 * time.Second
)

type hookRPCParams struct {
	BotID      string  `json:"botId"`
	SessionKey *string `json:"sessionKey,omitempty"`
	Payload    []byte  `json:"payload"`
}

// runMCP 运行 stdio MCP 代理（兼容 `lulubot mcp` 与 `lulubot mcp serve`）。
func runMCP(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	rest := args
	if len(rest) > 0 && rest[0] == "serve" {
		rest = rest[1:]
	}
	homeDir := flagValue(rest, "--home")
	botID := flagValue(rest, "--bot-id")
	socketPath := socketPathForHome(homeDir)

	ctx := context.Background()
	var client mcp.ServerClient
	if sc, err := mcp.DialSocketClient(ctx, socketPath, mcpDialTimeout); err == nil {
		defer sc.Close()
		client = sc
	} else {
		_, _ = fmt.Fprintf(stderr, "无法连接 lulubot server：%v\n", err)
	}

	bridge := mcp.NewStdioBridge(mcp.StdioBridgeConfig{
		Client: client,
		BotID:  botID,
		In:     stdin,
		Out:    stdout,
		Err:    stderr,
	})
	if err := bridge.Run(ctx); err != nil {
		_, _ = fmt.Fprintf(stderr, "lulubot mcp 异常退出：%v\n", err)
		return exitCodeErr
	}
	return exitCodeOK
}

// runHook 从 stdin 读取 Agent 钩子载荷并上报给本机 server；任何错误静默退出 0，绝不阻断 Agent。
func runHook(args []string, stdin io.Reader) int {
	reportAgentPayload(protocol.MethodHook, args, stdin)
	return exitCodeOK
}

// runStatusLine 从 stdin 读取 Claude Code statusLine 用量 JSON 并上报；静默容错退出 0。
func runStatusLine(args []string, stdin io.Reader) int {
	reportAgentPayload(protocol.MethodStatusLine, args, stdin)
	return exitCodeOK
}

func reportAgentPayload(method string, args []string, stdin io.Reader) {
	if stdin == nil {
		return
	}
	homeDir := flagValue(args, "--home")
	botID := strings.TrimSpace(flagValue(args, "--bot-id"))
	if botID == "" {
		botID = strings.TrimSpace(os.Getenv(mcp.BotIDEnvName))
	}
	var sessionKey *string
	if sk := strings.TrimSpace(os.Getenv(mcp.SessionKeyEnvName)); sk != "" {
		sessionKey = &sk
	}

	deadline := time.Now().Add(hookReportTimeout)
	payload, ok := readAllWithTimeout(io.LimitReader(stdin, maxHookPayloadBytes), hookReportTimeout)
	if !ok || len(payload) == 0 {
		return
	}
	remaining := time.Until(deadline)
	if remaining <= 0 {
		return
	}
	_, _ = callUnixRPC(homeDir, remaining, method, hookRPCParams{
		BotID:      botID,
		SessionKey: sessionKey,
		Payload:    payload,
	})
}

func readAllWithTimeout(r io.Reader, timeout time.Duration) ([]byte, bool) {
	type readResult struct {
		data []byte
		err  error
	}
	ch := make(chan readResult, 1)
	go func() {
		data, err := io.ReadAll(r)
		ch <- readResult{data: data, err: err}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case res := <-ch:
		return res.data, res.err == nil
	case <-timer.C:
		return nil, false
	}
}

func flagValue(args []string, name string) string {
	prefix := name + "="
	for i := 0; i < len(args); i++ {
		if args[i] == name && i+1 < len(args) {
			return args[i+1]
		}
		if strings.HasPrefix(args[i], prefix) {
			return strings.TrimPrefix(args[i], prefix)
		}
	}
	return ""
}
