package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// schedule 子命令帮助说明与 MCP 工具名常量。
const (
	scheduleCmdUsage = `用法：
  lulubot schedule list [Bot]                                       列出定时任务（指定 Bot 时只列该 Bot）
  lulubot schedule create <Bot> --name <名> --prompt <内容> (--cron <expr> | --in <秒> | --at <时间>)
                                [--session-mode isolated|main] [--max-runs N] [--rotate-runs N] [--delivery-thread <话题>]  创建定时任务
  lulubot schedule update <任务ID或名称> [--name <名>] [--prompt <内容>] [--cron <expr>] [--at <时间>]
                                [--enable | --disable] [--max-runs N] [--rotate-runs N]
                                [--delivery-thread <话题> | --clear-delivery-thread]                                 修改定时任务
  lulubot schedule run <任务ID或名称>                              立即触发一次
  lulubot schedule enable <任务ID或名称>                           启用
  lulubot schedule disable <任务ID或名称>                          暂停
  lulubot schedule delete <任务ID或名称>                           删除
`
	scheduleMCPCreateTool = "schedule_create"
	scheduleMCPUpdateTool = "schedule_update"
)

func runSchedule(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, scheduleCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runScheduleList(rest, stdout, stderr)
	case "create":
		return runScheduleCreate(rest, stdout, stderr)
	case "update":
		return runScheduleUpdate(rest, stdout, stderr)
	case "run":
		return runScheduleAction(rest, protocol.MethodRunScheduleNow, "已立即触发", stdout, stderr)
	case "enable":
		return runScheduleToggle(rest, false, stdout, stderr)
	case "disable":
		return runScheduleToggle(rest, true, stdout, stderr)
	case "delete":
		return runScheduleAction(rest, protocol.MethodDeleteSchedule, "已删除定时任务", stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 schedule 子命令：%s\n%s", sub, scheduleCmdUsage)
		return exitCodeErr
	}
}

func runScheduleList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("schedule list", flag.ContinueOnError)
	fs.SetOutput(stderr)
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 1 {
		_, _ = io.WriteString(stderr, scheduleCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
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
	count := 0
	for _, sc := range snap.Schedules {
		if botID != "" && sc.BotID != botID {
			continue
		}
		count++
		_, _ = fmt.Fprintf(stdout, "%s  %s  Bot=%s  %s  上次=%s  规则=%s  下次=%s  触发=%d\n",
			sc.ID,
			formatBoolLabel(sc.Enabled, "启用", "暂停"),
			scheduleBotName(snap, sc.BotID),
			sc.Name,
			formatScheduleLastStatus(sc.LastStatus),
			formatScheduleRule(sc),
			formatOptionalTime(sc.NextFireAt),
			sc.FireCount,
		)
		_, _ = fmt.Fprintf(stdout, "    指令：%s\n", previewLine(sc.Prompt))
	}
	if count == 0 {
		_, _ = fmt.Fprintln(stdout, "没有定时任务")
	}
	return exitCodeOK
}

func formatScheduleLastStatus(st *protocol.ScheduleRunStatus) string {
	if st == nil {
		return "-"
	}
	if st.Message != nil && strings.TrimSpace(*st.Message) != "" {
		return st.Type + "：" + *st.Message
	}
	return st.Type
}

func formatScheduleRule(sc protocol.BotSchedule) string {
	if sc.Kind.Type == "cron" && sc.Kind.Expression != nil {
		return "cron " + *sc.Kind.Expression
	}
	if sc.Kind.FireAt != nil {
		return "一次性 " + sc.Kind.FireAt.Local().Format(cliDetailTimeLayout)
	}
	return sc.Kind.Type
}

func runScheduleCreate(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, scheduleCmdUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	fs := flag.NewFlagSet("schedule create", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "", "任务名称（必填）")
	prompt := fs.String("prompt", "", "触发时发送给 Bot 的指令内容（必填）")
	cron := fs.String("cron", "", "5 段 Cron 表达式（本机时区）")
	delaySeconds := fs.Int("in", 0, "相对当前时间的延迟秒数（一次性任务）")
	fireAt := fs.String("at", "", "一次性触发的绝对时间（ISO-8601）")
	sessionMode := fs.String("session-mode", "", "执行会话模式：isolated 或 main")
	maxRuns := fs.Int("max-runs", 0, "最大触发次数")
	rotateRuns := fs.Int("rotate-runs", 0, "独立会话跑满多少轮后换新会话")
	deliveryThread := fs.String("delivery-thread", "", "主动 post 的投递目标话题（默认 Bot 默认话题）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	if strings.TrimSpace(*name) == "" || strings.TrimSpace(*prompt) == "" {
		_, _ = fmt.Fprintln(stderr, "--name 和 --prompt 必填")
		return exitCodeErr
	}
	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) { visited[f.Name] = true })
	ruleCount := 0
	arguments := map[string]any{
		"name":   strings.TrimSpace(*name),
		"prompt": strings.TrimSpace(*prompt),
	}
	if visited["cron"] {
		ruleCount++
		arguments["cron"] = strings.TrimSpace(*cron)
	}
	if visited["in"] {
		ruleCount++
		arguments["delay_seconds"] = *delaySeconds
	}
	if visited["at"] {
		ruleCount++
		arguments["fire_at"] = strings.TrimSpace(*fireAt)
	}
	if ruleCount != 1 {
		_, _ = fmt.Fprintln(stderr, "--cron、--in、--at 必须且只能指定一个")
		return exitCodeErr
	}
	if visited["session-mode"] {
		arguments["session_mode"] = strings.TrimSpace(*sessionMode)
	}
	if visited["max-runs"] {
		arguments["max_runs"] = *maxRuns
	}
	if visited["rotate-runs"] {
		arguments["session_rotate_runs"] = *rotateRuns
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
	if visited["delivery-thread"] && strings.TrimSpace(*deliveryThread) != "" {
		th, err := resolveThreadArg(snap, *deliveryThread)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		arguments["delivery_thread"] = th.ID
	}
	text, err := callMCPTool(bot.ID, scheduleMCPCreateTool, arguments)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "创建定时任务失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, text)
	return exitCodeOK
}

