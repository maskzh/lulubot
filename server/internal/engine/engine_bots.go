package engine

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// Bot 与工作区管理相关常量。
const (
	// defaultLeadBotName 首次引导创建的默认主助手名称。
	defaultLeadBotName = "Lulu"
	// defaultLeadSummary 首次引导创建的默认主助手职责简介。
	defaultLeadSummary = "你的主助手，也负责创建和管理其他 Bot"
	// defaultLeadDirName 默认主助手的工作目录名。
	defaultLeadDirName = "lulu"
	// luluAvatarMarker 内置小鹿形象头像标识（与 Swift Bot.luluAvatar 保持一致）。
	luluAvatarMarker = "builtin:lulu"
	// newBotBaseName 界面快速新建 Bot 的默认前缀名。
	newBotBaseName = "新 Bot"
	// botShortIDLength 新建 Bot 默认目录与会话短 ID 长度。
	botShortIDLength = 6
	// contextResetPromptText 清空上下文分割线展示文案。
	contextResetPromptText = "已清空上下文"
)

func (e *Engine) findBotLocked(botID string) (protocol.Bot, bool) {
	for _, b := range e.bots {
		if b.ID == botID {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func (e *Engine) findAgentLocked(agentID string) (protocol.ExternalAgent, bool) {
	for _, a := range e.agents {
		if a.ID == agentID {
			return a, true
		}
	}
	return protocol.ExternalAgent{}, false
}

func (e *Engine) findAgent(agentID string) (protocol.ExternalAgent, bool) {
	for _, a := range e.store.LoadAgents() {
		if a.ID == agentID {
			return a, true
		}
	}
	return protocol.ExternalAgent{}, false
}

// prepareWorkspace 幂等准备指定 Bot 默认话题的工作区配置（MCP、钩子、共享技能与 AGENTS.md）。
func (e *Engine) prepareWorkspace(bot protocol.Bot) error {
	agent, ok := e.findAgent(bot.AgentID)
	if !ok {
		return fmt.Errorf("未找到外部 Agent「%s」", bot.AgentID)
	}
	var memLoc *memory.Location
	if e.memoryClient != nil {
		loc := e.memoryClient.Location()
		if loc.Database == "" {
			loc = memory.DefaultLocation(e.store.RootDir())
		}
		memLoc = &loc
	}
	sharedDir := filepath.Join(e.store.RootDir(), "shared")
	var defaultThread protocol.Thread
	for _, th := range e.store.LoadThreads() {
		if th.BotID == bot.ID && (th.Kind == protocol.ThreadKindDefault || th.ID == bot.ID) {
			defaultThread = th
			break
		}
	}
	projectCtx, memoryNamespaces := e.projectContextForThread(defaultThread, bot)
	return adapter.PrepareWorkspace(adapter.PrepareOptions{
		Bot:                  bot,
		Agent:                agent,
		Helpers:              e.currentHelpers(),
		SharedMCPs:           e.store.LoadSharedMCPs(),
		SharedSkillsDir:      filepath.Join(sharedDir, "skills"),
		MemoryLocation:       memLoc,
		SharedWorkspacePath:  filepath.Join(e.store.RootDir(), "bots", store.BotsSharedDirName),
		HomeDir:              e.store.RootDir(),
		InstructionsTemplate: adapter.LoadInstructionsTemplate(sharedDir),
		Project:              projectCtx,
		MemoryNamespaces:     memoryNamespaces,
	})
}

type botCreateSpec struct {
	Name          string
	Summary       *string
	AgentID       string
	Instructions  *string
	DirectoryName string
	ProjectID     *string
	Template      *protocol.Bot
}

// createBotRecord 创建新 Bot、持久化并准备工作区、默认话题与自定义角色设定。
func (e *Engine) createBotRecord(name string, summary *string, agentID string, instructions *string, directoryName string) (protocol.Bot, error) {
	return e.createBotRecordSpec(botCreateSpec{
		Name:          name,
		Summary:       summary,
		AgentID:       agentID,
		Instructions:  instructions,
		DirectoryName: directoryName,
	})
}

func (e *Engine) createBotRecordSpec(spec botCreateSpec) (protocol.Bot, error) {
	name := strings.TrimSpace(spec.Name)
	if name == "" {
		return protocol.Bot{}, fmt.Errorf("名字不能为空")
	}
	agentID := strings.TrimSpace(spec.AgentID)
	summary := spec.Summary
	instructions := spec.Instructions
	var model, effort *string
	disabledGroups := protocol.DefaultDisabledToolGroups()
	if spec.Template != nil {
		tpl := spec.Template
		if agentID == "" {
			agentID = tpl.AgentID
		}
		if summary == nil && tpl.Summary != nil {
			cp := *tpl.Summary
			summary = &cp
		}
		if tpl.Model != nil {
			cp := *tpl.Model
			model = &cp
		}
		if tpl.Effort != nil {
			cp := *tpl.Effort
			effort = &cp
		}
		if instructions == nil {
			if custom, err := adapter.ReadCustomInstructions(*tpl); err == nil && strings.TrimSpace(custom) != "" {
				c := strings.TrimSpace(custom)
				instructions = &c
			}
		}
	}
	if _, ok := e.findAgent(agentID); !ok {
		return protocol.Bot{}, fmt.Errorf("未找到外部 Agent「%s」", agentID)
	}
	existing := e.store.LoadBots()
	botsDir := filepath.Join(e.store.RootDir(), "bots")
	isTaken := func(dir string) bool {
		for _, b := range existing {
			if filepath.Base(b.WorkspacePath) == dir {
				return true
			}
			_, err := os.Stat(filepath.Join(botsDir, dir))
			return err == nil
		}
		return false
	}

	id := util.NewUUID()
	var dir string
	if spec.DirectoryName != "" {
		candidate := spec.DirectoryName
		suffix := 2
		for isTaken(candidate) {
			candidate = fmt.Sprintf("%s-%d", spec.DirectoryName, suffix)
			suffix++
		}
		dir = candidate
	} else {
		hexID := strings.ReplaceAll(id, "-", "")
		length := botShortIDLength
		for length < len(hexID) {
			cand := "bot-" + hexID[:length]
			if !isTaken(cand) {
				break
			}
			length++
		}
		dir = "bot-" + hexID[:length]
	}

	bot := protocol.Bot{
		ID:                 id,
		Name:               name,
		AgentID:            agentID,
		WorkspacePath:      filepath.Join(botsDir, dir),
		MemoryNamespace:    dir,
		EnabledMCPs:        []string{},
		EnabledSkills:      []string{},
		CreatedAt:          protocol.NewTimestamp(e.clock().UTC()),
		Summary:            summary,
		IMChannels:         []protocol.IMChannelConfig{},
		DisabledToolGroups: disabledGroups,
		Model:              model,
		Effort:             effort,
		ProjectID:          spec.ProjectID,
	}
	if err := e.store.UpsertBot(bot); err != nil {
		return protocol.Bot{}, err
	}
	var threadErr error
	if !e.doSync(func() {
		_, threadErr = e.createThreadRecordLocked(bot, bot.Name, protocol.ThreadKindDefault, nil, nil, nil, nil)
	}) {
		return protocol.Bot{}, fmt.Errorf("引擎正在停止")
	}
	if threadErr != nil {
		return protocol.Bot{}, threadErr
	}
	if err := e.prepareWorkspace(bot); err != nil {
		return protocol.Bot{}, err
	}
	if instructions != nil && strings.TrimSpace(*instructions) != "" {
		if err := adapter.WriteCustomInstructions(*instructions, bot); err != nil {
			return protocol.Bot{}, err
		}
		_ = e.prepareWorkspace(bot)
	}
	return bot, nil
}

func (e *Engine) createLead(agent protocol.ExternalAgent) (protocol.Bot, error) {
	summary := defaultLeadSummary
	lead, err := e.createBotRecord(defaultLeadBotName, &summary, agent.ID, nil, defaultLeadDirName)
	if err != nil {
		return protocol.Bot{}, err
	}
	lead.IsLead = true
	avatar := luluAvatarMarker
	lead.Avatar = &avatar
	if err := e.store.UpsertBot(lead); err != nil {
		return protocol.Bot{}, err
	}
	if err := e.store.SetLead(lead.ID); err != nil {
		return protocol.Bot{}, err
	}
	_ = e.prepareWorkspace(lead)
	e.doSync(func() {
		e.reloadLocked(true)
		e.initializeReadCursorLocked(lead.ID, e.clock().UTC())
	})
	return lead, nil
}

func (e *Engine) createBotForUI(agent protocol.ExternalAgent) (protocol.Bot, error) {
	var name string
	e.doSync(func() {
		taken := make(map[string]struct{}, len(e.bots))
		for _, b := range e.bots {
			taken[b.Name] = struct{}{}
		}
		if _, exists := taken[newBotBaseName]; !exists {
			name = newBotBaseName
			return
		}
		for i := 2; i <= 99; i++ {
			cand := fmt.Sprintf("%s %d", newBotBaseName, i)
			if _, exists := taken[cand]; !exists {
				name = cand
				return
			}
		}
		name = fmt.Sprintf("%s %d", newBotBaseName, len(e.bots)+1)
	})
	bot, err := e.createBotRecord(name, nil, agent.ID, nil, "")
	if err != nil {
		return protocol.Bot{}, err
	}
	e.doSync(func() {
		e.reloadLocked(true)
		e.initializeReadCursorLocked(bot.ID, e.clock().UTC())
	})
	return bot, nil
}

func (e *Engine) makeLead(bot protocol.Bot) {
	_ = e.store.SetLead(bot.ID)
	var allBots []protocol.Bot
	e.doSync(func() {
		e.reloadLocked(true)
		allBots = append([]protocol.Bot(nil), e.bots...)
	})
	for _, b := range allBots {
		_ = e.prepareWorkspace(b)
	}
}

func (e *Engine) updateBot(bot protocol.Bot) {
	var prev *protocol.Bot
	e.doSync(func() {
		if existing, ok := e.findBotLocked(bot.ID); ok {
			cp := existing
			prev = &cp
		}
	})
	_ = e.store.UpsertBot(bot)
	_ = e.prepareWorkspace(bot)
	if !e.doSync(func() {
		if prev != nil && effectiveScheduleAgentID(*prev) != effectiveScheduleAgentID(bot) {
			e.stopScheduleSessionsLocked(bot)
		}
		modelOrEffortChanged := prev != nil && (normalizedOptionalString(prev.Model) != normalizedOptionalString(bot.Model) ||
			normalizedOptionalString(prev.Effort) != normalizedOptionalString(bot.Effort))
		if modelOrEffortChanged {
			if _, ok := e.botModels[bot.ID]; ok {
				delete(e.botModels, bot.ID)
				e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
			}
			hasPending := false
			for _, tk := range e.tasks {
				if tk.BotID == bot.ID && protocol.IsPendingTaskStatus(tk.Status) {
					hasPending = true
					break
				}
			}
			if hasPending {
				e.toastLocked("已保存配置，当前任务结束后新会话生效", bot.ID)
			} else {
				for _, th := range e.threads {
					if th.BotID != bot.ID || !th.IsOpen() || th.Run == nil || th.Run.TerminalName == "" {
						continue
					}
					if e.hasRunningTaskOnThreadLocked(th.ID) {
						continue
					}
					e.spawnStopThreadRun(th.ID, th.Run.Generation)
				}
			}
		}
		e.reloadLocked(true)
	}) {
		return
	}
	e.syncCurrentIMChannels()
}

func normalizedOptionalString(v *string) string {
	if v == nil {
		return ""
	}
	return strings.TrimSpace(*v)
}

func effectiveScheduleAgentID(bot protocol.Bot) string {
	if bot.ScheduleAgentID != nil && *bot.ScheduleAgentID != "" {
		return *bot.ScheduleAgentID
	}
	return bot.AgentID
}

func (e *Engine) deleteBot(bot protocol.Bot, purgeData bool) error {
	var target protocol.Bot
	var proceed bool
	var guardErr error
	var threadIDs []string
	if !e.doSync(func() {
		existing, ok := e.findBotLocked(bot.ID)
		if !ok {
			existing = bot
		}
		if existing.IsLead {
			return
		}
		for _, project := range e.projects {
			if project.Status == protocol.ProjectStatusActive && project.LeadBotID == existing.ID {
				guardErr = fmt.Errorf("Bot「%s」是活跃项目「%s」的 lead，不能删除，请先移交项目 lead", existing.Name, project.Name)
				return
			}
		}
		target = existing
		proceed = true
		for _, th := range e.threads {
			if th.BotID == existing.ID {
				threadIDs = append(threadIDs, th.ID)
			}
		}
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if guardErr != nil {
		return guardErr
	}
	if !proceed {
		return nil
	}
	// 先写盘关闭全部话题，阻止并发投递与启动，再按话题串行停止终端（幂等，可重试恢复）
	for _, thID := range threadIDs {
		var writeErr error
		e.doSync(func() {
			th, _, ok := e.findThreadLocked(thID)
			if !ok || !th.IsOpen() {
				return
			}
			_, _, writeErr = e.mutateThreadLocked(thID, func(cur *protocol.Thread) bool {
				cur.Status = protocol.ThreadStatusClosed
				return true
			})
		})
		if writeErr != nil {
			return writeErr
		}
	}
	for _, thID := range threadIDs {
		var gen int
		e.doSync(func() {
			if th, _, ok := e.findThreadLocked(thID); ok && th.Run != nil {
				gen = th.Run.Generation
			}
		})
		if gen == 0 {
			e.removeThreadOpMutex(thID)
			continue
		}
		if err := e.stopThreadRun(e.ctx, thID, gen); err != nil {
			return fmt.Errorf("删除 Bot 前停止话题 %s 终端失败：%w", thID, err)
		}
	}

	var sharedWorkspaceWithOther bool
	var sharedMemoryWithOther bool
	var deleteErr error
	if !e.doSync(func() {
		existing, ok := e.findBotLocked(target.ID)
		if !ok {
			existing = target
		}
		deleted, err := e.deleteBotWithResultLocked(existing.ID, threadIDs)
		if err != nil {
			deleteErr = err
			return
		}
		removeThreadIDs := deleted.ThreadIDs
		if len(removeThreadIDs) == 0 {
			removeThreadIDs = threadIDs
		}
		if e.taskStore == nil {
			e.reloadLocked(true)
			e.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool { return sf.BotID == existing.ID })
		} else {
			e.applyDeletedBotEntitiesLocked(existing.ID, deleted, removeThreadIDs)
		}
		for _, thID := range removeThreadIDs {
			delete(e.threadStatuses, thID)
			delete(e.threadActivities, thID)
			delete(e.subagentsByThread, thID)
			delete(e.sessionTitles, thID)
			delete(e.readCursors, thID)
			delete(e.topicArchives, thID)
			delete(e.activeMainScheduleIDs, thID)
			e.turnState.cancelPostReplyGrace(thID)
		}
		delete(e.botModels, existing.ID)
		delete(e.botUsages, existing.ID)
		if e.taskStore != nil {
			e.broadcastLocked(protocol.EventBots, protocol.BotsEventData{Bots: e.bots})
			e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{}, RemovedIDs: removeThreadIDs})
			e.broadcastLocked(protocol.EventSurfaces, protocol.SurfacesEventData{Surfaces: e.surfaces})
			e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
			e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
			e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
			e.broadcastReadCursorsLocked()
		}
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
		e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
		e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByThread: copySubagentsMap(e.subagentsByThread)})
		e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})

		targetWorkspace := filepath.Clean(existing.WorkspacePath)
		targetNamespace := strings.TrimSpace(existing.MemoryNamespace)
		for _, other := range e.bots {
			if other.ID == existing.ID {
				continue
			}
			if targetWorkspace != "" && filepath.Clean(other.WorkspacePath) == targetWorkspace {
				sharedWorkspaceWithOther = true
			}
			if targetNamespace != "" && strings.TrimSpace(other.MemoryNamespace) == targetNamespace {
				sharedMemoryWithOther = true
			}
		}
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if deleteErr != nil {
		return deleteErr
	}
	for _, thID := range threadIDs {
		e.removeThreadOpMutex(thID)
	}
	e.syncCurrentIMChannels()
	if purgeData {
		workspacePath := target.WorkspacePath
		memoryNamespace := target.MemoryNamespace
		botID := target.ID
		e.spawn(func(ctx context.Context) {
			if !sharedWorkspaceWithOther {
				e.removeManagedBotWorkspace(workspacePath)
			}
			if !sharedMemoryWithOther && e.memoryClient != nil {
				_, _ = e.memoryClient.ClearNamespace(ctx, memoryNamespace)
			}
			if generatedContentStore := e.store.GeneratedContentStore(); generatedContentStore != nil {
				if deleted := generatedContentStore.DeleteByBot(botID); deleted > 0 {
					e.broadcastGeneratedContents()
				}
			}
		})
	}
	return nil
}

