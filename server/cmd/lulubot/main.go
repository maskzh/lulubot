package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// CLI 参数与展示常量。
const (
	// cliConnectTimeout CLI 连接本机服务端的最大等待时间。
	cliConnectTimeout = 3 * time.Second
	// defaultTaskLimit tasks 子命令默认列出的最近任务条数。
	defaultTaskLimit = 10
	// previewMaxRunes tasks 列表单行文本预览的最大字符数。
	previewMaxRunes = 60
	// taskTimeLayout tasks 列表输出的时间格式。
	taskTimeLayout = "01-02 15:04"
	// socketFileName Unix Domain Socket 文件名。
	socketFileName = "server.sock"
	// exitCodeOK 正常退出码。
	exitCodeOK = 0
	// exitCodeErr 失败退出码。
	exitCodeErr = 1
)

// cliUsage 命令行子命令帮助说明文本。
const cliUsage = `用法：
  lulubot server [--listen host:port] [--token <token>] [--mcp-port <port>]  启动后台服务
  lulubot status                                                             查看各 Bot 运行状态
  lulubot tasks [Bot 名] [-n 条数]                                            查看最近任务与回复
  lulubot send <Bot 名> <消息>                                                给 Bot 发消息
  lulubot mcp [serve] [--home <dir>]                                         stdio MCP 代理入口
  lulubot hook [--bot-id <id>] [--home <dir>]                                Agent 生命周期钩子上报
  lulubot statusline [--bot-id <id>] [--home <dir>]                          Claude Code 状态栏用量上报
`

type dispatchSendParams struct {
	Bot           protocol.Bot                `json:"bot"`
	Prompt        string                      `json:"prompt"`
	DisplayPrompt string                      `json:"displayPrompt"`
	Attachments   protocol.MessageAttachments `json:"attachments"`
}

func main() {
	os.Exit(runWithIO(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	return runWithIO(args, os.Stdin, stdout, stderr)
}

func runWithIO(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, cliUsage)
		return exitCodeOK
	}

	cmd := args[0]
	rest := args[1:]
	switch cmd {
	case "server":
		return runServer(rest, stdout, stderr)
	case "status":
		return runStatus(stdout, stderr)
	case "tasks":
		return runTasks(rest, stdout, stderr)
	case "send":
		return runSend(rest, stdout, stderr)
	case "mcp":
		return runMCP(rest, stdin, stdout, stderr)
	case "hook":
		return runHook(rest, stdin)
	case "statusline":
		return runStatusLine(rest, stdin)
	default:
		_, _ = fmt.Fprintf(stderr, "未知子命令：%s\n%s", cmd, cliUsage)
		return exitCodeErr
	}
}

func runServer(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("server", flag.ContinueOnError)
	fs.SetOutput(stderr)
	listenRaw := fs.String("listen", "", "远程 WebSocket 与 Artifact HTTP 监听地址（如 127.0.0.1:7788）")
	token := fs.String("token", "", "可选远程访问鉴权令牌")
	mcpPort := fs.Int("mcp-port", transport.DefaultMCPPort, "本机 Streamable HTTP MCP 监听端口（0 取随机端口，负数禁用并退回 stdio）")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}

	listenAddr := ""
	if strings.TrimSpace(*listenRaw) != "" {
		normalized, err := normalizeListenAddr(*listenRaw)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "--listen 地址不合法：%v\n", err)
			return exitCodeErr
		}
		listenAddr = normalized
	}

	st := store.NewFileStore("")
	build := currentBuildID()
	eng := engine.New(st, engine.Options{Build: build})
	if err := eng.Start(); err != nil {
		_, _ = fmt.Fprintf(stderr, "lulubot server 初始化失败：%v\n", err)
		return exitCodeErr
	}

	socketPath := filepath.Join(st.RunDir(), socketFileName)
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:    socketPath,
		ListenAddr:    listenAddr,
		Token:         *token,
		Build:         build,
		ArtifactStore: st.ArtifactStore(),
		Handler:       eng,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		_, _ = fmt.Fprintf(stderr, "lulubot server 启动失败：%v\n", err)
		return exitCodeErr
	}

	eng.SetMacInvoker(srv.InvokeMac)
	if wsAddr := srv.WebSocketAddr(); wsAddr != "" {
		eng.SetArtifactBaseURL("http://" + wsAddr)
	}
	if *mcpPort >= 0 {
		if access, err := srv.StartMCPListener(*mcpPort, st.RunDir(), eng.RespondMCPHTTP); err == nil {
			eng.SetMCPHTTPAccess(access)
			_, _ = fmt.Fprintf(stdout, "本机 MCP HTTP：http://%s/mcp/<botId>\n", srv.MCPAddr())
		} else {
			_, _ = fmt.Fprintf(stderr, "本机 MCP HTTP 启动失败，退回 stdio 模式：%v\n", err)
		}
	}

	_, _ = fmt.Fprintf(stdout, "lulubot server 已启动（%s）\n", socketPath)
	if wsAddr := srv.WebSocketAddr(); wsAddr != "" {
		_, _ = fmt.Fprintf(stdout, "远程连接：ws://%s%s\n", wsAddr, protocol.WebSocketPath)
	}

	sigCtx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer cancel()

	select {
	case <-sigCtx.Done():
		_, _ = fmt.Fprintln(stdout, "收到退出信号，正在停止 lulubot server…")
		srv.Close()
		eng.Stop()
	case <-srv.Done():
		if srv.StopReason() == transport.StopReasonShutdown {
			eng.Shutdown()
		} else {
			eng.Stop()
		}
		_, _ = fmt.Fprintln(stdout, "lulubot server 已退出")
	}
	return exitCodeOK
}

