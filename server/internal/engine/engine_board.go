package engine

import (
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/group"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 共享协作板上下文注入与标签常量。
const (
	// maxBoardEnvelopeEntries 单次 envelope 最多注入的共享板增量条目数。
	maxBoardEnvelopeEntries = 10
	// maxBoardEntryRunes 单条板消息注入到 envelope 时的最大字符（rune）数。
	maxBoardEntryRunes = 600
	// maxBoardEnvelopeRunes 单次 envelope 注入共享板正文的总字符（rune）预算上限。
	maxBoardEnvelopeRunes = 4000
	// boardEnvelopeTag 共享板外层 XML 标签名。
	boardEnvelopeTag = "board"
	// boardEntryTag 共享板单条记录 XML 标签名。
	boardEntryTag = "entry"
	// boardOmittedTag 共享板省略计数 XML 标签名。
	boardOmittedTag = "omitted"
	// boardUserSenderName 根任务来自用户时在共享板上显示的默认发送者名称。
	boardUserSenderName = "用户"
	// boardTruncateSuffix 板消息超长截断时追加的省略后缀。
	boardTruncateSuffix = "…"
)

// resolveParentTaskForBotSend 解析 bot_message_send 对应的父任务：
// 优先采用显式传入的 parentTaskID（须归属 caller 且非群聊）；缺省时仅当 caller 当前恰好存在 1 条运行中单聊任务时采纳，避免并发歧义串树。
func (e *Engine) resolveParentTaskForBotSend(callerID, explicitParentTaskID string) *protocol.DispatchTask {
	tasks := e.store.LoadTasks()
	trimmed := strings.TrimSpace(explicitParentTaskID)
	if trimmed != "" {
		for _, tk := range tasks {
			if tk.ID == trimmed && tk.BotID == callerID && tk.GroupID == nil {
				cp := tk
				return &cp
			}
		}
		return nil
	}

	var matched *protocol.DispatchTask
	count := 0
	for _, tk := range tasks {
		if tk.BotID == callerID && tk.GroupID == nil && tk.Status == protocol.TaskStatusRunning {
			cp := tk
			matched = &cp
			count++
			if count > 1 {
				return nil
			}
		}
	}
	if count == 1 {
		return matched
	}
	return nil
}

// ensureRootBoardSeeded 在首次升级为协作树时将根任务原始内容补写为共享板 #1 条目（按 root:<id> 幂等去重）。
func (e *Engine) ensureRootBoardSeeded(parent protocol.DispatchTask, rootTaskID string) {
	if strings.TrimSpace(rootTaskID) == "" {
		return
	}
	rootTask := parent
	if parent.ID != rootTaskID {
		for _, tk := range e.store.LoadTasks() {
			if tk.ID == rootTaskID {
				rootTask = tk
				break
			}
		}
		if rootTask.ID != rootTaskID {
			return
		}
	}
	text := strings.TrimSpace(rootTask.UserFacingPrompt())
	if text == "" {
		return
	}
	fromBotID := ""
	fromName := boardUserSenderName
	if rootTask.SenderBotID != nil && *rootTask.SenderBotID != "" {
		fromBotID = *rootTask.SenderBotID
		fromName = e.botNameByID(fromBotID)
	} else if rootTask.FromBotID != nil && *rootTask.FromBotID != "" {
		fromBotID = *rootTask.FromBotID
		fromName = e.botNameByID(fromBotID)
	}
	_, _, _ = e.store.AppendBoardEntry(rootTaskID, store.BoardEntry{
		Timestamp: rootTask.CreatedAt,
		Kind:      store.BoardEntryKindRoot,
		TaskID:    rootTask.ID,
		FromBotID: fromBotID,
		FromName:  fromName,
		Text:      text,
		Depth:     0,
		DedupKey:  "root:" + rootTaskID,
	})
}

// appendBoardReply 将协作树内单聊任务的回复写入共享板并推进发言方自身的已读水位。
func (e *Engine) appendBoardReply(task protocol.DispatchTask, caller protocol.Bot, body, dedupKey string) {
	if task.GroupID != nil && *task.GroupID != "" {
		return
	}
	if task.RootTaskID == nil || strings.TrimSpace(*task.RootTaskID) == "" {
		return
	}
	trimmed := strings.TrimSpace(body)
	if trimmed == "" {
		return
	}
	rootID := *task.RootTaskID
	parentID := ""
	if task.ParentTaskID != nil {
		parentID = *task.ParentTaskID
	}
	targetBotID := ""
	targetName := ""
	if task.FromBotID != nil && *task.FromBotID != "" {
		targetBotID = *task.FromBotID
		targetName = e.botNameByID(targetBotID)
	}
	entry, _, err := e.store.AppendBoardEntry(rootID, store.BoardEntry{
		Timestamp:    protocol.NewTimestamp(e.clock().UTC()),
		Kind:         store.BoardEntryKindReply,
		TaskID:       task.ID,
		ParentTaskID: parentID,
		FromBotID:    caller.ID,
		FromName:     caller.Name,
		TargetBotID:  targetBotID,
		TargetName:   targetName,
		Text:         trimmed,
		Depth:        task.RelayDepth,
		DedupKey:     dedupKey,
	})
	if err == nil && entry.Seq > 0 {
		_ = e.store.MarkBoardRead(rootID, caller.ID, entry.Seq)
	}
}

// formatBoardContextForTask 为协作树内任务生成增量 <board> 注入段，并返回本次看到的最新 seq（供送达后推进水位）。
func (e *Engine) formatBoardContextForTask(task protocol.DispatchTask, recipient protocol.Bot) (string, int) {
	if task.GroupID != nil && *task.GroupID != "" {
		return "", 0
	}
	if task.RootTaskID == nil || strings.TrimSpace(*task.RootTaskID) == "" {
		return "", 0
	}
	rootID := *task.RootTaskID
	entries, err := e.store.LoadBoardEntries(rootID)
	if err != nil || len(entries) == 0 {
		return "", 0
	}
	state, err := e.store.LoadBoardState(rootID)
	if err != nil {
		return "", 0
	}

	maxSeq := entries[len(entries)-1].Seq
	lastRead := state.ReadSeqByBot[recipient.ID]

	unread := make([]store.BoardEntry, 0, len(entries))
	for _, entry := range entries {
		if entry.Seq <= lastRead {
			continue
		}
		if isSelfPromptBoardEntry(entry, task) {
			continue
		}
		unread = append(unread, entry)
	}
	if len(unread) == 0 {
		return "", maxSeq
	}

	omitted := 0
	shown := unread
	if len(shown) > maxBoardEnvelopeEntries {
		omitted += len(shown) - maxBoardEnvelopeEntries
		shown = shown[len(shown)-maxBoardEnvelopeEntries:]
	}

	// 按单条上限截断，再从最新条目往前应用总字符预算，保证至少保留最新一条
	truncatedTexts := make([]string, len(shown))
	for i, entry := range shown {
		truncatedTexts[i] = truncateRunes(entry.Text, maxBoardEntryRunes)
	}
	keptStart := len(shown) - 1
	usedRunes := utf8.RuneCountInString(truncatedTexts[keptStart])
	for i := len(shown) - 2; i >= 0; i-- {
		cost := utf8.RuneCountInString(truncatedTexts[i])
		if usedRunes+cost > maxBoardEnvelopeRunes {
			break
		}
		usedRunes += cost
		keptStart = i
	}
	if keptStart > 0 {
		omitted += keptStart
		shown = shown[keptStart:]
		truncatedTexts = truncatedTexts[keptStart:]
	}

	lines := make([]string, 0, len(shown)+1)
	if omitted > 0 {
		lines = append(lines, group.FormatElement(boardOmittedTag, []group.Attr{
			group.AttrString("count", strconv.Itoa(omitted)),
		}, ""))
	}
	for i, entry := range shown {
		attrs := []group.Attr{
			group.AttrString("seq", strconv.Itoa(entry.Seq)),
			group.AttrString("kind", entry.Kind),
			group.AttrString("from", entry.FromName),
		}
		if entry.TargetName != "" {
			attrs = append(attrs, group.AttrString("to", entry.TargetName))
		}
		body := escapeBoardClosingTags(truncatedTexts[i])
		lines = append(lines, group.FormatElement(boardEntryTag, attrs, body))
	}

	boardAttrs := []group.Attr{
		group.AttrString("root", rootID),
		group.AttrString("path", e.store.BoardFilePath(rootID)),
		group.AttrString("from_seq", strconv.Itoa(shown[0].Seq)),
	}
	return group.FormatElement(boardEnvelopeTag, boardAttrs, strings.Join(lines, "\n")), maxSeq
}

func isSelfPromptBoardEntry(entry store.BoardEntry, task protocol.DispatchTask) bool {
	if entry.TaskID == task.ID {
		return true
	}
	if task.ParentTaskID != nil && *task.ParentTaskID != "" &&
		entry.TaskID == *task.ParentTaskID &&
		entry.Kind == store.BoardEntryKindReply &&
		strings.TrimSpace(entry.Text) == strings.TrimSpace(task.Prompt) {
		return true
	}
	return false
}

func truncateRunes(text string, limit int) string {
	trimmed := strings.TrimSpace(text)
	if limit <= 0 || utf8.RuneCountInString(trimmed) <= limit {
		return trimmed
	}
	runes := []rune(trimmed)
	return string(runes[:limit]) + boardTruncateSuffix
}

func escapeBoardClosingTags(text string) string {
	out := text
	for _, tag := range []string{boardEntryTag, boardEnvelopeTag, "lulubot"} {
		out = strings.ReplaceAll(out, "</"+tag, "&lt;/"+tag)
	}
	return out
}

func (e *Engine) botNameByID(botID string) string {
	for _, b := range e.store.LoadBots() {
		if b.ID == botID {
			return b.Name
		}
	}
	return fmt.Sprintf("%s", botID)
}