// applyDeletedBotEntitiesLocked 按 DeletedBot 结果同步清理内存实体、项目成员与看板 PendingWake 引用。
func (e *Engine) applyDeletedBotEntitiesLocked(botID string, deleted store.DeletedBot, threadIDs []string) {
	bots := make([]protocol.Bot, 0, len(e.bots))
	for _, b := range e.bots {
		if b.ID != botID {
			bots = append(bots, b)
		}
	}
	e.bots = bots
	threadSet := make(map[string]struct{}, len(threadIDs))
	for _, id := range threadIDs {
		threadSet[id] = struct{}{}
	}
	threads := make([]protocol.Thread, 0, len(e.threads))
	for _, th := range e.threads {
		if _, gone := threadSet[th.ID]; !gone && th.BotID != botID {
			threads = append(threads, th)
		}
	}
	e.threads = threads
	surfaceSet := make(map[string]struct{}, len(deleted.SurfaceIDs))
	for _, id := range deleted.SurfaceIDs {
		surfaceSet[id] = struct{}{}
	}
	surfaces := make([]protocol.BotSurface, 0, len(e.surfaces))
	for _, sf := range e.surfaces {
		if _, gone := surfaceSet[sf.ID]; gone || sf.BotID == botID {
			continue
		}
		surfaces = append(surfaces, sf)
	}
	e.surfaces = surfaces
	scheduleSet := make(map[string]struct{}, len(deleted.ScheduleIDs))
	for _, id := range deleted.ScheduleIDs {
		scheduleSet[id] = struct{}{}
	}
	schedules := make([]protocol.BotSchedule, 0, len(e.schedules))
	for _, sc := range e.schedules {
		if _, gone := scheduleSet[sc.ID]; gone || sc.BotID == botID {
			continue
		}
		schedules = append(schedules, sc)
	}
	e.schedules = schedules
	for _, thID := range threadIDs {
		delete(e.readCursors, thID)
	}
	projectsChanged := false
	for i := range e.projects {
		project := cloneProject(e.projects[i])
		members := make([]string, 0, len(project.MemberBotIDs))
		for _, id := range project.MemberBotIDs {
			if id != botID {
				members = append(members, id)
			}
		}
		if len(members) == len(project.MemberBotIDs) {
			continue
		}
		project.MemberBotIDs = members
		e.projects[i] = project
		if err := e.store.UpsertProject(project); err != nil {
			log.Printf("[engine] 删除 Bot %s 后清理项目 %s 成员失败：%v", botID, project.ID, err)
		}
		projectsChanged = true
	}
	if projectsChanged {
		e.broadcastProjectsLocked()
	}
	e.cleanupDeletedBotBoardRefsLocked(botID, threadIDs, deleted.TaskIDs)
}

