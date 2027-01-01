package engine

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 项目看板快照与状态展示常量。
const (
	// projectBoardSnapUnreadLimit board_snapshot 单次展示未读条目上限。
	projectBoardSnapUnreadLimit = 20
	// projectBoardThreadLimit board_snapshot 单次展示开放会话行数上限。
	projectBoardThreadLimit = 30
	// projectBoardReplySummaryWidth 派单会话最近回复摘要最大字符数。
	projectBoardReplySummaryWidth = 60
	// projectBoardSystemSenderName 项目看板系统事件发送者名称。
	projectBoardSystemSenderName = "系统"
	// projectBoardStateBlockedLabel 等用户确认会话状态标签。
	projectBoardStateBlockedLabel = "等用户确认"
	// projectBoardStateWorkingLabel 工作中会话状态标签。
	projectBoardStateWorkingLabel = "工作中"
	// projectBoardStateIdleLabel 空闲会话状态标签。
	projectBoardStateIdleLabel = "空闲"
	// projectBoardEndedThreadLimit 态势快照最多展示的最近已结束会话条数。
	projectBoardEndedThreadLimit = 3
	// projectBoardSnapshotEndedHeader 态势快照「最近已结束」分节标题。
	projectBoardSnapshotEndedHeader = "最近已结束："
	// projectBoardEndedDoneLabel 已结束会话最后一个任务已完成时的结果标签。
	projectBoardEndedDoneLabel = "已完成"
	// projectBoardEndedAbortedLabel 已结束会话最后一个任务被取消（关闭时仍有未做完的活）时的结果标签。
	projectBoardEndedAbortedLabel = "已中止"
	// projectBoardEndedFailedLabel 已结束会话最后一个任务失败时的结果标签。
	projectBoardEndedFailedLabel = "失败"
	// projectBoardEndedClosedLabel 已结束会话没有任务可判断结果时的标签。
	projectBoardEndedClosedLabel = "已关闭"
	// projectBoardSnapshotThreadLimit 冷启动态势快照最多展示的开放会话条数。
	projectBoardSnapshotThreadLimit = 15
	// projectBoardSnapshotNoteLimit 冷启动态势快照最多展示的最近协作要点条数。
	projectBoardSnapshotNoteLimit = 5
	// projectBoardSnapshotNoteRunes 冷启动态势快照单条协作要点截断的字符上限。
	projectBoardSnapshotNoteRunes = 200
	// projectBoardSnapshotLineRunes 冷启动态势快照单条开放会话行截断的字符上限。
	projectBoardSnapshotLineRunes = 240
	// projectBoardSnapshotHeaderFmt 冷启动态势快照开放会话标题格式。
	projectBoardSnapshotHeaderFmt = "项目态势快照（开放会话 %d）："
	// projectBoardSnapshotNotesHeader 冷启动态势快照协作要点分节标题。
	projectBoardSnapshotNotesHeader = "最近协作要点："
	// projectBoardSnapshotOverflowFmt 冷启动态势快照开放会话超出上限时的省略提示格式。
	projectBoardSnapshotOverflowFmt = "另有 %d 条开放会话（可用 board_snapshot 查看全部）"
	// projectBoardToolOverflowFmt board_snapshot 工具开放会话超出上限时的省略提示格式。
	projectBoardToolOverflowFmt = "另有 %d 条"
	// projectBoardSnapshotPendingRunes 态势快照 pending 属性展示的最大字符数。
	projectBoardSnapshotPendingRunes = 120
	// boardSnapshotTag 项目态势快照外层 XML 标签名。
	boardSnapshotTag = "board_snapshot"
)

// threadBoardState 看板派生的会话状态档位（数值越小排序越靠前）。
type threadBoardState int

const (
	// threadBoardStateBlocked 等用户确认（排序最前）。
	threadBoardStateBlocked threadBoardState = iota
	// threadBoardStateWorking 工作中（working / running 或有排队任务）。
	threadBoardStateWorking
	// threadBoardStateIdle 空闲。
	threadBoardStateIdle
)

