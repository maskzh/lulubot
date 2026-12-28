// 说明：`topics/` 为历史目录名，内容按会话归档。

package engine

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 会话 JSONL 归档与会话轮换常量。
const (
	// topicArchiveDirName Bot 工作区内的会话归档子目录名。
	topicArchiveDirName = "topics"
	// topicArchiveExt 会话归档文件扩展名。
	topicArchiveExt = ".jsonl"
	// topicSessionPrefixLength 会话文件名中用于区分不同会话的会话 ID 前缀长度。
	topicSessionPrefixLength = 8
	// topicFileNameDateLayout 会话归档文件名的时间前缀格式。
	topicFileNameDateLayout = "2006-01-02-1504"
	// topicDirPerm 创建会话归档目录的默认权限。
	topicDirPerm os.FileMode = 0o755
	// topicFilePerm 创建会话归档文件的默认权限。
	topicFilePerm os.FileMode = 0o644
)

type topicArchiveEntry struct {
	TS             protocol.Timestamp `json:"ts"`
	Role           string             `json:"role"`
	Kind           string             `json:"kind"`
	Text           string             `json:"text"`
	TaskID         string             `json:"taskId"`
	ThreadID       string             `json:"threadId"`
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
	if protocol.IsPendingTaskStatus(task.Status) || task.Status == protocol.TaskStatusContextReset {
		return
	}
	bot, ok := e.findBotLocked(task.BotID)
	if !ok {
		return
	}
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	writer, exists := e.topicArchives[bot.ID]
	if !exists {
		writer = newTopicArchiveWriter(bot.WorkspacePath)
		e.topicArchives[bot.ID] = writer
	}
	topicStart := e.topicResetStartLocked(bot.ID, threadID, task.CreatedAt.Time)
	writer.appendTask(task, bot.Name, threadID, topicStart, e.clock())
}

