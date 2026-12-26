package main

import (
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

const projectCmdUsage = `用法：
  lulubot project list                                                   列出项目与看板卡片
  lulubot project show <项目>                                            查看项目详情与看板摘要
  lulubot project create --name <名> [--dir <目录>] [--lead <Bot>]         新建项目（默认全局 Lead）
  lulubot project update <项目> [--name <名>] [--dir <目录>] [--clear-dir] [--lead <Bot>]
  lulubot project invite <项目> <Bot>                                     邀请长期角色加入项目
  lulubot project remove-member <项目> <Bot>                              移除项目受邀成员
  lulubot project archive <项目> [--yes]                                  预检阻塞项并确认归档
`

func failCLI(w io.Writer, format string, args ...any) int {
	_, _ = fmt.Fprintf(w, format+"\n", args...)
	return exitCodeErr
}

func parseProjectArgs(args []string, bools ...string) ([]string, map[string]string, error) {
	pos, flags := []string{}, map[string]string{}
	boolSet := " " + strings.Join(bools, " ") + " "
	for i := 0; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "--") {
			pos = append(pos, a)
			continue
		}
		name := strings.TrimPrefix(a, "--")
		if strings.Contains(boolSet, " "+name+" ") {
			flags[name] = "true"
			continue
		}
		if name != "name" && name != "dir" && name != "lead" {
			return nil, nil, fmt.Errorf("未知参数：%s", a)
		}
		i++
		if i >= len(args) {
			return nil, nil, fmt.Errorf("参数 --%s 缺少值", name)
		}
		flags[name] = args[i]
	}
	return pos, flags, nil
}

func runProject(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, projectCmdUsage)
		return exitCodeOK
	}
	var code int
	switch cmd, rest := args[0], args[1:]; {
	case cmd == "list":
		code = runProjectView("", stdout, stderr, false)
	case cmd == "show" && len(rest) == 1:
		code = runProjectView(rest[0], stdout, stderr, true)
	case cmd == "create" || cmd == "update":
		code = runProjectCreateOrUpdate(rest, cmd == "update", stdout, stderr)
	case (cmd == "invite" || cmd == "remove-member") && len(rest) == 2:
		code = runProjectMember(rest, cmd == "invite", stdout, stderr)
	case cmd == "archive":
		code = runProjectArchive(rest, stdout, stderr)
	default:
		if cmd != "list" && cmd != "show" && cmd != "create" && cmd != "update" && cmd != "invite" && cmd != "remove-member" && cmd != "archive" {
			return failCLI(stderr, "未知 project 子命令：%s\n%s", cmd, projectCmdUsage)
		}
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	return code
}

func projectSummaryLine(p protocol.Project) string {
	line := fmt.Sprintf("%s [%s] %s lead=%s", p.ID, p.Status, p.Name, p.LeadBotID)
	if len(p.MemberBotIDs) > 0 {
		line += " members=" + strings.Join(p.MemberBotIDs, ",")
	}
	if ptr := p.Dir; ptr != nil && *ptr != "" {
		line += " dir=" + *ptr
	}
	return line
}

func fetchProjectSnapshot(stderr io.Writer) (protocol.EngineSnapshot, bool) {
	snap, err := fetchSnapshot("")
	if err != nil {
		failCLI(stderr, "%v", err)
		return snap, false
	}
	return snap, true
}

func resolveProjectForCLI(target string, stderr io.Writer) (protocol.Project, protocol.EngineSnapshot, bool) {
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return protocol.Project{}, snap, false
	}
	t := strings.TrimSpace(target)
	for _, p := range snap.Projects {
		if t != "" && (p.ID == t || strings.EqualFold(p.Name, t) || strings.HasPrefix(p.ID, t)) {
			return p, snap, true
		}
	}
	failCLI(stderr, "找不到项目「%s」", t)
	return protocol.Project{}, snap, false
}

