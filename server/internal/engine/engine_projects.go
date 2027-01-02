package engine

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"unicode"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

const (
	// projectIDShortLength 项目 ID 短键长度。
	projectIDShortLength = 10
)

// defaultProjectRootDir 新建项目默认目录的根路径（测试中可替换为临时目录）
var defaultProjectRootDir = func() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, "Documents", "LuluBot")
}

var errEngineStopped = errors.New("引擎正在停止")

// projectAuthFunc 项目写入闭包内的鉴权回调（exists=false 表示新建项目）。
type projectAuthFunc func(project protocol.Project, exists bool) error

func (fn projectAuthFunc) check(project protocol.Project, exists bool) error {
	if fn == nil {
		return nil
	}
	return fn(project, exists)
}

type createProjectParams struct {
	Name      string          `json:"name"`
	Dir       *string         `json:"dir,omitempty"`
	LeadBotID *string         `json:"leadBotId,omitempty"`
	NewLead   *newLeadParams  `json:"newLead,omitempty"`
	Auth      projectAuthFunc `json:"-"`
}

// newLeadParams 新建项目时同步新建的项目负责人（项目角色），与 leadBotId 互斥。
type newLeadParams struct {
	Name          string `json:"name"`
	AgentID       string `json:"agentId,omitempty"`
	TemplateBotID string `json:"templateBotId,omitempty"`
}

type updateProjectParams struct {
	ProjectID    string          `json:"projectId"`
	Name         *string         `json:"name,omitempty"`
	Dir          *string         `json:"dir,omitempty"`
	LeadBotID    *string         `json:"leadBotId,omitempty"`
	Instructions *string         `json:"-"`
	Auth         projectAuthFunc `json:"-"`
}

type projectMemberParams struct {
	ProjectID string          `json:"projectId"`
	BotID     string          `json:"botId"`
	Auth      projectAuthFunc `json:"-"`
}

type archiveProjectParams struct {
	ProjectID string          `json:"projectId"`
	Confirm   bool            `json:"confirm,omitempty"`
	Auth      projectAuthFunc `json:"-"`
}

func (e *Engine) projectOfThreadLocked(th protocol.Thread) (protocol.Project, bool) {
	if projectID := ptrValue(th.ProjectID); projectID != "" {
		return e.findProjectLocked(projectID)
	}
	return protocol.Project{}, false
}

