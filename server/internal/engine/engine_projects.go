package engine

import (
	"context"
	"fmt"
	"log"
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

// 项目生命周期与归档相关常量。
const (
	// projectIDPrefix 自动生成项目 ID 的前缀。
	projectIDPrefix = "prj-"
	// projectIDShortLength 项目 ID 短键长度。
	projectIDShortLength = 10
	// projectBoardRootEventMaxRunes 项目看板 root 事件正文最大字符数。
	projectBoardRootEventMaxRunes = 2000
)

type createProjectParams struct {
	Name      string  `json:"name"`
	Dir       *string `json:"dir,omitempty"`
	LeadBotID *string `json:"leadBotId,omitempty"`
}

type updateProjectParams struct {
	ID        string  `json:"id,omitempty"`
	ProjectID string  `json:"projectId,omitempty"`
	Name      *string `json:"name,omitempty"`
	Dir       *string `json:"dir,omitempty"`
	LeadBotID *string `json:"leadBotId,omitempty"`
	ClearDir  *bool   `json:"clearDir,omitempty"`
}

type projectMemberParams struct {
	ID        string `json:"id,omitempty"`
	ProjectID string `json:"projectId,omitempty"`
	BotID     string `json:"botId"`
}

type archiveProjectParams struct {
	ID        string `json:"id,omitempty"`
	ProjectID string `json:"projectId,omitempty"`
	Confirm   bool   `json:"confirm,omitempty"`
}

func (p updateProjectParams) projectID() string {
	if strings.TrimSpace(p.ProjectID) != "" {
		return strings.TrimSpace(p.ProjectID)
	}
	return strings.TrimSpace(p.ID)
}

func (p projectMemberParams) projectID() string {
	if strings.TrimSpace(p.ProjectID) != "" {
		return strings.TrimSpace(p.ProjectID)
	}
	return strings.TrimSpace(p.ID)
}

func (p archiveProjectParams) projectID() string {
	if strings.TrimSpace(p.ProjectID) != "" {
		return strings.TrimSpace(p.ProjectID)
	}
	return strings.TrimSpace(p.ID)
}

// findProjectLocked 在主循环内按 ID 查找项目副本。
func (e *Engine) findProjectLocked(projectID string) (protocol.Project, bool) {
	for _, p := range e.projects {
		if p.ID == projectID {
			return cloneProject(p), true
		}
	}
	return protocol.Project{}, false
}

func cloneProject(p protocol.Project) protocol.Project {
	cp := p
	cp.MemberBotIDs = append([]string(nil), p.MemberBotIDs...)
	if p.Dir != nil {
		dir := *p.Dir
		cp.Dir = &dir
	}
	if p.RootTaskID != nil {
		id := *p.RootTaskID
		cp.RootTaskID = &id
	}
	if p.ArchivedAt != nil {
		ts := *p.ArchivedAt
		cp.ArchivedAt = &ts
	}
	return cp
}

// reloadProjectsLocked 从磁盘重读项目列表，变化时更新内存并按需广播。
func (e *Engine) reloadProjectsLocked(broadcast bool) {
	next := e.store.LoadProjects()
	for i := range next {
		next[i].Normalize()
	}
	changed := len(next) != len(e.projects)
	if !changed {
		for i := range next {
			if !projectsEqual(next[i], e.projects[i]) {
				changed = true
				break
			}
		}
	}
	if changed {
		e.projects = next
	}
	if changed && broadcast {
		e.broadcastProjectsLocked()
	}
}

func projectsEqual(a, b protocol.Project) bool {
	if a.ID != b.ID || a.Name != b.Name || a.LeadBotID != b.LeadBotID || a.Status != b.Status ||
		a.Implicit != b.Implicit || !slices.Equal(a.MemberBotIDs, b.MemberBotIDs) {
		return false
	}
	if ptrValue(a.Dir) != ptrValue(b.Dir) || ptrValue(a.RootTaskID) != ptrValue(b.RootTaskID) {
		return false
	}
	if (a.ArchivedAt == nil) != (b.ArchivedAt == nil) {
		return false
	}
	if a.ArchivedAt != nil && !a.ArchivedAt.Equal(*b.ArchivedAt) {
		return false
	}
	return true
}

// projectSnapshotLocked 返回快照使用的显式项目列表与看板摘要（隐式项目不暴露给客户端）。
func (e *Engine) projectSnapshotLocked() ([]protocol.Project, map[string]protocol.ProjectBoardSummary) {
	projects := make([]protocol.Project, 0, len(e.projects))
	boards := make(map[string]protocol.ProjectBoardSummary)
	for _, p := range e.projects {
		if !protocol.IsExplicitProject(p) {
			continue
		}
		projects = append(projects, cloneProject(p))
		boards[p.ID] = e.projectBoardSummaryLocked(p)
	}
	return projects, boards
}

// projectBoardSummaryLocked 构建单个项目的轻量看板摘要（卡片列表 + 项目话题运行态）。
func (e *Engine) projectBoardSummaryLocked(project protocol.Project) protocol.ProjectBoardSummary {
	summary := protocol.ProjectBoardSummary{
		ProjectID:      project.ID,
		Cards:          []protocol.BoardCard{},
		ThreadStatuses: map[string]protocol.BotRuntimeStatus{},
	}
	if state, err := e.store.LoadProjectBoardState(project.ID); err == nil {
		ids := make([]string, 0, len(state.Cards))
		for id := range state.Cards {
			ids = append(ids, id)
		}
		sort.Strings(ids)
		for _, id := range ids {
			card := state.Cards[id]
			card.Artifacts = append([]string(nil), card.Artifacts...)
			summary.Cards = append(summary.Cards, card)
		}
	}
	for _, th := range e.threads {
		if th.ProjectID == nil || *th.ProjectID != project.ID {
			continue
		}
		if st, ok := e.threadStatuses[th.ID]; ok {
			summary.ThreadStatuses[th.ID] = st
		}
	}
	return summary
}

// broadcastProjectsLocked 广播显式项目列表与看板摘要（隐式项目不进入客户端事件）。
func (e *Engine) broadcastProjectsLocked() {
	projects, boards := e.projectSnapshotLocked()
	e.broadcastLocked(protocol.EventProjects, protocol.ProjectsEventData{
		Projects:      projects,
		ProjectBoards: boards,
	})
}

// isBotProjectMember 判断 Bot 是否为项目成员（lead、受邀长期角色或项目角色）。
func (e *Engine) isBotProjectMember(project protocol.Project, botID string) bool {
	if botID == "" {
		return false
	}
	if project.LeadBotID == botID || slices.Contains(project.MemberBotIDs, botID) {
		return true
	}
	if bot, ok := e.findBotLocked(botID); ok && bot.ProjectID != nil && *bot.ProjectID == project.ID {
		return true
	}
	return false
}

func projectHasBotMember(project protocol.Project, bots []protocol.Bot, botID string) bool {
	if botID == "" {
		return false
	}
	if project.LeadBotID == botID || slices.Contains(project.MemberBotIDs, botID) {
		return true
	}
	for _, b := range bots {
		if b.ID == botID && b.ProjectID != nil && *b.ProjectID == project.ID {
			return true
		}
	}
	return false
}

// isBotArchivedLocked 判断 Bot 是否为已停服（归档中或已归档）的项目角色。
func (e *Engine) isBotArchivedLocked(bot protocol.Bot) bool {
	if bot.ProjectID == nil || strings.TrimSpace(*bot.ProjectID) == "" {
		return false
	}
	project, ok := e.findProjectLocked(*bot.ProjectID)
	if !ok {
		return true
	}
	return project.Status != protocol.ProjectStatusActive
}

// projectForThreadLocked 返回话题所属显式/隐式项目（若有）。
func (e *Engine) projectForThreadLocked(threadID string) (protocol.Project, bool) {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || th.ProjectID == nil || strings.TrimSpace(*th.ProjectID) == "" {
		return protocol.Project{}, false
	}
	return e.findProjectLocked(strings.TrimSpace(*th.ProjectID))
}

// resolveProjectForMCPCallerLocked 解析 MCP 调用方当前项目：优先话题所属项目；长期角色默认话题在唯一活跃项目内时回退该成员项目。
func (e *Engine) resolveProjectForMCPCallerLocked(bot protocol.Bot, thread protocol.Thread) (protocol.Project, bool) {
	if thread.ProjectID != nil && strings.TrimSpace(*thread.ProjectID) != "" {
		return e.findProjectLocked(strings.TrimSpace(*thread.ProjectID))
	}
	if bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) != "" {
		return e.findProjectLocked(strings.TrimSpace(*bot.ProjectID))
	}
	if thread.Kind != protocol.ThreadKindDefault {
		return protocol.Project{}, false
	}
	var matched protocol.Project
	count := 0
	for _, p := range e.projects {
		if p.Implicit || p.Status != protocol.ProjectStatusActive {
			continue
		}
		if projectHasBotMember(p, e.bots, bot.ID) {
			matched = p
			count++
		}
	}
	if count == 1 {
		return cloneProject(matched), true
	}
	return protocol.Project{}, false
}