// cleanupDeletedBotBoardRefsLocked 清理全部看板中指向被删 Bot/话题/任务的 PendingWake 引用。
func (e *Engine) cleanupDeletedBotBoardRefsLocked(botID string, threadIDs, taskIDs []string) {
	lister, ok := e.store.(interface{ ListBoardKeys() ([]string, error) })
	if !ok {
		return
	}
	keys, err := lister.ListBoardKeys()
	if err != nil {
		log.Printf("[engine] 读取看板列表失败：%v", err)
		return
	}
	threadSet := make(map[string]struct{}, len(threadIDs)+1)
	threadSet[botID] = struct{}{}
	for _, id := range threadIDs {
		threadSet[id] = struct{}{}
	}
	taskSet := make(map[string]struct{}, len(taskIDs))
	for _, id := range taskIDs {
		taskSet[id] = struct{}{}
	}
	for _, key := range keys {
		if _, _, err := e.store.UpdateBoardState(key, func(state *store.BoardState) bool {
			changed := false
			for tid := range state.PendingWakeByThread {
				if _, gone := threadSet[tid]; gone {
					delete(state.PendingWakeByThread, tid)
					changed = true
				}
			}
			for tid, req := range state.PendingWakeRequesterByThread {
				if _, gone := threadSet[tid]; gone || req == botID {
					delete(state.PendingWakeRequesterByThread, tid)
					changed = true
				}
			}
			for tid, taskID := range state.PendingWakeTaskIDByThread {
				if _, gone := threadSet[tid]; gone {
					delete(state.PendingWakeTaskIDByThread, tid)
					changed = true
					continue
				}
				if _, gone := taskSet[taskID]; gone {
					delete(state.PendingWakeTaskIDByThread, tid)
					changed = true
				}
			}
			return changed
		}); err != nil {
			log.Printf("[engine] 清理看板 %s 中已删 Bot 的 PendingWake 引用失败：%v", key, err)
		}
	}
}

