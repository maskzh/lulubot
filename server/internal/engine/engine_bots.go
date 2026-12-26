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
	"github.com/maskzh/lulubot/server/internal/group"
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
	// contextResetPromptText 开启新话题分割线展示文案。
	contextResetPromptText = "已开启新话题"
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

// prepareWorkspace 幂等准备指定 Bot 的工作区配置（MCP、钩子、共享技能与 AGENTS.md）。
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
	})
}

// createBotRecord 创建新 Bot、持久化并准备工作区与自定义角色设定。
func (e *Engine) createBotRecord(name string, summary *string, agentID string, instructions *string, directoryName string) (protocol.Bot, error) {
	if _, ok := e.findAgent(agentID); !ok {
		return protocol.Bot{}, fmt.Errorf("未找到外部 Agent「%s」", agentID)
	}
	existing := e.store.LoadBots()
	botsDir := filepath.Join(e.store.RootDir(), "bots")
	isTaken := func(dir, session string) bool {
		for _, b := range existing {
			if b.HerdrSessionName == session {
				return true
			}
		}
		_, err := os.Stat(filepath.Join(botsDir, dir))
		return err == nil
	}

	id := util.NewUUID()
	var dir, session string
	if directoryName != "" {
		candidate := directoryName
		suffix := 2
		for isTaken(candidate, "bot-"+candidate) {
			candidate = fmt.Sprintf("%s-%d", directoryName, suffix)
			suffix++
		}
		dir = candidate
		session = "bot-" + candidate
	} else {
		hexID := strings.ReplaceAll(id, "-", "")
		length := botShortIDLength
		for length < len(hexID) {
			cand := "bot-" + hexID[:length]
			if !isTaken(cand, cand) {
				break
			}
			length++
		}
		dir = "bot-" + hexID[:length]
		session = dir
	}

	bot := protocol.Bot{
		ID:               id,
		Name:             name,
		AgentID:          agentID,
		WorkspacePath:    filepath.Join(botsDir, dir),
		HerdrSessionName: session,
		MemoryNamespace:  session,
		EnabledMCPs:      []string{},
		EnabledSkills:    []string{},
		CreatedAt:        protocol.NewTimestamp(e.clock().UTC()),
		Summary:          summary,
		IMChannels:       []protocol.IMChannelConfig{},
		// 新建 Bot 默认只开启记忆、Bot 协作与交互卡片（启用白名单），其余能力由用户在 Bot 详情中手动开启
		DisabledToolGroups: protocol.DefaultDisabledToolGroups(),
	}
	if err := e.store.UpsertBot(bot); err != nil {
		return protocol.Bot{}, err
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
	var needsRestartIdleTerminal bool
	e.doSync(func() {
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
				needsRestartIdleTerminal = true
			}
		}
		e.reloadLocked(true)
	})
	if needsRestartIdleTerminal {
		target := bot
		e.spawn(func(ctx context.Context) {
			if e.runtime != nil && e.runtime.IsAvailable() {
				lock := e.terminalOpMutex(target.HerdrSessionName)
				lock.Lock()
				err := e.runtime.StopTerminal(ctx, target.HerdrSessionName)
				if err != nil {
					log.Printf("[bot] 停止终端 %s 失败，登记待清理重试：%v", target.HerdrSessionName, err)
					e.recordFailedTerminalCleanup(ctx, target.HerdrSessionName, pendingTerminalCleanup{
						ForgetConversation: true,
						OwnerBotID:         target.ID,
						ExpectedSessionID:  adapter.EffectiveSessionID(target),
					})
				} else {
					e.clearPendingTerminalCleanup(target.HerdrSessionName)
				}
				lock.Unlock()
			}
			e.refreshBotStates(ctx, target.HerdrSessionName)
		})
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
	e.doSync(func() {
		existing, ok := e.findBotLocked(bot.ID)
		if !ok {
			existing = bot
		}
		if existing.IsLead {
			return
		}
		if _, busy := e.stoppingBotIDs[existing.ID]; busy {
			return
		}
		e.stoppingBotIDs[existing.ID] = struct{}{}
		target = existing
		proceed = true
	})
	if !proceed {
		return nil
	}
	clearGuard := func() {
		e.doSync(func() {
			delete(e.stoppingBotIDs, target.ID)
		})
	}

	type stopTarget struct {
		name    string
		cleanup pendingTerminalCleanup
	}
	targets := []stopTarget{{
		name: target.HerdrSessionName,
		cleanup: pendingTerminalCleanup{
			ForgetConversation: true,
			OwnerBotID:         target.ID,
			ExpectedSessionID:  adapter.EffectiveSessionID(target),
		},
	}}
	var groupsSnapshot []protocol.BotGroup
	var schedulesSnapshot []protocol.BotSchedule
	e.doSync(func() {
		groupsSnapshot = append([]protocol.BotGroup(nil), e.groups...)
		schedulesSnapshot = append([]protocol.BotSchedule(nil), e.schedules...)
	})
	for _, grp := range groupsSnapshot {
		sess := group.GroupSession(target, grp.ID, false)
		targets = append(targets, stopTarget{
			name: sess.HerdrSessionName,
			cleanup: pendingTerminalCleanup{
				ForgetConversation: true,
				OwnerBotID:         target.ID,
				ExpectedSessionID:  adapter.EffectiveSessionID(sess),
				GroupID:            grp.ID,
			},
		})
	}
	for _, sc := range schedulesSnapshot {
		if sc.BotID != target.ID || sc.SessionMode != protocol.ScheduleSessionIsolated {
			continue
		}
		sess := adapter.ScheduleSession(target, sc, false)
		targets = append(targets, stopTarget{
			name: sess.HerdrSessionName,
			cleanup: pendingTerminalCleanup{
				ForgetConversation: true,
				OwnerBotID:         target.ID,
				ExpectedSessionID:  adapter.EffectiveSessionID(sess),
				ScheduleID:         sc.ID,
				ScheduleEpoch:      sc.SessionEpoch,
			},
		})
	}
	if !e.runtimeAvailable() {
		for _, st := range targets {
			if e.sessionMappingExists(st.name) {
				clearGuard()
				return fmt.Errorf("herdr 运行时不可用，无法确认终端 %s 已停止，请稍后重试", st.name)
			}
		}
	} else {
		for _, st := range targets {
			lock := e.terminalOpMutex(st.name)
			lock.Lock()
			stopErr := e.runtime.StopTerminal(e.ctx, st.name)
			if stopErr != nil {
				e.recordFailedTerminalCleanup(e.ctx, st.name, st.cleanup)
				lock.Unlock()
				clearGuard()
				return fmt.Errorf("删除 Bot 前停止终端 %s 失败：%w", st.name, stopErr)
			}
			e.clearPendingTerminalCleanup(st.name)
			stoppedName := st.name
			_ = e.store.RemoveAgentSessions(func(name string) bool { return name == stoppedName })
			lock.Unlock()
		}
	}

	var sharedWorkspaceWithOther bool
	var sharedMemoryWithOther bool
	e.doSync(func() {
		existing, ok := e.findBotLocked(target.ID)
		if !ok {
			existing = target
		}
		e.stopGroupSessionsLocked(existing, func(string) bool { return true })
		e.stopScheduleSessionsLocked(existing)
		e.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool { return sf.BotID == existing.ID })
		delete(e.activeMainScheduleIDs, existing.ID)
		e.turnState.cancelPostReplyGrace(existing.ID)
		delete(e.topicArchives, existing.ID)
		if _, ok := e.botStatuses[existing.ID]; ok {
			delete(e.botStatuses, existing.ID)
			e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
		}
		if _, ok := e.sessionTitles[existing.ID]; ok {
			delete(e.sessionTitles, existing.ID)
			e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
		}
		if _, ok := e.botModels[existing.ID]; ok {
			delete(e.botModels, existing.ID)
			e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
		}
		if _, ok := e.botUsages[existing.ID]; ok {
			delete(e.botUsages, existing.ID)
			e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
		}
		if _, ok := e.botActivities[existing.ID]; ok {
			delete(e.botActivities, existing.ID)
			e.broadcastLocked(protocol.EventBotActivities, protocol.BotActivitiesEventData{BotActivities: copyMap(e.botActivities)})
		}
		if _, ok := e.subagentsByBot[existing.ID]; ok {
			delete(e.subagentsByBot, existing.ID)
			e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByBot: copySubagentsMap(e.subagentsByBot)})
		}
		if _, ok := e.readCursors[existing.ID]; ok {
			delete(e.readCursors, existing.ID)
			e.broadcastReadCursorsLocked()
		}
		_ = e.groupSvc.RemoveBotFromAllGroups(existing.ID)
		_ = e.store.DeleteBot(existing.ID)
		e.reloadLocked(true)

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
		delete(e.stoppingBotIDs, existing.ID)
	})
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
