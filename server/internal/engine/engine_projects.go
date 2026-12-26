package engine

import (
	"context"
	"errors"
	"fmt"
	"log"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

const (
	// projectIDShortLength 项目 ID 短键长度。
	projectIDShortLength = 10
	// projectBoardRootEventMaxRunes 项目看板 root 事件正文最大字符数。
	projectBoardRootEventMaxRunes = 2000
)

var errEngineStopped = errors.New("引擎正在停止")

type createProjectParams struct {
	Name      string  `json:"name"`
	Dir       *string `json:"dir,omitempty"`
	LeadBotID *string `json:"leadBotId,omitempty"`
}

type updateProjectParams struct {
	ProjectID string  `json:"projectId"`
	Name      *string `json:"name,omitempty"`
	Dir       *string `json:"dir,omitempty"`
	LeadBotID *string `json:"leadBotId,omitempty"`
	ClearDir  *bool   `json:"clearDir,omitempty"`
}

type projectMemberParams struct {
	ProjectID string `json:"projectId"`
	BotID     string `json:"botId"`
}

type archiveProjectParams struct {
	ProjectID string `json:"projectId"`
	Confirm   bool   `json:"confirm,omitempty"`
}

func (e *Engine) projectOfThreadLocked(th protocol.Thread) (protocol.Project, bool) {
	if projectID := ptrValue(th.ProjectID); projectID != "" {
		return e.findProjectLocked(projectID)
	}
	return protocol.Project{}, false
}

func (e *Engine) threadServiceErrLocked(th protocol.Thread) error {
	if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
		return fmt.Errorf("话题正在停止或重置，请稍后重试")
	}
	if projectID := ptrValue(th.ProjectID); projectID != "" {
		if project, ok := e.findProjectLocked(projectID); !ok || project.Status != protocol.ProjectStatusActive {
			return fmt.Errorf("话题所属项目已归档或正在归档，已停服")
		}
	}
	return nil
}

func (e *Engine) findProjectLocked(projectID string) (protocol.Project, bool) {
	for _, p := range e.projects {
		if p.ID == projectID {
			return cloneProject(p), true
		}
	}
	return protocol.Project{}, false
}

func clonePtr[T any](p *T) *T {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func cloneProject(p protocol.Project) protocol.Project {
	cp := p
	cp.MemberBotIDs = append([]string(nil), p.MemberBotIDs...)
	cp.Dir, cp.ArchivedAt = clonePtr(p.Dir), clonePtr(p.ArchivedAt)
	return cp
}

func (e *Engine) reloadProjectsLocked(broadcast bool) {
	next, err := e.store.LoadProjects()
	if err != nil {
		log.Printf("[project] 读取项目索引失败，保留当前内存状态：%v", err)
		return
	}
	changed := len(next) != len(e.projects)
	for i := 0; !changed && i < len(next); i++ {
		changed = !projectsEqual(next[i], e.projects[i])
	}
	if changed {
		e.projects = next
		if broadcast {
			e.broadcastProjectsLocked()
		}
	}
}

func projectsEqual(a, b protocol.Project) bool {
	return a.ID == b.ID && a.Name == b.Name && a.LeadBotID == b.LeadBotID && a.Status == b.Status &&
		slices.Equal(a.MemberBotIDs, b.MemberBotIDs) && ptrValue(a.Dir) == ptrValue(b.Dir) &&
		((a.ArchivedAt == nil && b.ArchivedAt == nil) || (a.ArchivedAt != nil && b.ArchivedAt != nil && a.ArchivedAt.Equal(*b.ArchivedAt)))
}

func (e *Engine) projectSnapshotLocked() ([]protocol.Project, map[string]protocol.ProjectBoardSummary) {
	projects := make([]protocol.Project, 0, len(e.projects))
	boards := make(map[string]protocol.ProjectBoardSummary, len(e.projects))
	for _, p := range e.projects {
		projects = append(projects, cloneProject(p))
		summary := protocol.ProjectBoardSummary{ProjectID: p.ID, Cards: []protocol.BoardCard{}}
		if state, err := e.store.LoadBoardState(p.ID); err == nil {
			for _, id := range slices.Sorted(maps.Keys(state.Cards)) {
				card := state.Cards[id]
				card.Artifacts = append([]string(nil), card.Artifacts...)
				summary.Cards = append(summary.Cards, card)
			}
		}
		boards[p.ID] = summary
	}
	return projects, boards
}

func (e *Engine) broadcastProjectsLocked() {
	projects, boards := e.projectSnapshotLocked()
	e.broadcastLocked(protocol.EventProjects, protocol.ProjectsEventData{Projects: projects, ProjectBoards: boards})
}

func isBotProjectMember(project protocol.Project, bot protocol.Bot) bool {
	return bot.ID != "" && (bot.ID == project.LeadBotID || slices.Contains(project.MemberBotIDs, bot.ID) ||
		(bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) == project.ID))
}