// removeManagedBotWorkspace 仅删除位于 <root>/bots/ 下的直接托管子目录，严禁触碰共享目录、符号链接目标或外部路径。
func (e *Engine) removeManagedBotWorkspace(workspacePath string) {
	trimmed := strings.TrimSpace(workspacePath)
	if trimmed == "" {
		return
	}
	botsRoot := filepath.Clean(filepath.Join(e.store.RootDir(), "bots"))
	cleanTarget := filepath.Clean(trimmed)
	if filepath.Dir(cleanTarget) != botsRoot {
		return
	}
	base := filepath.Base(cleanTarget)
	if base == "" || base == "." || base == ".." || base == store.BotsSharedDirName {
		return
	}
	info, err := os.Lstat(cleanTarget)
	if err != nil {
		return
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return
	}
	_ = os.RemoveAll(cleanTarget)
}

func (e *Engine) updateServerSettingsLocked(settings protocol.ServerSettings) {
	if !reflect.DeepEqual(e.serverSettings, settings) {
		e.serverSettings = settings
		e.broadcastLocked(protocol.EventServerSettings, protocol.ServerSettingsEventData{ServerSettings: e.serverSettings})
	}
	_ = e.store.SaveServerSettings(settings)
	e.applySpeechSettingsLocked(true)
}

