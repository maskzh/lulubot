package engine

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/group"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 话题 JSONL 归档与会话轮换常量。
const (
	// topicArchiveDirName Bot 工作区内的话题归档子目录名。
	topicArchiveDirName = "topics"
	// topicArchiveExt 话题归档文件扩展名。
	topicArchiveExt = ".jsonl"
	// topicSessionPrefixLength 话题文件名中用于区分不同话题的会话 ID 前缀长度。
	topicSessionPrefixLength = 8
	// topicFileNameDateLayout 话题归档文件名的时间前缀格式。
	topicFileNameDateLayout = "2006-01-02-1504"
	// topicDirPerm 创建话题归档目录的默认权限。
	topicDirPerm os.FileMode = 0o755
	// topicFilePerm 创建话题归档文件的默认权限。
	topicFilePerm os.FileMode = 0o644
)

type topicArchiveEntry struct {
	TS             protocol.Timestamp `json:"ts"`
	Role           string             `json:"role"`
	Kind           string             `json:"kind"`
	Text           string             `json:"text"`
	TaskID         string             `json:"taskId"`
	Bot            string             `json:"bot"`
	AgentID        *string            `json:"agentId,omitempty"`
	AgentName      *string            `json:"agentName,omitempty"`
	Integration    *string            `json:"integration,omitempty"`
	AgentSessionID *string            `json:"agentSessionId,omitempty"`
	CWD            *string            `json:"cwd,omitempty"`
	Attachments    []string           `json:"attachments,omitempty"`
}

type topicArchiveWriter struct {
	dir             string
	archivedTaskIDs map[string]struct{}
	filesBySession  map[string]string
}

func newTopicArchiveWriter(workspacePath string) *topicArchiveWriter {
	return &topicArchiveWriter{
		dir:             filepath.Join(workspacePath, topicArchiveDirName),
		archivedTaskIDs: make(map[string]struct{}),
		filesBySession:  make(map[string]string),
	}
}

func (e *Engine) archiveTopicTaskLocked(task protocol.DispatchTask) {
	if task.GroupID != nil || protocol.IsPendingTaskStatus(task.Status) || task.Status == protocol.TaskStatusContextReset {
		return
	}
	bot, ok := e.findBotLocked(task.BotID)
	if !ok {
		return
	}
	writer, exists := e.topicArchives[bot.ID]
	if !exists {
		writer = newTopicArchiveWriter(bot.WorkspacePath)
		e.topicArchives[bot.ID] = writer
	}
	var topicStart *time.Time
	for _, tk := range e.tasks {
		if tk.BotID == bot.ID && tk.GroupID == nil && tk.Status == protocol.TaskStatusContextReset && !tk.CreatedAt.After(task.CreatedAt.Time) {
			if topicStart == nil || tk.CreatedAt.After(*topicStart) {
				t := tk.CreatedAt.Time
				topicStart = &t
			}
		}
	}
	writer.appendTask(task, bot.Name, adapter.EffectiveSessionID(bot), topicStart, e.clock())
}

func (w *topicArchiveWriter) appendTask(task protocol.DispatchTask, botName, sessionID string, topicStart *time.Time, now time.Time) bool {
	if _, done := w.archivedTaskIDs[task.ID]; done {
		return false
	}
	content := renderTopicJSONL(task, botName)
	if content == "" {
		return false
	}
	filePath, ok := w.filesBySession[sessionID]
	if !ok {
		filePath = w.resolveTopicFile(sessionID, topicStart, now)
	}
	if err := os.MkdirAll(w.dir, topicDirPerm); err != nil {
		return false
	}
	f, err := os.OpenFile(filePath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, topicFilePerm)
	if err != nil {
		return false
	}
	_, writeErr := f.WriteString(content)
	closeErr := f.Close()
	if writeErr != nil || closeErr != nil {
		return false
	}
	w.filesBySession[sessionID] = filePath
	w.archivedTaskIDs[task.ID] = struct{}{}
	return true
}