func (e *Engine) isProjectLeadBotLocked(botID string) bool {
	for _, p := range e.projects {
		if p.LeadBotID == botID && p.Status == protocol.ProjectStatusActive {
			return true
		}
	}
	return false
}

func (e *Engine) loadStoredProject(projectID string) (protocol.Project, bool) {
	projects, err := e.store.LoadProjects()
	if err != nil {
		return protocol.Project{}, false
	}
	for _, p := range projects {
		if p.ID == projectID {
			return p, true
		}
	}
	return protocol.Project{}, false
}

func (e *Engine) projectContextForThread(thread protocol.Thread, bot protocol.Bot) (*adapter.ProjectContext, []string) {
	if ptrValue(thread.ProjectID) == "" {
		return nil, nil
	}
	project, ok := e.loadStoredProject(ptrValue(thread.ProjectID))
	if !ok {
		return nil, nil
	}
	leadName := project.LeadBotID
	var names []string
	for _, b := range e.store.LoadBots() {
		if b.ID == project.LeadBotID {
			leadName = b.Name
		} else if isBotProjectMember(project, b) {
			names = append(names, b.Name)
		}
	}
	sort.Strings(names)
	dir := ptrValue(project.Dir)
	ctx := adapter.ProjectContext{
		ID: project.ID, Name: project.Name, LeadName: leadName, Members: names, Dir: dir,
		DocsDir: e.store.ProjectDocsDir(project.ID), BoardPath: e.store.ProjectBoardPath(project.ID), FilesDir: e.store.ProjectFilesDir(project.ID),
	}
	if ptrValue(bot.ProjectID) == project.ID {
		return &ctx, []string{project.MemoryNamespace(), bot.MemoryNamespace}
	}
	return &ctx, []string{bot.MemoryNamespace, project.MemoryNamespace()}
}

func (e *Engine) validateProjectDir(raw *string) (*string, error) {
	if ptrValue(raw) == "" {
		return nil, nil
	}
	trimmed := strings.TrimSpace(*raw)
	if trimmed == "~" || strings.HasPrefix(trimmed, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			trimmed = filepath.Join(home, strings.TrimPrefix(trimmed, "~"))
		}
	}
	abs, err := filepath.Abs(trimmed)
	if err != nil {
		return nil, fmt.Errorf("项目目录不合法：%w", err)
	}
	real, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return nil, fmt.Errorf("项目目录不存在：%s", trimmed)
	}
	if info, statErr := os.Stat(real); statErr != nil || !info.IsDir() {
		return nil, fmt.Errorf("项目目录不是有效目录：%s", trimmed)
	}
	if rootReal, err := filepath.EvalSymlinks(e.store.RootDir()); err == nil {
		if rel, relErr := filepath.Rel(rootReal, real); relErr == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
			return nil, fmt.Errorf("项目目录不能位于 LuluBot 托管数据目录内：%s", trimmed)
		}
	}
	return &real, nil
}

func newProjectID() string {
	return protocol.ProjectIDPrefix + strings.ReplaceAll(util.NewUUID(), "-", "")[:projectIDShortLength]
}

func (e *Engine) botStoppedErrLocked(bot protocol.Bot) error {
	if th, ok := e.defaultThreadForBotLocked(bot.ID); ok {
		return e.threadServiceErrLocked(th)
	}
	return nil
}

func (e *Engine) saveProjectLocked(project protocol.Project) error {
	if err := e.store.UpsertProject(project); err != nil {
		return err
	}
	e.reloadProjectsLocked(false)
	e.broadcastProjectsLocked()
	return nil
}

func emptyProjectResult(project protocol.Project) protocol.ProjectResult {
	return protocol.ProjectResult{Project: cloneProject(project), Blockers: []string{}}
}

func (e *Engine) projectSync(fn func()) error {
	if !e.doSync(fn) {
		return errEngineStopped
	}
	return nil
}

