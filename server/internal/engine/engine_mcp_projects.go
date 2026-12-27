package engine

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func (b *engineMCPBackend) isGlobalLead(botID string) bool {
	lead := false
	if !b.eng.doSync(func() {
		for _, bot := range b.eng.bots {
			if bot.ID == botID && bot.IsLead {
				lead = true
				return
			}
		}
	}) {
		return false
	}
	return lead
}

func (b *engineMCPBackend) findProjectByNameOrID(key string) (protocol.Project, error) {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return protocol.Project{}, mcp.ToolError{Message: "缺少项目 ID 或名称"}
	}
	var (
		found protocol.Project
		ok    bool
	)
	if !b.eng.doSync(func() {
		for _, p := range b.eng.projects {
			if p.ID == trimmed || strings.EqualFold(p.Name, trimmed) {
				found = cloneProject(p)
				ok = true
				return
			}
		}
	}) {
		return protocol.Project{}, mcp.ToolError{Message: "引擎正在停止"}
	}
	if !ok {
		return protocol.Project{}, mcp.ToolError{Message: fmt.Sprintf("项目不存在：%s", trimmed)}
	}
	return found, nil
}

func (b *engineMCPBackend) canManageProject(caller mcp.Caller, project protocol.Project) error {
	if b.isGlobalLead(caller.Bot.ID) {
		return nil
	}
	if project.LeadBotID == caller.Bot.ID {
		return nil
	}
	return mcp.ToolError{Message: fmt.Sprintf("只有全局 Lead 或项目「%s」的 Lead 可以操作该项目", project.Name)}
}