func runScheduleUpdate(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, scheduleCmdUsage)
		return exitCodeErr
	}
	fs := flag.NewFlagSet("schedule update", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "", "新的任务名称")
	prompt := fs.String("prompt", "", "新的触发指令内容")
	cron := fs.String("cron", "", "新的 5 段 Cron 表达式")
	fireAt := fs.String("at", "", "新的一次性触发时间（ISO-8601）")
	enable := fs.Bool("enable", false, "启用任务")
	disable := fs.Bool("disable", false, "暂停任务")
	maxRuns := fs.Int("max-runs", 0, "新的最大触发次数")
	rotateRuns := fs.Int("rotate-runs", 0, "新的换会话轮数")
	deliveryThread := fs.String("delivery-thread", "", "新的投递目标话题（传空字符串恢复默认）")
	clearDeliveryThread := fs.Bool("clear-delivery-thread", false, "清除投递目标话题并恢复默认")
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
	if visited["enable"] && visited["disable"] {
		_, _ = fmt.Fprintln(stderr, "--enable 和 --disable 不能同时指定")
		return exitCodeErr
	}
	if visited["cron"] && visited["at"] {
		_, _ = fmt.Fprintln(stderr, "--cron 和 --at 不能同时指定")
		return exitCodeErr
	}
	if *clearDeliveryThread && visited["delivery-thread"] {
		_, _ = fmt.Fprintln(stderr, "--clear-delivery-thread 和 --delivery-thread 不能同时指定")
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	sc, err := resolveScheduleArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	arguments := map[string]any{"id": sc.ID}
	if visited["name"] {
		arguments["name"] = strings.TrimSpace(*name)
	}
	if visited["prompt"] {
		arguments["prompt"] = strings.TrimSpace(*prompt)
	}
	if visited["cron"] {
		arguments["cron"] = strings.TrimSpace(*cron)
	}
	if visited["at"] {
		arguments["fire_at"] = strings.TrimSpace(*fireAt)
	}
	if visited["enable"] {
		arguments["enabled"] = *enable
	}
	if visited["disable"] {
		arguments["enabled"] = !*disable
	}
	if visited["max-runs"] {
		arguments["max_runs"] = *maxRuns
	}
	if visited["rotate-runs"] {
		arguments["session_rotate_runs"] = *rotateRuns
	}
	if *clearDeliveryThread {
		arguments["delivery_thread"] = ""
	} else if visited["delivery-thread"] {
		if strings.TrimSpace(*deliveryThread) == "" {
			arguments["delivery_thread"] = ""
		} else {
			th, err := resolveThreadArg(snap, *deliveryThread)
			if err != nil {
				_, _ = fmt.Fprintf(stderr, "%v\n", err)
				return exitCodeErr
			}
			arguments["delivery_thread"] = th.ID
		}
	}
	text, err := callMCPTool(sc.BotID, scheduleMCPUpdateTool, arguments)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "修改定时任务失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, text)
	return exitCodeOK
}

func runScheduleAction(args []string, method, successPrefix string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, scheduleCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	sc, err := resolveScheduleArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(method, map[string]any{"schedule": sc}); err != nil {
		_, _ = fmt.Fprintf(stderr, "操作定时任务失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "%s：%s（%s）\n", successPrefix, sc.Name, sc.ID)
	return exitCodeOK
}

func runScheduleToggle(args []string, wantDisable bool, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, scheduleCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	sc, err := resolveScheduleArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	// toggleScheduleEnabled 为翻转操作，仅在当前状态与目标不一致时调用
	wantEnabled := !wantDisable
	if sc.Enabled != wantEnabled {
		if _, err := callRPC(protocol.MethodToggleScheduleEnabled, map[string]any{"schedule": sc}); err != nil {
			_, _ = fmt.Fprintf(stderr, "切换定时任务状态失败：%v\n", err)
			return exitCodeErr
		}
	}
	_, _ = fmt.Fprintf(stdout, "定时任务「%s」（%s）已%s\n", sc.Name, sc.ID, formatBoolLabel(wantEnabled, "启用", "暂停"))
	return exitCodeOK
}

func callMCPTool(botID, tool string, arguments map[string]any) (string, error) {
	raw, err := json.Marshal(arguments)
	if err != nil {
		return "", err
	}
	reply, err := callRPC(protocol.MethodMCPCall, map[string]any{
		"botId":     botID,
		"tool":      tool,
		"arguments": string(raw),
	})
	if err != nil {
		return "", err
	}
	if reply.Kind != protocol.ReplyKindText || reply.Text == nil {
		return "", fmt.Errorf("lulubot server 返回了非预期的应答类型")
	}
	return *reply.Text, nil
}