func (e *Engine) createProject(params createProjectParams) (result protocol.ProjectResult, err error) {
	name := strings.TrimSpace(params.Name)
	if name == "" {
		return result, fmt.Errorf("项目名称不能为空")
	}
	dir, err := e.validateProjectDir(params.Dir)
	if err != nil {
		return result, err
	}
	err = e.projectSync(func() {
		leadID := strings.TrimSpace(ptrValue(params.LeadBotID))
		if leadID == "" {
			for _, b := range e.bots {
				if b.IsLead {
					leadID = b.ID
					break
				}
			}
		}
		lead, ok := e.findBotLocked(leadID)
		if leadID == "" || !ok {
			err = fmt.Errorf("Lead Bot 不存在或未指定：%s", leadID)
			return
		}
		if svcErr := e.botStoppedErrLocked(lead); svcErr != nil {
			err = fmt.Errorf("Lead Bot「%s」已停服：%s", lead.Name, svcErr)
			return
		}
		id := newProjectID()
		for slices.ContainsFunc(e.projects, func(p protocol.Project) bool { return p.ID == id }) {
			id = newProjectID()
		}
		project := protocol.Project{ID: id, Name: name, Dir: dir, LeadBotID: leadID, Status: protocol.ProjectStatusActive, CreatedAt: protocol.NowTimestamp()}
		if err = e.store.EnsureProjectDirs(project); err != nil {
			return
		}
		_, _, _ = e.store.UpsertBoardState(project.ID, func(st *store.BoardState) bool {
			if st.CoordinatorBotID == "" {
				st.CoordinatorBotID = leadID
				return true
			}
			return false
		})
		if err = e.saveProjectLocked(project); err == nil {
			result = emptyProjectResult(project)
		}
	})
	return result, err
}

func (e *Engine) updateProject(params updateProjectParams) (result protocol.ProjectResult, err error) {
	projectID := strings.TrimSpace(params.ProjectID)
	if projectID == "" {
		return result, fmt.Errorf("缺少 projectId")
	}
	var newDir *string
	clearDir := params.ClearDir != nil && *params.ClearDir
	if clearDir {
		empty := ""
		newDir = &empty
	} else if params.Dir != nil {
		if newDir, err = e.validateProjectDir(params.Dir); err != nil {
			return result, err
		}
	}
	err = e.projectSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Status == protocol.ProjectStatusArchived {
			err = fmt.Errorf("项目已归档，不能修改")
			return
		}
		if params.Name != nil {
			if project.Name = strings.TrimSpace(*params.Name); project.Name == "" {
				err = fmt.Errorf("项目名称不能为空")
				return
			}
		}
		if params.LeadBotID != nil {
			lead, exists := e.findBotLocked(strings.TrimSpace(*params.LeadBotID))
			if !exists {
				err = fmt.Errorf("Lead Bot 不存在：%s", *params.LeadBotID)
				return
			}
			if svcErr := e.botStoppedErrLocked(lead); svcErr != nil {
				err = fmt.Errorf("Lead Bot「%s」已停服：%s", lead.Name, svcErr)
				return
			}
			if !isBotProjectMember(project, lead) {
				err = fmt.Errorf("Lead Bot「%s」不是项目成员", lead.Name)
				return
			}
			project.LeadBotID = lead.ID
		}
		if params.Dir != nil || clearDir {
			if project.Dir = newDir; ptrValue(project.Dir) == "" {
				project.Dir = nil
			}
		}
		if err = e.saveProjectLocked(project); err == nil {
			result = emptyProjectResult(project)
		}
	})
	if err == nil {
		e.refreshProjectWorkspaces(projectID)
	}
	return result, err
}

func (e *Engine) inviteProjectMember(params projectMemberParams) (protocol.ProjectResult, error) {
	return e.mutateProjectMember(params, false)
}

func (e *Engine) removeProjectMember(params projectMemberParams) (protocol.ProjectResult, error) {
	return e.mutateProjectMember(params, true)
}

