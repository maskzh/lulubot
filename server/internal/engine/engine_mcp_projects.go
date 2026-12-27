package engine

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// projectAuth 返回在主循环写闭包内校验调用方会话与项目权限的回调（exists=false 表示新建项目）。
func (b *engineMCPBackend) projectAuth(caller mcp.Caller) projectAuthFunc {
	return func(project protocol.Project, exists bool) error {
		if err := b.validateCallerLocked(caller); err != nil {
			return err
		}
		global := b.eng.isGlobalLeadLocked(caller.Bot.ID)
		if !exists {
			if !global {
				return mcp.ToolError{Message: "只有全局 Lead 可以创建项目"}
			}
			return nil
		}
		if !b.eng.canManageProjectLocked(global, caller.Bot.ID, project) {
			return mcp.ToolError{Message: "只有全局 Lead 或项目的活跃 Lead 可以管理该项目"}
		}
		return nil
	}
}

// resolveManageableProject 按完整 ID 优先解析调用方有权管理的项目；名称重名时要求改用完整 ID。
func (b *engineMCPBackend) resolveManageableProject(caller mcp.Caller, key string) (protocol.Project, error) {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return protocol.Project{}, mcp.ToolError{Message: "缺少项目 ID 或名称"}
	}
	var (
		found     protocol.Project
		actionErr error
	)
	if !b.eng.doSync(func() {
		if err := b.validateCallerLocked(caller); err != nil {
			actionErr = err
			return
		}
		global := b.eng.isGlobalLeadLocked(caller.Bot.ID)
		for _, p := range b.eng.projects {
			if p.ID != trimmed {
				continue
			}
			if !b.eng.canManageProjectLocked(global, caller.Bot.ID, p) {
				actionErr = mcp.ToolError{Message: "只有全局 Lead 或项目的活跃 Lead 可以管理该项目"}
				return
			}
			found = cloneProject(p)
			return
		}
		var matched []protocol.Project
		for _, p := range b.eng.projects {
			if b.eng.canManageProjectLocked(global, caller.Bot.ID, p) && strings.EqualFold(p.Name, trimmed) {
				matched = append(matched, cloneProject(p))
			}
		}
		switch len(matched) {
		case 0:
			actionErr = mcp.ToolError{Message: fmt.Sprintf("项目不存在：%s", trimmed)}
		case 1:
			found = matched[0]
		default:
			ids := make([]string, 0, len(matched))
			for _, p := range matched {
				ids = append(ids, p.ID+"("+p.Name+")")
			}
			actionErr = mcp.ToolError{Message: fmt.Sprintf("项目名称「%s」匹配到多个项目，请改用完整 ID：%s", trimmed, strings.Join(ids, "、"))}
		}
	}) {
		return protocol.Project{}, mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return protocol.Project{}, actionErr
	}
	return found, nil
}