func (e *Engine) threadServiceErrLocked(th protocol.Thread) error {
	if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
		return fmt.Errorf("会话正在停止或重置，请稍后重试")
	}
	if projectID := ptrValue(th.ProjectID); projectID != "" {
		project, ok := e.findProjectLocked(projectID)
		if !ok || project.Status != protocol.ProjectStatusActive {
			return fmt.Errorf("会话所属项目已归档或正在归档，已停服")
		}
		bot, ok := e.findBotLocked(th.BotID)
		if !ok || !isBotProjectMember(project, bot) {
			return fmt.Errorf("会话成员已不在项目中，已停服")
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

func cloneProject(p protocol.Project) protocol.Project {
	cp := p
	cp.MemberBotIDs = append([]string(nil), p.MemberBotIDs...)
	if p.Dir != nil {
		dir := *p.Dir
		cp.Dir = &dir
	}
	if p.ArchivedAt != nil {
		ts := *p.ArchivedAt
		cp.ArchivedAt = &ts
	}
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

func (e *Engine) projectSnapshotLocked() []protocol.Project {
	projects := make([]protocol.Project, len(e.projects))
	for i, p := range e.projects {
		projects[i] = cloneProject(p)
	}
	return projects
}

func (e *Engine) broadcastProjectsLocked() {
	e.broadcastLocked(protocol.EventProjects, protocol.ProjectsEventData{Projects: e.projectSnapshotLocked()})
}

func isBotProjectMember(project protocol.Project, bot protocol.Bot) bool {
	return bot.ID != "" && (bot.ID == project.LeadBotID || slices.Contains(project.MemberBotIDs, bot.ID) ||
		(bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) == project.ID))
}

// isProjectLeadBotLocked 判断 Bot 是否为某个活跃项目的负责人（用于暴露 project_* 与创建项目角色能力）；
// 注意：它不等于项目记忆读写权限，项目记忆权限统一由 memory.Client 的项目命名空间回调实时判定。
func (e *Engine) isProjectLeadBotLocked(botID string) bool {
	return slices.ContainsFunc(e.projects, func(p protocol.Project) bool {
		return p.LeadBotID == botID && p.Status == protocol.ProjectStatusActive
	})
}

// isGlobalLeadLocked 判断指定 Bot 当前是否为全局 Lead。
func (e *Engine) isGlobalLeadLocked(botID string) bool {
	for _, bot := range e.bots {
		if bot.ID == botID && bot.IsLead {
			return true
		}
	}
	return false
}

// canManageProjectLocked 判断调用方凭全局 Lead 或活跃项目 Lead 资格能否管理项目。
func (e *Engine) canManageProjectLocked(globalLead bool, botID string, p protocol.Project) bool {
	return globalLead || (p.Status == protocol.ProjectStatusActive && p.LeadBotID == botID)
}

func (e *Engine) loadStoredProject(projectID string) (protocol.Project, bool) {
	projects, err := e.store.LoadProjects()
	idx := slices.IndexFunc(projects, func(p protocol.Project) bool { return p.ID == projectID })
	if err != nil || idx < 0 {
		return protocol.Project{}, false
	}
	return projects[idx], true
}

func (e *Engine) projectContextForThread(thread protocol.Thread, bot protocol.Bot) (*adapter.ProjectContext, []string) {
	project, ok := e.loadStoredProject(ptrValue(thread.ProjectID))
	if ptrValue(thread.ProjectID) == "" || !ok {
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
	dir := ptrValue(thread.TargetDir)
	if dir == "" {
		dir = ptrValue(project.Dir)
	}
	ctx := adapter.ProjectContext{
		ID: project.ID, Name: project.Name, LeadName: leadName, Members: names, Dir: dir,
		InstructionsPath: e.store.ProjectInstructionsPath(project.ID), BoardPath: e.store.ProjectBoardPath(project.ID), FilesDir: e.store.ProjectFilesDir(project.ID),
	}
	if ptrValue(bot.ProjectID) == project.ID {
		return &ctx, []string{project.MemoryNamespace(), bot.MemoryNamespace}
	}
	return &ctx, []string{bot.MemoryNamespace, project.MemoryNamespace()}
}

func defaultProjectDir(name string) (string, error) {
	var last rune
	cleaned := strings.Map(func(r rune) rune {
		switch {
		case strings.ContainsRune("/\\:\u2028\u2029", r), unicode.IsControl(r):
			r = '-'
		case unicode.IsSpace(r):
			r = ' '
		}
		if r == last && (r == '-' || r == ' ') {
			return -1
		}
		last = r
		return r
	}, name)
	cleaned = strings.Trim(cleaned, ". -")
	if cleaned == "" {
		return "", fmt.Errorf("项目名无法生成默认目录")
	}
	root := defaultProjectRootDir()
	if root == "" {
		return "", fmt.Errorf("无法获取默认项目根目录")
	}
	return filepath.Join(root, cleaned), nil
}

func (e *Engine) validateProjectDir(trimmed string, autoCreate bool) (*string, error) {
	if trimmed == "" {
		return nil, fmt.Errorf("项目目录不能为空")
	}
	if trimmed == "~" || strings.HasPrefix(trimmed, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			trimmed = filepath.Join(home, strings.TrimPrefix(trimmed, "~"))
		}
	}
	abs, err := filepath.Abs(trimmed)
	if err != nil {
		return nil, fmt.Errorf("项目目录不合法：%w", err)
	}
	real, evalErr := filepath.EvalSymlinks(abs)
	if evalErr != nil {
		if !autoCreate || !isUnderDefaultProjectRoot(abs) {
			return nil, fmt.Errorf("项目目录不存在：%s", trimmed)
		}
		// 默认项目根目录下尚不存在的子目录：先解析最近已存在祖先做边界检查，确认安全后再创建
		resolved, err := evalSymlinksWithMissingTail(abs)
		if err != nil {
			return nil, fmt.Errorf("项目目录不存在：%s", trimmed)
		}
		if e.isInsideManagedRoot(resolved) {
			return nil, fmt.Errorf("项目目录不能位于 LuluBot 托管数据目录内：%s", trimmed)
		}
		if err := os.MkdirAll(abs, 0o755); err != nil {
			return nil, fmt.Errorf("项目目录不合法：%w", err)
		}
		if real, err = filepath.EvalSymlinks(abs); err != nil {
			return nil, fmt.Errorf("项目目录不存在：%s", trimmed)
		}
	}
	if info, statErr := os.Stat(real); statErr != nil || !info.IsDir() {
		return nil, fmt.Errorf("项目目录不是有效目录：%s", trimmed)
	}
	if e.isInsideManagedRoot(real) {
		return nil, fmt.Errorf("项目目录不能位于 LuluBot 托管数据目录内：%s", trimmed)
	}
	return &real, nil
}

// isUnderDefaultProjectRoot 判断绝对路径是否位于默认项目根目录下的子目录（不含根目录本身，大小写不敏感）
func isUnderDefaultProjectRoot(abs string) bool {
	root := defaultProjectRootDir()
	if root == "" {
		return false
	}
	rootAbs, err := filepath.Abs(root)
	if err != nil {
		return false
	}
	rootPrefix := strings.ToLower(filepath.Clean(rootAbs)) + string(os.PathSeparator)
	target := strings.ToLower(filepath.Clean(abs))
	return len(target) > len(rootPrefix) && strings.HasPrefix(target, rootPrefix)
}

// evalSymlinksWithMissingTail 对最近已存在的祖先目录解析软链，再拼回尚不存在的路径尾部
func evalSymlinksWithMissingTail(abs string) (string, error) {
	real, err := filepath.EvalSymlinks(abs)
	if err == nil {
		return real, nil
	}
	parent := filepath.Dir(abs)
	if parent == abs {
		return "", err
	}
	realParent, err := evalSymlinksWithMissingTail(parent)
	if err != nil {
		return "", err
	}
	return filepath.Join(realParent, filepath.Base(abs)), nil
}

// isInsideManagedRoot 判断路径是否位于 LuluBot 托管数据目录内
func (e *Engine) isInsideManagedRoot(path string) bool {
	rootReal, err := filepath.EvalSymlinks(e.store.RootDir())
	if err != nil {
		return false
	}
	rel, relErr := filepath.Rel(rootReal, path)
	if relErr != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator))
}

