package main

import (
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// thread 子命令帮助说明。
const threadCmdUsage = `用法：
  lulubot thread list [Bot] [--project <项目>] [--all] [--closed]                   列出开放话题（默认隐藏系统后台话题，--all 展示全部；--closed 需指定 --project 列出已关闭话题）
  lulubot thread create <Bot> [--title <标题>] [--project <项目>] [--target-dir <目录>]  新建话题
  lulubot thread rename <话题> <新标题>                                             重命名话题
  lulubot thread close <话题>                                                       关闭话题
  lulubot thread reopen <话题>                                                      重新打开已关闭话题
`

func runThread(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || isHelpArg(args[0]) {
		_, _ = io.WriteString(stdout, threadCmdUsage)
		return exitCodeOK
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "list":
		return runThreadList(rest, stdout, stderr)
	case "create":
		return runThreadCreate(rest, stdout, stderr)
	case "rename":
		return runThreadRename(rest, stdout, stderr)
	case "close":
		return runThreadClose(rest, stdout, stderr)
	case "reopen":
		return runThreadReopen(rest, stdout, stderr)
	default:
		return failCLI(stderr, "未知 thread 子命令：%s\n%s", sub, threadCmdUsage)
	}
}

// resolveThreadArg 按完整话题 ID 优先解析，其次 ID 前缀与标题并集去重，非唯一时报歧义。
func resolveThreadArg(snap protocol.EngineSnapshot, target string) (protocol.Thread, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.Thread{}, fmt.Errorf("请指定话题 ID 或标题")
	}
	for _, th := range snap.Threads {
		if th.ID == t {
			return th, nil
		}
	}
	seen := make(map[string]struct{}, len(snap.Threads))
	var matched []protocol.Thread
	for _, th := range snap.Threads {
		if !strings.HasPrefix(th.ID, t) && !strings.EqualFold(th.Title, t) {
			continue
		}
		if _, ok := seen[th.ID]; ok {
			continue
		}
		seen[th.ID] = struct{}{}
		matched = append(matched, th)
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	if len(matched) > 1 {
		ids := make([]string, 0, len(matched))
		for _, th := range matched {
			ids = append(ids, th.ID+"("+th.Title+")")
		}
		return protocol.Thread{}, fmt.Errorf("话题「%s」匹配到多个话题，请改用完整 ID：%s", t, strings.Join(ids, "、"))
	}
	return protocol.Thread{}, fmt.Errorf("找不到话题「%s」", target)
}

func threadProjectName(snap protocol.EngineSnapshot, th protocol.Thread) string {
	if th.ProjectID == nil || strings.TrimSpace(*th.ProjectID) == "" {
		return ""
	}
	for _, p := range snap.Projects {
		if p.ID == *th.ProjectID {
			return p.Name
		}
	}
	return *th.ProjectID
}

func threadRuntimeState(snap protocol.EngineSnapshot, threadID string) string {
	return defaultDash(snap.ThreadStatuses[threadID].State)
}

func resolveThreadForCLI(snap protocol.EngineSnapshot, target string, stderr io.Writer) (protocol.Thread, bool) {
	th, err := resolveThreadArg(snap, target)
	if err != nil {
		failCLI(stderr, "%v", err)
		return protocol.Thread{}, false
	}
	return th, true
}

func runThreadList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("thread list", flag.ContinueOnError)
	fs.SetOutput(stderr)
	projectFilter := fs.String("project", "", "只列出指定项目的话题")
	showAll := fs.Bool("all", false, "包含定时任务与派单等系统后台话题")
	showClosed := fs.Bool("closed", false, "列出指定项目的已关闭话题（需同时指定 --project）")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 1 {
		return failCLI(stderr, "%s", threadCmdUsage)
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	var botID, projectID string
	if fs.NArg() == 1 {
		bot, err := resolveBotArg(fs.Arg(0), snap.Bots)
		if err != nil {
			return failCLI(stderr, "%v", err)
		}
		botID = bot.ID
	}
	if v := strings.TrimSpace(*projectFilter); v != "" {
		p, err := resolveProjectArg(snap, v)
		if err != nil {
			return failCLI(stderr, "%v", err)
		}
		projectID = p.ID
	}
	if *showClosed {
		if projectID == "" {
			return failCLI(stderr, "--closed 需要同时指定 --project")
		}
		closedThreads, err := fetchAllClosedThreads(projectID)
		if err != nil {
			return failCLI(stderr, "列出已关闭话题失败：%v", err)
		}
		count := 0
		for _, th := range closedThreads {
			if botID != "" && th.BotID != botID {
				continue
			}
			count++
			_, _ = fmt.Fprintf(stdout, "%s  %s  Bot=%s  Project=%s  [closed]  %s\n",
				th.ID, th.Kind, scheduleBotName(snap, th.BotID), defaultDash(threadProjectName(snap, th)), th.Title)
		}
		if count == 0 {
			_, _ = fmt.Fprintln(stdout, "没有已关闭话题")
		}
		return exitCodeOK
	}
	count := 0
	for _, th := range snap.Threads {
		if !th.IsOpen() || (!*showAll && th.IsSystemBackground()) || (botID != "" && th.BotID != botID) || (projectID != "" && (th.ProjectID == nil || *th.ProjectID != projectID)) {
			continue
		}
		count++
		_, _ = fmt.Fprintf(stdout, "%s  %s  Bot=%s  Project=%s  [%s]  %s\n",
			th.ID, th.Kind, scheduleBotName(snap, th.BotID), defaultDash(threadProjectName(snap, th)), threadRuntimeState(snap, th.ID), th.Title)
	}
	if count == 0 {
		_, _ = fmt.Fprintln(stdout, "没有开放话题")
	}
	return exitCodeOK
}

func runThreadCreate(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("thread create", flag.ContinueOnError)
	fs.SetOutput(stderr)
	title := fs.String("title", "", "话题标题")
	project := fs.String("project", "", "所属项目 ID 或名称")
	targetDir := fs.String("target-dir", "", "话题运行目标目录")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() != 1 {
		return failCLI(stderr, "%s", threadCmdUsage)
	}
	bot, snap, ok := resolveBotForCLI(fs.Arg(0), stderr)
	if !ok {
		return exitCodeErr
	}
	params := map[string]any{"botId": bot.ID}
	if v := strings.TrimSpace(*title); v != "" {
		params["title"] = v
	}
	if v := strings.TrimSpace(*project); v != "" {
		p, err := resolveProjectArg(snap, v)
		if err != nil {
			return failCLI(stderr, "%v", err)
		}
		params["projectId"] = p.ID
	}
	if v := strings.TrimSpace(*targetDir); v != "" {
		params["targetDir"] = v
	}
	th, err := callThreadRPC(protocol.MethodCreateThread, params)
	if err != nil {
		return failCLI(stderr, "创建话题失败：%v", err)
	}
	_, _ = fmt.Fprintf(stdout, "已创建话题「%s」（%s，Bot=%s）\n", th.Title, th.ID, bot.Name)
	return exitCodeOK
}

func callThreadRPC(method string, params map[string]any) (*protocol.Thread, error) {
	reply, err := callRPC(method, params)
	if err != nil {
		return nil, err
	}
	if reply.Kind != protocol.ReplyKindThread || reply.Thread == nil {
		return nil, fmt.Errorf("lulubot server 返回了非预期的应答类型")
	}
	return reply.Thread, nil
}

func runThreadRename(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		return failCLI(stderr, "%s", threadCmdUsage)
	}
	newTitle := strings.TrimSpace(args[1])
	if newTitle == "" {
		return failCLI(stderr, "新标题不能为空")
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	th, ok := resolveThreadForCLI(snap, args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	updated, err := callThreadRPC(protocol.MethodRenameThread, map[string]any{"threadId": th.ID, "title": newTitle})
	if err != nil {
		return failCLI(stderr, "重命名话题失败：%v", err)
	}
	_, _ = fmt.Fprintf(stdout, "已重命名话题 %s：「%s」\n", updated.ID, updated.Title)
	return exitCodeOK
}

func runThreadClose(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		return failCLI(stderr, "%s", threadCmdUsage)
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	th, ok := resolveThreadForCLI(snap, args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	updated, err := callThreadRPC(protocol.MethodCloseThread, map[string]any{"threadId": th.ID})
	if err != nil {
		return failCLI(stderr, "关闭话题失败：%v", err)
	}
	_, _ = fmt.Fprintf(stdout, "已关闭话题「%s」（%s）\n", updated.Title, updated.ID)
	return exitCodeOK
}

// callListClosedThreads 调用 listClosedThreads RPC 获取一页已关闭话题。
func callListClosedThreads(projectID, cursor string, limit int) (protocol.ClosedThreadsResult, error) {
	params := map[string]any{"projectId": projectID}
	if cursor != "" {
		params["cursor"] = cursor
	}
	if limit > 0 {
		params["limit"] = limit
	}
	reply, err := callRPC(protocol.MethodListClosedThreads, params)
	if err != nil {
		return protocol.ClosedThreadsResult{}, err
	}
	if reply.Kind != protocol.ReplyKindClosedThreads || reply.ClosedThreads == nil {
		return protocol.ClosedThreadsResult{}, fmt.Errorf("lulubot server 返回了非预期的应答类型")
	}
	return *reply.ClosedThreads, nil
}

// fetchAllClosedThreads 按 cursor 翻页拉取指定项目全部已关闭话题。
func fetchAllClosedThreads(projectID string) ([]protocol.Thread, error) {
	var all []protocol.Thread
	cursor := ""
	seenCursors := map[string]struct{}{}
	for {
		page, err := callListClosedThreads(projectID, cursor, 100)
		if err != nil {
			return nil, err
		}
		all = append(all, page.ClosedThreads...)
		if page.NextCursor == nil || *page.NextCursor == "" {
			return all, nil
		}
		if _, exists := seenCursors[*page.NextCursor]; exists {
			return nil, fmt.Errorf("分页游标重复：%s", *page.NextCursor)
		}
		seenCursors[*page.NextCursor] = struct{}{}
		cursor = *page.NextCursor
	}
}

// resolveClosedThreadForCLI 在全部项目的已关闭话题中按 ID / 前缀 / 标题解析目标话题；找不到时原样返回输入。
func resolveClosedThreadForCLI(snap protocol.EngineSnapshot, target string) (string, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return "", fmt.Errorf("请指定话题 ID 或标题")
	}
	var matched []protocol.Thread
	seen := map[string]struct{}{}
	for _, p := range snap.Projects {
		closed, err := fetchAllClosedThreads(p.ID)
		if err != nil {
			return "", err
		}
		for _, th := range closed {
			if th.ID != t && !strings.HasPrefix(th.ID, t) && !strings.EqualFold(th.Title, t) {
				continue
			}
			if _, ok := seen[th.ID]; ok {
				continue
			}
			seen[th.ID] = struct{}{}
			matched = append(matched, th)
		}
	}
	switch len(matched) {
	case 0:
		// 未命中已关闭话题时尝试按开放话题（含默认话题）解析，交由服务端给出明确拒绝原因
		if th, err := resolveThreadArg(snap, t); err == nil {
			return th.ID, nil
		}
		return t, nil
	case 1:
		return matched[0].ID, nil
	default:
		ids := make([]string, 0, len(matched))
		for _, th := range matched {
			ids = append(ids, th.ID+"("+th.Title+")")
		}
		return "", fmt.Errorf("已关闭话题「%s」匹配到多个话题，请改用完整 ID：%s", t, strings.Join(ids, "、"))
	}
}

func runThreadReopen(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		return failCLI(stderr, "%s", threadCmdUsage)
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	threadID, err := resolveClosedThreadForCLI(snap, args[0])
	if err != nil {
		return failCLI(stderr, "%v", err)
	}
	updated, err := callThreadRPC(protocol.MethodReopenThread, map[string]any{"threadId": threadID})
	if err != nil {
		return failCLI(stderr, "重新打开话题失败：%v", err)
	}
	_, _ = fmt.Fprintf(stdout, "已重新打开话题「%s」（%s）\n", updated.Title, updated.ID)
	return exitCodeOK
}
