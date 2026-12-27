package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/archive"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// bot 子命令相关常量。
const (
	// botHTTPTimeout 远程 HTTP 导入导出请求超时上限。
	botHTTPTimeout = 5 * time.Minute
	// botCmdUsage bot 子命令帮助说明。
	botCmdUsage = `用法：
  lulubot bot im show|set|remove|test <Bot> ...   IM 渠道管理（set 支持 --enabled=false / --show-in-desktop=false / --receive-images=false）
  lulubot bot refresh-usage <Bot>                 刷新 Bot 配额用量
  lulubot bot export <Bot ID或名称> [-o <文件>] [--generated-contents=true] [--include-secrets=false] [--home <dir>] [--server <url>] [--token <token>]
  lulubot bot import <归档文件> [--mode restore|overwrite|clone] [--agent <id>] [--name <名>] [--enable-schedules=false] [--enable-im=false] [--home <dir>] [--server <url>] [--token <token>]
` + botAdminUsage
)

func runBot(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, botCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runBotList(stdout, stderr)
	case "show":
		return runBotShow(rest, stdout, stderr)
	case "create":
		return runBotCreate(rest, stdout, stderr)
	case "update":
		return runBotUpdate(rest, stdout, stderr)
	case "delete":
		return runBotDelete(rest, stdout, stderr)
	case "make-lead":
		return runBotMakeLead(rest, stdout, stderr)
	case "switch-agent":
		return runBotSwitchAgent(rest, stdout, stderr)
	case "reset-context":
		return runBotResetContext(rest, stdout, stderr)
	case "answer":
		return runBotAnswer(rest, stdout, stderr)
	case "permission":
		return runBotPermission(rest, stdout, stderr)
	case "export":
		return runBotExport(rest, stdout, stderr)
	case "import":
		return runBotImport(rest, stdout, stderr)
	case "im":
		return runBotIM(rest, stdout, stderr)
	case "refresh-usage":
		return runBotRefreshUsage(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 bot 子命令：%s\n%s", sub, botCmdUsage)
		return exitCodeErr
	}
}

func runBotExport(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("bot export", flag.ContinueOnError)
	fs.SetOutput(stderr)
	outPath := fs.String("o", "", "输出归档文件路径（默认 <BotID>.lulubot-bot.tar.gz）")
	includeGeneratedContentsFlag := fs.Bool("generated-contents", true, "是否包含该 Bot 名下的生成内容（网页、图片、视频等）")
	includeSecrets := fs.Bool("include-secrets", false, "是否包含 IM 渠道敏感密钥（默认剥离）")
	homeDir := fs.String("home", "", "本地数据目录（默认读取 LULUBOT_HOME 或 ~/.lulubot）")
	serverURL := fs.String("server", "", "远程服务端地址（如 http://127.0.0.1:7788 或 https://host.ts.net）")
	token := fs.String("token", "", "远程服务端鉴权令牌（可选）")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	includeGeneratedContents := *includeGeneratedContentsFlag
	if fs.NArg() != 1 {
		_, _ = fmt.Fprintf(stderr, "请指定要导出的 Bot ID 或名称\n%s", botCmdUsage)
		return exitCodeErr
	}
	target := strings.TrimSpace(fs.Arg(0))
	if target == "" {
		_, _ = fmt.Fprintln(stderr, "Bot ID 或名称不能为空")
		return exitCodeErr
	}

	if strings.TrimSpace(*serverURL) != "" {
		return runRemoteBotExport(strings.TrimSpace(*serverURL), *token, target, *outPath, includeGeneratedContents, *includeSecrets, stdout, stderr)
	}

	st, err := openCLIStore(*homeDir)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "打开本地数据目录失败：%v\n", err)
		return exitCodeErr
	}
	defer st.Close()
	bot, ok := resolveLocalBot(st.LoadBots(), target)
	if !ok {
		_, _ = fmt.Fprintf(stderr, "未找到 Bot「%s」\n", target)
		return exitCodeErr
	}

	dest := strings.TrimSpace(*outPath)
	if dest == "" {
		dest = bot.ID + archive.ArchiveFileExtension
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		_, _ = fmt.Fprintf(stderr, "创建输出目录失败：%v\n", err)
		return exitCodeErr
	}

	f, err := os.OpenFile(dest, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "创建归档文件失败：%v\n", err)
		return exitCodeErr
	}
	deps := localArchiveDeps(st, true)
	manifest, exportErr := archive.Export(context.Background(), deps, bot.ID, f, archive.ExportOptions{
		IncludeGeneratedContents: includeGeneratedContents,
		IncludeSecrets:           *includeSecrets,
	})
	closeErr := f.Close()
	if exportErr != nil {
		_ = os.Remove(dest)
		_, _ = fmt.Fprintf(stderr, "导出 Bot 失败：%v\n", exportErr)
		return exitCodeErr
	}
	if closeErr != nil {
		_ = os.Remove(dest)
		_, _ = fmt.Fprintf(stderr, "写入归档文件失败：%v\n", closeErr)
		return exitCodeErr
	}

	_, _ = fmt.Fprintf(
		stdout,
		"已导出 Bot「%s」（%s）→ %s\n  工作区文件：%d | 记忆：%d | 任务：%d | 卡片：%d | 定时任务：%d | 生成内容：%d\n",
		manifest.BotName,
		manifest.BotID,
		dest,
		manifest.Counts.WorkspaceFiles,
		manifest.Counts.Memories,
		manifest.Counts.Tasks,
		manifest.Counts.Surfaces,
		manifest.Counts.Schedules,
		manifest.Counts.GeneratedContents,
	)
	return exitCodeOK
}