func newProjectID() string {
	return protocol.ProjectIDPrefix + strings.ReplaceAll(util.NewUUID(), "-", "")[:projectIDShortLength]
}

func (e *Engine) botStoppedErrLocked(bot protocol.Bot) error {
	th, ok := e.defaultThreadForBotLocked(bot.ID)
	if !ok {
		return nil
	}
	return e.threadServiceErrLocked(th)
}

func (e *Engine) saveProjectLocked(project protocol.Project) error {
	if err := e.store.UpsertProject(project); err != nil {
		return err
	}
	e.reloadProjectsLocked(false)
	e.broadcastProjectsLocked()
	return nil
}
func emptyProjectResult(p protocol.Project) protocol.ProjectResult {
	return protocol.ProjectResult{Project: cloneProject(p), Blockers: []string{}}
}
func (e *Engine) projectSync(fn func() error) error {
	var err error
	if e.doSync(func() { err = fn() }) {
		return err
	}
	return errEngineStopped
}

func (e *Engine) createProject(params createProjectParams) (result protocol.ProjectResult, err error) {
	name := strings.TrimSpace(params.Name)
	if name == "" {
		return result, fmt.Errorf("项目名称不能为空")
	}
	rawDir := ptrValue(params.Dir)
	if rawDir == "" {
		if rawDir, err = defaultProjectDir(name); err != nil {
			return result, err
		}
	}
	// 新建负责人时的 Bot 记录与角色设定；Bot、项目、默认会话在同一事务内落盘，工作区提交后再准备
	var newLead *protocol.Bot
	var leadInstructions *string
	err = e.projectSync(func() error {
		if err := params.Auth.check(protocol.Project{}, false); err != nil {
			return err
		}
		id := newProjectID()
		for slices.ContainsFunc(e.projects, func(p protocol.Project) bool { return p.ID == id }) {
			id = newProjectID()
		}
		var lead protocol.Bot
		if params.NewLead != nil {
			spec, err := e.resolveBotSpecLocked(botRequest{
				Name:        params.NewLead.Name,
				AgentID:     params.NewLead.AgentID,
				TemplateKey: params.NewLead.TemplateBotID,
				ProjectID:   &id,
			})
			if err != nil {
				return err
			}
			if lead, leadInstructions, err = e.newBotRecord(spec); err != nil {
				return err
			}
			newLead = &lead
		} else {
			leadID := strings.TrimSpace(ptrValue(params.LeadBotID))
			if leadID == "" {
				for _, b := range e.bots {
					if b.IsLead {
						leadID = b.ID
						break
					}
				}
			}
			var ok bool
			lead, ok = e.findBotLocked(leadID)
			if leadID == "" || !ok {
				return fmt.Errorf("Lead Bot 不存在或未指定：%s", leadID)
			}
			if svcErr := e.botStoppedErrLocked(lead); svcErr != nil {
				return fmt.Errorf("Lead Bot「%s」已停服：%s", lead.Name, svcErr)
			}
		}
		dir, err := e.validateProjectDir(rawDir, true)
		if err != nil {
			return err
		}
		project := protocol.Project{ID: id, Name: name, Dir: dir, LeadBotID: lead.ID, Status: protocol.ProjectStatusActive, CreatedAt: protocol.NowTimestamp()}
		if err := e.store.EnsureProjectDirs(project); err != nil {
			return err
		}
		err = e.commitLocked(func(s *txSession) error {
			if newLead != nil {
				if err := s.UpsertBot(lead); err != nil {
					return err
				}
			}
			_, _, _ = s.UpdateBoardState(project.ID, func(st *store.BoardState) bool {
				if st.CoordinatorBotID == "" {
					st.CoordinatorBotID = lead.ID
					return true
				}
				return false
			})
			if err := s.UpsertProject(project); err != nil {
				return err
			}
			// 先广播 Bot 再广播项目，新 Bot 带 projectId 不进全局列表，随后项目到达时负责人已存在
			s.Broadcast(func() {
				if newLead != nil {
					e.reloadStateLocked(true, false)
					e.initializeReadCursorLocked(lead.ID, e.clock().UTC())
				}
				e.reloadProjectsLocked(true)
			})
			if newLead != nil {
				_, err := e.createThreadRecordLocked(lead, lead.Name, protocol.ThreadKindDefault, dir, nil, nil, nil)
				return err
			}
			return nil
		})
		if err != nil {
			removeManagedDir(e.store.ProjectsDir(), e.store.ProjectDir(project.ID))
			return err
		}
		result = emptyProjectResult(project)
		return nil
	})
	if err != nil || newLead == nil {
		return result, err
	}
	if err = e.finishBotWorkspace(*newLead, leadInstructions); err != nil {
		// 工作区准备失败：整项目补偿删除（Bot、默认会话、工作目录一并清理）
		if delErr := e.deleteProject(deleteProjectParams{ProjectID: result.Project.ID}); delErr != nil {
			log.Printf("[project] 新建负责人失败后清理项目 %s 出错：%v", result.Project.ID, delErr)
		}
		return protocol.ProjectResult{}, err
	}
	return result, nil
}