func (w *topicArchiveWriter) resolveTopicFile(sessionID string, topicStart *time.Time, now time.Time) string {
	suffix := sessionID
	if len(suffix) > topicSessionPrefixLength {
		suffix = suffix[:topicSessionPrefixLength]
	}
	if entries, err := os.ReadDir(w.dir); err == nil {
		var matches []string
		wantSuffix := "-" + suffix + topicArchiveExt
		for _, ent := range entries {
			if !ent.IsDir() && strings.HasSuffix(ent.Name(), wantSuffix) {
				matches = append(matches, ent.Name())
			}
		}
		if len(matches) > 0 {
			sort.Strings(matches)
			return filepath.Join(w.dir, matches[len(matches)-1])
		}
	}
	start := now
	if topicStart != nil {
		start = *topicStart
	}
	return filepath.Join(w.dir, start.Local().Format(topicFileNameDateLayout)+"-"+suffix+topicArchiveExt)
}

func renderTopicJSONL(task protocol.DispatchTask, botName string) string {
	if task.Status == protocol.TaskStatusContextReset || task.IsSystemMessage() || group.IsGroupMemberTask(task) {
		return ""
	}
	type indexedEntry struct {
		idx   int
		entry topicArchiveEntry
	}
	var items []indexedEntry
	nextIdx := 0
	makeEntry := func(role, kind, text string, ts protocol.Timestamp, att *protocol.MessageAttachments) topicArchiveEntry {
		var attList []string
		if att != nil {
			if att.ScreenshotPath != nil && *att.ScreenshotPath != "" {
				attList = append(attList, *att.ScreenshotPath)
			}
			for _, it := range att.Items {
				if it.PathOrURL != "" {
					attList = append(attList, it.PathOrURL)
				}
			}
		}
		return topicArchiveEntry{
			TS:             ts,
			Role:           role,
			Kind:           kind,
			Text:           text,
			TaskID:         task.ID,
			Bot:            botName,
			AgentID:        task.AgentID,
			AgentName:      task.AgentName,
			Integration:    task.Integration,
			AgentSessionID: task.AgentSessionID,
			CWD:            task.CWD,
			Attachments:    attList,
		}
	}

	if task.Label == nil {
		// 异步子代理内部唤醒提示不写入话题归档，避免污染搜索与后续上下文
		prompt := task.UserFacingPrompt()
		if !task.IsSubagentWake() && strings.TrimSpace(prompt) != "" {
			items = append(items, indexedEntry{nextIdx, makeEntry("user", "prompt", prompt, task.CreatedAt, task.Attachments)})
			nextIdx++
		}
		for _, fu := range task.FollowUps {
			text := fu.Prompt
			if fu.DisplayPrompt != nil {
				text = *fu.DisplayPrompt
			}
			if strings.TrimSpace(text) == "" {
				continue
			}
			items = append(items, indexedEntry{nextIdx, makeEntry("user", "followup", text, fu.CreatedAt, fu.Attachments)})
			nextIdx++
		}
	}
	for _, post := range task.PostReplies {
		items = append(items, indexedEntry{nextIdx, makeEntry("bot", "post", post.Text, post.CreatedAt, nil)})
		nextIdx++
	}
	if task.Reply != nil {
		items = append(items, indexedEntry{nextIdx, makeEntry("bot", "reply", task.Reply.Text, task.Reply.CreatedAt, nil)})
		nextIdx++
	}

	hasUser := false
	for _, it := range items {
		if it.entry.Role == "user" {
			hasUser = true
			break
		}
	}
	// 子代理唤醒任务没有用户消息，但父 Bot 的正式回复仍需归档
	if !hasUser && (!task.IsSubagentWake() || len(items) == 0) {
		return ""
	}

	sort.Slice(items, func(i, j int) bool {
		if items[i].entry.TS.Equal(items[j].entry.TS) {
			return items[i].idx < items[j].idx
		}
		return items[i].entry.TS.Before(items[j].entry.TS.Time)
	})

	var buf bytes.Buffer
	for _, it := range items {
		line, err := protocol.MarshalDisk(it.entry, false)
		if err != nil {
			return ""
		}
		buf.Write(line)
		buf.WriteByte('\n')
	}
	return buf.String()
}

