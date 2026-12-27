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
  lulubot thread list [Bot] [--project <项目>]                                      列出开放话题
  lulubot thread create <Bot> [--title <标题>] [--project <项目>] [--target-dir <目录>]  新建话题
  lulubot thread rename <话题> <新标题>                                             重命名话题
  lulubot thread close <话题>                                                       关闭话题
`

// 话题运行态与缺省展示常量。
const (
	// threadStateEmpty 话题当前无运行态时的展示占位。
	threadStateEmpty = "-"
)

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
	default:
		return failCLI(stderr, "未知 thread 子命令：%s\n%s", sub, threadCmdUsage)
	}
}

// resolveThreadArg 按话题 ID、唯一 ID 前缀或唯一标题解析话题。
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
	var prefixMatched []protocol.Thread
	for _, th := range snap.Threads {
		if strings.HasPrefix(th.ID, t) {
			prefixMatched = append(prefixMatched, th)
		}
	}
	if len(prefixMatched) == 1 {
		return prefixMatched[0], nil
	}
	if len(prefixMatched) > 1 {
		return protocol.Thread{}, fmt.Errorf("话题 ID 前缀「%s」匹配到多个话题，请改用完整 ID：%s", t, threadIDList(prefixMatched))
	}
	var titleMatched []protocol.Thread
	for _, th := range snap.Threads {
		if strings.EqualFold(th.Title, t) {
			titleMatched = append(titleMatched, th)
		}
	}
	if len(titleMatched) == 1 {
		return titleMatched[0], nil
	}
	if len(titleMatched) > 1 {
		return protocol.Thread{}, fmt.Errorf("话题标题「%s」匹配到多个话题，请改用完整 ID：%s", t, threadIDList(titleMatched))
	}
	return protocol.Thread{}, fmt.Errorf("找不到话题「%s」", target)
}

func threadIDList(threads []protocol.Thread) string {
	ids := make([]string, 0, len(threads))
	for _, th := range threads {
		ids = append(ids, th.ID+"("+th.Title+")")
	}
	return strings.Join(ids, "、")
}

func resolveProjectArg(snap protocol.EngineSnapshot, target string) (protocol.Project, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return protocol.Project{}, fmt.Errorf("请指定项目 ID 或名称")
	}
	for _, p := range snap.Projects {
		if p.ID == t {
			return p, nil
		}
	}
	for _, p := range snap.Projects {
		if strings.EqualFold(p.Name, t) {
			return p, nil
		}
	}
	var matched []protocol.Project
	for _, p := range snap.Projects {
		if strings.HasPrefix(p.ID, t) {
			matched = append(matched, p)
		}
	}
	if len(matched) == 1 {
		return matched[0], nil
	}
	return protocol.Project{}, fmt.Errorf("找不到项目「%s」", target)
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
	if st, ok := snap.ThreadStatuses[threadID]; ok && st.State != "" {
		return st.State
	}
	return threadStateEmpty
}

func runThreadList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("thread list", flag.ContinueOnError)
	fs.SetOutput(stderr)
	projectFilter := fs.String("project", "", "只列出指定项目的话题")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 1 {
		_, _ = io.WriteString(stderr, threadCmdUsage)
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	var botID string
	if fs.NArg() == 1 {
		bot, err := resolveBotArg(fs.Arg(0), snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		botID = bot.ID
	}
	var projectID string
	if strings.TrimSpace(*projectFilter) != "" {
		p, err := resolveProjectArg(snap, *projectFilter)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		projectID = p.ID
	}
	count := 0
	for _, th := range snap.Threads {
		if !th.IsOpen() {
			continue
		}
		if botID != "" && th.BotID != botID {
			continue
		}
		if projectID != "" && (th.ProjectID == nil || *th.ProjectID != projectID) {
			continue
		}
		count++
		projectName := defaultDash(threadProjectName(snap, th))
		_, _ = fmt.Fprintf(stdout, "%s  %s  Bot=%s  Project=%s  [%s]  %s\n",
			th.ID, th.Kind, scheduleBotName(snap, th.BotID), projectName, threadRuntimeState(snap, th.ID), th.Title)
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
		_, _ = io.WriteString(stderr, threadCmdUsage)
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	bot, err := resolveBotArg(fs.Arg(0), snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	params := map[string]any{"botId": bot.ID}
	if v := strings.TrimSpace(*title); v != "" {
		params["title"] = v
	}
	if v := strings.TrimSpace(*project); v != "" {
		p, err := resolveProjectArg(snap, v)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		params["projectId"] = p.ID
	}
	if v := strings.TrimSpace(*targetDir); v != "" {
		params["targetDir"] = v
	}
	reply, err := callRPC(protocol.MethodCreateThread, params)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "创建话题失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindThread || reply.Thread == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已创建话题「%s」（%s，Bot=%s）\n", reply.Thread.Title, reply.Thread.ID, bot.Name)
	return exitCodeOK
}

func runThreadRename(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		_, _ = io.WriteString(stderr, threadCmdUsage)
		return exitCodeErr
	}
	newTitle := strings.TrimSpace(args[1])
	if newTitle == "" {
		_, _ = fmt.Fprintln(stderr, "新标题不能为空")
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	th, err := resolveThreadArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	reply, err := callRPC(protocol.MethodRenameThread, map[string]any{"threadId": th.ID, "title": newTitle})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "重命名话题失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindThread || reply.Thread == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已重命名话题 %s：「%s」\n", reply.Thread.ID, reply.Thread.Title)
	return exitCodeOK
}

func runThreadClose(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, threadCmdUsage)
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	th, err := resolveThreadArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	reply, err := callRPC(protocol.MethodCloseThread, map[string]any{"threadId": th.ID})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "关闭话题失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindThread || reply.Thread == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已关闭话题「%s」（%s）\n", reply.Thread.Title, reply.Thread.ID)
	return exitCodeOK
}