func (e *Engine) mutateProjectMember(params projectMemberParams, remove bool) (result protocol.ProjectResult, err error) {
	projectID, botID := strings.TrimSpace(params.ProjectID), strings.TrimSpace(params.BotID)
	if projectID == "" || botID == "" {
		return result, fmt.Errorf("缺少 projectId 或 botId")
	}
	err = e.projectSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Status != protocol.ProjectStatusActive {
			err = fmt.Errorf("项目已归档或正在归档，不能更新成员")
			return
		}
		changed := !remove
		if !remove {
			bot, exists := e.findBotLocked(botID)
			if !exists {
				err = fmt.Errorf("Bot 不存在：%s", botID)
				return
			}
			if ptrValue(bot.ProjectID) != "" {
				err = fmt.Errorf("「%s」是项目角色，不能作为受邀长期成员加入", bot.Name)
				return
			}
			if bot.ID != project.LeadBotID && !slices.Contains(project.MemberBotIDs, bot.ID) {
				project.MemberBotIDs = append(project.MemberBotIDs, bot.ID)
				changed = true
			}
		} else if botID == project.LeadBotID {
			err = fmt.Errorf("不能移除项目 lead")
			return
		} else if slices.Contains(project.MemberBotIDs, botID) {
			project.MemberBotIDs = slices.DeleteFunc(project.MemberBotIDs, func(id string) bool { return id == botID })
			changed = true
		}
		if changed {
			if err = e.saveProjectLocked(project); err != nil {
				return
			}
		}
		result = emptyProjectResult(project)
	})
	if err == nil {
		e.refreshProjectWorkspaces(projectID)
	}
	return result, err
}

func (e *Engine) refreshProjectWorkspaces(projectID string) {
	project, ok := e.loadStoredProject(projectID)
	if !ok {
		return
	}
	botByID := map[string]protocol.Bot{}
	for _, b := range e.store.LoadBots() {
		botByID[b.ID] = b
		if ptrValue(b.ProjectID) == project.ID {
			_ = e.prepareWorkspace(b)
		}
	}
	for _, th := range e.store.LoadThreads() {
		b, ok := botByID[th.BotID]
		if ptrValue(th.ProjectID) != project.ID || !ok {
			continue
		}
		ag, ok := e.findAgent(th.AgentID)
		if !ok {
			ag, ok = e.findAgent(b.AgentID)
		}
		if ok {
			_ = e.prepareThreadWorkspace(th, b, ag)
		}
	}
}

func (e *Engine) projectArchiveBlockersLocked(project protocol.Project) (blockers []string) {
	for _, th := range e.threads {
		if ptrValue(th.ProjectID) != project.ID {
			continue
		}
		st := e.threadStatuses[th.ID]
		if st.State == protocol.BotStateBlocked {
			blockers = append(blockers, fmt.Sprintf("话题「%s」(%s) 阻塞中", th.Title, th.ID))
		} else if e.hasPendingThreadTaskLocked(th.ID) || st.State == protocol.BotStateWorking || st.State == protocol.BotStateRunning || th.Run != nil {
			blockers = append(blockers, fmt.Sprintf("话题「%s」(%s) 运行中", th.Title, th.ID))
		}
	}
	state, err := e.store.LoadBoardState(project.ID)
	if err != nil {
		return blockers
	}
	for _, id := range slices.Sorted(maps.Keys(state.Cards)) {
		if card := state.Cards[id]; card.Status == protocol.BoardCardDoing || card.Status == protocol.BoardCardBlocked {
			blockers = append(blockers, fmt.Sprintf("卡片 %s「%s」处于 %s", card.ID, card.Title, card.Status))
		}
	}
	return blockers
}

type projectThreadStop struct {
	threadID   string
	generation int
}

