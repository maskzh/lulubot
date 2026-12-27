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
	"sync"
	"syscall"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/tailnet"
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
	// secretsStoreModeMemory 内存隔离密钥存储模式（供测试与沙箱使用，不触碰系统钥匙串与磁盘）。
	secretsStoreModeMemory = "memory"
	// secretsStoreModeFile 本地文件密钥存储模式（写入 LULUBOT_HOME/config/secrets.json，权限 0600）。
	secretsStoreModeFile = "file"
)

// version 命令行版本号，发布构建通过 -ldflags "-X main.version=<版本>" 注入。
var version = "dev"

// cliUsage 命令行子命令帮助说明文本。
const cliUsage = `用法：
  lulubot --version                                                                                                    查看版本号
  lulubot server [--listen host:port] [--token <token>] [--mcp-port <port>] [--tailnet] [--tailnet-hostname <name>]  启动后台服务
  lulubot status                                                                                                       查看各 Bot 运行状态
  lulubot tasks [Bot 名] [-n 条数]                                                                                      查看最近任务与回复
  lulubot send <Bot 名> [--] <消息> | send --thread <话题> [--] <消息>                                                   给 Bot 或指定开放话题发消息
  lulubot settings [show|set|secret|test-bark] ...                                                                     查看或修改服务端设置与密钥
  lulubot bot <list|show|create|update|delete|im|refresh-usage|...>                                                    Bot 管理（含 IM 渠道与 export/import 归档）
  lulubot agent <list|update|remove>                                                                                   外部 Agent 管理
  lulubot task <retry|cancel> <任务ID>                                                                                 重试或取消任务
  lulubot chat <history|search|stop|read|unread|pin|unpin|open-rex> ...                                                会话历史、搜索、状态与 Rex 操作
  lulubot surface <list|submit|dismiss> ...                                                                            交互卡片查看与操作
  lulubot subagent <list|stop> ...                                                                                     编码子代理查看与停止
  lulubot schedule <list|create|update|run|enable|disable|delete> ...                                                  定时任务管理
  lulubot tailnet <status|peers|logout>                                                                                内嵌 Tailscale 节点管理
  lulubot content <list|delete> ...                                                                                    生成内容管理
  lulubot project <list|show|create|update|invite|remove-member|archive> ...                                            项目与共享看板管理
  lulubot thread <list|create|rename|close> ...                                                                        话题管理
  lulubot reload | refresh | stop [--shutdown]                                                                         重载状态、刷新运行状态或停止服务
  lulubot transcribe <音频文件>                                                                                        语音转文字
  lulubot mcp [serve] [--home <dir>] | mcp call <Bot> <工具名> [--args <JSON>]                                          stdio MCP 代理入口或调用内置 MCP 工具
  lulubot hook [--bot-id <id>] [--home <dir>]                                                                          Agent 生命周期钩子上报
  lulubot statusline [--bot-id <id>] [--home <dir>]                                                                    Claude Code 状态栏用量上报
  lulubot store-check --db <sqlite路径>                                                                                只读校验 SQLite 全表可被 Go 模型与 SQLStore 解码加载
  lulubot --skill                                                                                                      输出面向 Agent 的完整命令说明（含写操作全量提交约定）
`