// endedThreadOutcomeLocked 按会话最后一个任务的状态派生结束结果标签（关闭会取消未做完的任务，故已取消即中止）。
// 已关闭会话的任务不在内存窗口里，只对最多 projectBoardEndedThreadLimit 条展示行回查存储。
func (e *Engine) endedThreadOutcomeLocked(threadID string) string {
	records, err := e.store.LoadThreadTasksWithSeq(threadID)
	if err != nil || len(records) == 0 {
		return projectBoardEndedClosedLabel
	}
	// 记录按创建时间倒序，首条即最后一个任务
	switch records[0].Task.Status {
	case protocol.TaskStatusCompleted:
		return projectBoardEndedDoneLabel
	case protocol.TaskStatusCancelled:
		return projectBoardEndedAbortedLabel
	case protocol.TaskStatusFailed:
		return projectBoardEndedFailedLabel
	default:
		return projectBoardEndedClosedLabel
	}
}

// projectEndedThreadLinesLocked 派生指定观察者可见的最近已结束会话行（与开放会话同一可见性：Lead 看全部，成员只看自己的；不含主会话与定时任务会话）。
func (e *Engine) projectEndedThreadLinesLocked(project protocol.Project, viewerBotID string, now time.Time) []string {
	isLead := viewerBotID == project.LeadBotID
	ended := make([]protocol.Thread, 0)
	for _, th := range e.threads {
		if ptrValue(th.ProjectID) != project.ID || th.IsOpen() || th.Kind == protocol.ThreadKindDefault || th.Kind == protocol.ThreadKindSchedule {
			continue
		}
		if isLead || th.BotID == viewerBotID {
			ended = append(ended, th)
		}
	}
	sort.SliceStable(ended, func(i, j int) bool {
		if !ended[i].UpdatedAt.Equal(ended[j].UpdatedAt) {
			return ended[i].UpdatedAt.After(ended[j].UpdatedAt.Time)
		}
		return ended[i].ID < ended[j].ID
	})
	if len(ended) > projectBoardEndedThreadLimit {
		ended = ended[:projectBoardEndedThreadLimit]
	}
	lines := make([]string, 0, len(ended))
	for _, th := range ended {
		lines = append(lines, fmt.Sprintf("- [%s] %s｜%s｜%s｜%s",
			e.endedThreadOutcomeLocked(th.ID), th.Title, e.botNameByID(th.BotID), th.ID, formatBoardRelativeTime(now, th.UpdatedAt.Time)))
	}
	return lines
}

func (e *Engine) projectBoardCallerLocked(caller mcp.Caller) (protocol.Thread, protocol.Project, error) {
	th, _, ok := e.findThreadLocked(caller.ThreadID)
	if !ok {
		return protocol.Thread{}, protocol.Project{}, mcp.ToolError{Message: "会话不存在"}
	}
	project, ok := e.projectOfThreadLocked(th)
	if !ok {
		return th, protocol.Project{}, mcp.ToolError{Message: "当前会话不属于任何项目，无法读写项目看板"}
	}
	callerBot, ok := e.findBotLocked(caller.Bot.ID)
	if !ok || !isBotProjectMember(project, callerBot) {
		return th, project, mcp.ToolError{Message: fmt.Sprintf("「%s」不是项目「%s」成员", caller.Bot.Name, project.Name)}
	}
	return th, project, nil
}

// projectBoardThreadItem 项目看板派生的轻量排序项（排序截取后才补齐名称与回复摘要）。
type projectBoardThreadItem struct {
	// thread 会话快照（排序与展示用）。
	thread protocol.Thread
	// state 会话在看板中的三档状态。
	state threadBoardState
}

// projectBoardThreadLine 项目看板派生出的单条开放会话摘要。
type projectBoardThreadLine struct {
	// thread 会话快照（排序与展示用）。
	thread protocol.Thread
	// state 会话在看板中的三档状态。
	state threadBoardState
	// line 展示给 Agent 的完整会话行。
	line string
}