func (e *Engine) updateProject(params updateProjectParams) (result protocol.ProjectResult, err error) {
	projectID := strings.TrimSpace(params.ProjectID)
	if projectID == "" {
		return result, fmt.Errorf("缺少 projectId")
	}
	var newDir *string
	if params.Dir != nil {
		if newDir, err = e.validateProjectDir(ptrValue(params.Dir), false); err != nil {
			return result, err
		}
	}
	updateMetadata := params.Name != nil || newDir != nil || params.LeadBotID != nil
	var pauseIDs []string
	err = e.projectSync(func() error {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			return fmt.Errorf("项目不存在：%s", projectID)
		}
		if err := params.Auth.check(project, true); err != nil {
			return err
		}
		if project.Status == protocol.ProjectStatusArchived {
			return fmt.Errorf("项目已归档，不能修改")
		}
		if project.Status != protocol.ProjectStatusActive {
			return fmt.Errorf("项目正在归档，不能修改")
		}
		oldLeadID := project.LeadBotID
		if params.Name != nil {
			if project.Name = strings.TrimSpace(*params.Name); project.Name == "" {
				return fmt.Errorf("项目名称不能为空")
			}
		}
		if params.LeadBotID != nil {
			lead, exists := e.findBotLocked(strings.TrimSpace(*params.LeadBotID))
			if !exists {
				return fmt.Errorf("Lead Bot 不存在：%s", *params.LeadBotID)
			}
			if svcErr := e.botStoppedErrLocked(lead); svcErr != nil {
				return fmt.Errorf("Lead Bot「%s」已停服：%s", lead.Name, svcErr)
			}
			if !isBotProjectMember(project, lead) {
				return fmt.Errorf("Lead Bot「%s」不是项目成员", lead.Name)
			}
			project.LeadBotID = lead.ID
		}
		if newDir != nil {
			project.Dir = newDir
		}
		if params.Instructions != nil {
			path := e.store.ProjectInstructionsPath(project.ID)
			if *params.Instructions == "" {
				if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
					return err
				}
			} else if err := util.WriteFileAtomic(path, []byte(*params.Instructions), 0o644); err != nil {
				return err
			}
		}
		if updateMetadata {
			if err := e.saveProjectLocked(project); err != nil {
				return err
			}
		}
		if project.LeadBotID != oldLeadID {
			oldLead, exists := e.findBotLocked(oldLeadID)
			if !exists || !isBotProjectMember(project, oldLead) {
				pauseIDs = e.enabledProjectScheduleIDsLocked(projectID, oldLeadID)
			}
		}
		result = emptyProjectResult(project)
		return nil
	})
	if err == nil && updateMetadata {
		if pauseErr := e.pauseSchedules(pauseIDs, "已不再是项目成员"); pauseErr != nil {
			return result, pauseErr
		}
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
	var stops []projectThreadStop
	var pauseIDs []string
	err = e.projectSync(func() error {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			return fmt.Errorf("项目不存在：%s", projectID)
		}
		if err := params.Auth.check(project, true); err != nil {
			return err
		}
		if project.Status != protocol.ProjectStatusActive {
			return fmt.Errorf("项目已归档或正在归档，不能更新成员")
		}
		changed := false
		if !remove {
			bot, exists := e.findBotLocked(botID)
			if !exists {
				return fmt.Errorf("Bot 不存在：%s", botID)
			}
			if ptrValue(bot.ProjectID) != "" {
				return fmt.Errorf("「%s」是项目角色，不能作为受邀长期成员加入", bot.Name)
			}
			if bot.ID != project.LeadBotID && !slices.Contains(project.MemberBotIDs, bot.ID) {
				project.MemberBotIDs = append(project.MemberBotIDs, bot.ID)
				changed = true
			}
		} else if botID == project.LeadBotID {
			return fmt.Errorf("不能移除项目 lead")
		} else if !slices.Contains(project.MemberBotIDs, botID) {
			label := botID
			if bot, exists := e.findBotLocked(botID); exists {
				label = bot.Name
			}
			return fmt.Errorf("「%s」不是项目受邀成员", label)
		} else {
			project.MemberBotIDs = slices.DeleteFunc(project.MemberBotIDs, func(id string) bool { return id == botID })
			changed = true
		}
		if changed {
			if err := e.saveProjectLocked(project); err != nil {
				return err
			}
		}
		if remove {
			pauseIDs = e.enabledProjectScheduleIDsLocked(projectID, botID)
			if bot, exists := e.findBotLocked(botID); exists && ptrValue(bot.ProjectID) == "" {
				var stopErr error
				stops, stopErr = e.stopProjectThreadsLocked(projectID, botID)
				if stopErr != nil {
					return stopErr
				}
			}
		}
		result = emptyProjectResult(project)
		return nil
	})
	if err == nil {
		if stopErr := e.stopThreadRunsAndVerify(stops); stopErr != nil {
			return result, stopErr
		}
		if pauseErr := e.pauseSchedules(pauseIDs, "成员已移出项目"); pauseErr != nil {
			return result, pauseErr
		}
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
			blockers = append(blockers, fmt.Sprintf("会话「%s」(%s) 阻塞中", th.Title, th.ID))
		} else if e.hasPendingThreadTaskLocked(th.ID) || st.State == protocol.BotStateWorking || st.State == protocol.BotStateRunning || th.Run != nil {
			blockers = append(blockers, fmt.Sprintf("会话「%s」(%s) 运行中", th.Title, th.ID))
		}
	}
	if count := len(e.enabledProjectScheduleIDsLocked(project.ID, "")); count > 0 {
		blockers = append(blockers, fmt.Sprintf("%d 个启用中的项目定时任务将被暂停", count))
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
		err = e.projectSync(func() error {
			project, ok := e.findProjectLocked(projectID)
			if !ok {
				return fmt.Errorf("项目不存在：%s", projectID)
			}
			if err := params.Auth.check(project, true); err != nil {
				return err
			}
			result = protocol.ProjectResult{Project: cloneProject(project), Blockers: e.projectArchiveBlockersLocked(project), NeedsConfirm: true, Archived: project.Status == protocol.ProjectStatusArchived}
			return nil
		})
		return result, err
	}
	var blockers []string
	var stops []projectThreadStop
	var pauseIDs []string
	err = e.projectSync(func() error {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			return fmt.Errorf("项目不存在：%s", projectID)
		}
		if err := params.Auth.check(project, true); err != nil {
			return err
		}
		if project.Status == protocol.ProjectStatusArchived {
			return nil
		}
		blockers = e.projectArchiveBlockersLocked(project)
		if project.Status != protocol.ProjectStatusArchiving {
			project.Status = protocol.ProjectStatusArchiving
			if err := e.saveProjectLocked(project); err != nil {
				return err
			}
		}
		e.clearProjectBoardDeliveriesLocked(project.ID)
		var stopErr error
		stops, stopErr = e.stopProjectThreadsLocked(projectID, "")
		if stopErr == nil {
			pauseIDs = e.enabledProjectScheduleIDsLocked(projectID, "")
		}
		return stopErr
	})
	if err != nil {
		return result, err
	}
	if err = e.pauseSchedules(pauseIDs, "项目已归档"); err != nil {
		return result, err
	}
	var cur protocol.Project
	var found bool
	e.doSync(func() { cur, found = e.findProjectLocked(projectID) })
	if found && cur.Status == protocol.ProjectStatusArchived {
		return protocol.ProjectResult{Project: cloneProject(cur), Blockers: blockers, Archived: true}, nil
	}
	if err = e.stopThreadRunsAndVerify(stops); err != nil {
		return result, err
	}
	e.cleanupProjectRoleThreadConfig(projectID)
	err = e.projectSync(func() error {
		project, exists := e.findProjectLocked(projectID)
		if !exists {
			return fmt.Errorf("项目不存在：%s", projectID)
		}
		if project.Status != protocol.ProjectStatusArchived {
			now := protocol.NowTimestamp()
			project.Status, project.ArchivedAt = protocol.ProjectStatusArchived, &now
			if err := e.saveProjectLocked(project); err != nil {
				return err
			}
		}
		result = protocol.ProjectResult{Project: cloneProject(project), Blockers: blockers, Archived: true}
		return nil
	})
	return result, err
}