func runStatus(stdout, stderr io.Writer) int {
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	for _, bot := range snap.Bots {
		state := protocol.BotStateOffline
		if st, ok := snap.BotStatuses[bot.ID]; ok && st.State != "" {
			state = st.State
		}
		pending := 0
		for _, tk := range snap.Tasks {
			if tk.BotID == bot.ID && protocol.IsPendingTaskStatus(tk.Status) {
				pending++
			}
		}
		leadMark := " "
		if bot.IsLead {
			leadMark = "★"
		}
		line := fmt.Sprintf("%s %s  [%s]  %s", leadMark, bot.Name, bot.AgentID, state)
		if pending > 0 {
			line += fmt.Sprintf("  进行中 %d", pending)
		}
		if act, ok := snap.BotActivities[bot.ID]; ok && act.Kind != "" {
			line += "  " + act.Kind
		}
		_, _ = fmt.Fprintln(stdout, line)
	}
	return exitCodeOK
}

func runTasks(args []string, stdout, stderr io.Writer) int {
	limit := defaultTaskLimit
	var botFilter string
	for i := 0; i < len(args); i++ {
		if args[i] == "-n" {
			if i+1 >= len(args) {
				_, _ = io.WriteString(stderr, cliUsage)
				return exitCodeErr
			}
			v, err := strconv.Atoi(args[i+1])
			if err != nil || v <= 0 {
				_, _ = io.WriteString(stderr, cliUsage)
				return exitCodeErr
			}
			limit = v
			i++
			continue
		}
		if strings.HasPrefix(args[i], "-n=") {
			v, err := strconv.Atoi(strings.TrimPrefix(args[i], "-n="))
			if err != nil || v <= 0 {
				_, _ = io.WriteString(stderr, cliUsage)
				return exitCodeErr
			}
			limit = v
			continue
		}
		if botFilter == "" {
			botFilter = args[i]
		}
	}

	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}

	var botID string
	if botFilter != "" {
		bot, err := findBotByName(botFilter, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		botID = bot.ID
	}

	filtered := make([]protocol.DispatchTask, 0, len(snap.Tasks))
	for _, tk := range snap.Tasks {
		if botID == "" || tk.BotID == botID {
			filtered = append(filtered, tk)
		}
	}
	sort.Slice(filtered, func(i, j int) bool {
		return filtered[i].CreatedAt.Before(filtered[j].CreatedAt.Time)
	})
	if len(filtered) > limit {
		filtered = filtered[len(filtered)-limit:]
	}

	for _, tk := range filtered {
		ts := tk.CreatedAt.Local().Format(taskTimeLayout)
		_, _ = fmt.Fprintf(stdout, "%s  %s  %s  %s\n", ts, tk.BotName, tk.Status, previewLine(tk.UserFacingPrompt()))
		if tk.Reply != nil {
			_, _ = fmt.Fprintf(stdout, "    ↳ %s\n", previewLine(tk.Reply.Text))
		}
	}
	return exitCodeOK
}

