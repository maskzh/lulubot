package engine

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"unicode/utf8"
)

// 项目看板快照与状态展示常量。
const (
	// projectBoardSnapUnreadLimit board_snapshot 单次展示未读条目上限。
	projectBoardSnapUnreadLimit = 20
	// projectBoardTopicLimit board_snapshot 单次展示开放话题行数上限。
	projectBoardTopicLimit = 30
	// projectBoardReplySummaryWidth 派单话题最近回复摘要最大字符数。
	projectBoardReplySummaryWidth = 60
	// projectBoardSystemSenderName 项目看板系统事件发送者名称。
	projectBoardSystemSenderName = "系统"
	// projectBoardStateBlockedLabel 等用户确认话题状态标签。
	projectBoardStateBlockedLabel = "等用户确认"
	// projectBoardStateWorkingLabel 工作中话题状态标签。
	projectBoardStateWorkingLabel = "工作中"
	// projectBoardStateIdleLabel 空闲话题状态标签。
	projectBoardStateIdleLabel = "空闲"
	// projectBoardFirstRoundTopicLimit 新项目话题首轮态势快照最多展示的开放话题条数。
	projectBoardFirstRoundTopicLimit = 15
	// projectBoardFirstRoundNoteLimit 新项目话题首轮态势快照最多展示的最近协作要点条数。
	projectBoardFirstRoundNoteLimit = 5
	// projectBoardFirstRoundNoteRunes 首轮态势快照单条协作要点截断的字符上限。
	projectBoardFirstRoundNoteRunes = 200
	// projectBoardFirstRoundLineRunes 首轮态势快照单条开放话题行截断的字符上限。
	projectBoardFirstRoundLineRunes = 240
	// projectBoardFirstRoundHeaderFmt 首轮态势快照开放话题标题格式。
	projectBoardFirstRoundHeaderFmt = "项目态势快照（开放话题 %d）："
	// projectBoardFirstRoundNotesHeader 首轮态势快照协作要点分节标题。
	projectBoardFirstRoundNotesHeader = "最近协作要点："
	// projectBoardFirstRoundOverflowFmt 首轮态势快照开放话题超出上限时的省略提示格式。
	projectBoardFirstRoundOverflowFmt = "另有 %d 条开放话题（可用 board_snapshot 查看全部）"
)

// threadBoardState 看板派生的话题状态档位（数值越小排序越靠前）。
type threadBoardState int

const (
	// threadBoardStateBlocked 等用户确认（排序最前）。
	threadBoardStateBlocked threadBoardState = iota
	// threadBoardStateWorking 工作中（working / running 或有排队任务）。
	threadBoardStateWorking
	// threadBoardStateIdle 空闲。
	threadBoardStateIdle
)

func (e *Engine) projectBoardCallerLocked(caller mcp.Caller) (protocol.Thread, protocol.Project, error) {
	th, _, ok := e.findThreadLocked(caller.ThreadID)
	if !ok {
		return protocol.Thread{}, protocol.Project{}, mcp.ToolError{Message: "话题不存在"}
	}
	project, ok := e.projectOfThreadLocked(th)
	if !ok {
		return th, protocol.Project{}, mcp.ToolError{Message: "当前话题不属于任何项目，无法读写项目看板"}
	}
	callerBot, ok := e.findBotLocked(caller.Bot.ID)
	if !ok || !isBotProjectMember(project, callerBot) {
		return th, project, mcp.ToolError{Message: fmt.Sprintf("「%s」不是项目「%s」成员", caller.Bot.Name, project.Name)}
	}
	return th, project, nil
}

// projectBoardTopicLine 项目看板派生出的单条开放话题摘要。
type projectBoardTopicLine struct {
	// thread 话题快照（排序与展示用）。
	thread protocol.Thread
	// state 话题在看板中的三档状态。
	state threadBoardState
	// line 展示给 Agent 的完整话题行。
	line string
}