// isProjectLeadBot 判断机器人是否为任一活跃显式/隐式项目的 lead（用于 MCP bot_create 暴露）。
func (e *Engine) isProjectLeadBotLocked(botID string) bool {
	for _, p := range e.projects {
		if p.LeadBotID == botID && p.Status == protocol.ProjectStatusActive {
			return true
		}
	}
	return false
}

// projectAdapterContextForBot 构造项目角色 Bot 工作区准备所需的项目上下文与额外记忆命名空间。
func (e *Engine) projectAdapterContextForBot(bot protocol.Bot) (*adapter.ProjectContext, []string) {
	if bot.ProjectID == nil || strings.TrimSpace(*bot.ProjectID) == "" {
		return nil, nil
	}
	projectID := strings.TrimSpace(*bot.ProjectID)
	var project protocol.Project
	found := false
	for _, p := range e.store.LoadProjects() {
		if p.ID == projectID {
			project = p
			found = true
			break
		}
	}
	if !found {
		return nil, nil
	}
	ctx := e.buildProjectAdapterContext(project)
	return &ctx, []string{project.MemoryNamespace(), bot.MemoryNamespace}
}

// projectAdapterContextForThread 构造话题工作区准备所需的项目上下文与额外记忆命名空间。
func (e *Engine) projectAdapterContextForThread(thread protocol.Thread, bot protocol.Bot) (*adapter.ProjectContext, []string) {
	projectID := ""
	if thread.ProjectID != nil {
		projectID = strings.TrimSpace(*thread.ProjectID)
	}
	if projectID == "" && bot.ProjectID != nil {
		projectID = strings.TrimSpace(*bot.ProjectID)
	}
	if projectID == "" {
		return nil, nil
	}
	var project protocol.Project
	found := false
	for _, p := range e.store.LoadProjects() {
		if p.ID == projectID {
			project = p
			found = true
			break
		}
	}
	if !found {
		return nil, nil
	}
	ctx := e.buildProjectAdapterContext(project)
	if bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) == project.ID {
		return &ctx, []string{project.MemoryNamespace(), bot.MemoryNamespace}
	}
	return &ctx, []string{bot.MemoryNamespace, project.MemoryNamespace()}
}