func runSend(args []string, stdout, stderr io.Writer) int {
	if len(args) < 2 {
		_, _ = io.WriteString(stderr, cliUsage)
		return exitCodeErr
	}
	botName := args[0]
	message := strings.Join(args[1:], " ")

	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := findBotByName(botName, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}

	reply, err := callUnixRPC("", cliConnectTimeout, protocol.MethodDispatchUserMessage, dispatchSendParams{
		Bot:           bot,
		Prompt:        message,
		DisplayPrompt: message,
	})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "发送失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Error != nil {
		_, _ = fmt.Fprintf(stderr, "发送失败：%s\n", reply.Error.Message)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已发送给 %s\n", bot.Name)
	return exitCodeOK
}

func findBotByName(name string, bots []protocol.Bot) (protocol.Bot, error) {
	names := make([]string, 0, len(bots))
	for _, b := range bots {
		names = append(names, b.Name)
		if strings.EqualFold(b.Name, name) {
			return b, nil
		}
	}
	return protocol.Bot{}, fmt.Errorf("找不到 Bot「%s」，可用：%s", name, strings.Join(names, "、"))
}

func socketPathForHome(homeDir string) string {
	st := store.NewFileStore(homeDir)
	return filepath.Join(st.RunDir(), socketFileName)
}

func callUnixRPC(homeDir string, timeout time.Duration, method string, params any) (protocol.EngineReply, error) {
	socketPath := socketPathForHome(homeDir)
	helloFrame, err := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           currentBuildID(),
		Client:          protocol.ClientKindTool,
	})
	if err != nil {
		return protocol.EngineReply{}, err
	}
	reqFrame, err := protocol.NewClientFrame(1, method, params)
	if err != nil {
		return protocol.EngineReply{}, err
	}
	replies, err := transport.DialUnixFrame(socketPath, timeout, helloFrame, reqFrame)
	if err != nil {
		return protocol.EngineReply{}, fmt.Errorf("无法连接 lulubot server，请先启动服务：%w", err)
	}
	if len(replies) < 2 || replies[1].Frame == nil || replies[1].Frame.Reply == nil {
		return protocol.EngineReply{}, fmt.Errorf("lulubot server 没有返回应答")
	}
	return *replies[1].Frame.Reply, nil
}

func fetchSnapshot(homeDir string) (protocol.EngineSnapshot, error) {
	reply, err := callUnixRPC(homeDir, cliConnectTimeout, protocol.MethodSnapshot, nil)
	if err != nil {
		return protocol.EngineSnapshot{}, err
	}
	if reply.Error != nil {
		return protocol.EngineSnapshot{}, fmt.Errorf("lulubot server 返回错误：%s", reply.Error.Message)
	}
	if reply.Kind != protocol.ReplyKindSnapshot || reply.Snapshot == nil {
		return protocol.EngineSnapshot{}, fmt.Errorf("lulubot server 返回了非预期的应答类型")
	}
	return reply.Snapshot.Snapshot, nil
}

func normalizeListenAddr(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if idx := strings.Index(s, "://"); idx >= 0 {
		s = s[idx+3:]
	}
	if idx := strings.IndexByte(s, '/'); idx >= 0 {
		s = s[:idx]
	}
	if s == "" {
		return "", fmt.Errorf("地址为空")
	}
	if host, portStr, err := net.SplitHostPort(s); err == nil {
		port, err := strconv.Atoi(portStr)
		if err != nil || port < 0 || port > 65535 {
			return "", fmt.Errorf("端口不合法：%s", portStr)
		}
		return net.JoinHostPort(host, strconv.Itoa(port)), nil
	}
	return net.JoinHostPort(s, strconv.Itoa(protocol.DefaultPort)), nil
}

func currentBuildID() string {
	exe, err := os.Executable()
	if err != nil {
		return "unknown"
	}
	info, err := os.Stat(exe)
	if err != nil {
		return "unknown"
	}
	return fmt.Sprintf("%d-%d", info.Size(), info.ModTime().Unix())
}

func previewLine(text string) string {
	first := text
	if idx := strings.IndexAny(first, "\r\n"); idx >= 0 {
		first = first[:idx]
	}
	runes := []rune(first)
	if len(runes) > previewMaxRunes {
		return string(runes[:previewMaxRunes]) + "…"
	}
	return first
}