func (e *Engine) updateAgentLocked(agent protocol.ExternalAgent) {
	all := append([]protocol.ExternalAgent(nil), e.agents...)
	updated := false
	for i := range all {
		if all[i].ID == agent.ID {
			all[i] = agent
			updated = true
			break
		}
	}
	if !updated {
		all = append(all, agent)
	}
	_ = e.store.SaveAgents(all)
	e.reloadLocked(true)
}

func (e *Engine) removeAgentLocked(agent protocol.ExternalAgent) {
	if agent.IsBuiltin {
		return
	}
	for _, b := range e.bots {
		if b.AgentID == agent.ID || (b.ScheduleAgentID != nil && *b.ScheduleAgentID == agent.ID) {
			return
		}
	}
	kept := make([]protocol.ExternalAgent, 0, len(e.agents))
	for _, a := range e.agents {
		if a.ID != agent.ID {
			kept = append(kept, a)
		}
	}
	_ = e.store.SaveAgents(kept)
	e.reloadLocked(true)
}

func (e *Engine) openInRex(ctx context.Context, bot protocol.Bot, subagentName string) error {
	req := rt.BuildOpenInRexRequest(util.NewUUID(), bot, subagentName)
	resp, err := e.invokeMac(ctx, req)
	if err != nil {
		return err
	}
	if !resp.OK {
		msg := strings.TrimSpace(resp.Output)
		if msg == "" {
			msg = "在 Rex 中打开失败"
		}
		return errors.New(msg)
	}
	return nil
}