type dispatchSendParams struct {
	ThreadID      string                      `json:"threadId"`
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
	if len(args) == 1 && isSkillFlag(args[0]) {
		_, _ = io.WriteString(stdout, cliSkillManifest)
		return exitCodeOK
	}
	if len(args) == 1 && (args[0] == "--version" || args[0] == "-version" || args[0] == "version") {
		_, _ = fmt.Fprintf(stdout, "lulubot %s\n", version)
		return exitCodeOK
	}

	cmd := args[0]
	rest := args[1:]
	if printCommandHelp(cmd, rest, stdout) {
		return exitCodeOK
	}
	switch cmd {
	case "server":
		return runServer(rest, stdout, stderr)
	case "status":
		return runStatus(stdout, stderr)
	case "tasks":
		return runTasks(rest, stdout, stderr)
	case "send":
		return runSend(rest, stdout, stderr)
	case "settings":
		return runSettings(rest, stdout, stderr)
	case "bot":
		return runBot(rest, stdout, stderr)
	case "agent":
		return runAgent(rest, stdout, stderr)
	case "task":
		return runTask(rest, stdout, stderr)
	case "chat":
		return runChat(rest, stdout, stderr)
	case "surface":
		return runSurface(rest, stdout, stderr)
	case "subagent":
		return runSubagent(rest, stdout, stderr)
	case "schedule":
		return runSchedule(rest, stdout, stderr)
	case "tailnet":
		return runTailnet(rest, stdout, stderr)
	case "content":
		return runContent(rest, stdout, stderr)
	case "project":
		return runProject(rest, stdout, stderr)
	case "thread":
		return runThread(rest, stdout, stderr)
	case "reload":
		return runReload(stdout, stderr)
	case "refresh":
		return runRefresh(stdout, stderr)
	case "stop":
		return runStop(rest, stdout, stderr)
	case "transcribe":
		return runTranscribe(rest, stdout, stderr)
	case "mcp":
		if len(rest) > 0 && rest[0] == "call" {
			return runMCPCall(rest[1:], stdout, stderr)
		}
		return runMCP(rest, stdin, stdout, stderr)
	case "hook":
		return runHook(rest, stdin)
	case "statusline":
		return runStatusLine(rest, stdin)
	case "store-check":
		return runStoreCheck(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知子命令：%s\n%s", cmd, cliUsage)
		return exitCodeErr
	}
}

func makeServerOnStop(eng *engine.Engine, st *store.SQLStore, logErr func(format string, a ...any)) func(reason transport.StopReason) {
	return func(reason transport.StopReason) {
		if reason == transport.StopReasonShutdown {
			eng.Shutdown()
		} else {
			eng.Stop()
		}
		if err := st.Close(); err != nil && logErr != nil {
			logErr("关闭存储失败：%v", err)
		}
	}
}

func runServer(args []string, stdout, stderr io.Writer) int {
	// 清理宿主 CLI / Agent 注入的环境变量，避免传导给下游进程（mcp / hook / statusline 需要会话变量，不能在这里之外清理）
	runtime.SanitizeServerProcessEnv()
	fs := flag.NewFlagSet("server", flag.ContinueOnError)
	fs.SetOutput(stderr)
	listenRaw := fs.String("listen", "", "远程 WebSocket 与 生成内容 HTTP 监听地址（如 127.0.0.1:7788）")
	token := fs.String("token", "", "可选远程访问鉴权令牌")
	mcpPort := fs.Int("mcp-port", transport.DefaultMCPPort, "本机 Streamable HTTP MCP 监听端口（0 取随机端口，负数禁用并退回 stdio）")
	enableTailnet := fs.Bool("tailnet", false, "启用内嵌 Tailscale（tsnet）远程访问节点")
	tailnetHostname := fs.String("tailnet-hostname", "", "内嵌 Tailscale 节点主机名（留空时按本机主机名自动生成）")
	secretsStoreMode := fs.String("secrets-store", "", "密钥存储模式：留空用平台默认，memory 用纯内存隔离，file 用数据目录下文件")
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

	homeSocketPath := socketPathForHome("")
	instanceLock, err := transport.AcquireInstanceLock(homeSocketPath)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "lulubot server 启动失败：%v\n", err)
		return exitCodeErr
	}
	st, err := store.Open("")
	if err != nil {
		_ = instanceLock.Close()
		_, _ = fmt.Fprintf(stderr, "lulubot server 启动失败：%v\n", err)
		return exitCodeErr
	}
	st.EnableShutdownCheckpoint()
	if err := st.SyncAllBoards(); err != nil {
		_ = st.Close()
		_ = instanceLock.Close()
		_, _ = fmt.Fprintf(stderr, "lulubot server 启动失败：看板派生副本同步失败：%v\n", err)
		return exitCodeErr
	}
	var secFacade *secrets.Secrets
	switch strings.TrimSpace(*secretsStoreMode) {
	case "":
		// 使用平台默认存储（macOS 钥匙串 / 非 macOS 0600 文件）
	case secretsStoreModeMemory:
		secFacade = secrets.New(secrets.NewMemoryStore(nil), nil)
	case secretsStoreModeFile:
		secFacade = secrets.NewLive(secrets.NewFileSecretStore(filepath.Join(st.RootDir(), store.ConfigDirName, secrets.DefaultSecretsFileName)))
	default:
		_ = st.Close()
		_ = instanceLock.Close()
		_, _ = fmt.Fprintf(stderr, "不支持的 --secrets-store 模式：%s（可选 memory / file）\n", *secretsStoreMode)
		return exitCodeErr
	}
	build := currentBuildID()
	eng := engine.New(st, engine.Options{
		Build:              build,
		Secrets:            secFacade,
		ForceEnableTailnet: *enableTailnet,
		TailnetHostname:    strings.TrimSpace(*tailnetHostname),
	})

	var logMu sync.Mutex
	logOut := func(format string, a ...any) {
		logMu.Lock()
		defer logMu.Unlock()
		_, _ = fmt.Fprintf(stdout, format+"\n", a...)
	}
	logErr := func(format string, a ...any) {
		logMu.Lock()
		defer logMu.Unlock()
		_, _ = fmt.Fprintf(stderr, format+"\n", a...)
	}

	socketPath := filepath.Join(st.RunDir(), socketFileName)
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            socketPath,
		ListenAddr:            listenAddr,
		Token:                 *token,
		Build:                 build,
		GeneratedContentStore: st.GeneratedContentStore(),
		ArchiveHandler:        eng,
		Handler:               eng,
		Logf:                  logOut,
		OnStop:                makeServerOnStop(eng, st, logErr),
		InstanceLock:          instanceLock,
	})
	if err := srv.Start(); err != nil {
		_ = st.Close()
		_ = instanceLock.Close()
		_, _ = fmt.Fprintf(stderr, "lulubot server 启动失败：%v\n", err)
		return exitCodeErr
	}

	eng.SetMacInvoker(srv.InvokeMac)
	if wsAddr := srv.WebSocketAddr(); wsAddr != "" {
		if baseURL := generatedContentBaseURLForListenAddr(wsAddr); baseURL != "" {
			eng.SetGeneratedContentBaseURL(baseURL)
		}
	} else {
		// 未指定 --listen 时默认仅在本机回环 127.0.0.1:7788 托管生成内容预览（不开放 WebSocket RPC，端口冲突时仅告警）
		loopbackAddr := net.JoinHostPort("127.0.0.1", strconv.Itoa(protocol.DefaultPort))
		if boundAddr, err := srv.StartGeneratedContentHTTPListener(loopbackAddr); err == nil {
			if baseURL := generatedContentBaseURLForListenAddr(boundAddr); baseURL != "" {
				eng.SetGeneratedContentBaseURL(baseURL)
			}
		} else {
			logErr("本机生成内容 HTTP 回环监听（%s）启动失败：%v", loopbackAddr, err)
		}
	}
	if *mcpPort >= 0 {
		if access, err := srv.StartMCPListener(*mcpPort, st.RunDir(), eng.ResolveMCPSession); err == nil {
			eng.SetMCPHTTPAccess(access)
			logOut("本机 MCP HTTP：http://%s/mcp/<botId>", srv.MCPAddr())
		} else {
			logErr("本机 MCP HTTP 启动失败，退回 stdio 模式：%v", err)
		}
	}

	tnCtrl := tailnet.NewTSNetController(tailnet.TSNetOptions{
		StateDir: filepath.Join(st.RootDir(), tailnet.DefaultStateDirName),
		Handler:  srv.HTTPHandler(),
		Logf:     logOut,
		OnStatusChange: func(st protocol.TailnetStatus) {
			if st.State == protocol.TailnetStateFailed && st.Message != nil && *st.Message != "" {
				logErr("Tailscale 节点错误：%s", *st.Message)
			}
		},
	})
	eng.SetTailnetController(tnCtrl)

	if err := eng.Start(); err != nil {
		srv.Close()
		if closeErr := st.Close(); closeErr != nil {
			logErr("关闭存储失败：%v", closeErr)
		}
		logErr("lulubot server 初始化失败：%v", err)
		return exitCodeErr
	}

	logOut("lulubot server 已启动（%s）", socketPath)
	if wsAddr := srv.WebSocketAddr(); wsAddr != "" {
		logOut("远程连接：ws://%s%s", wsAddr, protocol.WebSocketPath)
	}

	sigCtx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer cancel()

	select {
	case <-sigCtx.Done():
		logOut("收到退出信号，正在停止 lulubot server…")
		srv.Close()
	case <-srv.Done():
		logOut("lulubot server 已退出")
	}
	if err := st.Close(); err != nil {
		logErr("关闭存储失败：%v", err)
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
		if st := botAggregateState(snap, bot.ID); st != "" {
			state = st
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
		if act, ok := botThreadActivity(snap, bot.ID); ok {
			line += "  " + formatStatusActivity(act)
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
	threadRef, rest := "", args
	if len(rest) > 0 {
		switch {
		case rest[0] == "--thread":
			if len(rest) < 2 || strings.TrimSpace(rest[1]) == "" {
				return failCLI(stderr, "%s", sendCmdUsage)
			}
			threadRef, rest = strings.TrimSpace(rest[1]), rest[2:]
		case strings.HasPrefix(rest[0], "--thread="):
			threadRef, rest = strings.TrimSpace(strings.TrimPrefix(rest[0], "--thread=")), rest[1:]
			if threadRef == "" {
				return failCLI(stderr, "%s", sendCmdUsage)
			}
		}
	}
	botName := ""
	if threadRef == "" {
		if len(rest) < 2 {
			return failCLI(stderr, "%s", cliUsage)
		}
		botName, rest = rest[0], rest[1:]
	}
	if len(rest) > 0 && rest[0] == "--" {
		rest = rest[1:]
	}
	if len(rest) == 0 {
		return failCLI(stderr, "%s", sendCmdUsage)
	}
	message := strings.Join(rest, " ")

	snap, err := fetchSnapshot("")
	if err != nil {
		return failCLI(stderr, "%v", err)
	}
	var bot protocol.Bot
	targetThreadID, threadTitle := "", ""
	if threadRef != "" {
		th, err := resolveThreadArg(snap, threadRef)
		if err != nil {
			return failCLI(stderr, "%v", err)
		}
		if !th.IsOpen() {
			return failCLI(stderr, "话题「%s」已关闭", th.Title)
		}
		if bot, err = resolveBotArg(th.BotID, snap.Bots); err != nil {
			return failCLI(stderr, "%v", err)
		}
		targetThreadID, threadTitle = th.ID, th.Title
	} else {
		if bot, err = findBotByName(botName, snap.Bots); err != nil {
			return failCLI(stderr, "%v", err)
		}
		targetThreadID = bot.ID
	}

	reply, err := callUnixRPC("", cliConnectTimeout, protocol.MethodDispatchUserMessage, dispatchSendParams{
		ThreadID:      targetThreadID,
		Prompt:        message,
		DisplayPrompt: message,
	})
	if err != nil {
		return failCLI(stderr, "发送失败：%v", err)
	}
	if reply.Error != nil {
		return failCLI(stderr, "发送失败：%s", reply.Error.Message)
	}
	if threadRef != "" {
		_, _ = fmt.Fprintf(stdout, "已发送到话题「%s」（%s，Bot=%s）\n", threadTitle, targetThreadID, bot.Name)
		return exitCodeOK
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

// socketPathForHome 纯路径推导 server socket 位置，不打开数据库也不创建任何目录。
func socketPathForHome(homeDir string) string {
	root := strings.TrimSpace(homeDir)
	if root == "" {
		root = store.ResolveHomeDir()
	}
	return filepath.Join(root, "run", socketFileName)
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
	if len(replies) >= 1 && replies[0].Frame != nil && replies[0].Frame.Reply != nil && replies[0].Frame.Reply.Error != nil {
		return *replies[0].Frame.Reply, nil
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

func generatedContentBaseURLForListenAddr(addr string) string {
	host, port, err := net.SplitHostPort(strings.TrimSpace(addr))
	if err != nil || port == "" {
		return ""
	}
	switch host {
	case "", "0.0.0.0", "::", "::0":
		host = "127.0.0.1"
	}
	return "http://" + net.JoinHostPort(host, port)
}

func formatStatusActivity(act protocol.BotActivity) string {
	detail := ""
	if act.Detail != nil {
		detail = strings.TrimSpace(*act.Detail)
	}
	withDetail := func(prefix string) string {
		if detail != "" {
			return prefix + " " + detail
		}
		return prefix
	}
	switch act.Kind {
	case "thinking":
		return "思考中"
	case "readingFile":
		return withDetail("读取")
	case "editingFile":
		return withDetail("编辑")
	case "writingFile":
		return withDetail("写入")
	case "runningCommand":
		return withDetail("执行")
	case "searching":
		return withDetail("搜索")
	case "browsingWeb":
		return withDetail("查阅网页")
	case "callingTool":
		return withDetail("调用")
	case "delegating":
		return withDetail("委派")
	case "updatingTasks":
		return "整理任务"
	default:
		if detail != "" {
			return act.Kind + " " + detail
		}
		return act.Kind
	}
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