// projectOpenThreadLinesLocked 从运行时会话派生指定观察者可见的项目开放会话行（已排序、按上限截取）。
// 先收集轻量项排序截取，再查 Bot 名称与最新回复，避免在全量会话上逐个回查任务。
// 遵循 ADR 不变量 5：Lead 看本项目全部非系统开放会话，成员只看自己的会话；用户会话只露标题与状态。
func (e *Engine) projectOpenThreadLinesLocked(project protocol.Project, viewerBotID string, now time.Time, limit int) ([]projectBoardThreadLine, int) {
	isLead := viewerBotID == project.LeadBotID
	// 单次扫描任务构建有待处理任务的会话集合，避免逐会话全扫任务
	pendingThreads := make(map[string]struct{})
	for i := range e.tasks {
		tk := e.tasks[i]
		if tk.ThreadID != "" && protocol.IsPendingTaskStatus(tk.Status) {
			pendingThreads[tk.ThreadID] = struct{}{}
		}
	}
	items := make([]projectBoardThreadItem, 0)
	for i := range e.threads {
		cur := e.threads[i]
		if ptrValue(cur.ProjectID) != project.ID || !cur.IsOpen() || cur.IsSystemBackground() {
			continue
		}
		if !isLead && cur.BotID != viewerBotID {
			continue
		}
		_, hasPending := pendingThreads[cur.ID]
		items = append(items, projectBoardThreadItem{thread: cloneThread(cur), state: e.threadBoardStateWithPendingLocked(cur, hasPending)})
	}
	total := len(items)
	sort.SliceStable(items, func(i, j int) bool {
		if items[i].state != items[j].state {
			return items[i].state < items[j].state
		}
		if !items[i].thread.LastActiveAt.Equal(items[j].thread.LastActiveAt) {
			return items[i].thread.LastActiveAt.After(items[j].thread.LastActiveAt.Time)
		}
		return items[i].thread.ID < items[j].thread.ID
	})
	if limit > 0 && len(items) > limit {
		items = items[:limit]
	}
	// 仅对截取后的派单会话一次性扫描任务，构建最近回复摘要映射
	dispatchThreads := make(map[string]struct{})
	for _, item := range items {
		if item.thread.Kind == protocol.ThreadKindDispatch {
			dispatchThreads[item.thread.ID] = struct{}{}
		}
	}
	latestReplies := make(map[string]string, len(dispatchThreads))
	if len(dispatchThreads) > 0 {
		bestCreated := make(map[string]time.Time, len(dispatchThreads))
		bestReply := make(map[string]time.Time, len(dispatchThreads))
		for i := range e.tasks {
			tk := e.tasks[i]
			// 派单摘要只取有实际跨 Bot 回传目标的任务回复，过滤用户在派单会话内直接发问产生的回复
			if tk.FromBotID == nil || strings.TrimSpace(*tk.FromBotID) == "" {
				continue
			}
			if tk.Reply == nil {
				continue
			}
			if _, wanted := dispatchThreads[tk.ThreadID]; !wanted {
				continue
			}
			text := strings.TrimSpace(tk.Reply.Text)
			if text == "" {
				continue
			}
			replyAt := tk.Reply.CreatedAt.Time
			prevCreated, seen := bestCreated[tk.ThreadID]
			if !seen || tk.CreatedAt.Time.After(prevCreated) ||
				(tk.CreatedAt.Time.Equal(prevCreated) && replyAt.After(bestReply[tk.ThreadID])) {
				bestCreated[tk.ThreadID] = tk.CreatedAt.Time
				bestReply[tk.ThreadID] = replyAt
				latestReplies[tk.ThreadID] = text
			}
		}
	}
	names := make(map[string]string, len(e.bots))
	for _, b := range e.bots {
		if b.Name != "" {
			names[b.ID] = b.Name
		}
	}
	nameByID := func(id string) string {
		if name, ok := names[id]; ok {
			return name
		}
		return e.botNameByID(id)
	}
	lines := make([]projectBoardThreadLine, 0, len(items))
	for _, item := range items {
		cur := item.thread
		memberName := nameByID(cur.BotID)
		who := memberName
		if cur.Kind == protocol.ThreadKindDispatch {
			dispatcherID := strings.TrimSpace(ptrValue(cur.DispatchedByBotID))
			if dispatcherID != "" && dispatcherID != cur.BotID {
				who = nameByID(dispatcherID) + " → " + memberName
			}
		}
		line := fmt.Sprintf("- [%s] %s｜%s｜%s｜%s",
			threadBoardStateLabel(item.state), cur.Title, who, cur.ID, formatBoardRelativeTime(now, cur.LastActiveAt.Time))
		if cur.Kind == protocol.ThreadKindDispatch {
			if reply := latestReplies[cur.ID]; reply != "" {
				line += "｜最近回复：" + truncateRunesToBudget(reply, projectBoardReplySummaryWidth)
			}
		}
		lines = append(lines, projectBoardThreadLine{thread: cur, state: item.state, line: line})
	}
	return lines, total
}