// projectOpenTopicLinesLocked 从运行时话题派生指定观察者可见的项目开放话题行（已排序、未截断）。
// 遵循 ADR 不变量 5：Lead 看本项目全部非系统开放话题，成员只看自己的话题；用户话题只露标题与状态。
func (e *Engine) projectOpenTopicLinesLocked(project protocol.Project, viewerBotID string, now time.Time) []projectBoardTopicLine {
	isLead := viewerBotID == project.LeadBotID
	items := make([]projectBoardTopicLine, 0)
	for _, cur := range e.threads {
		if ptrValue(cur.ProjectID) != project.ID || !cur.IsOpen() || cur.IsSystemBackground() {
			continue
		}
		if !isLead && cur.BotID != viewerBotID {
			continue
		}
		memberName := e.botNameByID(cur.BotID)
		who := memberName
		if cur.Kind == protocol.ThreadKindDispatch {
			dispatcherID := strings.TrimSpace(ptrValue(cur.DispatchedByBotID))
			if dispatcherID != "" && dispatcherID != cur.BotID {
				who = e.botNameByID(dispatcherID) + " → " + memberName
			}
		}
		state := e.threadBoardStateLocked(cur)
		line := fmt.Sprintf("- [%s] %s｜%s｜%s｜%s",
			threadBoardStateLabel(state), cur.Title, who, cur.ID, formatBoardRelativeTime(now, cur.LastActiveAt.Time))
		if cur.Kind == protocol.ThreadKindDispatch {
			if reply := e.latestThreadReplyTextLocked(cur.ID); reply != "" {
				line += "｜最近回复：" + truncateRunesToBudget(reply, projectBoardReplySummaryWidth)
			}
		}
		items = append(items, projectBoardTopicLine{thread: cloneThread(cur), state: state, line: line})
	}
	sort.SliceStable(items, func(i, j int) bool {
		if items[i].state != items[j].state {
			return items[i].state < items[j].state
		}
		if !items[i].thread.LastActiveAt.Equal(items[j].thread.LastActiveAt) {
			return items[i].thread.LastActiveAt.After(items[j].thread.LastActiveAt.Time)
		}
		return items[i].thread.ID < items[j].thread.ID
	})
	return items
}

// threadBoardStateLocked 从运行时状态与排队任务派生话题在看板中的三档状态。
func (e *Engine) threadBoardStateLocked(th protocol.Thread) threadBoardState {
	st, hasStatus := e.threadStatuses[th.ID]
	if hasStatus && st.State == protocol.BotStateBlocked {
		return threadBoardStateBlocked
	}
	if (hasStatus && (st.State == protocol.BotStateWorking || st.State == protocol.BotStateRunning)) || e.hasPendingThreadTaskLocked(th.ID) {
		return threadBoardStateWorking
	}
	return threadBoardStateIdle
}

func threadBoardStateLabel(state threadBoardState) string {
	switch state {
	case threadBoardStateBlocked:
		return projectBoardStateBlockedLabel
	case threadBoardStateWorking:
		return projectBoardStateWorkingLabel
	default:
		return projectBoardStateIdleLabel
	}
}

// formatBoardRelativeTime 将时间格式化为看板快照中的中文相对时间。
func formatBoardRelativeTime(now, ts time.Time) string {
	if ts.IsZero() {
		return "刚刚"
	}
	diff := now.Sub(ts)
	if diff < time.Minute {
		return "刚刚"
	}
	if diff < time.Hour {
		return fmt.Sprintf("%d 分钟前", int(diff/time.Minute))
	}
	if diff < 24*time.Hour {
		return fmt.Sprintf("%d 小时前", int(diff/time.Hour))
	}
	return fmt.Sprintf("%d 天前", int(diff/(24*time.Hour)))
}

// latestThreadReplyTextLocked 返回话题上最近一条带回复任务的 Reply.Text。
func (e *Engine) latestThreadReplyTextLocked(threadID string) string {
	var (
		bestText   string
		bestAt     time.Time
		bestReply  time.Time
		hasAnyBest bool
	)
	for i := range e.tasks {
		tk := e.tasks[i]
		if tk.ThreadID != threadID || tk.Reply == nil {
			continue
		}
		text := strings.TrimSpace(tk.Reply.Text)
		if text == "" {
			continue
		}
		replyAt := tk.Reply.CreatedAt.Time
		if !hasAnyBest || tk.CreatedAt.Time.After(bestAt) ||
			(tk.CreatedAt.Time.Equal(bestAt) && replyAt.After(bestReply)) {
			bestText, bestAt, bestReply, hasAnyBest = text, tk.CreatedAt.Time, replyAt, true
		}
	}
	return bestText
}

