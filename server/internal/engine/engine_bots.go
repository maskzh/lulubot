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

// prepareWorkspace 幂等准备指定 Bot 默认话题的工作区配置（MCP、钩子、共享技能与 AGENTS.md）。
func (e *Engine) prepareWorkspace(bot protocol.Bot) error {
	agent, ok := e.findAgent(bot.AgentID)
	if !ok {
		return fmt.Errorf("未找到外部 Agent「%s」", bot.AgentID)
	}
	thread := newDefaultThreadRecord(bot, agent, protocol.NowTimestamp())
	return e.prepareThreadWorkspace(thread, bot)
}

// createBotRecord 创建新 Bot、持久化并准备工作区、默认话题与自定义角色设定。
func (e *Engine) createBotRecord(name string, summary *string, agentID string, instructions *string, directoryName string) (protocol.Bot, error) {
	agent, ok := e.findAgent(agentID)
	if !ok {
		return protocol.Bot{}, fmt.Errorf("未找到外部 Agent「%s」", agentID)
	}
	existing := e.store.LoadBots()
	botsDir := filepath.Join(e.store.RootDir(), "bots")
	isTaken := func(dir string) bool {
		for _, b := range existing {
			if filepath.Base(b.WorkspacePath) == dir {
				return true
			}
		}
		_, err := os.Stat(filepath.Join(botsDir, dir))
		return err == nil
	}

	id := util.NewUUID()
	var dir string
	if directoryName != "" {
		candidate := directoryName
		suffix := 2
		for isTaken(candidate) {
			candidate = fmt.Sprintf("%s-%d", directoryName, suffix)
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
		ID:              id,
		Name:            name,
		AgentID:         agentID,
		WorkspacePath:   filepath.Join(botsDir, dir),
		MemoryNamespace: dir,
		EnabledMCPs:     []string{},
		EnabledSkills:   []string{},
		CreatedAt:       protocol.NewTimestamp(e.clock().UTC()),
		Summary:         summary,
		IMChannels:      []protocol.IMChannelConfig{},
		// 新建 Bot 默认只开启记忆、Bot 协作与交互卡片（启用白名单），其余能力由用户在 Bot 详情中手动开启
		DisabledToolGroups: protocol.DefaultDisabledToolGroups(),
	}
	if err := e.store.UpsertBot(bot); err != nil {
		return protocol.Bot{}, err
	}
	thread := newDefaultThreadRecord(bot, agent, bot.CreatedAt)
	if err := e.store.UpsertThread(thread); err != nil {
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
		var threadIDs []string
		e.doSync(func() {
			for _, th := range e.threads {
				if th.BotID == target.ID && th.IsOpen() {
					threadIDs = append(threadIDs, th.ID)
				}
			}
		})
		for _, threadID := range threadIDs {
			th, _, ok := e.findThreadLocked(threadID)
			if !ok || th.Run == nil || th.Run.TerminalName == "" {
				continue
			}
			if e.hasRunningTaskOnThreadLocked(threadID) {
				continue
			}
			e.stopThreadTerminalAsync(threadID)
		}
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
	var threadIDs []string
	e.doSync(func() {
		existing, ok := e.findBotLocked(bot.ID)
		if !ok {
			existing = bot
		}
		if existing.IsLead {
			return
		}
		if _, busy := e.stoppingThreadIDs[existing.ID]; busy {
			return
		}
		for _, th := range e.threads {
			if th.BotID == existing.ID {
				threadIDs = append(threadIDs, th.ID)
				e.stoppingThreadIDs[th.ID] = struct{}{}
			}
		}
		target = existing
		proceed = true
	})
	if !proceed {
		return nil
	}
	clearGuard := func() {
		e.doSync(func() {
			for _, thID := range threadIDs {
				delete(e.stoppingThreadIDs, thID)
			}
			delete(e.stoppingThreadIDs, target.ID)
		})
	}

	type stopTarget struct {
		threadID string
		termName string
	}
	var targets []stopTarget
	e.doSync(func() {
		for _, thID := range threadIDs {
			if th, _, ok := e.findThreadLocked(thID); ok && th.Run != nil && th.Run.TerminalName != "" {
				targets = append(targets, stopTarget{threadID: th.ID, termName: th.Run.TerminalName})
			}
		}
	})
	if !e.runtimeAvailable() {
		clearGuard()
		return fmt.Errorf("herdr 运行时不可用，无法确认终端已停止，请稍后重试")
	}
	for _, st := range targets {
		lock := e.terminalOpMutex("thread:" + st.threadID)
		lock.Lock()
		stopErr := e.runtime.StopTerminal(e.ctx, st.termName)
		if stopErr != nil {
			lock.Unlock()
			clearGuard()
			return fmt.Errorf("删除 Bot 前停止终端 %s 失败：%w", st.termName, stopErr)
		}
		e.doSync(func() {
			if th, idx, ok := e.findThreadLocked(st.threadID); ok {
				th.Run = nil
				th.UpdatedAt = protocol.NowTimestamp()
				e.threads[idx] = th
				_ = e.store.UpsertThread(th)
			}
		})
		lock.Unlock()
	}

	var sharedWorkspaceWithOther bool
	var sharedMemoryWithOther bool
	e.doSync(func() {
		existing, ok := e.findBotLocked(target.ID)
		if !ok {
			existing = target
		}
		for _, sc := range e.schedules {
			if sc.BotID == existing.ID {
				_ = e.stopScheduleSessionsForDeleteLocked(sc, existing)
			}
		}
		e.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool { return sf.BotID == existing.ID })
		for _, thID := range threadIDs {
			delete(e.threadStatuses, thID)
			delete(e.threadActivities, thID)
			delete(e.subagentsByThread, thID)
			delete(e.sessionTitles, thID)
			delete(e.readCursors, thID)
			delete(e.topicArchives, thID)
			delete(e.activeMainScheduleIDs, thID)
			delete(e.stoppingScheduleIDs, thID)
			e.turnState.cancelPostReplyGrace(thID)
		}
		delete(e.botModels, existing.ID)
		delete(e.botUsages, existing.ID)
		_ = e.store.DeleteBot(existing.ID)
		e.reloadLocked(true)
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
		e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
		e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByThread: copySubagentsMap(e.subagentsByThread)})
		e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
		e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
		e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
		e.broadcastReadCursorsLocked()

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
		for _, thID := range threadIDs {
			delete(e.stoppingThreadIDs, thID)
		}
		delete(e.stoppingThreadIDs, existing.ID)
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

// stopThreadTerminalAsync 异步优雅停止指定话题终端：先写 stopping 意图，确认消失后仅清空 Run。
func (e *Engine) stopThreadTerminalAsync(threadID string) {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || th.Run == nil || th.Run.TerminalName == "" {
		return
	}
	gen := th.Run.Generation
	termName := th.Run.TerminalName
	e.markThreadRunStateLocked(threadID, gen, protocol.ThreadRunStopping)
	e.spawn(func(ctx context.Context) {
		lock := e.terminalOpMutex("thread:" + threadID)
		lock.Lock()
		defer lock.Unlock()
		if e.runtime == nil || !e.runtime.IsAvailable() {
			return
		}
		if err := e.runtime.StopTerminal(ctx, termName); err != nil {
			log.Printf("[thread] 停止终端 %s 失败，保留 stopping 等待重试：%v", termName, err)
			return
		}
		e.doSync(func() {
			e.clearThreadRunLocked(threadID, gen)
		})
		e.refreshBotStates(ctx, termName)
	})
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