// threadBoardStateLocked 从运行时状态与排队任务派生会话在看板中的三档状态。
func (e *Engine) threadBoardStateLocked(th protocol.Thread) threadBoardState {
	return e.threadBoardStateWithPendingLocked(th, e.hasPendingThreadTaskLocked(th.ID))
}

// threadBoardStateWithPendingLocked 按已预计算的待处理任务标记派生会话看板状态。
func (e *Engine) threadBoardStateWithPendingLocked(th protocol.Thread, hasPending bool) threadBoardState {
	st, hasStatus := e.threadStatuses[th.ID]
	if hasStatus && st.State == protocol.BotStateBlocked {
		return threadBoardStateBlocked
	}
	if (hasStatus && (st.State == protocol.BotStateWorking || st.State == protocol.BotStateRunning)) || hasPending {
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

		items, totalThreads := b.eng.projectOpenThreadLinesLocked(project, caller.Bot.ID, now, projectBoardThreadLimit)
		header := fmt.Sprintf("项目：%s（%s）\n开放会话（%d）：", project.Name, project.ID, totalThreads)
		threadSection := renderProjectSnapshotBody(header, items, nil, totalThreads, projectSnapshotRenderConfig{
			ThreadLimit: projectBoardThreadLimit,
			MaxRunes:    maxBoardEnvelopeRunes,
			OverflowFmt: projectBoardToolOverflowFmt,
			EndedLines:  b.eng.projectEndedThreadLinesLocked(project, caller.Bot.ID, now),
		})

		lastRead, maxSeq := state.ReadSeqByThread[th.ID], state.ReadSeqByThread[th.ID]
		var unread []string
		for _, entry := range entries {
			maxSeq = max(maxSeq, entry.Seq)
			if entry.Seq <= lastRead || entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake || entry.FromBotID == caller.Bot.ID {
				continue
			}
			// 项目看板条目统一走可见性判定：历史遗留 root 与面向用户 reply 对所有成员和 Lead 屏蔽
			if !store.IsProjectBoardEntryVisible(entry) {
				continue
			}
			if !isLead && entry.TargetBotID != caller.Bot.ID && entry.Kind != store.BoardEntryKindSystem {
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
		sections := []string{threadSection}
		if len(unread) > 0 {
			sections = append(sections, "未读：\n"+strings.Join(unread, "\n"))
		}
		result = strings.Join(sections, "\n")
		_ = b.eng.store.MarkBoardRead(project.ID, th.ID, maxSeq)
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	return result, actionErr
}

// projectSnapshotRenderConfig 公共项目态势快照渲染配置（会话条数、要点条数与字符预算）。
type projectSnapshotRenderConfig struct {
	// ThreadLimit 最多展示的开放会话行数（<=0 不限制）。
	ThreadLimit int
	// NoteLimit 最多展示的最近协作要点条数（<=0 不展示）。
	NoteLimit int
	// NoteRunes 单条协作要点最大字符数（<=0 不单独截断）。
	NoteRunes int
	// LineRunes 单条会话行最大字符数（<=0 不单独截断）。
	LineRunes int
	// MaxRunes 正文总字符预算（<=0 不限制）。
	MaxRunes int
	// EscapeClosing 是否转义闭合标签并按转义后的真实长度裁剪（XML 注入场景）。
	EscapeClosing bool
	// OverflowFmt 会话超出展示上限时的省略提示格式（%d 为数量）。
	OverflowFmt string
	// EndedLines 最近已结束会话行（已带结果标签），排在协作要点之后（预算不足时最先被省略），首行放不下则整段省略。
	EndedLines []string
}

// renderProjectSnapshotBody 公共态势渲染：按配置拼装标题、开放会话与最近协作要点，严格控制字符预算。
func renderProjectSnapshotBody(header string, threads []projectBoardThreadLine, notes []string, totalThreads int, cfg projectSnapshotRenderConfig) string {
	formatLine := func(text string, limit int) string {
		trimmed := strings.TrimSpace(text)
		if limit > 0 {
			if cfg.EscapeClosing {
				return truncateEscapedBoardRunes(trimmed, limit)
			}
			return truncateRunesToBudget(trimmed, limit)
		}
		if cfg.EscapeClosing {
			return escapeBoardClosingTags(trimmed)
		}
		return trimmed
	}
	header = formatLine(header, 0)
	shownLimit := len(threads)
	if cfg.ThreadLimit > 0 && shownLimit > cfg.ThreadLimit {
		shownLimit = cfg.ThreadLimit
	}
	preparedThreads := make([]string, 0, shownLimit)
	for i := 0; i < shownLimit; i++ {
		preparedThreads = append(preparedThreads, formatLine(threads[i].line, cfg.LineRunes))
	}
	preparedNotes := make([]string, 0)
	if cfg.NoteLimit > 0 && len(notes) > 0 {
		start := len(notes) - cfg.NoteLimit
		if start < 0 {
			start = 0
		}
		for _, note := range notes[start:] {
			preparedNotes = append(preparedNotes, formatLine(note, cfg.NoteRunes))
		}
	}

	lines := make([]string, 0, 1+len(preparedThreads)+1+len(preparedNotes))
	used := 0
	if header != "" {
		lines = append(lines, header)
		used = utf8.RuneCountInString(header)
	}
	lineCost := func(line string) int {
		cost := utf8.RuneCountInString(line)
		if len(lines) > 0 {
			cost++
		}
		return cost
	}
	omittedThreads := 0
	for i, line := range preparedThreads {
		cost := lineCost(line)
		if cfg.MaxRunes > 0 && used+cost > cfg.MaxRunes {
			omittedThreads = len(preparedThreads) - i
			break
		}
		lines = append(lines, line)
		used += cost
	}
	overflow := totalThreads - shownLimit + omittedThreads
	if overflow < 0 {
		overflow = 0
	}
	if overflow > 0 && cfg.OverflowFmt != "" {
		overflowLine := formatLine(fmt.Sprintf(cfg.OverflowFmt, overflow), cfg.LineRunes)
		cost := lineCost(overflowLine)
		if cfg.MaxRunes <= 0 || used+cost <= cfg.MaxRunes {
			lines = append(lines, overflowLine)
			used += cost
		}
	}
	if len(preparedNotes) > 0 {
		notesHeader := formatLine(projectBoardSnapshotNotesHeader, 0)
		headerCost := lineCost(notesHeader)
		if cfg.MaxRunes <= 0 || used+headerCost <= cfg.MaxRunes {
			remaining := 0
			if cfg.MaxRunes > 0 {
				remaining = cfg.MaxRunes - used - headerCost
			}
			kept := make([]string, 0, len(preparedNotes))
			for i := len(preparedNotes) - 1; i >= 0; i-- {
				cost := 1 + utf8.RuneCountInString(preparedNotes[i])
				if cfg.MaxRunes > 0 && cost > remaining {
					break
				}
				remaining -= cost
				kept = append(kept, preparedNotes[i])
			}
			if len(kept) > 0 {
				lines = append(lines, notesHeader)
				used += headerCost
				for i := len(kept) - 1; i >= 0; i-- {
					lines = append(lines, kept[i])
					used += 1 + utf8.RuneCountInString(kept[i])
				}
			}
		}
	}
	if len(cfg.EndedLines) > 0 {
		endedHeader := formatLine(projectBoardSnapshotEndedHeader, 0)
		headerCost := lineCost(endedHeader)
		firstLine := formatLine(cfg.EndedLines[0], cfg.LineRunes)
		// 标题与首行必须一起放得下才输出，避免只剩光秃秃的标题
		if cfg.MaxRunes <= 0 || used+headerCost+1+utf8.RuneCountInString(firstLine) <= cfg.MaxRunes {
			lines = append(lines, endedHeader)
			used += headerCost
			for _, raw := range cfg.EndedLines {
				line := formatLine(raw, cfg.LineRunes)
				cost := lineCost(line)
				if cfg.MaxRunes > 0 && used+cost > cfg.MaxRunes {
					break
				}
				lines = append(lines, line)
				used += cost
			}
		}
	}
	body := strings.Join(lines, "\n")
	// 兜底保证正文严格不超过预算（防止单行标题本身超长）
	if cfg.MaxRunes > 0 && utf8.RuneCountInString(body) > cfg.MaxRunes {
		body = string([]rune(body)[:cfg.MaxRunes])
	}
	return body
}

// truncateEscapedBoardRunes 按转义闭合标签后的真实 rune 长度截断文本（含省略后缀），保证结果不超过 limit。
func truncateEscapedBoardRunes(text string, limit int) string {
	trimmed := strings.TrimSpace(text)
	escaped := escapeBoardClosingTags(trimmed)
	if limit <= 0 || utf8.RuneCountInString(escaped) <= limit {
		return escaped
	}
	suffixRunes := []rune(boardTruncateSuffix)
	if len(suffixRunes) >= limit {
		return string(suffixRunes[:limit])
	}
	target := limit - len(suffixRunes)
	raw := []rune(trimmed)
	lo, hi := 0, len(raw)
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if utf8.RuneCountInString(escapeBoardClosingTags(string(raw[:mid]))) <= target {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return escapeBoardClosingTags(string(raw[:lo])) + boardTruncateSuffix
}

// projectBoardSnapshotSection 在项目会话冷启动投递时生成精简项目态势快照的 <board_snapshot> 片段。
func (e *Engine) projectBoardSnapshotSection(project protocol.Project, recipient protocol.Bot, task protocol.DispatchTask, entries []store.BoardEntry, threadOwners, threadProjects map[string]string) string {
	var section string
	if !e.doSync(func() {
		section = e.projectBoardSnapshotSectionLocked(project, recipient, task, entries, threadOwners, threadProjects, e.clock().UTC())
	}) {
		return ""
	}
	return section
}

// projectBoardSnapshotSectionLocked 在引擎主循环内派生冷启动项目态势快照并严格控制总字符预算（调用方持锁）。
func (e *Engine) projectBoardSnapshotSectionLocked(project protocol.Project, recipient protocol.Bot, task protocol.DispatchTask, entries []store.BoardEntry, threadOwners, threadProjects map[string]string, now time.Time) string {
	threadLines, totalThreads := e.projectOpenThreadLinesLocked(project, recipient.ID, now, projectBoardSnapshotThreadLimit)
	// 最近显式 board_post 写入的 note 要点，从最新向前取至上限
	noteDisplay := make([]string, 0, projectBoardSnapshotNoteLimit)
	for i := len(entries) - 1; i >= 0 && len(noteDisplay) < projectBoardSnapshotNoteLimit; i-- {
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
		noteDisplay = append(noteDisplay, fmt.Sprintf("- [note] %s：%s", fromName, text))
	}
	for i, j := 0, len(noteDisplay)-1; i < j; i, j = i+1, j-1 {
		noteDisplay[i], noteDisplay[j] = noteDisplay[j], noteDisplay[i]
	}
	var pendingNames []string
	if task.FromBotID == nil {
		pendingNames = e.pendingBoardDownstreamNames(project.ID, task, recipient.ID)
	}
	attrs := []envelope.Attr{
		envelope.AttrString("root", project.ID),
		envelope.AttrString("path", e.store.BoardFilePath(project.ID)),
	}
	if len(pendingNames) > 0 {
		if pending := truncateRunesToBudget(strings.Join(pendingNames, ", "), projectBoardSnapshotPendingRunes); pending != "" {
			attrs = append(attrs, envelope.AttrString(boardAttrPending, pending))
		}
	}
	// 按包含 pending 的真实外层标签开销计算正文预算，保证整个片段严格不超过 maxBoardEnvelopeRunes
	wrapperOverhead := utf8.RuneCountInString(envelope.FormatElement(boardSnapshotTag, attrs, "x")) - 1
	bodyBudget := maxBoardEnvelopeRunes - wrapperOverhead
	if bodyBudget < 0 {
		bodyBudget = 0
	}
	header := fmt.Sprintf(projectBoardSnapshotHeaderFmt, totalThreads)
	body := renderProjectSnapshotBody(header, threadLines, noteDisplay, totalThreads, projectSnapshotRenderConfig{
		ThreadLimit:   projectBoardSnapshotThreadLimit,
		NoteLimit:     projectBoardSnapshotNoteLimit,
		NoteRunes:     projectBoardSnapshotNoteRunes,
		LineRunes:     projectBoardSnapshotLineRunes,
		MaxRunes:      bodyBudget,
		EscapeClosing: true,
		OverflowFmt:   projectBoardSnapshotOverflowFmt,
		EndedLines:    e.projectEndedThreadLinesLocked(project, recipient.ID, now),
	})
	return envelope.FormatElement(boardSnapshotTag, attrs, body)
}