func (e *Engine) buildProjectAdapterContext(project protocol.Project) adapter.ProjectContext {
	bots := e.store.LoadBots()
	leadName := project.LeadBotID
	names := make([]string, 0, len(project.MemberBotIDs)+4)
	seen := map[string]struct{}{}
	for _, b := range bots {
		if b.ID == project.LeadBotID {
			leadName = b.Name
		}
		if projectHasBotMember(project, bots, b.ID) && b.ID != project.LeadBotID {
			if _, ok := seen[b.ID]; !ok {
				seen[b.ID] = struct{}{}
				names = append(names, b.Name)
			}
		}
	}
	sort.Strings(names)
	dir := ""
	if project.Dir != nil {
		dir = strings.TrimSpace(*project.Dir)
	}
	return adapter.ProjectContext{
		ID:        project.ID,
		Name:      project.Name,
		LeadName:  leadName,
		Members:   names,
		Dir:       dir,
		DocsDir:   e.store.ProjectDocsDir(project.ID),
		BoardPath: e.store.ProjectBoardPath(project.ID),
		FilesDir:  e.store.ProjectFilesDir(project.ID),
	}
}

// validateProjectDir 校验项目外部目录真实路径（仅引用，不写入、不删除、不重命名）。
func validateProjectDir(raw *string) (*string, error) {
	if raw == nil {
		return nil, nil
	}
	trimmed := strings.TrimSpace(*raw)
	if trimmed == "" {
		return nil, nil
	}
	if trimmed == "~" || strings.HasPrefix(trimmed, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if trimmed == "~" {
				trimmed = home
			} else {
				trimmed = filepath.Join(home, trimmed[2:])
			}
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
	info, err := os.Stat(real)
	if err != nil || !info.IsDir() {
		return nil, fmt.Errorf("项目目录不是有效目录：%s", trimmed)
	}
	return &real, nil
}

func newProjectID() string {
	hexID := strings.ReplaceAll(util.NewUUID(), "-", "")
	return projectIDPrefix + hexID[:projectIDShortLength]
}

// createProject 新建显式项目并创建托管目录（docs/files），不触碰外部 Dir。
func (e *Engine) createProject(params createProjectParams) (protocol.ProjectResult, error) {
	name := strings.TrimSpace(params.Name)
	if name == "" {
		return protocol.ProjectResult{}, fmt.Errorf("项目名称不能为空")
	}
	dir, err := validateProjectDir(params.Dir)
	if err != nil {
		return protocol.ProjectResult{}, err
	}
	var result protocol.ProjectResult
	if !e.doSync(func() {
		leadID := strings.TrimSpace(ptrValue(params.LeadBotID))
		if leadID == "" {
			for _, b := range e.bots {
				if b.IsLead {
					leadID = b.ID
					break
				}
			}
		}
		if leadID == "" {
			err = fmt.Errorf("缺少项目 lead：请指定 leadBotId 或先创建全局 Lead Bot")
			return
		}
		lead, ok := e.findBotLocked(leadID)
		if !ok {
			err = fmt.Errorf("Lead Bot 不存在：%s", leadID)
			return
		}
		if e.isBotArchivedLocked(lead) {
			err = fmt.Errorf("Lead Bot「%s」所属项目已归档或正在归档", lead.Name)
			return
		}
		id := newProjectID()
		for _, existing := range e.projects {
			if existing.ID == id {
				id = newProjectID()
				break
			}
		}
		now := protocol.NowTimestamp()
		project := protocol.Project{
			ID:           id,
			Name:         name,
			Dir:          dir,
			LeadBotID:    leadID,
			MemberBotIDs: []string{},
			Status:       protocol.ProjectStatusActive,
			CreatedAt:    now,
		}
		if err = e.store.EnsureProjectDirs(project); err != nil {
			return
		}
		if err = e.store.UpsertProject(project); err != nil {
			return
		}
		e.reloadProjectsLocked(false)
		e.broadcastProjectsLocked()
		result = protocol.ProjectResult{Project: cloneProject(project), Blockers: []string{}}
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	return result, err
}

// updateProject 更新项目名称、外部目录引用或 lead。
func (e *Engine) updateProject(params updateProjectParams) (protocol.ProjectResult, error) {
	projectID := params.projectID()
	if projectID == "" {
		return protocol.ProjectResult{}, fmt.Errorf("缺少 projectId")
	}
	var newDir *string
	clearDir := params.ClearDir != nil && *params.ClearDir
	dirChanged := params.Dir != nil || clearDir
	if clearDir {
		empty := ""
		newDir = &empty
	} else if params.Dir != nil {
		resolved, err := validateProjectDir(params.Dir)
		if err != nil {
			return protocol.ProjectResult{}, err
		}
		newDir = resolved
	}
	var result protocol.ProjectResult
	var err error
	if !e.doSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Implicit {
			err = fmt.Errorf("隐式项目不支持手工修改")
			return
		}
		if project.Status == protocol.ProjectStatusArchived {
			err = fmt.Errorf("项目已归档，不能修改")
			return
		}
		if params.Name != nil {
			trimmed := strings.TrimSpace(*params.Name)
			if trimmed == "" {
				err = fmt.Errorf("项目名称不能为空")
				return
			}
			project.Name = trimmed
		}
		if params.LeadBotID != nil {
			leadID := strings.TrimSpace(*params.LeadBotID)
			lead, exists := e.findBotLocked(leadID)
			if !exists {
				err = fmt.Errorf("Lead Bot 不存在：%s", leadID)
				return
			}
			if e.isBotArchivedLocked(lead) {
				err = fmt.Errorf("Lead Bot「%s」所属项目已归档或正在归档", lead.Name)
				return
			}
			if !e.isBotProjectMember(project, lead.ID) {
				err = fmt.Errorf("Lead Bot「%s」不是项目成员", lead.Name)
				return
			}
			project.LeadBotID = lead.ID
		}
		if dirChanged {
			if newDir == nil || strings.TrimSpace(*newDir) == "" {
				project.Dir = nil
			} else {
				project.Dir = newDir
			}
		}
		if err = e.store.UpsertProject(project); err != nil {
			return
		}
		e.reloadProjectsLocked(false)
		e.broadcastProjectsLocked()
		result = protocol.ProjectResult{Project: cloneProject(project), Blockers: []string{}}
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	if err != nil {
		return protocol.ProjectResult{}, err
	}
	e.refreshProjectWorkspaces(projectID)
	return result, nil
}

// inviteProjectMember 邀请长期角色加入项目（项目角色通过 bot_create(project) 创建，不写入 MemberBotIDs）。
func (e *Engine) inviteProjectMember(params projectMemberParams) (protocol.ProjectResult, error) {
	projectID := params.projectID()
	botID := strings.TrimSpace(params.BotID)
	if projectID == "" || botID == "" {
		return protocol.ProjectResult{}, fmt.Errorf("缺少 projectId 或 botId")
	}
	var result protocol.ProjectResult
	var err error
	if !e.doSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Status != protocol.ProjectStatusActive {
			err = fmt.Errorf("项目已归档或正在归档，不能邀请成员")
			return
		}
		bot, ok := e.findBotLocked(botID)
		if !ok {
			err = fmt.Errorf("Bot 不存在：%s", botID)
			return
		}
		if bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) != "" {
			err = fmt.Errorf("「%s」是项目角色，不能作为受邀长期成员加入", bot.Name)
			return
		}
		if !slices.Contains(project.MemberBotIDs, bot.ID) && bot.ID != project.LeadBotID {
			project.MemberBotIDs = append(project.MemberBotIDs, bot.ID)
			if err = e.store.UpsertProject(project); err != nil {
				return
			}
			e.reloadProjectsLocked(false)
			e.broadcastProjectsLocked()
		}
		result = protocol.ProjectResult{Project: cloneProject(project), Blockers: []string{}}
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	if err != nil {
		return protocol.ProjectResult{}, err
	}
	e.refreshProjectWorkspaces(projectID)
	return result, nil
}

// removeProjectMember 移除受邀长期角色成员（不可移除 lead）。
func (e *Engine) removeProjectMember(params projectMemberParams) (protocol.ProjectResult, error) {
	projectID := params.projectID()
	botID := strings.TrimSpace(params.BotID)
	if projectID == "" || botID == "" {
		return protocol.ProjectResult{}, fmt.Errorf("缺少 projectId 或 botId")
	}
	var result protocol.ProjectResult
	var err error
	if !e.doSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Status != protocol.ProjectStatusActive {
			err = fmt.Errorf("项目已归档或正在归档，不能移除成员")
			return
		}
		if botID == project.LeadBotID {
			err = fmt.Errorf("不能移除项目 lead")
			return
		}
		if slices.Contains(project.MemberBotIDs, botID) {
			kept := make([]string, 0, len(project.MemberBotIDs))
			for _, id := range project.MemberBotIDs {
				if id != botID {
					kept = append(kept, id)
				}
			}
			project.MemberBotIDs = kept
			if err = e.store.UpsertProject(project); err != nil {
				return
			}
			e.reloadProjectsLocked(false)
			e.broadcastProjectsLocked()
		}
		result = protocol.ProjectResult{Project: cloneProject(project), Blockers: []string{}}
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	if err != nil {
		return protocol.ProjectResult{}, err
	}
	e.refreshProjectWorkspaces(projectID)
	return result, nil
}

// refreshProjectWorkspaces 刷新项目角色工作区与项目话题运行目录中的项目层指令引用。
func (e *Engine) refreshProjectWorkspaces(projectID string) {
	project, ok := func() (protocol.Project, bool) {
		var p protocol.Project
		var found bool
		e.doSync(func() {
			p, found = e.findProjectLocked(projectID)
		})
		return p, found
	}()
	if !ok || project.Implicit {
		return
	}
	bots := e.store.LoadBots()
	botByID := make(map[string]protocol.Bot, len(bots))
	for _, b := range bots {
		botByID[b.ID] = b
	}
	for _, b := range bots {
		if b.ProjectID != nil && *b.ProjectID == project.ID {
			_ = e.prepareWorkspace(b)
		}
	}
	for _, th := range e.store.LoadThreads() {
		if th.ProjectID == nil || *th.ProjectID != project.ID {
			continue
		}
		b, ok := botByID[th.BotID]
		if !ok {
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

// projectArchiveBlockersLocked 汇总归档阻塞项：项目内运行中/阻塞话题与 doing/blocked 卡片。
func (e *Engine) projectArchiveBlockersLocked(project protocol.Project) []string {
	blockers := make([]string, 0)
	for _, th := range e.threads {
		if th.ProjectID == nil || *th.ProjectID != project.ID {
			continue
		}
		st := e.threadStatuses[th.ID]
		pending := e.hasPendingThreadTaskLocked(th.ID)
		blocked := st.State == protocol.BotStateBlocked
		running := pending || st.State == protocol.BotStateWorking || st.State == protocol.BotStateRunning || th.Run != nil
		if blocked {
			blockers = append(blockers, fmt.Sprintf("话题「%s」(%s) 阻塞中", th.Title, th.ID))
		} else if running {
			blockers = append(blockers, fmt.Sprintf("话题「%s」(%s) 运行中", th.Title, th.ID))
		}
	}
	if state, err := e.store.LoadProjectBoardState(project.ID); err == nil {
		ids := make([]string, 0, len(state.Cards))
		for id := range state.Cards {
			ids = append(ids, id)
		}
		sort.Strings(ids)
		for _, id := range ids {
			card := state.Cards[id]
			if card.Status == protocol.BoardCardDoing || card.Status == protocol.BoardCardBlocked {
				blockers = append(blockers, fmt.Sprintf("卡片 %s「%s」处于 %s", card.ID, card.Title, card.Status))
			}
		}
	}
	if e.projectPrecheckHook != nil {
		for _, line := range e.projectPrecheckHook(cloneProject(project)) {
			if strings.TrimSpace(line) != "" {
				blockers = append(blockers, line)
			}
		}
	}
	return blockers
}

// archiveProject 归档项目：confirm=false 时仅返回预检阻塞项；confirm=true 执行 6 步安全归档。
func (e *Engine) archiveProject(params archiveProjectParams) (protocol.ProjectResult, error) {
	projectID := params.projectID()
	if projectID == "" {
		return protocol.ProjectResult{}, fmt.Errorf("缺少 projectId")
	}
	if !params.Confirm {
		var result protocol.ProjectResult
		var err error
		if !e.doSync(func() {
			project, ok := e.findProjectLocked(projectID)
			if !ok {
				err = fmt.Errorf("项目不存在：%s", projectID)
				return
			}
			if project.Implicit {
				err = fmt.Errorf("隐式项目不支持手工归档")
				return
			}
			blockers := e.projectArchiveBlockersLocked(project)
			result = protocol.ProjectResult{
				Project:      cloneProject(project),
				Blockers:     blockers,
				NeedsConfirm: true,
				Archived:     project.Status == protocol.ProjectStatusArchived,
			}
		}) {
			return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
		}
		return result, err
	}

	// 第 1–2 步：置 archiving，拒绝新派单并汇总阻塞项
	var (
		project  protocol.Project
		blockers []string
		err      error
	)
	if !e.doSync(func() {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		if project.Implicit {
			err = fmt.Errorf("隐式项目不支持手工归档")
			return
		}
		if project.Status == protocol.ProjectStatusArchived {
			blockers = e.projectArchiveBlockersLocked(project)
			return
		}
		blockers = e.projectArchiveBlockersLocked(project)
		project.Status = protocol.ProjectStatusArchiving
		if err = e.store.UpsertProject(project); err != nil {
			return
		}
		e.reloadProjectsLocked(false)
		e.broadcastProjectsLocked()
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	if err != nil {
		return protocol.ProjectResult{}, err
	}
	if project.Status == protocol.ProjectStatusArchived {
		return protocol.ProjectResult{Project: project, Blockers: blockers, Archived: true}, nil
	}

	// 第 3 步：停止且仅停止本项目话题（Thread.ProjectID == 本项目）并核实 Run 已清空
	var threadIDs []string
	var roleBotIDs []string
	if !e.doSync(func() {
		for _, th := range e.threads {
			if th.ProjectID != nil && *th.ProjectID == projectID {
				threadIDs = append(threadIDs, th.ID)
			}
		}
		for _, b := range e.bots {
			if b.ProjectID != nil && *b.ProjectID == projectID {
				roleBotIDs = append(roleBotIDs, b.ID)
			}
		}
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	for _, thID := range threadIDs {
		if err := e.stopProjectThread(ctxOrBackground(), thID); err != nil {
			return protocol.ProjectResult{}, fmt.Errorf("停止项目话题 %s 失败：%w", thID, err)
		}
	}

	// 第 4 步：可选 lead 经验提炼钩子（默认跳过）
	if e.projectRefineHook != nil {
		e.projectRefineHook(project)
	}

	// 第 5 步：项目角色停服（禁投递、撤 MCP 权限），回收其非默认话题 RunDir
	for _, roleBotID := range roleBotIDs {
		for _, th := range e.store.LoadThreads() {
			if th.BotID != roleBotID || th.Kind == protocol.ThreadKindDefault {
				continue
			}
			if err := e.stopProjectThread(ctxOrBackground(), th.ID); err != nil {
				return protocol.ProjectResult{}, fmt.Errorf("停止项目角色话题 %s 失败：%w", th.ID, err)
			}
			e.removeManagedThreadRunDir(th.RunDir)
		}
	}

	// 第 6 步：冻结看板并置 archived
	var result protocol.ProjectResult
	if !e.doSync(func() {
		cur, ok := e.findProjectLocked(projectID)
		if !ok {
			err = fmt.Errorf("项目不存在：%s", projectID)
			return
		}
		now := protocol.NowTimestamp()
		cur.Status = protocol.ProjectStatusArchived
		cur.ArchivedAt = &now
		if err = e.store.UpsertProject(cur); err != nil {
			return
		}
		e.reloadProjectsLocked(false)
		// 取消本项目话题上所有未完成任务，防止归档后继续投递
		var pending []protocol.DispatchTask
		projectThreadSet := make(map[string]struct{})
		for _, th := range e.threads {
			if th.ProjectID != nil && *th.ProjectID == projectID {
				projectThreadSet[th.ID] = struct{}{}
			}
		}
		for _, tk := range e.tasks {
			if _, ok := projectThreadSet[tk.ThreadID]; ok && protocol.IsPendingTaskStatus(tk.Status) {
				pending = append(pending, tk)
			}
		}
		for i, tk := range pending {
			e.cancelTaskInternalLocked(tk, i == len(pending)-1, "项目归档")
		}
		e.broadcastProjectsLocked()
		result = protocol.ProjectResult{
			Project:      cloneProject(cur),
			Blockers:     blockers,
			NeedsConfirm: false,
			Archived:     true,
		}
	}) {
		return protocol.ProjectResult{}, fmt.Errorf("引擎正在停止")
	}
	if err != nil {
		return protocol.ProjectResult{}, err
	}
	return result, nil
}

// stopProjectThread 停止单个项目话题当前运行代次并核实 Run 已清空（无运行时返回 nil 表示无需停）。
func (e *Engine) stopProjectThread(ctx context.Context, threadID string) error {
	var generation int
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.Run == nil {
			generation = 0
			return
		}
		generation = th.Run.Generation
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if generation == 0 {
		return nil
	}
	if err := e.stopThreadRun(ctx, threadID, generation); err != nil {
		return err
	}
	var cleared bool
	e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		cleared = !ok || th.Run == nil
	})
	if !cleared {
		return fmt.Errorf("话题 %s 终端停止后 Run 尚未清空", threadID)
	}
	return nil
}

func ctxOrBackground() context.Context {
	return context.Background()
}

// removeManagedThreadRunDir 仅删除 threads/ 直接子目录，绝不删除软链目标或外部目录。
func (e *Engine) removeManagedThreadRunDir(runDir string) {
	clean := filepath.Clean(strings.TrimSpace(runDir))
	if clean == "" || strings.TrimSpace(runDir) == "" {
		return
	}
	threadsRoot := filepath.Clean(e.store.ThreadsDir())
	if filepath.Dir(clean) != threadsRoot {
		return
	}
	info, err := os.Lstat(clean)
	if err != nil {
		return
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return
	}
	if err := os.RemoveAll(clean); err != nil {
		log.Printf("[project] 回收项目角色话题运行目录 %s 失败：%v", clean, err)
	}
}

// projectThreadForBotLocked 解析 Bot 在项目内的唤醒目标话题。
func (e *Engine) projectThreadForBotLocked(project protocol.Project, botID, preferredThreadID string) string {
	if preferredThreadID != "" {
		if th, _, ok := e.findThreadLocked(preferredThreadID); ok && th.BotID == botID && th.IsOpen() &&
			th.ProjectID != nil && *th.ProjectID == project.ID {
			return th.ID
		}
	}
	for _, th := range e.threads {
		if th.BotID == botID && th.IsOpen() && th.ProjectID != nil && *th.ProjectID == project.ID {
			return th.ID
		}
	}
	if th, ok := e.defaultThreadForBotLocked(botID); ok && th.IsOpen() {
		return th.ID
	}
	return botID
}

// findActiveImplicitProjectByRootLocked 在主循环内按根任务 ID 查找活跃隐式项目。
func (e *Engine) findActiveImplicitProjectByRootLocked(rootTaskID string) (protocol.Project, bool) {
	rootID := strings.TrimSpace(rootTaskID)
	if rootID == "" {
		return protocol.Project{}, false
	}
	for _, p := range e.projects {
		if !p.Implicit || p.RootTaskID == nil || strings.TrimSpace(*p.RootTaskID) != rootID {
			continue
		}
		if p.Status != protocol.ProjectStatusActive {
			return protocol.Project{}, false
		}
		return cloneProject(p), true
	}
	return protocol.Project{}, false
}

// recordImplicitProjectEvent 向隐式项目看板镜像记录事件（旧按根任务协作板并存期间的只写镜像）。
func (e *Engine) recordImplicitProjectEvent(rootTaskID string, entry protocol.BoardEntry) {
	project, ok := e.findActiveImplicitProjectByRootLocked(rootTaskID)
	if !ok {
		return
	}
	_, _, _ = e.store.AppendProjectBoardEntry(project.ID, entry)
}

// ensureImplicitProject 为非项目话题的 Bot 首次跨 Bot 协作创建隐式项目（幂等按根任务 ID）。
func (e *Engine) ensureImplicitProjectLocked(caller protocol.Bot, callerThreadID, rootTaskID string) (protocol.Project, bool) {
	rootID := strings.TrimSpace(rootTaskID)
	if rootID == "" {
		return protocol.Project{}, false
	}
	for _, p := range e.projects {
		if p.Implicit && p.RootTaskID != nil && strings.TrimSpace(*p.RootTaskID) == rootID {
			return cloneProject(p), true
		}
	}
	now := protocol.NowTimestamp()
	pid := newProjectID()
	for _, existing := range e.projects {
		if existing.ID == pid {
			pid = newProjectID()
			break
		}
	}
	rootCopy := rootID
	project := protocol.Project{
		ID:           pid,
		Name:         "隐式项目",
		LeadBotID:    caller.ID,
		MemberBotIDs: []string{},
		Status:       protocol.ProjectStatusActive,
		Implicit:     true,
		RootTaskID:   &rootCopy,
		CreatedAt:    now,
	}
	if err := e.store.EnsureProjectDirs(project); err != nil {
		return protocol.Project{}, false
	}
	if err := e.store.UpsertProject(project); err != nil {
		return protocol.Project{}, false
	}
	e.projects = append(e.projects, project)
	// 写入根请求事件（幂等）
	if rootTask, ok := e.findTaskLockedByID(rootID); ok {
		text := truncateRunes(strings.TrimSpace(rootTask.UserFacingPrompt()), projectBoardRootEventMaxRunes)
		from := &protocol.BoardActor{BotID: protocol.BoardUserActorID, Name: boardUserSenderName}
		if rootTask.FromBotID != nil && strings.TrimSpace(*rootTask.FromBotID) != "" {
			from = &protocol.BoardActor{BotID: *rootTask.FromBotID, ThreadID: ptrValue(rootTask.FromThreadID), Name: e.botNameByID(*rootTask.FromBotID)}
		}
		_, _, _ = e.store.AppendProjectBoardEntry(project.ID, protocol.BoardEntry{
			Timestamp: rootTask.CreatedAt,
			Kind:      protocol.BoardEntryKindRoot,
			TurnID:    rootTask.TurnID,
			From:      from,
			TaskID:    rootTask.ID,
			Text:      text,
			DedupKey:  "root:" + rootID,
		})
	}
	_ = callerThreadID
	return cloneProject(project), true
}

func (e *Engine) findTaskLockedByID(taskID string) (protocol.DispatchTask, bool) {
	for _, tk := range e.tasks {
		if tk.ID == taskID {
			return tk, true
		}
	}
	return protocol.DispatchTask{}, false
}

// maybeAutoArchiveImplicitProjectsLocked 在任务结束后检查隐式项目：根任务完成且无 pending 自动归档。
func (e *Engine) maybeAutoArchiveImplicitProjectsLocked() {
	for i := range e.projects {
		project := e.projects[i]
		if !project.Implicit || project.Status != protocol.ProjectStatusActive || project.RootTaskID == nil {
			continue
		}
		rootID := strings.TrimSpace(*project.RootTaskID)
		if rootID == "" {
			continue
		}
		rootTask, ok := e.findTaskLockedByID(rootID)
		if !ok || (rootTask.Status != protocol.TaskStatusCompleted && rootTask.Status != protocol.TaskStatusCancelled) {
			continue
		}
		pending := false
		for _, tk := range e.tasks {
			if !protocol.IsPendingTaskStatus(tk.Status) {
				continue
			}
			if tk.ID != rootID && (tk.RootTaskID == nil || strings.TrimSpace(*tk.RootTaskID) != rootID) {
				continue
			}
			// 根任务已完成时，旧协作板转发给发起方的回复通知任务不再阻塞隐式项目归档
			if tk.ID != rootID && tk.FromBotID == nil && tk.SenderBotID != nil && tk.ParentTaskID != nil {
				continue
			}
			pending = true
			break
		}
		if pending {
			continue
		}
		now := protocol.NowTimestamp()
		project.Status = protocol.ProjectStatusArchived
		project.ArchivedAt = &now
		if err := e.store.UpsertProject(project); err != nil {
			continue
		}
		e.projects[i] = project
	}
}

// projectMemoryNamespace 返回项目记忆命名空间 project-<id>。
func projectMemoryNamespace(project protocol.Project) string {
	return project.MemoryNamespace()
}

// storeProjectBoardState 便捷读取项目看板派生状态。
func (e *Engine) storeProjectBoardState(projectID string) store.ProjectBoardState {
	state, err := e.store.LoadProjectBoardState(projectID)
	if err != nil {
		return store.ProjectBoardState{
			ProjectID:           projectID,
			Cards:               map[string]protocol.BoardCard{},
			ReadSeqByThread:     map[string]int{},
			WakeCountByTurn:     map[string]int{},
			CircuitBrokenByTurn: map[string]bool{},
			DedupKeys:           map[string]int{},
		}
	}
	return state
}
