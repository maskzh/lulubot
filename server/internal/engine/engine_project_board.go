package engine

import (
	"context"
	"fmt"
	"maps"
	"slices"
	"strings"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

const (
	// projectBoardSnapUnreadLimit board_snapshot 单次展示未读条目上限。
	projectBoardSnapUnreadLimit = 20
	// projectBoardCardSummaryWidth 卡片标题摘要最大字符数。
	projectBoardCardSummaryWidth = 60
	// projectBoardSystemSenderName 项目看板系统事件发送者名称。
	projectBoardSystemSenderName = "系统"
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

func (b *engineMCPBackend) BoardPost(_ context.Context, caller mcp.Caller, text string, card *protocol.BoardCard) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	body := strings.TrimSpace(text)
	if body == "" && card == nil {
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
		if card != nil {
			entry.Kind, entry.Card = store.BoardEntryKindCard, card
		}
		res, _, err := b.eng.appendBoardEntryLocked(project.ID, entry)
		if err != nil {
			actionErr = mcp.ToolError{Message: err.Error()}
			return
		}
		// 卡片绑定话题且带标题时，复用卡片标题升级该话题的自动标题。
		if res.Card != nil && strings.TrimSpace(res.Card.ThreadID) != "" && strings.TrimSpace(res.Card.Title) != "" {
			b.eng.upgradeAutoThreadTitleLocked(res.Card.ThreadID, res.Card.Title, autoTitleCardMaxRunes)
		}
		result = "已写入项目看板。"
		if card != nil && res.Card != nil {
			result = fmt.Sprintf("已更新卡片 %s（rev %d，%s）", res.Card.ID, res.Card.Rev, res.Card.Status)
		}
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
		ids := slices.Sorted(maps.Keys(state.Cards))
		lines := make([]string, 0, len(ids))
		for _, id := range ids {
			card := state.Cards[id]
			if (isLead && card.Status == protocol.BoardCardDone) || (!isLead && card.OwnerBotID != caller.Bot.ID) {
				continue
			}
			line := fmt.Sprintf("- %s [%s] %s（负责人：%s）", card.ID, card.Status, card.Title, b.eng.botNameByID(card.OwnerBotID))
			if result := strings.TrimSpace(card.Result); result != "" {
				line += "：" + truncateRunes(result, projectBoardCardSummaryWidth)
			}
			lines = append(lines, line)
		}
		lastRead, maxSeq := state.ReadSeqByThread[th.ID], state.ReadSeqByThread[th.ID]
		var unread []string
		for _, entry := range entries {
			maxSeq = max(maxSeq, entry.Seq)
			if entry.Seq <= lastRead || entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake || entry.FromBotID == caller.Bot.ID {
				continue
			}
			if !isLead && entry.TargetBotID != caller.Bot.ID && (entry.Card == nil || entry.Card.OwnerBotID != caller.Bot.ID) &&
				entry.Kind != store.BoardEntryKindSystem && entry.Kind != store.BoardEntryKindRoot {
				continue
			}
			if len(unread) >= projectBoardSnapUnreadLimit {
				unread = unread[1:]
			}
			fromName := entry.FromName
			if fromName == "" {
				fromName = projectBoardSystemSenderName
			}
			unread = append(unread, fmt.Sprintf("#%d [%s] %s：%s", entry.Seq, entry.Kind, fromName, truncateRunes(entry.Text, maxBoardEntryRunes)))
		}
		var parts []string
		if len(lines) > 0 {
			parts = append(parts, "卡片：\n"+strings.Join(lines, "\n"))
		}
		if len(unread) > 0 {
			parts = append(parts, "未读：\n"+strings.Join(unread, "\n"))
		}
		result = strings.Join(parts, "\n")
		if result == "" {
			result = "看板暂无内容。"
		}
		b.eng.markProjectBoardReadLocked(th.ID, maxSeq, caller.Bot)
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	return result, actionErr
}