func (e *Engine) archiveProject(params archiveProjectParams) (result protocol.ProjectResult, err error) {
	projectID := strings.TrimSpace(params.ProjectID)
	if projectID == "" {
		return result, fmt.Errorf("缺少 projectId")
	}
	if !params.Confirm {
		err = e.projectSync(func() {
			project, ok := e.findProjectLocked(projectID)
			if !ok {
				err = fmt.Errorf("项目不存在：%s", projectID)
				return
			}
			result = protocol.ProjectResult{Project: cloneProject(project), Blockers: e.projectArchiveBlockersLocked(project), NeedsConfirm: true, Archived: project.Status == protocol.ProjectStatusArchived}
		})
		return result, err
	}
	var blockers []string
	var stops []projectThreadStop
	err = e.projectSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Status == protocol.ProjectStatusArchived {
			return
		}
		blockers = e.projectArchiveBlockersLocked(project)
		if project.Status != protocol.ProjectStatusArchiving {
			project.Status = protocol.ProjectStatusArchiving
			if err = e.saveProjectLocked(project); err != nil {
				return
			}
		}
		for _, th := range e.threads {
			if ptrValue(th.ProjectID) != projectID {
				continue
			}
			if th.Kind == protocol.ThreadKindDefault || !th.IsOpen() {
				if th.Run != nil && th.Run.Generation > 0 {
					stops = append(stops, projectThreadStop{th.ID, th.Run.Generation})
				}
				continue
			}
			updated, stopGen, closeErr := e.closeThreadLocked(th.ID)
			if closeErr != nil {
				err = closeErr
				return
			}
			if stopGen == 0 && updated.Run != nil {
				stopGen = updated.Run.Generation
			}
			if stopGen > 0 {
				stops = append(stops, projectThreadStop{updated.ID, stopGen})
			}
		}
	})
	if err != nil {
		return result, err
	}
	var cur protocol.Project
	var found bool
	e.doSync(func() { cur, found = e.findProjectLocked(projectID) })
	if found && cur.Status == protocol.ProjectStatusArchived {
		return protocol.ProjectResult{Project: cloneProject(cur), Blockers: blockers, Archived: true}, nil
	}
	for _, st := range stops {
		if stopErr := e.stopThreadRun(context.Background(), st.threadID, st.generation); stopErr != nil {
			return result, fmt.Errorf("停止项目话题 %s 失败：%w", st.threadID, stopErr)
		}
		var cleared bool
		if !e.doSync(func() {
			th, _, exists := e.findThreadLocked(st.threadID)
			cleared = !exists || th.Run == nil || th.Run.Generation != st.generation
		}) {
			return result, errEngineStopped
		}
		if !cleared {
			return result, fmt.Errorf("话题 %s 终端停止后 Run 尚未清空", st.threadID)
		}
	}
	e.cleanupProjectRoleThreadConfig(projectID)
	err = e.projectSync(func() {
		project, exists := e.findProjectLocked(projectID)
		if !exists {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Status != protocol.ProjectStatusArchived {
			now := protocol.NowTimestamp()
			project.Status, project.ArchivedAt = protocol.ProjectStatusArchived, &now
			if err = e.saveProjectLocked(project); err != nil {
				return
			}
		}
		result = protocol.ProjectResult{Project: cloneProject(project), Blockers: blockers, Archived: true}
	})
	return result, err
}

func (e *Engine) cleanupProjectRoleThreadConfig(projectID string) {
	roles := map[string]struct{}{}
	for _, b := range e.store.LoadBots() {
		if ptrValue(b.ProjectID) == projectID {
			roles[b.ID] = struct{}{}
		}
	}
	threadsRoot := filepath.Clean(e.store.ThreadsDir())
	managed := []string{
		"AGENTS.md", "CLAUDE.md", ".mcp.json", "target", ".lulubot/progress-hook.sh", ".lulubot/statusline-hook.sh",
		".lulubot/statusline.sh", ".lulubot/memory-boot-hook.sh", ".lulubot/memory-boot.sh",
		".pi/mcp.json", ".pi/extensions/lulubot-progress.ts", ".claude/settings.local.json", ".codex/hooks.json",
	}
	for _, th := range e.store.LoadThreads() {
		_, role := roles[th.BotID]
		clean := filepath.Clean(strings.TrimSpace(th.RunDir))
		if th.Kind == protocol.ThreadKindDefault || ptrValue(th.ProjectID) != projectID || !role ||
			strings.TrimSpace(th.RunDir) == "" || filepath.Dir(clean) != threadsRoot {
			continue
		}
		if info, err := os.Lstat(clean); err != nil || info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
			continue
		}
		for _, rel := range managed {
			target := filepath.Join(clean, rel)
			if info, err := os.Lstat(target); err == nil && (!info.IsDir() || info.Mode()&os.ModeSymlink != 0) {
				_ = os.Remove(target)
			}
		}
	}
}

func (e *Engine) resumeArchivingProjects() {
	var ids []string
	if !e.doSync(func() {
		for _, p := range e.projects {
			if p.Status == protocol.ProjectStatusArchiving {
				ids = append(ids, p.ID)
			}
		}
	}) {
		return
	}
	for _, id := range ids {
		if _, err := e.archiveProject(archiveProjectParams{ProjectID: id, Confirm: true}); err != nil {
			log.Printf("[project] 续做归档项目 %s 失败：%v", id, err)
		}
	}
}