func runProjectView(target string, stdout, stderr io.Writer, detail bool) int {
	var p protocol.Project
	var snap protocol.EngineSnapshot
	var ok bool
	if target == "" {
		snap, ok = fetchProjectSnapshot(stderr)
	} else {
		p, snap, ok = resolveProjectForCLI(target, stderr)
	}
	if !ok {
		return exitCodeErr
	}
	projects := []protocol.Project{p}
	if target == "" {
		if projects = snap.Projects; len(projects) == 0 {
			_, _ = fmt.Fprintln(stdout, "暂无项目")
			return exitCodeOK
		}
	}
	for _, item := range projects {
		_, _ = fmt.Fprintln(stdout, projectSummaryLine(item))
		for _, card := range snap.ProjectBoards[item.ID].Cards {
			rev := ""
			if detail {
				rev = fmt.Sprintf(" rev=%d", card.Rev)
			}
			_, _ = fmt.Fprintf(stdout, "  - %s [%s]%s %s (owner=%s)\n", card.ID, card.Status, rev, card.Title, card.OwnerBotID)
		}
	}
	return exitCodeOK
}

func resolveProjectBotArg(snap protocol.EngineSnapshot, raw string, stderr io.Writer) string {
	bot, err := resolveBotArg(raw, snap.Bots)
	if err != nil {
		failCLI(stderr, "%v", err)
		return ""
	}
	return bot.ID
}

func runProjectCreateOrUpdate(args []string, update bool, stdout, stderr io.Writer) int {
	pos, f, err := parseProjectArgs(args, "clear-dir")
	if err != nil || (update && len(pos) != 1) || (!update && len(pos) > 1) {
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	name := strings.TrimSpace(f["name"])
	if !update && name == "" {
		return failCLI(stderr, "缺少 --name")
	}
	method, action, params := protocol.MethodCreateProject, "创建项目", map[string]any{}
	if update {
		p, _, ok := resolveProjectForCLI(pos[0], stderr)
		if !ok {
			return exitCodeErr
		}
		method, action, params["projectId"] = protocol.MethodUpdateProject, "更新项目", p.ID
	} else if name != "" {
		params["name"] = name
	}
	for _, k := range []string{"name", "dir"} {
		if v := strings.TrimSpace(f[k]); v != "" {
			params[k] = v
		}
	}
	if f["clear-dir"] != "" {
		params["clearDir"] = true
	}
	if v := strings.TrimSpace(f["lead"]); v != "" {
		snap, ok := fetchProjectSnapshot(stderr)
		if !ok {
			return exitCodeErr
		}
		id := resolveProjectBotArg(snap, v, stderr)
		if id == "" {
			return exitCodeErr
		}
		params["leadBotId"] = id
	}
	return finishProjectRPC(method, params, action, stdout, stderr)
}

func runProjectMember(args []string, invite bool, stdout, stderr io.Writer) int {
	p, snap, ok := resolveProjectForCLI(args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	botID := resolveProjectBotArg(snap, args[1], stderr)
	if botID == "" {
		return exitCodeErr
	}
	method := protocol.MethodInviteProjectMember
	if !invite {
		method = protocol.MethodRemoveProjectMember
	}
	return finishProjectRPC(method, map[string]any{"projectId": p.ID, "botId": botID}, "更新项目成员", stdout, stderr)
}

func runProjectArchive(args []string, stdout, stderr io.Writer) int {
	pos, f, err := parseProjectArgs(args, "yes")
	if err != nil || len(pos) != 1 {
		_, _ = io.WriteString(stderr, projectCmdUsage)
		return exitCodeErr
	}
	p, _, ok := resolveProjectForCLI(pos[0], stderr)
	if !ok {
		return exitCodeErr
	}
	return finishProjectRPC(protocol.MethodArchiveProject, map[string]any{"projectId": p.ID, "confirm": f["yes"] != ""}, "归档项目", stdout, stderr)
}

func finishProjectRPC(method string, params map[string]any, action string, stdout, stderr io.Writer) int {
	reply, err := callRPC(method, params)
	if err != nil || reply.Project == nil {
		return failCLI(stderr, "%s失败：%v", action, err)
	}
	res := reply.Project
	for i, b := range res.Blockers {
		if i == 0 {
			_, _ = fmt.Fprintln(stdout, "阻塞项：")
		}
		_, _ = fmt.Fprintln(stdout, "  - "+b)
	}
	switch {
	case res.Archived:
		_, _ = fmt.Fprintln(stdout, "项目已归档："+res.Project.ID)
	case res.NeedsConfirm:
		_, _ = fmt.Fprintln(stdout, "请确认后重新执行：lulubot project archive "+res.Project.ID+" --yes")
	default:
		_, _ = fmt.Fprintln(stdout, "已"+action+"："+projectSummaryLine(res.Project))
	}
	return exitCodeOK
}