func (e *Engine) stopProjectThreadsLocked(projectID, botID string) (stops []projectThreadStop, err error) {
	for _, th := range e.threads {
		if ptrValue(th.ProjectID) != projectID || (botID != "" && th.BotID != botID) {
			continue
		}
		// 归档只停运行不关闭会话：历史只读可查，写入与新建由项目状态经 threadServiceErrLocked 统一冻结
		if botID == "" || th.Kind == protocol.ThreadKindDefault || !th.IsOpen() {
			e.cancelThreadTasksLocked(th.ID)
			if th.Run != nil && th.Run.Generation > 0 {
				stops = append(stops, projectThreadStop{th.ID, th.Run.Generation})
			}
			continue
		}
		updated, stopGen, closeErr := e.closeThreadLocked(th.ID)
		if closeErr != nil {
			return stops, closeErr
		}
		if stopGen == 0 && updated.Run != nil {
			stopGen = updated.Run.Generation
		}
		if stopGen > 0 {
			stops = append(stops, projectThreadStop{updated.ID, stopGen})
		}
	}
	return stops, nil
}

// projectThreadActiveLocked 判断会话所属项目是否仍为 active（私聊会话始终视为活跃）
func (e *Engine) projectThreadActiveLocked(th protocol.Thread) bool {
	projectID := ptrValue(th.ProjectID)
	if projectID == "" {
		return true
	}
	project, ok := e.findProjectLocked(projectID)
	return ok && project.Status == protocol.ProjectStatusActive
}