func (b *engineMCPBackend) BoardPost(_ context.Context, caller mcp.Caller, text string) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	body := strings.TrimSpace(text)
	if body == "" {
		return "", mcp.ToolError{Message: "内容不能为空"}
	}
	var result string
	var actionErr error
	if !b.eng.doSync(func() {
		th, project, err := b.eng.projectBoardCallerLocked(caller)
		if err != nil {
			actionErr = err
			return
		}
		entry := store.BoardEntry{
			Kind: store.BoardEntryKindNote, TurnID: b.eng.currentTurnIDForThreadLocked(th.ID),
			FromBotID: caller.Bot.ID, FromName: caller.Bot.Name, FromThreadID: th.ID, Text: body,
		}
		if _, _, err := b.eng.appendBoardEntryLocked(project.ID, entry); err != nil {
			actionErr = mcp.ToolError{Message: err.Error()}
			return
		}
		result = "已写入项目看板。"
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	return result, actionErr
}

func (b *engineMCPBackend) BoardSnapshot(_ context.Context, caller mcp.Caller) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	var result string
	var actionErr error
	if !b.eng.doSync(func() {
		th, project, err := b.eng.projectBoardCallerLocked(caller)
		if err != nil {
			actionErr = err
			return
		}
		state, stateErr := b.eng.store.LoadBoardState(project.ID)
		entries, entriesErr := b.eng.store.LoadBoardEntries(project.ID)
		if stateErr != nil || entriesErr != nil {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("读取项目看板失败：%v %v", stateErr, entriesErr)}
			return
		}
		isLead := caller.Bot.ID == project.LeadBotID
		now := b.eng.clock().UTC()

		items := b.eng.projectOpenTopicLinesLocked(project, caller.Bot.ID, now)
		totalTopics := len(items)
		shown := items
		overflow := 0
		if len(shown) > projectBoardTopicLimit {
			overflow = len(shown) - projectBoardTopicLimit
			shown = shown[:projectBoardTopicLimit]
		}
		topicLines := make([]string, 0, len(shown)+3)
		topicLines = append(topicLines,
			fmt.Sprintf("项目：%s（%s）", project.Name, project.ID),
			fmt.Sprintf("开放话题（%d）：", totalTopics))
		for _, item := range shown {
			topicLines = append(topicLines, item.line)
		}
		if overflow > 0 {
			topicLines = append(topicLines, fmt.Sprintf("另有 %d 条", overflow))
		}

		lastRead, maxSeq := state.ReadSeqByThread[th.ID], state.ReadSeqByThread[th.ID]
		var unread []string
		for _, entry := range entries {
			maxSeq = max(maxSeq, entry.Seq)
			if entry.Seq <= lastRead || entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake || entry.FromBotID == caller.Bot.ID {
				continue
			}
			if !isLead && entry.TargetBotID != caller.Bot.ID && entry.Kind != store.BoardEntryKindSystem && entry.Kind != store.BoardEntryKindRoot {
				continue
			}
			if len(unread) >= projectBoardSnapUnreadLimit {
				unread = unread[1:]
			}
			fromName := entry.FromName
			if fromName == "" {
				fromName = projectBoardSystemSenderName
			}
			kindLabel := entry.Kind
			bodyText := entry.Text
			if entry.Kind == store.BoardEntryKindCard {
				// 历史卡片条目只读兼容：按 note 渲染，正文为空时回退卡片标题。
				kindLabel = store.BoardEntryKindNote
				if strings.TrimSpace(bodyText) == "" && entry.Card != nil {
					bodyText = entry.Card.Title
				}
			}
			unread = append(unread, fmt.Sprintf("#%d [%s] %s：%s", entry.Seq, kindLabel, fromName, truncateRunes(bodyText, maxBoardEntryRunes)))
		}
		sections := []string{strings.Join(topicLines, "\n")}
		if len(unread) > 0 {
			sections = append(sections, "未读：\n"+strings.Join(unread, "\n"))
		}
		result = strings.Join(sections, "\n")
		b.eng.markProjectBoardReadLocked(th.ID, maxSeq, caller.Bot)
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	return result, actionErr
}

// projectBoardFirstRoundSection 在新项目话题首轮投递时生成精简项目态势快照的 <board> 片段。
func (e *Engine) projectBoardFirstRoundSection(project protocol.Project, recipient protocol.Bot, task protocol.DispatchTask, entries []store.BoardEntry, threadOwners, threadProjects map[string]string) string {
	var section string
	if !e.doSync(func() {
		section = e.projectBoardFirstRoundSectionLocked(project, recipient, task, entries, threadOwners, threadProjects, e.clock().UTC())
	}) {
		return ""
	}
	return section
}

// projectBoardFirstRoundSectionLocked 在引擎主循环内派生首轮项目态势快照并控制总字符预算（调用方持锁）。
func (e *Engine) projectBoardFirstRoundSectionLocked(project protocol.Project, recipient protocol.Bot, task protocol.DispatchTask, entries []store.BoardEntry, threadOwners, threadProjects map[string]string, now time.Time) string {
	topicLines := e.projectOpenTopicLinesLocked(project, recipient.ID, now)
	header := fmt.Sprintf(projectBoardFirstRoundHeaderFmt, len(topicLines))
	shownTopics := len(topicLines)
	if shownTopics > projectBoardFirstRoundTopicLimit {
		shownTopics = projectBoardFirstRoundTopicLimit
	}
	topicDisplay := make([]string, 0, shownTopics)
	for i := 0; i < shownTopics; i++ {
		topicDisplay = append(topicDisplay, truncateRunes(topicLines[i].line, projectBoardFirstRoundLineRunes))
	}
	topicOverflow := len(topicLines) - shownTopics
	// 最近显式 board_post 写入的 note 要点，从最新向前取至上限
	noteDisplay := make([]string, 0, projectBoardFirstRoundNoteLimit)
	for i := len(entries) - 1; i >= 0 && len(noteDisplay) < projectBoardFirstRoundNoteLimit; i-- {
		entry := entries[i]
		if entry.Kind != store.BoardEntryKindNote {
			continue
		}
		text := strings.TrimSpace(entry.Text)
		if text == "" {
			continue
		}
		fromName := entry.FromName
		if fromName == "" {
			fromName = projectBoardSystemSenderName
		}
		noteDisplay = append(noteDisplay, fmt.Sprintf("- [note] %s：%s", fromName, truncateRunes(text, projectBoardFirstRoundNoteRunes)))
	}
	// 逆序还原为时间正序，便于阅读
	for i, j := 0, len(noteDisplay)-1; i < j; i, j = i+1, j-1 {
		noteDisplay[i], noteDisplay[j] = noteDisplay[j], noteDisplay[i]
	}
	var pendingNames []string
	if task.FromBotID == nil {
		pendingNames = e.pendingBoardDownstreamNames(project.ID, task.ID, recipient.ID, threadOwners, threadProjects)
	}
	attrs := []envelope.Attr{
		envelope.AttrString("root", project.ID),
		envelope.AttrString("path", e.store.BoardFilePath(project.ID)),
	}
	if len(pendingNames) > 0 {
		attrs = append(attrs, envelope.AttrString(boardAttrPending, strings.Join(pendingNames, ", ")))
	}
	// 预留外层 <board> 标签开销，保证整个片段不超过 maxBoardEnvelopeRunes
	wrapperOverhead := utf8.RuneCountInString(envelope.FormatElement(boardEnvelopeTag, attrs, "x")) - 1
	bodyBudget := maxBoardEnvelopeRunes - wrapperOverhead - 2
	if bodyBudget < 0 {
		bodyBudget = 0
	}
	body := fitProjectSnapshotBody(header, topicDisplay, topicOverflow, noteDisplay, bodyBudget)
	return envelope.FormatElement(boardEnvelopeTag, attrs, escapeBoardClosingTags(body))
}

// fitProjectSnapshotBody 按总字符预算拼装首轮态势快照正文：开放话题优先，其后从最新开始保留协作要点。
func fitProjectSnapshotBody(header string, topicLines []string, topicOverflow int, noteLines []string, budget int) string {
	lines := []string{header}
	used := utf8.RuneCountInString(header)
	omittedTopics := 0
	for i, line := range topicLines {
		cost := utf8.RuneCountInString(line) + 1
		if used+cost > budget {
			omittedTopics = len(topicLines) - i
			break
		}
		lines = append(lines, line)
		used += cost
	}
	overflow := topicOverflow + omittedTopics
	if overflow > 0 {
		overflowLine := fmt.Sprintf(projectBoardFirstRoundOverflowFmt, overflow)
		if cost := utf8.RuneCountInString(overflowLine) + 1; used+cost <= budget {
			lines = append(lines, overflowLine)
			used += cost
		}
	}
	if len(noteLines) > 0 {
		headerCost := utf8.RuneCountInString(projectBoardFirstRoundNotesHeader) + 1
		if used+headerCost < budget {
			remaining := budget - used - headerCost
			kept := make([]string, 0, len(noteLines))
			for i := len(noteLines) - 1; i >= 0; i-- {
				cost := utf8.RuneCountInString(noteLines[i]) + 1
				if cost > remaining {
					break
				}
				kept = append(kept, noteLines[i])
				remaining -= cost
			}
			if len(kept) > 0 {
				lines = append(lines, projectBoardFirstRoundNotesHeader)
				for i := len(kept) - 1; i >= 0; i-- {
					lines = append(lines, kept[i])
				}
			}
		}
	}
	return strings.Join(lines, "\n")
}