// ListProjects 列出调用方可见的项目概览：全局 Lead 看全部，项目 Lead 只看自己担任 Lead 的项目。
func (b *engineMCPBackend) ListProjects(_ context.Context, caller mcp.Caller) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	var (
		lines     []string
		actionErr error
	)
	if !b.eng.doSync(func() {
		globalLead := false
		for _, bot := range b.eng.bots {
			if bot.ID == caller.Bot.ID && bot.IsLead {
				globalLead = true
				break
			}
		}
		visible := make([]protocol.Project, 0, len(b.eng.projects))
		for _, p := range b.eng.projects {
			if globalLead || p.LeadBotID == caller.Bot.ID {
				visible = append(visible, p)
			}
		}
		if !globalLead && len(visible) == 0 {
			actionErr = mcp.ToolError{Message: "只有全局 Lead 或项目 Lead 可以查看项目"}
			return
		}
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
		for _, p := range visible {
			state, err := b.eng.store.LoadBoardState(p.ID)
			counts := map[string]int{}
			if err == nil {
				for _, card := range state.Cards {
					counts[card.Status]++
				}
			}
			leadName := botNames[p.LeadBotID]
			if leadName == "" {
				leadName = p.LeadBotID
			}
			memberNames := make([]string, 0, len(p.MemberBotIDs))
			for _, id := range p.MemberBotIDs {
				name := botNames[id]
				if name == "" {
					name = id
				}
				memberNames = append(memberNames, name)
			}
			members := "无"
			if len(memberNames) > 0 {
				members = strings.Join(memberNames, "、")
			}
			dir := "-"
			if v := ptrValue(p.Dir); v != "" {
				dir = v
			}
			lines = append(lines, fmt.Sprintf("- %s｜%s｜状态=%s｜Lead=%s｜成员=%s｜目录=%s｜开放话题=%d｜看板=待办%d/进行中%d/阻塞%d/完成%d",
				p.ID, p.Name, p.Status, leadName, members, dir, openThreads[p.ID],
				counts[protocol.BoardCardTodo], counts[protocol.BoardCardDoing], counts[protocol.BoardCardBlocked], counts[protocol.BoardCardDone]))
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
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if !b.isGlobalLead(caller.Bot.ID) {
		return "", mcp.ToolError{Message: "只有全局 Lead 可以创建项目"}
	}
	leadID := caller.Bot.ID
	if params.Lead != nil && strings.TrimSpace(*params.Lead) != "" {
		lead, err := b.findBotByNameOrID(*params.Lead)
		if err != nil {
			return "", err
		}
		leadID = lead.ID
	}
	result, err := b.eng.createProject(createProjectParams{Name: params.Name, Dir: params.Dir, LeadBotID: &leadID})
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	return fmt.Sprintf("已创建项目「%s」（%s，Lead：%s）", result.Project.Name, result.Project.ID, b.eng.botNameByID(result.Project.LeadBotID)), nil
}

// UpdateProject 全局 Lead 或该项目 Lead 可更新项目属性。
func (b *engineMCPBackend) UpdateProject(_ context.Context, caller mcp.Caller, params mcp.ProjectUpdateParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	project, err := b.findProjectByNameOrID(params.Project)
	if err != nil {
		return "", err
	}
	if err := b.canManageProject(caller, project); err != nil {
		return "", err
	}
	req := updateProjectParams{ProjectID: project.ID, Name: params.Name, Dir: params.Dir, ClearDir: params.ClearDir}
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

// InviteProjectMember 全局 Lead 或该项目 Lead 可邀请长期 Bot 加入项目。
func (b *engineMCPBackend) InviteProjectMember(_ context.Context, caller mcp.Caller, params mcp.ProjectMemberParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	project, err := b.findProjectByNameOrID(params.Project)
	if err != nil {
		return "", err
	}
	if err := b.canManageProject(caller, project); err != nil {
		return "", err
	}
	bot, err := b.findBotByNameOrID(params.Bot)
	if err != nil {
		return "", err
	}
	result, err := b.eng.inviteProjectMember(projectMemberParams{ProjectID: project.ID, BotID: bot.ID})
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	return fmt.Sprintf("已邀请「%s」加入项目「%s」", bot.Name, result.Project.Name), nil
}

// RemoveProjectMember 全局 Lead 或该项目 Lead 可将受邀成员移出项目。
func (b *engineMCPBackend) RemoveProjectMember(_ context.Context, caller mcp.Caller, params mcp.ProjectMemberParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	project, err := b.findProjectByNameOrID(params.Project)
	if err != nil {
		return "", err
	}
	if err := b.canManageProject(caller, project); err != nil {
		return "", err
	}
	bot, err := b.findBotByNameOrID(params.Bot)
	if err != nil {
		return "", err
	}
	result, err := b.eng.removeProjectMember(projectMemberParams{ProjectID: project.ID, BotID: bot.ID})
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	return fmt.Sprintf("已将「%s」移出项目「%s」", bot.Name, result.Project.Name), nil
}

// ArchiveProject 全局 Lead 或该项目 Lead 可预检并归档项目（confirm=false 只返回预检与阻塞项）。
func (b *engineMCPBackend) ArchiveProject(_ context.Context, caller mcp.Caller, params mcp.ProjectArchiveParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	project, err := b.findProjectByNameOrID(params.Project)
	if err != nil {
		return "", err
	}
	if err := b.canManageProject(caller, project); err != nil {
		return "", err
	}
	result, err := b.eng.archiveProject(archiveProjectParams{ProjectID: project.ID, Confirm: params.Confirm})
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	if !params.Confirm {
		if result.Archived {
			return fmt.Sprintf("项目「%s」已归档，无需重复归档", result.Project.Name), nil
		}
		if len(result.Blockers) == 0 {
			return fmt.Sprintf("预检完成：项目「%s」当前没有阻塞项。请先向用户确认是否归档，用户确认后再以 confirm=true 重新调用 project_archive。", result.Project.Name), nil
		}
		return fmt.Sprintf("预检完成：项目「%s」当前有 %d 个阻塞项：\n- %s\n请先向用户确认是否继续归档，用户确认后再以 confirm=true 重新调用 project_archive。",
			result.Project.Name, len(result.Blockers), strings.Join(result.Blockers, "\n- ")), nil
	}
	if result.Archived {
		return fmt.Sprintf("已归档项目「%s」（%s）", result.Project.Name, result.Project.ID), nil
	}
	return fmt.Sprintf("项目「%s」归档未完成", result.Project.Name), nil
}