func runBotImport(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("bot import", flag.ContinueOnError)
	fs.SetOutput(stderr)
	mode := fs.String("mode", string(archive.ImportModeRestore), "导入模式：restore（默认）、overwrite、clone")
	targetAgent := fs.String("agent", "", "指定目标 Agent ID（留空时沿用原 Agent，不存在自动回退）")
	newName := fs.String("name", "", "覆盖导入后的 Bot 名称（可选）")
	enableSchedules := fs.Bool("enable-schedules", false, "保持定时任务原启用状态（默认暂停以防双服重复触发）")
	enableIM := fs.Bool("enable-im", false, "保持 IM 渠道原启用状态（默认暂停）")
	homeDir := fs.String("home", "", "本地数据目录（默认读取 LULUBOT_HOME 或 ~/.lulubot）")
	serverURL := fs.String("server", "", "远程服务端地址（如 http://127.0.0.1:7788 或 https://host.ts.net）")
	token := fs.String("token", "", "远程服务端鉴权令牌（可选）")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() != 1 {
		_, _ = fmt.Fprintf(stderr, "请指定要导入的归档文件路径\n%s", botCmdUsage)
		return exitCodeErr
	}
	srcPath := strings.TrimSpace(fs.Arg(0))
	opts := archive.ImportOptions{
		Mode:             archive.ImportMode(strings.TrimSpace(*mode)),
		TargetAgentID:    strings.TrimSpace(*targetAgent),
		NewName:          strings.TrimSpace(*newName),
		EnableSchedules:  *enableSchedules,
		EnableIMChannels: *enableIM,
	}

	if strings.TrimSpace(*serverURL) != "" {
		return runRemoteBotImport(strings.TrimSpace(*serverURL), *token, srcPath, opts, stdout, stderr)
	}

	instanceLock, lockErr := transport.AcquireInstanceLock(socketPathForHome(*homeDir))
	if lockErr != nil {
		_, _ = fmt.Fprintf(stderr, "无法执行本地 Bot 导入：%v（本机 server 正在运行，请改用 --server 远程导入，或先停止本机 server）\n", lockErr)
		return exitCodeErr
	}
	defer instanceLock.Close()

	st, err := openCLIStore(*homeDir)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "打开本地数据目录失败：%v\n", err)
		return exitCodeErr
	}
	defer st.Close()
	f, err := os.Open(srcPath)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "打开归档文件失败：%v\n", err)
		return exitCodeErr
	}
	defer f.Close()

	deps := localArchiveDeps(st, false)
	result, err := archive.Import(context.Background(), deps, f, opts)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "导入 Bot 失败：%v\n", err)
		return exitCodeErr
	}

	// 离线导入时同样刷新工作区托管文件（如 AGENTS.md 托管块）
	if importedBot, ok := resolveLocalBot(st.LoadBots(), result.Bot.ID); ok {
		for _, ag := range st.LoadAgents() {
			if ag.ID == importedBot.AgentID {
				sharedDir := filepath.Join(st.RootDir(), "shared")
				loc := memory.DefaultLocation(st.RootDir())
				_ = adapter.PrepareWorkspace(adapter.PrepareOptions{
					Bot:                  importedBot,
					Agent:                ag,
					SharedMCPs:           st.LoadSharedMCPs(),
					SharedSkillsDir:      filepath.Join(sharedDir, "skills"),
					MemoryLocation:       &loc,
					SharedWorkspacePath:  filepath.Join(st.RootDir(), "bots", store.BotsSharedDirName),
					HomeDir:              st.RootDir(),
					InstructionsTemplate: adapter.LoadInstructionsTemplate(sharedDir),
				})
				break
			}
		}
	}

	printImportResult(stdout, result)
	return exitCodeOK
}