// ListProjects 列出调用方可见项目：全局 Lead 看全部，活跃项目 Lead 只看自己担任 Lead 的项目。
func (b *engineMCPBackend) ListProjects(_ context.Context, caller mcp.Caller) (string, error) {
	var (
		lines     []string
		actionErr error
	)
	if !b.eng.doSync(func() {
		if err := b.validateCallerLocked(caller); err != nil {
			actionErr = err
			return
		}
		global := b.eng.isGlobalLeadLocked(caller.Bot.ID)
		projects, boards := b.eng.projectSnapshotLocked()
		botNames := make(map[string]string, len(b.eng.bots))
		for _, bot := range b.eng.bots {
			botNames[bot.ID] = bot.Name
		}
		openThreads := make(map[string]int)
		for _, th := range b.eng.threads {
			if pid := ptrValue(th.ProjectID); pid != "" && th.IsOpen() {
				openThreads[pid]++
			}
		}
		for _, p := range projects {
			if !b.eng.canManageProjectLocked(global, caller.Bot.ID, p) {
				continue
			}
			counts := map[string]int{}
			for _, card := range boards[p.ID].Cards {
				counts[card.Status]++
			}
			leadName := botNames[p.LeadBotID]
			if leadName == "" {
				leadName = p.LeadBotID
			}
			var memberNames []string
			for _, bot := range b.eng.bots {
				if bot.ID != p.LeadBotID && isBotProjectMember(p, bot) {
					memberNames = append(memberNames, bot.Name)
				}
			}
			members, dir := "无", "-"
			if len(memberNames) > 0 {
				members = strings.Join(memberNames, "、")
			}
			if v := ptrValue(p.Dir); v != "" {
				dir = v
			}
			lines = append(lines, fmt.Sprintf("- %s｜%s｜状态=%s｜Lead=%s｜成员=%s｜目录=%s｜开放话题=%d｜看板=待办%d/进行中%d/阻塞%d/完成%d",
				p.ID, p.Name, p.Status, leadName, members, dir, openThreads[p.ID],
				counts[protocol.BoardCardTodo], counts[protocol.BoardCardDoing], counts[protocol.BoardCardBlocked], counts[protocol.BoardCardDone]))
		}
		if !global && len(lines) == 0 {
			actionErr = mcp.ToolError{Message: "只有全局 Lead 或活跃项目 Lead 可以查看项目"}
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return "", actionErr
	}
	if len(lines) == 0 {
		return "还没有项目", nil
	}
	return strings.Join(lines, "\n"), nil
}

// CreateProject 仅全局 Lead 可创建项目，直接复用引擎 createProject。
func (b *engineMCPBackend) CreateProject(_ context.Context, caller mcp.Caller, params mcp.ProjectCreateParams) (string, error) {
	leadID := caller.Bot.ID
	if params.Lead != nil && strings.TrimSpace(*params.Lead) != "" {
		lead, err := b.findBotByNameOrID(*params.Lead)
		if err != nil {
			return "", err
		}
		leadID = lead.ID
	}
	result, err := b.eng.createProject(createProjectParams{Name: params.Name, Dir: params.Dir, LeadBotID: &leadID, Auth: b.projectAuth(caller)})
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	return fmt.Sprintf("已创建项目「%s」（%s，Lead：%s）", result.Project.Name, result.Project.ID, b.eng.botNameByID(result.Project.LeadBotID)), nil
}

// UpdateProject 全局 Lead 或该项目 Lead 可更新项目属性。
func (b *engineMCPBackend) UpdateProject(_ context.Context, caller mcp.Caller, params mcp.ProjectUpdateParams) (string, error) {
	project, err := b.resolveManageableProject(caller, params.Project)
	if err != nil {
		return "", err
	}
	req := updateProjectParams{ProjectID: project.ID, Name: params.Name, Dir: params.Dir, ClearDir: params.ClearDir, Auth: b.projectAuth(caller)}
	if params.Lead != nil && strings.TrimSpace(*params.Lead) != "" {
		lead, err := b.findBotByNameOrID(*params.Lead)
		if err != nil {
			return "", err
		}
		leadID := lead.ID
		req.LeadBotID = &leadID
	}
	result, err := b.eng.updateProject(req)
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	return fmt.Sprintf("已更新项目「%s」（%s）", result.Project.Name, result.Project.ID), nil
}

func (b *engineMCPBackend) mutateProjectMember(caller mcp.Caller, params mcp.ProjectMemberParams, remove bool) (protocol.Project, protocol.Bot, error) {
	project, err := b.resolveManageableProject(caller, params.Project)
	if err != nil {
		return protocol.Project{}, protocol.Bot{}, err
	}
	bot, err := b.findBotByNameOrID(params.Bot)
	if err != nil {
		return protocol.Project{}, protocol.Bot{}, err
	}
	req := projectMemberParams{ProjectID: project.ID, BotID: bot.ID, Auth: b.projectAuth(caller)}
	var result protocol.ProjectResult
	if remove {
		result, err = b.eng.removeProjectMember(req)
	} else {
		result, err = b.eng.inviteProjectMember(req)
	}
	if err != nil {
		return protocol.Project{}, protocol.Bot{}, mcp.ToolError{Message: err.Error()}
	}
	return result.Project, bot, nil
}

// InviteProjectMember 全局 Lead 或该项目 Lead 可邀请长期 Bot 加入项目。
func (b *engineMCPBackend) InviteProjectMember(_ context.Context, caller mcp.Caller, params mcp.ProjectMemberParams) (string, error) {
	project, bot, err := b.mutateProjectMember(caller, params, false)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("已邀请「%s」加入项目「%s」", bot.Name, project.Name), nil
}

// RemoveProjectMember 全局 Lead 或该项目 Lead 可将受邀成员移出项目。
func (b *engineMCPBackend) RemoveProjectMember(_ context.Context, caller mcp.Caller, params mcp.ProjectMemberParams) (string, error) {
	project, bot, err := b.mutateProjectMember(caller, params, true)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("已将「%s」移出项目「%s」", bot.Name, project.Name), nil
}

// ArchiveProject 全局 Lead 或该项目 Lead 可预检并归档项目（confirm=false 只返回预检与阻塞项）。
func (b *engineMCPBackend) ArchiveProject(_ context.Context, caller mcp.Caller, params mcp.ProjectArchiveParams) (string, error) {
	project, err := b.resolveManageableProject(caller, params.Project)
	if err != nil {
		return "", err
	}
	result, err := b.eng.archiveProject(archiveProjectParams{ProjectID: project.ID, Confirm: params.Confirm, Auth: b.projectAuth(caller)})
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	if !params.Confirm {
		if result.Archived {
			return fmt.Sprintf("项目「%s」（ID：%s）已归档，无需重复归档", result.Project.Name, result.Project.ID), nil
		}
		prefix := fmt.Sprintf("预检完成：项目「%s」（ID：%s）", result.Project.Name, result.Project.ID)
		confirmHint := fmt.Sprintf("请先向用户确认是否归档，用户确认后再以 project=\"%s\"、confirm=true 重新调用 project_archive。", result.Project.ID)
		if len(result.Blockers) == 0 {
			return prefix + "当前没有阻塞项。" + confirmHint, nil
		}
		return fmt.Sprintf("%s当前有 %d 个阻塞项：\n- %s\n%s", prefix, len(result.Blockers), strings.Join(result.Blockers, "\n- "), confirmHint), nil
	}
	if result.Archived {
		return fmt.Sprintf("已归档项目「%s」（%s）", result.Project.Name, result.Project.ID), nil
	}
	return fmt.Sprintf("项目「%s」归档未完成", result.Project.Name), nil
}
