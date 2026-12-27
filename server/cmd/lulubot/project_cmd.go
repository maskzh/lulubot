package main

import (
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

const projectCmdUsage = `用法：
  lulubot project list | show <项目>
  lulubot project create --name <名> [--dir <目录>] [--lead <Bot>]
  lulubot project update <项目> [--name <名>] [--dir <目录>] [--clear-dir] [--lead <Bot>]
  lulubot project invite <项目> <Bot> | remove-member <项目> <Bot> | archive <项目> [--yes]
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
	cmd, rest := args[0], args[1:]
	switch cmd {
	case "list":
		return runProjectView("", stdout, stderr, false)
	case "show":
		if len(rest) == 1 {
			return runProjectView(rest[0], stdout, stderr, true)
		}
	case "create", "update":
		return runProjectCreateOrUpdate(rest, cmd == "update", stdout, stderr)
	case "invite", "remove-member":
		if len(rest) == 2 {
			return runProjectMember(rest, cmd == "invite", stdout, stderr)
		}
	case "archive":
		return runProjectArchive(rest, stdout, stderr)
	default:
		return failCLI(stderr, "未知 project 子命令：%s\n%s", cmd, projectCmdUsage)
	}
	_, _ = io.WriteString(stderr, projectCmdUsage)
	return exitCodeErr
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

// resolveProjectArg 按完整项目 ID 优先解析，其次名称与 ID 前缀并集去重，非唯一时报歧义。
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
	seen := make(map[string]struct{}, len(snap.Projects))
	var matched []protocol.Project
	for _, p := range snap.Projects {
		if !strings.EqualFold(p.Name, t) && !strings.HasPrefix(p.ID, t) {
			continue
		}
		if _, ok := seen[p.ID]; ok {
			continue
		}
		seen[p.ID] = struct{}{}
		matched = append(matched, p)
	}
	switch len(matched) {
	case 0:
		return protocol.Project{}, fmt.Errorf("找不到项目「%s」", target)
	case 1:
		return matched[0], nil
	default:
		ids := make([]string, 0, len(matched))
		for _, p := range matched {
			ids = append(ids, p.ID+"("+p.Name+")")
		}
		return protocol.Project{}, fmt.Errorf("项目「%s」匹配到多个项目，请改用完整 ID：%s", t, strings.Join(ids, "、"))
	}
}

func resolveProjectForCLI(target string, stderr io.Writer) (protocol.Project, protocol.EngineSnapshot, bool) {
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return protocol.Project{}, snap, false
	}
	p, err := resolveProjectArg(snap, target)
	if err != nil {
		failCLI(stderr, "%v", err)
		return protocol.Project{}, snap, false
	}
	return p, snap, true
}

func runProjectView(target string, stdout, stderr io.Writer, showDetail bool) int {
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
			_, _ = fmt.Fprintf(stdout, "  - %s [%s] %s (owner=%s) rev=%d\n", card.ID, card.Status, card.Title, card.OwnerBotID, card.Rev)
		}
		if showDetail {
			printProjectMembers(stdout, snap, item)
			printProjectOpenThreads(stdout, snap, item)
		}
	}
	return exitCodeOK
}

func printProjectMembers(w io.Writer, snap protocol.EngineSnapshot, p protocol.Project) {
	_, _ = fmt.Fprintln(w, "成员：")
	if p.LeadBotID != "" {
		_, _ = fmt.Fprintf(w, "  - [Lead] %s（%s）\n", scheduleBotName(snap, p.LeadBotID), p.LeadBotID)
	}
	for _, b := range snap.Bots {
		if b.ProjectID != nil && *b.ProjectID == p.ID && b.ID != p.LeadBotID {
			_, _ = fmt.Fprintf(w, "  - [项目角色] %s（%s）\n", b.Name, b.ID)
		}
	}
	for _, id := range p.MemberBotIDs {
		if id == p.LeadBotID {
			continue
		}
		_, _ = fmt.Fprintf(w, "  - [受邀成员] %s（%s）\n", scheduleBotName(snap, id), id)
	}
}

func printProjectOpenThreads(w io.Writer, snap protocol.EngineSnapshot, p protocol.Project) {
	count := 0
	for _, th := range snap.Threads {
		if th.ProjectID == nil || *th.ProjectID != p.ID || !th.IsOpen() {
			continue
		}
		if count == 0 {
			_, _ = fmt.Fprintln(w, "开放话题：")
		}
		count++
		_, _ = fmt.Fprintf(w, "  - %s [%s] %s（Bot=%s，运行态=%s）\n",
			th.ID, th.Kind, th.Title, scheduleBotName(snap, th.BotID), threadRuntimeState(snap, th.ID))
	}
	if count == 0 {
		_, _ = fmt.Fprintln(w, "开放话题：无")
	}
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