func runRemoteBotExport(baseURL, token, botID, outPath string, includeGeneratedContents, includeSecrets bool, stdout, stderr io.Writer) int {
	u := strings.TrimRight(baseURL, "/") + "/api/v1/bots/" + url.PathEscape(botID) + "/export"
	q := url.Values{}
	q.Set("generatedContents", strconv.FormatBool(includeGeneratedContents))
	q.Set("includeSecrets", strconv.FormatBool(includeSecrets))
	reqURL := u + "?" + q.Encode()

	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, reqURL, nil)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "构造导出请求失败：%v\n", err)
		return exitCodeErr
	}
	if strings.TrimSpace(token) != "" {
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(token))
	}

	client := &http.Client{Timeout: botHTTPTimeout}
	resp, err := client.Do(req)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "请求远程服务端失败：%v\n", err)
		return exitCodeErr
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		_, _ = fmt.Fprintf(stderr, "远程导出失败（HTTP %d）：%s\n", resp.StatusCode, strings.TrimSpace(string(body)))
		return exitCodeErr
	}

	dest := strings.TrimSpace(outPath)
	if dest == "" {
		dest = botID + archive.ArchiveFileExtension
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		_, _ = fmt.Fprintf(stderr, "创建输出目录失败：%v\n", err)
		return exitCodeErr
	}
	f, err := os.OpenFile(dest, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "创建输出文件失败：%v\n", err)
		return exitCodeErr
	}
	n, copyErr := io.Copy(f, resp.Body)
	closeErr := f.Close()
	if copyErr != nil || closeErr != nil {
		_ = os.Remove(dest)
		_, _ = fmt.Fprintf(stderr, "保存远程归档失败：%v\n", firstErr(copyErr, closeErr))
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已从远程服务端导出 Bot %s → %s（%d 字节）\n", botID, dest, n)
	return exitCodeOK
}