// topicResetStartLocked 查找会话内不晚于任务时间的最新清空上下文任务；关闭会话已移出热内存时回查 SQLite。
func (e *Engine) topicResetStartLocked(botID, threadID string, taskCreated time.Time) *time.Time {
	var latest *time.Time
	consider := func(tk protocol.DispatchTask) {
		tkThreadID := tk.ThreadID
		if tkThreadID == "" {
			tkThreadID = tk.BotID
		}
		if tk.BotID != botID || tkThreadID != threadID || tk.Status != protocol.TaskStatusContextReset || tk.CreatedAt.After(taskCreated) {
			return
		}
		if latest == nil || tk.CreatedAt.After(*latest) {
			t := tk.CreatedAt.Time
			latest = &t
		}
	}
	for _, tk := range e.tasks {
		consider(tk)
	}
	if latest == nil && !e.threadOpenLocked(threadID) {
		if records, err := e.store.LoadThreadTasksWithSeq(threadID); err == nil {
			for _, rec := range records {
				consider(rec.Task)
			}
		}
	}
	return latest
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
	if task.Status == protocol.TaskStatusContextReset || task.IsSystemMessage() {
		return ""
	}
	threadID := task.ThreadID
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
			ThreadID:       threadID,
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
		// 异步子代理内部唤醒提示不写入会话归档，避免污染搜索与后续上下文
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

// --- 新会话轮换与 Agent 切换 ---

func (e *Engine) resetBotContext(bot protocol.Bot) error {
	return e.resetDefaultThread(bot, nil)
}

func (e *Engine) switchBotAgent(bot protocol.Bot, agent protocol.ExternalAgent) error {
	if bot.AgentID == agent.ID {
		return nil
	}
	return e.resetDefaultThread(bot, &agent)
}

// resetDefaultThread 重置 Bot 主会话：在会话锁内确认旧终端停止后，写盘清理会话与映射，按需切换 Agent。
func (e *Engine) resetDefaultThread(bot protocol.Bot, newAgent *protocol.ExternalAgent) error {
	var (
		existing protocol.Bot
		thread   protocol.Thread
		blocked  bool
	)
	if !e.doSync(func() {
		found, ok := e.findBotLocked(bot.ID)
		if !ok {
			found = bot
		}
		th, ok := e.defaultThreadForBotLocked(found.ID)
		if !ok {
			blocked = true
			return
		}
		if e.hasPendingThreadTaskLocked(th.ID) || e.activeMainScheduleIDs[th.ID] != "" || e.isThreadRunningLocked(th.ID) {
			blocked = true
			if newAgent != nil {
				e.toastLocked("任务进行中，暂无法切换 Agent", found.ID)
			} else {
				e.toastLocked("任务进行中，暂无法清空上下文", found.ID)
			}
			return
		}
		if newAgent == nil && th.Generation == 0 && !e.hasAnyTaskOnThreadLocked(th.ID) {
			blocked = true
			e.toastLocked("当前上下文已是空的", found.ID)
			return
		}
		existing = found
		thread = th
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if blocked {
		return nil
	}
	var (
		blockedNow bool
		stopGen    int
	)
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(thread.ID)
		if !ok {
			blockedNow = true
			return
		}
		if e.hasPendingThreadTaskLocked(th.ID) || e.activeMainScheduleIDs[th.ID] != "" || e.isThreadRunningLocked(th.ID) {
			blockedNow = true
			if newAgent != nil {
				e.toastLocked("任务进行中，暂无法切换 Agent", existing.ID)
			} else {
				e.toastLocked("任务进行中，暂无法清空上下文", existing.ID)
			}
			return
		}
		if th.Run != nil && th.Run.TerminalName != "" {
			stopGen = th.Run.Generation
		}
		thread = th
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if blockedNow {
		return nil
	}
	if stopGen > 0 {
		if err := e.stopThreadRun(e.ctx, thread.ID, stopGen); err != nil {
			return fmt.Errorf("停止旧会话终端失败：%w", err)
		}
	}
	var finalErr error
	var finalBot protocol.Bot
	if !e.doSync(func() {
		found, ok := e.findBotLocked(existing.ID)
		if ok {
			existing = found
		}
		now := e.clock().UTC()
		updated := existing
		finalBot = updated
		if newAgent != nil {
			updated.AgentID = newAgent.ID
			updated.Model = nil
			updated.Effort = nil
		}
		updatedThread, _, writeErr := e.mutateThreadLocked(thread.ID, func(cur *protocol.Thread) bool {
			cur.Run = nil
			cur.Session = protocol.ThreadSession{State: protocol.ThreadSessionNone}
			if newAgent != nil {
				cur.AgentID = newAgent.ID
			}
			return true
		})
		if writeErr != nil {
			finalErr = writeErr
			return
		}
		if err := e.commitOnLoop(func(s *txSession) error { return s.UpsertBot(updated) }); err != nil {
			finalErr = err
			return
		}
		if newAgent != nil {
			e.stopScheduleSessionsLocked(updated)
		}
		delete(e.activeMainScheduleIDs, thread.ID)
		e.turnState.cancelPostReplyGrace(thread.ID)
		e.turnState.cancelSettle(thread.ID)

		marker := newContextResetTask(updated, now)
		_ = e.upsertTaskLocked(marker)

		delete(e.sessionTitles, thread.ID)
		e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
		if _, ok := e.threadActivities[thread.ID]; ok {
			delete(e.threadActivities, thread.ID)
			e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
		}
		if _, ok := e.subagentsByThread[thread.ID]; ok {
			delete(e.subagentsByThread, thread.ID)
			e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByThread: copySubagentsMap(e.subagentsByThread)})
		}
		if newAgent != nil {
			if _, ok := e.botModels[updated.ID]; ok {
				delete(e.botModels, updated.ID)
				e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
			}
			if _, ok := e.botUsages[updated.ID]; ok {
				delete(e.botUsages, updated.ID)
				e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
			}
		}
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: updated.ID})
		e.reloadLocked(true)
		if _, _, ok := e.findThreadLocked(thread.ID); !ok {
			finalErr = fmt.Errorf("会话 %s 重置后丢失", thread.ID)
			return
		}
		_ = updatedThread
		if newAgent != nil {
			e.toastLocked(fmt.Sprintf("已将「%s」切换为 %s 并清空上下文", updated.Name, newAgent.Name), updated.ID)
		} else {
			e.toastLocked(fmt.Sprintf("已清空「%s」的上下文", updated.Name), updated.ID)
		}
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if finalErr == nil {
		if newAgent != nil {
			_ = e.prepareWorkspace(finalBot)
		}
		e.refreshAgentModelsForAgentAsync(finalBot.AgentID)
	}
	return finalErr
}

func newContextResetTask(bot protocol.Bot, now time.Time) protocol.DispatchTask {
	ts := protocol.NewTimestamp(now)
	label := contextResetPromptText
	return protocol.DispatchTask{
		ID:            "reset-" + makeTaskID(now),
		BotID:         bot.ID,
		BotName:       bot.Name,
		ThreadID:      bot.ID,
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