func (e *Engine) stopThreadRunsAndVerify(stops []projectThreadStop) error {
	for _, st := range stops {
		if stopErr := e.stopThreadRun(context.Background(), st.threadID, st.generation); stopErr != nil {
			return fmt.Errorf("停止项目会话 %s 失败：%w", st.threadID, stopErr)
		}
		var cleared bool
		if !e.doSync(func() {
			th, _, exists := e.findThreadLocked(st.threadID)
			cleared = !exists || th.Run == nil || th.Run.Generation != st.generation
		}) {
			return errEngineStopped
		}
		if !cleared {
			return fmt.Errorf("会话 %s 终端停止后 Run 尚未清空", st.threadID)
		}
	}
	return nil
}

func (e *Engine) clearProjectBoardDeliveriesLocked(boardKey string) {
	nowMs := timeNowMs(e)
	_ = e.withTx(func(s *txSession) error {
		rows, err := s.ListBoardDeliveries(boardKey, "", []string{"pending", "enqueued"})
		if err != nil {
			return err
		}
		for _, row := range rows {
			if _, err := s.SetBoardDeliveryState(boardKey, row.EventSeq, row.TargetThreadID, []string{"pending", "enqueued"}, "dropped", nil, nowMs); err != nil {
				return err
			}
		}
		return nil
	})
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
		root, err := os.OpenRoot(clean)
		if err != nil {
			continue
		}
		for _, rel := range managed {
			info, lstatErr := root.Lstat(rel)
			if lstatErr != nil || (info.IsDir() && info.Mode()&os.ModeSymlink == 0) {
				continue
			}
			_ = root.Remove(rel)
		}
		_ = root.Close()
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