// --- 新话题轮换与 Agent 切换 ---

func (e *Engine) resetBotContext(bot protocol.Bot) error {
	return e.resetSessionAndPrepare(bot, nil)
}

func (e *Engine) switchBotAgent(bot protocol.Bot, agent protocol.ExternalAgent) error {
	if bot.AgentID == agent.ID {
		return nil
	}
	return e.resetSessionAndPrepare(bot, &agent)
}

func (e *Engine) isBotBusyLocked(botID string) bool {
	if e.hasPendingMainTaskLocked(botID) {
		return true
	}
	if e.activeMainScheduleIDs[botID] != "" {
		return true
	}
	if st, ok := e.botStatuses[botID]; ok {
		if st.State == protocol.BotStateWorking || st.State == protocol.BotStateBlocked {
			return true
		}
	}
	return false
}

// hasActiveSubagentsLocked 判断 Bot 名下是否存在运行中的子代理（与客户端聊天区底部子代理条口径一致）。
func (e *Engine) hasActiveSubagentsLocked(botID string) bool {
	return len(e.subagentsByBot[botID]) > 0
}

func (e *Engine) hasActiveTopicLocked(bot protocol.Bot) bool {
	if bot.HasConversation {
		return true
	}
	if st, ok := e.botStatuses[bot.ID]; ok && st.State != protocol.BotStateOffline {
		return true
	}
	return false
}

