package engine

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
)

// Bot 与工作区管理相关常量。
const (
	// defaultLeadBotName 首次引导创建的默认主助手名称。
	defaultLeadBotName = "Lulu"
	// defaultLeadSummary 首次引导创建的默认主助手职责简介。
	defaultLeadSummary = "你的主助手，也负责创建和管理其他 Bot"
	// defaultLeadDirName 默认主助手的工作目录名。
	defaultLeadDirName = "lulu"
	// luluAvatarMarker 内置小鹿形象头像标识。
	luluAvatarMarker = "lulu"
	// newBotBaseName 界面快速新建 Bot 的默认前缀名。
	newBotBaseName = "新 Bot"
	// botShortIDLength 新建 Bot 默认目录与会话短 ID 长度。
	botShortIDLength = 6
	// uuidByteLength 生成随机 UUID v4 使用的字节数。
	uuidByteLength = 16
	// contextResetPromptText 开启新话题分割线展示文案。
	contextResetPromptText = "已开启新话题"
)

// newUUID 生成小写随机 UUID v4 字符串。
func newUUID() string {
	var b [uuidByteLength]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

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

	id := newUUID()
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
		ID:                 id,
		Name:               name,
		AgentID:            agentID,
		WorkspacePath:      filepath.Join(botsDir, dir),
		HerdrSessionName:   session,
		MemoryNamespace:    session,
		EnabledMCPs:        []string{},
		EnabledSkills:      []string{},
		CreatedAt:          protocol.NewTimestamp(e.clock().UTC()),
		Summary:            summary,
		IMChannels:         []protocol.IMChannelConfig{},
		DisabledToolGroups: []string{},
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
	e.doSync(func() {
		if prev != nil && effectiveScheduleAgentID(*prev) != effectiveScheduleAgentID(bot) {
			e.stopScheduleSessionsLocked(bot)
		}
		e.reloadLocked(true)
	})
	e.syncCurrentIMChannels()
}

func effectiveScheduleAgentID(bot protocol.Bot) string {
	if bot.ScheduleAgentID != nil && *bot.ScheduleAgentID != "" {
		return *bot.ScheduleAgentID
	}
	return bot.AgentID
}

func (e *Engine) deleteBot(bot protocol.Bot) {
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
		target = existing
		proceed = true

		e.stopGroupSessionsLocked(target, func(string) bool { return true })
		e.stopScheduleSessionsLocked(target)
		delete(e.activeMainScheduleIDs, target.ID)
		delete(e.finishedTaskWorkingTurns, target.ID)
		if _, ok := e.botStatuses[target.ID]; ok {
			delete(e.botStatuses, target.ID)
			e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
		}
		if _, ok := e.sessionTitles[target.ID]; ok {
			delete(e.sessionTitles, target.ID)
			e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
		}
		if _, ok := e.botModels[target.ID]; ok {
			delete(e.botModels, target.ID)
			e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
		}
		if _, ok := e.botUsages[target.ID]; ok {
			delete(e.botUsages, target.ID)
			e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
		}
		if _, ok := e.botActivities[target.ID]; ok {
			delete(e.botActivities, target.ID)
			e.broadcastLocked(protocol.EventBotActivities, protocol.BotActivitiesEventData{BotActivities: copyMap(e.botActivities)})
		}
		e.clearActivityFile(target.ID)
		if _, ok := e.subagentsByBot[target.ID]; ok {
			delete(e.subagentsByBot, target.ID)
			e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByBot: copySubagentsMap(e.subagentsByBot)})
		}
		if _, ok := e.readCursors[target.ID]; ok {
			delete(e.readCursors, target.ID)
			e.broadcastReadCursorsLocked()
		}
		for _, grp := range e.groups {
			if slices.Contains(grp.MemberIDs, target.ID) {
				updated := grp
				kept := make([]string, 0, len(grp.MemberIDs))
				for _, mid := range grp.MemberIDs {
					if mid != target.ID {
						kept = append(kept, mid)
					}
				}
				updated.MemberIDs = kept
				if updated.SeenIDs != nil {
					delete(updated.SeenIDs, target.ID)
				}
				_ = e.store.UpsertGroup(updated)
			}
		}
		_ = e.store.DeleteBot(target.ID)
		e.reloadLocked(true)
	})
	if proceed {
		e.syncCurrentIMChannels()
		if e.runtime != nil && e.runtime.IsAvailable() {
			go e.runtime.StopTerminal(e.ctx, target.HerdrSessionName)
		}
	}
}

func (e *Engine) updateFeatureSettingsLocked(settings protocol.FeatureSettings) {
	if !reflect.DeepEqual(e.featureSettings, settings) {
		e.featureSettings = settings
		e.broadcastLocked(protocol.EventFeatureSettings, protocol.FeatureSettingsEventData{FeatureSettings: e.featureSettings})
	}
	_ = e.store.SaveFeatureSettings(settings)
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
	req := rt.BuildOpenInRexRequest(newUUID(), bot, subagentName)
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
