package engine

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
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

		type topicItem struct {
			thread protocol.Thread
			state  threadBoardState
			line   string
		}
		items := make([]topicItem, 0)
		for _, cur := range b.eng.threads {
			if ptrValue(cur.ProjectID) != project.ID || !cur.IsOpen() || cur.IsSystemBackground() {
				continue
			}
			if !isLead && cur.BotID != caller.Bot.ID {
				continue
			}
			memberName := b.eng.botNameByID(cur.BotID)
			who := memberName
			if cur.Kind == protocol.ThreadKindDispatch {
				dispatcherID := strings.TrimSpace(ptrValue(cur.DispatchedByBotID))
				if dispatcherID != "" && dispatcherID != cur.BotID {
					who = b.eng.botNameByID(dispatcherID) + " → " + memberName
				}
			}
			line := fmt.Sprintf("- [%s] %s｜%s｜%s｜%s",
				threadBoardStateLabel(b.eng.threadBoardStateLocked(cur)), cur.Title, who, cur.ID, formatBoardRelativeTime(now, cur.LastActiveAt.Time))
			if cur.Kind == protocol.ThreadKindDispatch {
				if reply := b.eng.latestThreadReplyTextLocked(cur.ID); reply != "" {
					line += "｜最近回复：" + truncateRunesToBudget(reply, projectBoardReplySummaryWidth)
				}
			}
			items = append(items, topicItem{thread: cloneThread(cur), state: b.eng.threadBoardStateLocked(cur), line: line})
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
