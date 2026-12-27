package main

import (
	"flag"
	"fmt"
	"io"
	"sort"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 会话、卡片与子代理子命令帮助说明及常量。
const (
	// sessionCmdUsage session 相关命令集合帮助说明。
	sessionCmdUsage = `用法：
  lulubot task retry <任务ID>                                       重试失败任务
  lulubot task cancel <任务ID>                                      取消进行中任务
  lulubot chat history <Bot|会话ID> [--before <任务ID>] [-n 条数]     查看会话历史消息
  lulubot chat search <关键词> [--conversation <Bot|会话ID>] [-n 条数] 搜索会话消息
  lulubot chat stop <会话ID>                                        停止会话当前运行
  lulubot chat read <Bot|会话ID> [--at <RFC3339时间>]               标记会话已读
  lulubot chat unread <Bot|会话ID>                                  标记会话未读
  lulubot chat pin <会话ID>                                         置顶会话
  lulubot chat unpin <会话ID>                                       取消置顶会话
  lulubot chat open-rex <Bot> [--thread <会话>]                     在 Mac Rex 中打开 Bot 主会话或指定会话终端
  lulubot surface list [--bot <Bot>]                                列出交互卡片
  lulubot surface submit <卡片ID> <动作名> [--data JSON] [--context JSON] 提交卡片动作
  lulubot surface dismiss <卡片ID>                                  关闭卡片
  lulubot subagent list [--bot <Bot>]                               列出编码子代理
  lulubot subagent stop <子代理名称>                                停止编码子代理
`
	// taskIDWidth chat history 输出中任务 ID 的最大展示宽度。
	taskIDWidth = 18
)

func runTask(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, sessionCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	if len(rest) != 1 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	task, err := resolveTaskArg(snap, rest[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	switch sub {
	case "retry":
		if _, err := callRPC(protocol.MethodRetryTask, map[string]any{"task": task}); err != nil {
			_, _ = fmt.Fprintf(stderr, "重试任务失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "已重试任务 %s\n", task.ID)
		return exitCodeOK
	case "cancel":
		if _, err := callRPC(protocol.MethodCancelTask, map[string]any{"task": task}); err != nil {
			_, _ = fmt.Fprintf(stderr, "取消任务失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "已取消任务 %s\n", task.ID)
		return exitCodeOK
	default:
		_, _ = fmt.Fprintf(stderr, "未知 task 子命令：%s\n%s", sub, sessionCmdUsage)
		return exitCodeErr
	}
}

func runChat(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, sessionCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "history":
		return runChatHistory(rest, stdout, stderr)
	case "search":
		return runChatSearch(rest, stdout, stderr)
	case "stop":
		return runChatStop(rest, stdout, stderr)
	case "read":
		return runChatRead(rest, stdout, stderr)
	case "unread":
		return runChatUnread(rest, stdout, stderr)
	case "pin":
		return runChatPin(rest, true, stdout, stderr)
	case "unpin":
		return runChatPin(rest, false, stdout, stderr)
	case "open-rex":
		return runChatOpenRex(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 chat 子命令：%s\n%s", sub, sessionCmdUsage)
		return exitCodeErr
	}
}

func runChatHistory(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	target := args[0]
	fs := flag.NewFlagSet("chat history", flag.ContinueOnError)
	fs.SetOutput(stderr)
	before := fs.String("before", "", "分页游标：只取该任务 ID 之前的历史")
	limit := fs.Int("n", cliDefaultHistoryLimit, "返回条数")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 || *limit <= 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	convID := resolveConversationID(snap, target)
	params := map[string]any{"threadId": convID, "limit": *limit}
	if strings.TrimSpace(*before) != "" {
		params["beforeTaskId"] = strings.TrimSpace(*before)
	}
	reply, err := callRPC(protocol.MethodTaskHistory, params)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "读取历史失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindTaskHistory || reply.TaskHistory == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	page := reply.TaskHistory
	if len(page.Tasks) == 0 {
		_, _ = fmt.Fprintln(stdout, "没有历史消息")
		return exitCodeOK
	}
	for _, tk := range page.Tasks {
		printTaskBlock(stdout, tk)
	}
	if page.HasMore {
		_, _ = fmt.Fprintf(stdout, "（还有更早的历史，可用 --before %s 继续查看）\n", page.Tasks[0].ID)
	}
	return exitCodeOK
}

func printTaskBlock(w io.Writer, tk protocol.DispatchTask) {
	ts := tk.CreatedAt.Local().Format(taskTimeLayout)
	id := tk.ID
	if len(id) > taskIDWidth {
		id = id[:taskIDWidth]
	}
	_, _ = fmt.Fprintf(w, "%s  %s  %s  %s  %s\n", ts, id, tk.Status, tk.BotName, tk.UserFacingPrompt())
	if tk.Reply != nil {
		_, _ = fmt.Fprintf(w, "    ↳ %s\n", tk.Reply.Text)
	}
	if tk.ErrorMessage != nil && strings.TrimSpace(*tk.ErrorMessage) != "" {
		_, _ = fmt.Fprintf(w, "    ! %s\n", *tk.ErrorMessage)
	}
}

func runChatSearch(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	query := args[0]
	fs := flag.NewFlagSet("chat search", flag.ContinueOnError)
	fs.SetOutput(stderr)
	conversation := fs.String("conversation", "", "限定会话（Bot 名或会话 ID）")
	limit := fs.Int("n", cliDefaultSearchLimit, "返回条数")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 || *limit <= 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	params := map[string]any{"query": query, "limit": *limit}
	if strings.TrimSpace(*conversation) != "" {
		snap, err := fetchSnapshot("")
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		params["threadId"] = resolveConversationID(snap, *conversation)
	}
	reply, err := callRPC(protocol.MethodSearchMessages, params)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "搜索失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindSearchMessages || reply.SearchMessages == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	page := reply.SearchMessages
	if page.TotalHits == 0 {
		_, _ = fmt.Fprintln(stdout, "没有匹配的消息")
		return exitCodeOK
	}
	for _, conv := range page.Conversations {
		_, _ = fmt.Fprintf(stdout, "【%s】（%s，命中 %d 条）\n", conv.Name, conv.ConversationID, conv.TotalHits)
		for _, hit := range conv.Hits {
			ts := hit.CreatedAt.Local().Format(taskTimeLayout)
			_, _ = fmt.Fprintf(stdout, "  %s  %s/%s  %s\n", ts, hit.Role, hit.Kind, previewLine(hit.Text))
		}
	}
	if page.HasMore {
		_, _ = fmt.Fprintln(stdout, "（结果已截断，可缩小关键词或增加 -n）")
	}
	return exitCodeOK
}

func runChatStop(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	convID := resolveConversationID(snap, args[0])
	if _, err := callRPC(protocol.MethodStopConversation, map[string]any{"threadId": convID}); err != nil {
		_, _ = fmt.Fprintf(stderr, "停止会话失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已停止会话 %s 的当前运行\n", convID)
	return exitCodeOK
}

func runChatRead(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	target := args[0]
	fs := flag.NewFlagSet("chat read", flag.ContinueOnError)
	fs.SetOutput(stderr)
	atRaw := fs.String("at", "", "已读时间点（RFC3339，默认当前时间）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	at := protocol.NowTimestamp()
	if strings.TrimSpace(*atRaw) != "" {
		parsed, err := protocol.ParseTimestamp(strings.TrimSpace(*atRaw))
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "--at 时间格式不合法：%v\n", err)
			return exitCodeErr
		}
		at = parsed
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	convID := resolveConversationID(snap, target)
	if _, err := callRPC(protocol.MethodMarkRead, map[string]any{"threadId": convID, "at": at}); err != nil {
		_, _ = fmt.Fprintf(stderr, "标记已读失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已把会话 %s 标记为已读\n", convID)
	return exitCodeOK
}

func runChatUnread(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	convID := resolveConversationID(snap, args[0])
	if _, err := callRPC(protocol.MethodMarkUnread, map[string]any{"threadId": convID}); err != nil {
		_, _ = fmt.Fprintf(stderr, "标记未读失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已把会话 %s 标记为未读\n", convID)
	return exitCodeOK
}

func runChatPin(args []string, pinned bool, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	convID := resolveConversationID(snap, args[0])
	if _, err := callRPC(protocol.MethodSetConversationPinned, map[string]any{"threadId": convID, "pinned": pinned}); err != nil {
		_, _ = fmt.Fprintf(stderr, "设置置顶失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "会话 %s：%s\n", convID, formatBoolLabel(pinned, "已置顶", "已取消置顶"))
	return exitCodeOK
}

func runChatOpenRex(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("chat open-rex", flag.ContinueOnError)
	fs.SetOutput(stderr)
	threadTarget := fs.String("thread", "", "要在 Rex 中打开的目标会话 ID 或标题（缺省打开 Bot 主会话）")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() != 1 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	bot, snap, ok := resolveBotForCLI(fs.Arg(0), stderr)
	if !ok {
		return exitCodeErr
	}
	params := map[string]any{"bot": bot}
	if target := strings.TrimSpace(*threadTarget); target != "" {
		thread, err := resolveThreadArg(snap, target)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		if thread.BotID != bot.ID {
			_, _ = fmt.Fprintf(stderr, "会话「%s」不属于 Bot「%s」\n", thread.ID, bot.Name)
			return exitCodeErr
		}
		params["threadId"] = thread.ID
	}
	if _, err := callRPC(protocol.MethodOpenInRex, params); err != nil {
		_, _ = fmt.Fprintf(stderr, "在 Rex 中打开失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已在 Rex 中打开「%s」的会话终端\n", bot.Name)
	return exitCodeOK
}

func runSurface(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, sessionCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runSurfaceList(rest, stdout, stderr)
	case "submit":
		return runSurfaceSubmit(rest, stdout, stderr)
	case "dismiss":
		return runSurfaceDismiss(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 surface 子命令：%s\n%s", sub, sessionCmdUsage)
		return exitCodeErr
	}
}

func runSurfaceList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("surface list", flag.ContinueOnError)
	fs.SetOutput(stderr)
	botFilter := fs.String("bot", "", "只列出指定 Bot 的卡片")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	var botID string
	if strings.TrimSpace(*botFilter) != "" {
		bot, err := resolveBotArg(*botFilter, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		botID = bot.ID
	}
	surfaces := append([]protocol.BotSurface(nil), snap.Surfaces...)
	sort.Slice(surfaces, func(i, j int) bool {
		return surfaces[i].CreatedAt.Before(surfaces[j].CreatedAt.Time)
	})
	count := 0
	for _, sf := range surfaces {
		if botID != "" && sf.BotID != botID {
			continue
		}
		count++
		_, _ = fmt.Fprintf(stdout, "%s  %s/%s  Bot=%s  %s\n", sf.ID, sf.Mode, sf.Status, scheduleBotName(snap, sf.BotID), defaultDash(formatOptionalText(sf.Title)))
	}
	if count == 0 {
		_, _ = fmt.Fprintln(stdout, "没有交互卡片")
	}
	return exitCodeOK
}

func runSurfaceSubmit(args []string, stdout, stderr io.Writer) int {
	if len(args) < 2 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	surfaceRef := args[0]
	actionName := strings.TrimSpace(args[1])
	fs := flag.NewFlagSet("surface submit", flag.ContinueOnError)
	fs.SetOutput(stderr)
	dataRaw := fs.String("data", "", "回调数据 JSON 对象")
	contextRaw := fs.String("context", "", "回调上下文 JSON 对象")
	if err := fs.Parse(args[2:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 || actionName == "" {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	data, err := parseA2UIMap("--data", *dataRaw)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	ctx, err := parseA2UIMap("--context", *contextRaw)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	surface, err := resolveSurfaceArg(snap, surfaceRef)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	params := map[string]any{"surface": surface, "actionName": actionName}
	if data != nil {
		params["data"] = data
	}
	if ctx != nil {
		params["context"] = ctx
	}
	if _, err := callRPC(protocol.MethodSubmitSurfaceAction, params); err != nil {
		_, _ = fmt.Fprintf(stderr, "提交卡片动作失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已提交卡片 %s 的动作：%s\n", surface.ID, actionName)
	return exitCodeOK
}

func runSurfaceDismiss(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	surface, err := resolveSurfaceArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodDismissSurface, map[string]any{"surface": surface}); err != nil {
		_, _ = fmt.Fprintf(stderr, "关闭卡片失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已关闭卡片 %s\n", surface.ID)
	return exitCodeOK
}

func runSubagent(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, sessionCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runSubagentList(rest, stdout, stderr)
	case "stop":
		if len(rest) != 1 {
			_, _ = io.WriteString(stderr, sessionCmdUsage)
			return exitCodeErr
		}
		if _, err := callRPC(protocol.MethodStopSubagent, map[string]any{"name": strings.TrimSpace(rest[0])}); err != nil {
			_, _ = fmt.Fprintf(stderr, "停止子代理失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "已停止子代理 %s\n", rest[0])
		return exitCodeOK
	default:
		_, _ = fmt.Fprintf(stderr, "未知 subagent 子命令：%s\n%s", sub, sessionCmdUsage)
		return exitCodeErr
	}
}

func runSubagentList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("subagent list", flag.ContinueOnError)
	fs.SetOutput(stderr)
	botFilter := fs.String("bot", "", "只列出指定 Bot 的子代理")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = io.WriteString(stderr, sessionCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	var botID string
	if strings.TrimSpace(*botFilter) != "" {
		bot, err := resolveBotArg(*botFilter, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		botID = bot.ID
	}
	threadOwner := make(map[string]string, len(snap.Threads))
	for _, th := range snap.Threads {
		threadOwner[th.ID] = th.BotID
	}
	threadIDs := make([]string, 0, len(snap.SubagentsByThread))
	for id := range snap.SubagentsByThread {
		threadIDs = append(threadIDs, id)
	}
	sort.Strings(threadIDs)
	count := 0
	for _, id := range threadIDs {
		ownerID := threadOwner[id]
		if ownerID == "" {
			ownerID = id
		}
		if botID != "" && ownerID != botID {
			continue
		}
		for _, info := range snap.SubagentsByThread[id] {
			count++
			live := "已结束"
			if info.IsLive {
				live = "运行中"
			}
			state := info.Status.State
			if state == "" {
				state = "-"
			}
			_, _ = fmt.Fprintf(stdout, "%s  Bot=%s  Thread=%s  [%s/%s]  Agent=%s  %s  %s\n",
				info.Name, scheduleBotName(snap, ownerID), id, live, state, info.AgentID, defaultDash(info.CWD), formatOptionalText(info.Reason))
		}
	}
	if count == 0 {
		_, _ = fmt.Fprintln(stdout, "没有编码子代理")
	}
	return exitCodeOK
}
