package main

import (
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// project 子命令帮助说明与常量。
const (
	// projectCmdUsage 项目子命令帮助说明。
	projectCmdUsage = `用法：
  lulubot project list                                                   列出项目与看板卡片
  lulubot project show <项目>                                            查看项目详情与看板摘要
  lulubot project create --name <名> [--dir <目录>] [--lead <Bot>]         新建项目（默认全局 Lead）
  lulubot project update <项目> [--name <名>] [--dir <目录>] [--clear-dir] [--lead <Bot>]
  lulubot project invite <项目> <Bot>                                     邀请长期角色加入项目
  lulubot project remove-member <项目> <Bot>                              移除项目受邀成员
  lulubot project archive <项目> [--yes]                                  预检阻塞项并确认归档
`
)

func runProject(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, projectCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runProjectList(stdout, stderr)
	case "show":
		return runProjectShow(rest, stdout, stderr)
	case "create":
		return runProjectCreate(rest, stdout, stderr)
	case "update":
		return runProjectUpdate(rest, stdout, stderr)
	case "invite":
		return runProjectMember(rest, true, stdout, stderr)
	case "remove-member":
		return runProjectMember(rest, false, stdout, stderr)
	case "archive":
		return runProjectArchive(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 project 子命令：%s\n%s", sub, projectCmdUsage)
		return exitCodeErr
	}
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
	for _, p := range snap.Projects {
		if strings.HasPrefix(p.ID, t) {
			return p, nil
		}
	}
	return protocol.Project{}, fmt.Errorf("找不到项目「%s」", t)
}

func projectSummaryLine(p protocol.Project) string {
	dir := ""
	if p.Dir != nil {
		dir = *p.Dir
	}
	line := fmt.Sprintf("%s [%s] %s lead=%s", p.ID, p.Status, p.Name, p.LeadBotID)
	if len(p.MemberBotIDs) > 0 {
		line += " members=" + strings.Join(p.MemberBotIDs, ",")
	}
	if dir != "" {
		line += " dir=" + dir
	}
	return line
}

func runProjectList(stdout, stderr io.Writer) int {
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if len(snap.Projects) == 0 {
		_, _ = fmt.Fprintln(stdout, "暂无项目")
		return exitCodeOK
	}
	for _, p := range snap.Projects {
		_, _ = fmt.Fprintln(stdout, projectSummaryLine(p))
		board := snap.ProjectBoards[p.ID]
		for _, card := range board.Cards {
			_, _ = fmt.Fprintf(stdout, "  - %s [%s] %s (owner=%s)\n", card.ID, card.Status, card.Title, card.OwnerBotID)
		}
	}
	return exitCodeOK
}

func runProjectShow(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	p, err := resolveProjectArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, projectSummaryLine(p))
	board := snap.ProjectBoards[p.ID]
	for _, card := range board.Cards {
		_, _ = fmt.Fprintf(stdout, "  - %s [%s] rev=%d %s (owner=%s)\n", card.ID, card.Status, card.Rev, card.Title, card.OwnerBotID)
	}
	for thID, st := range board.ThreadStatuses {
		_, _ = fmt.Fprintf(stdout, "  thread %s state=%s\n", thID, st.State)
	}
	return exitCodeOK
}

func runProjectCreate(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("project create", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "", "项目名称")
	dir := fs.String("dir", "", "可选项目目录")
	lead := fs.String("lead", "", "可选 lead Bot 名称或 ID（默认全局 Lead）")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if strings.TrimSpace(*name) == "" {
		_, _ = fmt.Fprintln(stderr, "缺少 --name")
		return exitCodeErr
	}
	params := map[string]any{"name": strings.TrimSpace(*name)}
	if strings.TrimSpace(*dir) != "" {
		params["dir"] = strings.TrimSpace(*dir)
	}
	if strings.TrimSpace(*lead) != "" {
		snap, err := fetchSnapshot("")
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		bot, err := resolveBotArg(*lead, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		params["leadBotId"] = bot.ID
	}
	reply, err := callRPC(protocol.MethodCreateProject, params)
	if err != nil || reply.Project == nil {
		_, _ = fmt.Fprintf(stderr, "创建项目失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, "已创建项目："+projectSummaryLine(reply.Project.Project))
	return exitCodeOK
}

func runProjectUpdate(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("project update", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "", "新名称")
	dir := fs.String("dir", "", "新项目目录")
	clearDir := fs.Bool("clear-dir", false, "清除项目目录引用")
	lead := fs.String("lead", "", "新 lead Bot 名称或 ID")
	if err := parseInterspersedFlags(fs, args); err != nil || fs.NArg() != 1 {
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	p, err := resolveProjectArg(snap, fs.Arg(0))
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	params := map[string]any{"projectId": p.ID}
	if *name != "" {
		params["name"] = *name
	}
	if *dir != "" {
		params["dir"] = *dir
	}
	if *clearDir {
		params["clearDir"] = true
	}
	if *lead != "" {
		bot, err := resolveBotArg(*lead, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		params["leadBotId"] = bot.ID
	}
	reply, err := callRPC(protocol.MethodUpdateProject, params)
	if err != nil || reply.Project == nil {
		_, _ = fmt.Fprintf(stderr, "更新项目失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, "已更新项目："+projectSummaryLine(reply.Project.Project))
	return exitCodeOK
}

func runProjectMember(args []string, invite bool, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	p, err := resolveProjectArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[1], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	method := protocol.MethodInviteProjectMember
	if !invite {
		method = protocol.MethodRemoveProjectMember
	}
	reply, err := callRPC(method, map[string]any{"projectId": p.ID, "botId": bot.ID})
	if err != nil || reply.Project == nil {
		_, _ = fmt.Fprintf(stderr, "更新项目成员失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, "已更新项目成员："+projectSummaryLine(reply.Project.Project))
	return exitCodeOK
}

func runProjectArchive(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("project archive", flag.ContinueOnError)
	fs.SetOutput(stderr)
	yes := fs.Bool("yes", false, "确认执行归档")
	if err := parseInterspersedFlags(fs, args); err != nil || fs.NArg() != 1 {
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	p, err := resolveProjectArg(snap, fs.Arg(0))
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	reply, err := callRPC(protocol.MethodArchiveProject, map[string]any{"projectId": p.ID, "confirm": *yes})
	if err != nil || reply.Project == nil {
		_, _ = fmt.Fprintf(stderr, "归档项目失败：%v\n", err)
		return exitCodeErr
	}
	res := reply.Project
	if len(res.Blockers) > 0 {
		_, _ = fmt.Fprintln(stdout, "阻塞项：")
		for _, b := range res.Blockers {
			_, _ = fmt.Fprintln(stdout, "  - "+b)
		}
	}
	if res.Archived {
		_, _ = fmt.Fprintln(stdout, "项目已归档："+res.Project.ID)
		return exitCodeOK
	}
	if res.NeedsConfirm {
		_, _ = fmt.Fprintln(stdout, "请确认后重新执行：lulubot project archive "+res.Project.ID+" --yes")
		return exitCodeOK
	}
	return exitCodeOK
}