func (e *Engine) resetSessionAndPrepare(bot protocol.Bot, newAgent *protocol.ExternalAgent) error {
	var existing protocol.Bot
	var blocked bool
	e.doSync(func() {
		found, ok := e.findBotLocked(bot.ID)
		if !ok {
			found = bot
		}
		if e.isBotBusyLocked(found.ID) {
			blocked = true
			if newAgent != nil {
				e.toastLocked("任务进行中，暂无法切换 Agent", found.ID)
			} else {
				e.toastLocked("任务进行中，暂无法开启新话题", found.ID)
			}
			return
		}
		if newAgent == nil && e.hasActiveSubagentsLocked(found.ID) {
			blocked = true
			e.toastLocked("子代理运行中，暂无法开启新话题", found.ID)
			return
		}
		if newAgent == nil && !e.hasActiveTopicLocked(found) {
			blocked = true
			e.toastLocked("当前已是新话题", found.ID)
			return
		}
		if _, busy := e.stoppingBotIDs[found.ID]; busy {
			blocked = true
			return
		}
		e.stoppingBotIDs[found.ID] = struct{}{}
		existing = found
	})
	if blocked {
		return nil
	}
	clearGuard := func() {
		e.doSync(func() {
			delete(e.stoppingBotIDs, existing.ID)
		})
	}

	// 先阻止同名新投递并确认旧终端停止，再提交重置/切换与清映射；失败保持原会话可重试
	if !e.runtimeAvailable() {
		if e.sessionMappingExists(existing.HerdrSessionName) {
			clearGuard()
			return fmt.Errorf("herdr 运行时不可用，无法确认旧会话终端 %s 已停止，请稍后重试", existing.HerdrSessionName)
		}
	} else {
		lock := e.terminalOpMutex(existing.HerdrSessionName)
		lock.Lock()
		stopErr := e.runtime.StopTerminal(e.ctx, existing.HerdrSessionName)
		if stopErr == nil {
			e.clearPendingTerminalCleanup(existing.HerdrSessionName)
		}
		lock.Unlock()
		if stopErr != nil {
			clearGuard()
			return fmt.Errorf("停止旧会话终端 %s 失败：%w", existing.HerdrSessionName, stopErr)
		}
	}

	var updated protocol.Bot
	e.doSync(func() {
		found, ok := e.findBotLocked(existing.ID)
		if ok {
			existing = found
		}
		now := e.clock().UTC()
		nowTS := protocol.NewTimestamp(now)
		for _, pending := range e.tasks {
			if pending.BotID != existing.ID || !protocol.IsPendingTaskStatus(pending.Status) {
				continue
			}
			if cancelled, ok := e.mutateTask(pending.ID, func(tk *protocol.DispatchTask) {
				tk.Status = protocol.TaskStatusCancelled
				tk.CompletedAt = &nowTS
				e.captureTerminalAgentBindingLocked(tk, existing)
			}); ok {
				e.archiveTopicTaskLocked(cancelled)
			}
		}
		e.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool {
			return sf.BotID == existing.ID
		})

		updated = existing
		if newAgent != nil {
			updated.AgentID = newAgent.ID
			updated.Model = nil
			updated.Effort = nil
		}
		newSID := util.NewUUID()
		updated.SessionID = &newSID
		updated.HasConversation = false
		_ = e.store.UpsertBot(updated)
		termName := existing.HerdrSessionName
		_ = e.store.RemoveAgentSessions(func(name string) bool { return name == termName })

		if newAgent != nil {
			e.stopGroupSessionsLocked(updated, func(string) bool { return true })
			e.stopScheduleSessionsLocked(updated)
		}
		delete(e.activeMainScheduleIDs, existing.ID)
		e.turnState.cancelPostReplyGrace(existing.ID)

		marker := newContextResetTask(updated, now)
		_ = e.store.UpsertTask(marker)

		e.botStatuses[existing.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
		e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
		if _, ok := e.sessionTitles[existing.ID]; ok {
			delete(e.sessionTitles, existing.ID)
			e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
		}
		if _, ok := e.botModels[existing.ID]; ok {
			delete(e.botModels, existing.ID)
			e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
		}
		if newAgent != nil {
			if _, ok := e.botUsages[existing.ID]; ok {
				delete(e.botUsages, existing.ID)
				e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
			}
		} else if usage, ok := e.botUsages[existing.ID]; ok {
			usage.ContextUsedPercent = nil
			if usage.ContextUsedPercent == nil && usage.FiveHourUsedPercent == nil && usage.SevenDayUsedPercent == nil {
				delete(e.botUsages, existing.ID)
			} else {
				e.botUsages[existing.ID] = usage
			}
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
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: existing.ID})
		e.reloadLocked(true)

		if newAgent != nil {
			e.toastLocked(fmt.Sprintf("已将「%s」切换为 %s 并开启新话题", updated.Name, newAgent.Name), updated.ID)
		} else {
			e.toastLocked(fmt.Sprintf("已为「%s」开启新话题", updated.Name), updated.ID)
		}
		delete(e.stoppingBotIDs, existing.ID)
	})

	if newAgent != nil {
		_ = e.prepareWorkspace(updated)
	}
	target := updated
	e.refreshAgentModelsForAgentAsync(target.AgentID)
	e.spawn(func(ctx context.Context) {
		e.refreshBotStates(ctx, target.HerdrSessionName)
	})
	return nil
}

func newContextResetTask(bot protocol.Bot, now time.Time) protocol.DispatchTask {
	ts := protocol.NewTimestamp(now)
	label := contextResetPromptText
	return protocol.DispatchTask{
		ID:            "reset-" + makeTaskID(now),
		BotID:         bot.ID,
		BotName:       bot.Name,
		Prompt:        label,
		DisplayPrompt: &label,
		CreatedAt:     ts,
		CompletedAt:   &ts,
		Status:        protocol.TaskStatusContextReset,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
}

func (e *Engine) captureTerminalAgentBindingLocked(task *protocol.DispatchTask, bot protocol.Bot) {
	aid := bot.AgentID
	task.AgentID = &aid
	if ag, ok := e.findAgentLocked(bot.AgentID); ok {
		name := ag.Name
		integ := string(ag.Integration)
		task.AgentName = &name
		task.Integration = &integ
	}
	sessions := e.store.LoadAgentSessions()
	sid := sessions[bot.HerdrSessionName]
	if sid == "" {
		sid = adapter.EffectiveSessionID(bot)
	}
	task.AgentSessionID = &sid
	cwd := bot.WorkspacePath
	task.CWD = &cwd
}