func runRemoteBotImport(baseURL, token, srcPath string, opts archive.ImportOptions, stdout, stderr io.Writer) int {
	f, err := os.Open(srcPath)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "打开归档文件失败：%v\n", err)
		return exitCodeErr
	}
	defer f.Close()

	q := url.Values{}
	if opts.Mode != "" {
		q.Set("mode", string(opts.Mode))
	}
	if opts.TargetAgentID != "" {
		q.Set("agent", opts.TargetAgentID)
	}
	if opts.NewName != "" {
		q.Set("name", opts.NewName)
	}
	if opts.EnableSchedules {
		q.Set("enableSchedules", "true")
	}
	if opts.EnableIMChannels {
		q.Set("enableIM", "true")
	}
	reqURL := strings.TrimRight(baseURL, "/") + "/api/v1/bots/import"
	if encoded := q.Encode(); encoded != "" {
		reqURL += "?" + encoded
	}

	req, err := http.NewRequestWithContext(context.Background(), http.MethodPost, reqURL, f)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "构造导入请求失败：%v\n", err)
		return exitCodeErr
	}
	req.Header.Set("Content-Type", "application/gzip")
	if strings.TrimSpace(token) != "" {
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(token))
	}

	client := &http.Client{Timeout: botHTTPTimeout}
	resp, err := client.Do(req)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "请求远程服务端失败：%v\n", err)
		return exitCodeErr
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		_, _ = fmt.Fprintf(stderr, "远程导入失败（HTTP %d）：%s\n", resp.StatusCode, strings.TrimSpace(string(body)))
		return exitCodeErr
	}

	var result archive.ImportResult
	if err := json.Unmarshal(body, &result); err != nil {
		_, _ = fmt.Fprintf(stderr, "解析远程导入响应失败：%v\n", err)
		return exitCodeErr
	}
	printImportResult(stdout, result)
	return exitCodeOK
}

// openCLIStore 以 CLI 模式打开 SQLite 单库（绝不触发 board.jsonl 重建）。
func openCLIStore(homeOverride string) (*store.SQLStore, error) {
	return store.Open(strings.TrimSpace(homeOverride))
}

func localArchiveDeps(st store.Store, isExport bool) archive.Dependencies {
	var mem memory.Backend
	loc := memory.DefaultLocation(st.RootDir())
	// 导出时若目标数据目录尚无 memory.db，无需额外拉起 ai-memory 子进程
	skipMemory := false
	if isExport {
		if _, err := os.Stat(loc.Database); os.IsNotExist(err) {
			skipMemory = true
		}
	}
	if !skipMemory {
		exePath, _ := os.Executable()
		if bin := memory.LocateBinary(exePath); bin != "" {
			mem = memory.NewCLIBackend(bin, loc)
		}
	}
	return archive.Dependencies{
		Store:                 st,
		GeneratedContentStore: st.GeneratedContentStore(),
		Memory:                mem,
	}
}

func resolveLocalBot(bots []protocol.Bot, idOrName string) (protocol.Bot, bool) {
	for _, b := range bots {
		if b.ID == idOrName {
			return b, true
		}
	}
	for _, b := range bots {
		if strings.EqualFold(b.Name, idOrName) {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func printImportResult(stdout io.Writer, result archive.ImportResult) {
	_, _ = fmt.Fprintf(
		stdout,
		"已导入 Bot「%s」（%s，模式：%s，Agent：%s）\n  工作区：%s\n  工作区文件：%d | 记忆：%d | 任务：%d | 卡片：%d | 定时任务：%d | 生成内容：%d\n",
		result.Bot.Name,
		result.Bot.ID,
		result.Mode,
		result.Bot.AgentID,
		result.Bot.WorkspacePath,
		result.Counts.WorkspaceFiles,
		result.Counts.Memories,
		result.Counts.Tasks,
		result.Counts.Surfaces,
		result.Counts.Schedules,
		result.Counts.GeneratedContents,
	)
	for origID, newID := range result.GeneratedContentIDMapping {
		_, _ = fmt.Fprintf(stdout, "  生成内容 ID 重映射：%s → %s\n", origID, newID)
	}
	for _, w := range result.Warnings {
		_, _ = fmt.Fprintf(stdout, "  提示：%s\n", w)
	}
}

func firstErr(a, b error) error {
	if a != nil {
		return a
	}
	return b
}
