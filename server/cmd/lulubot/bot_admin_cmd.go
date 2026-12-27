package main

import (
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// bot 管理子命令帮助与提示常量。
const (
	// botAdminUsage bot 管理子命令的补充帮助说明。
	botAdminUsage = `  lulubot bot list                                                                                 列出全部 Bot
  lulubot bot show <Bot>                                                                           查看 Bot 详情
  lulubot bot create --agent <Agent> [--lead]                                                      创建 Bot（或主助手 Lead）
  lulubot bot update <Bot> [--name <名>] [--summary <摘要>] [--avatar <头像>] [--model <模型>] [--effort <等级>] [--disabled-tool-groups a,b]  修改 Bot 配置
  lulubot bot delete <Bot> [--purge-data]                                                          删除 Bot（--purge-data 同时删除其数据）
  lulubot bot make-lead <Bot>                                                                      设为新的主助手
  lulubot bot switch-agent <Bot> <Agent>                                                           切换 Bot 绑定的 Agent（会重置会话上下文）
  lulubot bot reset-context <Bot>                                                                  重置 Bot 会话上下文
  lulubot bot answer <Bot> <文本>                                                                  回答 Bot 的阻塞提问
  lulubot bot permission <Bot> allow|deny                                                          响应 Bot 的权限确认
  lulubot bot im <show|set|remove|test> <Bot> ...                                                  IM 渠道查看、配置、移除与连通性测试
  lulubot bot im set <Bot> [--id <ID>] [--platform <类型>] [--enabled=false] [--show-in-desktop=false] [--receive-images=false] ...
  lulubot bot refresh-usage <Bot>                                                                 主动刷新 Bot 配额用量
`
)

func runBotList(stdout, stderr io.Writer) int {
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if len(snap.Bots) == 0 {
		_, _ = fmt.Fprintln(stdout, "还没有 Bot")
		return exitCodeOK
	}
	for _, b := range snap.Bots {
		leadMark := " "
		if b.IsLead {
			leadMark = "★"
		}
		state := protocol.BotStateOffline
		if st := botAggregateState(snap, b.ID); st != "" {
			state = st
		}
		_, _ = fmt.Fprintf(stdout, "%s %s  %s  [%s]  %s  %s\n", leadMark, b.ID, b.Name, b.AgentID, state, formatOptionalText(b.Summary))
	}
	return exitCodeOK
}

func runBotShow(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	b, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	state := protocol.BotStateOffline
	if st := botThreadState(snap, b.ID); st.State != "" {
		state = st.State
	}
	_, _ = fmt.Fprintf(stdout, "ID：%s\n名称：%s\nAgent：%s\n主助手：%s\n状态：%s\n",
		b.ID, b.Name, b.AgentID, formatBoolLabel(b.IsLead, "是", "否"), state)
	_, _ = fmt.Fprintf(stdout, "工作区：%s\n记忆命名空间：%s\n", b.WorkspacePath, b.MemoryNamespace)
	_, _ = fmt.Fprintf(stdout, "模型：%s\n推理等级：%s\n摘要：%s\n",
		defaultDash(formatOptionalText(b.Model)), defaultDash(formatOptionalText(b.Effort)), defaultDash(formatOptionalText(b.Summary)))
	if len(b.EnabledMCPs) > 0 {
		_, _ = fmt.Fprintf(stdout, "启用 MCP：%s\n", strings.Join(b.EnabledMCPs, "、"))
	}
	if len(b.EnabledSkills) > 0 {
		_, _ = fmt.Fprintf(stdout, "启用技能：%s\n", strings.Join(b.EnabledSkills, "、"))
	}
	if len(b.DisabledToolGroups) > 0 {
		_, _ = fmt.Fprintf(stdout, "禁用工具组：%s\n", strings.Join(b.DisabledToolGroups, "、"))
	}
	if len(b.IMChannels) > 0 {
		_, _ = fmt.Fprintf(stdout, "IM 渠道：%d 个\n", len(b.IMChannels))
	}
	_, _ = fmt.Fprintf(stdout, "创建时间：%s\n", b.CreatedAt.Local().Format(cliDetailTimeLayout))
	return exitCodeOK
}

func runBotCreate(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("bot create", flag.ContinueOnError)
	fs.SetOutput(stderr)
	agentID := fs.String("agent", "", "绑定的 Agent ID（必填）")
	asLead := fs.Bool("lead", false, "创建为主助手 Lead Bot")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if strings.TrimSpace(*agentID) == "" {
		_, _ = fmt.Fprintf(stderr, "请通过 --agent 指定 Agent\n%s", botAdminUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	agent, err := resolveAgentArg(*agentID, snap.Agents)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	method := protocol.MethodCreateBot
	if *asLead {
		method = protocol.MethodCreateLead
	}
	reply, err := callRPC(method, map[string]any{"agent": agent})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "创建 Bot 失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindBot || reply.Bot == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已创建 Bot「%s」（%s，Agent：%s）\n", reply.Bot.Name, reply.Bot.ID, reply.Bot.AgentID)
	return exitCodeOK
}

func runBotUpdate(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	fs := flag.NewFlagSet("bot update", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "", "新名称")
	summary := fs.String("summary", "", "新摘要（传空串清除）")
	avatar := fs.String("avatar", "", "新头像（传空串清除）")
	model := fs.String("model", "", "指定模型（传空串跟随 Agent 默认）")
	effort := fs.String("effort", "", "指定推理等级（传空串跟随 Agent 默认）")
	disabledToolGroups := fs.String("disabled-tool-groups", "", "禁用的工具组，逗号分隔（传空串清空）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) { visited[f.Name] = true })
	if len(visited) == 0 {
		_, _ = fmt.Fprintln(stderr, "没有指定要修改的字段")
		return exitCodeErr
	}

	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(botTarget, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if visited["name"] {
		if strings.TrimSpace(*name) == "" {
			_, _ = fmt.Fprintln(stderr, "名称不能为空")
			return exitCodeErr
		}
		bot.Name = strings.TrimSpace(*name)
	}
	if visited["summary"] {
		bot.Summary = optionalTrimmedString(*summary)
	}
	if visited["avatar"] {
		bot.Avatar = optionalTrimmedString(*avatar)
	}
	if visited["model"] {
		bot.Model = optionalTrimmedString(*model)
	}
	if visited["effort"] {
		bot.Effort = optionalTrimmedString(*effort)
	}
	if visited["disabled-tool-groups"] {
		groups := splitCommaList(*disabledToolGroups)
		if err := protocol.ValidateDisabledToolGroups(groups); err != nil {
			_, _ = fmt.Fprintf(stderr, "禁用工具组不合法：%v\n", err)
			return exitCodeErr
		}
		bot.DisabledToolGroups = groups
	}
	if _, err := callRPC(protocol.MethodUpdateBot, map[string]any{"bot": bot}); err != nil {
		_, _ = fmt.Fprintf(stderr, "更新 Bot 失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已更新 Bot「%s」（%s）\n", bot.Name, bot.ID)
	return exitCodeOK
}

func runBotDelete(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	fs := flag.NewFlagSet("bot delete", flag.ContinueOnError)
	fs.SetOutput(stderr)
	purgeData := fs.Bool("purge-data", false, "同时删除该 Bot 的工作区、记忆、任务与制品等数据")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(botTarget, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if bot.IsLead {
		_, _ = fmt.Fprintln(stderr, "主助手不能删除，请先把其他 Bot 设为主助手")
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": *purgeData}); err != nil {
		_, _ = fmt.Fprintf(stderr, "删除 Bot 失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已删除 Bot「%s」（%s）\n", bot.Name, bot.ID)
	return exitCodeOK
}

func runBotMakeLead(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodMakeLead, map[string]any{"bot": bot}); err != nil {
		_, _ = fmt.Fprintf(stderr, "设为主助手失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已把「%s」（%s）设为主助手\n", bot.Name, bot.ID)
	return exitCodeOK
}

func runBotSwitchAgent(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	agent, err := resolveAgentArg(args[1], snap.Agents)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodSwitchBotAgent, map[string]any{"bot": bot, "agent": agent}); err != nil {
		_, _ = fmt.Fprintf(stderr, "切换 Agent 失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已把「%s」切换到 Agent %s\n", bot.Name, agent.ID)
	return exitCodeOK
}

func runBotResetContext(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodResetBotContext, map[string]any{"bot": bot}); err != nil {
		_, _ = fmt.Fprintf(stderr, "重置上下文失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已重置「%s」的会话上下文\n", bot.Name)
	return exitCodeOK
}

func runBotAnswer(args []string, stdout, stderr io.Writer) int {
	if len(args) < 2 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	text := strings.Join(args[1:], " ")
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodAnswerBlocked, map[string]any{"threadId": resolveConversationID(snap, args[0]), "text": text}); err != nil {
		_, _ = fmt.Fprintf(stderr, "回答失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已回答「%s」的提问\n", bot.Name)
	return exitCodeOK
}

func runBotPermission(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	var allow bool
	switch strings.ToLower(strings.TrimSpace(args[1])) {
	case "allow", "yes", "true", "1":
		allow = true
	case "deny", "no", "false", "0":
		allow = false
	default:
		_, _ = fmt.Fprintf(stderr, "权限响应需为 allow 或 deny，收到：%s\n", args[1])
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodRespondToPermission, map[string]any{"threadId": resolveConversationID(snap, args[0]), "allow": allow}); err != nil {
		_, _ = fmt.Fprintf(stderr, "响应权限失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已响应「%s」的权限请求：%s\n", bot.Name, formatBoolLabel(allow, "允许", "拒绝"))
	return exitCodeOK
}

func optionalTrimmedString(raw string) *string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	return &trimmed
}

func splitCommaList(raw string) []string {
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		trimmed := strings.TrimSpace(p)
		if trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func defaultDash(raw string) string {
	if strings.TrimSpace(raw) == "" {
		return "-"
	}
	return raw
}
