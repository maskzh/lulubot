package engine

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 项目看板校验与提示文案常量。
const (
	// projectBoardSnapUnreadLimit board_snapshot 单次展示未读条目上限。
	projectBoardSnapUnreadLimit = 20
	// projectBoardCardSummaryWidth 卡片标题摘要最大字符数。
	projectBoardCardSummaryWidth = 60
	// projectBoardSystemSenderName 项目看板系统事件发送者名称。
	projectBoardSystemSenderName = "系统"
)

// newTurnID 生成用户一次发言对应的回合 ID（u-YYYYMMDD-HHMMSS-xxxx）。
func newTurnID(now time.Time) string {
	hexID := strings.ReplaceAll(util.NewUUID(), "-", "")
	return fmt.Sprintf("u-%s-%s", now.Local().Format(taskIDTimeLayout), hexID[:4])
}

func isBoardUserActor(actor *protocol.BoardActor) bool {
	return actor != nil && (actor.BotID == protocol.BoardUserActorID || actor.BotID == "")
}

func (e *Engine) boardActorForBotLocked(botID, threadID string) *protocol.BoardActor {
	if botID == "" {
		return nil
	}
	return &protocol.BoardActor{BotID: botID, ThreadID: threadID, Name: e.botNameByID(botID)}
}

func (e *Engine) currentTurnIDForThreadLocked(threadID string) string {
	for _, tk := range e.tasks {
		if tk.ThreadID != threadID || tk.TurnID == "" {
			continue
		}
		if protocol.IsPendingTaskStatus(tk.Status) {
			return tk.TurnID
		}
	}
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && tk.TurnID != "" {
			return tk.TurnID
		}
	}
	return newTurnID(e.clock().UTC())
}

// appendProjectBoardRawLocked 直接追加项目看板日志并广播最新看板摘要。
func (e *Engine) appendProjectBoardRawLocked(project protocol.Project, entry protocol.BoardEntry) (protocol.BoardEntry, bool, error) {
	if project.Status != protocol.ProjectStatusActive {
		return protocol.BoardEntry{}, false, fmt.Errorf("项目「%s」已归档或正在归档，看板已冻结", project.Name)
	}
	res, inserted, err := e.store.AppendProjectBoardEntry(project.ID, entry)
	if err != nil {
		return protocol.BoardEntry{}, false, err
	}
	if inserted && !project.Implicit {
		// 看板写入可能来自 MCP 回调协程，广播统一回到单写者主循环，避免并发读取引擎内存状态
		e.doAsync(func() {
			e.broadcastProjectsLocked()
		})
	}
	return res, inserted, nil
}

// appendProjectCardRejectNoteLocked 将被拒绝的卡片更新以 note 形式保留历史。
func (e *Engine) appendProjectCardRejectNoteLocked(project protocol.Project, entry protocol.BoardEntry, reason string) {
	text := strings.TrimSpace(entry.Text)
	if text == "" && entry.Card != nil {
		text = strings.TrimSpace(entry.Card.Title) + " " + strings.TrimSpace(entry.Card.Result)
	}
	noteText := fmt.Sprintf("卡片更新被拒绝（%s）：%s", reason, text)
	if entry.Card != nil {
		noteText = fmt.Sprintf("卡片 %s（rev %d）更新被拒绝（%s）：%s", entry.Card.ID, entry.Card.Rev, reason, text)
	}
	note := protocol.BoardEntry{
		Kind:         protocol.BoardEntryKindNote,
		TurnID:       entry.TurnID,
		From:         entry.From,
		To:           entry.To,
		TaskID:       entry.TaskID,
		ParentTaskID: entry.ParentTaskID,
		Text:         noteText,
		Card:         entry.Card,
		Depth:        entry.Depth,
	}
	if entry.DedupKey != "" {
		note.DedupKey = entry.DedupKey + ":rejected"
	}
	_, _, _ = e.appendProjectBoardRawLocked(project, note)
}

// appendProjectBoardEventLocked 写前校验并追加项目看板事件：卡片新卡仅 lead/用户可建，
// 更新校验 rev == 当前 rev+1 且写者为当前负责人 / lead / 用户，旧负责人迟到更新降为 note 保留历史。
func (e *Engine) appendProjectBoardEventLocked(project protocol.Project, entry protocol.BoardEntry) (protocol.BoardEntry, error) {
	if entry.Kind != protocol.BoardEntryKindCard || entry.Card == nil {
		res, _, err := e.appendProjectBoardRawLocked(project, entry)
		return res, err
	}
	card := *entry.Card
	card.ID = strings.TrimSpace(card.ID)
	card.Title = strings.TrimSpace(card.Title)
	card.Status = strings.TrimSpace(card.Status)
	card.OwnerBotID = strings.TrimSpace(card.OwnerBotID)
	card.ThreadID = strings.TrimSpace(card.ThreadID)
	if card.ID == "" {
		return protocol.BoardEntry{}, fmt.Errorf("卡片缺少 id")
	}
	entry.Card = &card
	isUser := isBoardUserActor(entry.From)
	isLead := entry.From != nil && entry.From.BotID == project.LeadBotID
	state := e.storeProjectBoardState(project.ID)
	existing, exists := state.Cards[card.ID]

	if !exists {
		if card.Rev != 0 && card.Rev != 1 {
			reason := fmt.Sprintf("新卡版本号必须为 1（实际 %d）", card.Rev)
			e.appendProjectCardRejectNoteLocked(project, entry, reason)
			return protocol.BoardEntry{}, fmt.Errorf("%s", reason)
		}
		if !isUser && !isLead {
			return protocol.BoardEntry{}, fmt.Errorf("只有项目 lead 或用户可以创建卡片")
		}
		if card.Status == "" {
			card.Status = protocol.BoardCardTodo
		}
		if !protocol.IsValidBoardCardStatus(card.Status) {
			return protocol.BoardEntry{}, fmt.Errorf("卡片状态不合法：%s", card.Status)
		}
		if card.OwnerBotID == "" {
			if isUser {
				card.OwnerBotID = project.LeadBotID
			} else {
				card.OwnerBotID = entry.From.BotID
			}
		}
		if !e.isBotProjectMember(project, card.OwnerBotID) {
			return protocol.BoardEntry{}, fmt.Errorf("卡片负责人不是项目成员：%s", card.OwnerBotID)
		}
		card.Rev = 1
		if card.Artifacts == nil {
			card.Artifacts = []string{}
		}
		entry.Card = &card
		res, _, err := e.appendProjectBoardRawLocked(project, entry)
		return res, err
	}

	if card.Rev != existing.Rev+1 {
		reason := fmt.Sprintf("版本冲突：当前 rev=%d，更新需要 rev=%d（收到 %d）", existing.Rev, existing.Rev+1, card.Rev)
		e.appendProjectCardRejectNoteLocked(project, entry, reason)
		return protocol.BoardEntry{}, fmt.Errorf("%s", reason)
	}
	actorAllowed := isUser || isLead || (entry.From != nil && entry.From.BotID == existing.OwnerBotID)
	if !actorAllowed {
		reason := "只有当前负责人、lead 或用户可以更新卡片"
		if entry.From != nil && entry.From.BotID != "" && entry.From.BotID != existing.OwnerBotID {
			reason = fmt.Sprintf("旧负责人「%s」迟到更新被拒绝（当前负责人已变更为「%s」）", e.botNameByID(entry.From.BotID), e.botNameByID(existing.OwnerBotID))
		}
		e.appendProjectCardRejectNoteLocked(project, entry, reason)
		return protocol.BoardEntry{}, fmt.Errorf("%s，已作为 note 保留历史", reason)
	}
	if !isUser && !isLead && card.OwnerBotID != "" && card.OwnerBotID != existing.OwnerBotID {
		reason := "只有 lead 或用户可以改派卡片负责人"
		e.appendProjectCardRejectNoteLocked(project, entry, reason)
		return protocol.BoardEntry{}, fmt.Errorf("%s", reason)
	}
	updated := existing
	updated.Rev = card.Rev
	if card.Title != "" {
		updated.Title = card.Title
	}
	if card.Status != "" {
		if !protocol.IsValidBoardCardStatus(card.Status) {
			return protocol.BoardEntry{}, fmt.Errorf("卡片状态不合法：%s", card.Status)
		}
		updated.Status = card.Status
	}
	if card.OwnerBotID != "" && card.OwnerBotID != existing.OwnerBotID {
		if !e.isBotProjectMember(project, card.OwnerBotID) {
			return protocol.BoardEntry{}, fmt.Errorf("卡片负责人不是项目成员：%s", card.OwnerBotID)
		}
		updated.OwnerBotID = card.OwnerBotID
	}
	if card.ThreadID != "" {
		updated.ThreadID = card.ThreadID
	}
	if card.Result != "" {
		updated.Result = card.Result
	}
	if card.Artifacts != nil {
		updated.Artifacts = append([]string{}, card.Artifacts...)
	}
	if updated.Artifacts == nil {
		updated.Artifacts = []string{}
	}
	entry.Card = &updated
	res, _, err := e.appendProjectBoardRawLocked(project, entry)
	return res, err
}

// markProjectBoardReadLocked 通过可重放日志推进指定话题已读水位（幂等，seq 不前进则不写）。
func (e *Engine) markProjectBoardReadLocked(project protocol.Project, threadID string, seq int, actor *protocol.BoardActor) {
	if seq <= 0 || strings.TrimSpace(threadID) == "" || project.Status != protocol.ProjectStatusActive {
		return
	}
	state := e.storeProjectBoardState(project.ID)
	if seq <= state.ReadSeqByThread[threadID] {
		return
	}
	readActor := protocol.BoardActor{BotID: protocol.BoardUserActorID, ThreadID: threadID, Name: boardSystemSenderName}
	if actor != nil {
		readActor = *actor
		readActor.ThreadID = threadID
	}
	_, _, _ = e.appendProjectBoardRawLocked(project, protocol.BoardEntry{
		Kind:     protocol.BoardEntryKindRead,
		From:     &readActor,
		Text:     fmt.Sprintf("已读至 #%d", seq),
		ReadSeq:  seq,
		DedupKey: fmt.Sprintf("read:%s:%d", threadID, seq),
	})
}

// formatProjectBoardContextForTask 生成项目看板增量 <board> 注入段并返回最新 seq 供送达后推进水位。
func (e *Engine) formatProjectBoardContextForTask(task protocol.DispatchTask, recipient protocol.Bot, threadID string, project protocol.Project) (string, int) {
	if project.Status != protocol.ProjectStatusActive {
		return "", 0
	}
	entries, err := e.store.LoadProjectBoardEntries(project.ID)
	if err != nil || len(entries) == 0 {
		return "", 0
	}
	state := e.storeProjectBoardState(project.ID)
	lastRead := state.ReadSeqByThread[threadID]
	maxSeq := entries[len(entries)-1].Seq
	unread := make([]protocol.BoardEntry, 0, len(entries))
	for _, entry := range entries {
		if entry.Seq <= lastRead {
			continue
		}
		if entry.From != nil && entry.From.BotID == recipient.ID {
			continue
		}
		if entry.Kind == protocol.BoardEntryKindRead || entry.Kind == protocol.BoardEntryKindWake {
			continue
		}
		unread = append(unread, entry)
	}
	if len(unread) == 0 {
		return "", maxSeq
	}
	shown := unread
	if len(shown) > maxBoardEnvelopeEntries {
		shown = shown[len(shown)-maxBoardEnvelopeEntries:]
	}
	lines := make([]string, 0, len(shown))
	for i := len(shown) - 1; i >= 0; i-- {
		entry := shown[i]
		text, _ := truncateRunesWithFlag(entry.Text, maxBoardEntryRunes)
		attrs := []envelope.Attr{
			envelope.AttrString("seq", strconv.Itoa(entry.Seq)),
			envelope.AttrString("kind", entry.Kind),
		}
		if entry.From != nil && entry.From.Name != "" {
			attrs = append(attrs, envelope.AttrString("from", entry.From.Name))
		}
		lines = append([]string{envelope.FormatElement(boardEntryTag, attrs, escapeBoardClosingTags(text))}, lines...)
	}
	boardAttrs := []envelope.Attr{
		envelope.AttrString("project", project.ID),
		envelope.AttrString("path", e.store.ProjectBoardPath(project.ID)),
		envelope.AttrString(boardAttrFromSeq, strconv.Itoa(shown[0].Seq)),
	}
	return envelope.FormatElement(boardEnvelopeTag, boardAttrs, strings.Join(lines, "\n")), maxSeq
}

// enqueueOrDeliverProjectWakeLocked 项目内自动唤醒：按 (projectId, turnId) 校验深度与预算，
// 先写去重 wake 日志扣次，再创建唤醒任务；超限熔断写 system 条目并通知 lead 一次。
func (e *Engine) enqueueOrDeliverProjectWakeLocked(
	project protocol.Project,
	target protocol.Bot,
	targetThreadID string,
	senderID string,
	fromBotID *string,
	parentTaskID string,
	turnID string,
	relayDepth int,
	prompt string,
) (delivered bool, circuitBroken bool) {
	if project.Status != protocol.ProjectStatusActive {
		return false, false
	}
	if e.isBotArchivedLocked(target) || !e.isBotProjectMember(project, target.ID) {
		return false, false
	}
	if strings.TrimSpace(turnID) == "" {
		turnID = newTurnID(e.clock().UTC())
	}
	state := e.storeProjectBoardState(project.ID)
	if relayDepth > e.maxBoardRelayDepth {
		reason := fmt.Sprintf("协作接力深度已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardRelayDepth, target.Name)
		e.triggerProjectCircuitBreakLocked(project, turnID, senderID, targetThreadID, parentTaskID, relayDepth, reason)
		return false, true
	}
	if state.CircuitBrokenByTurn[turnID] {
		return false, true
	}
	if state.WakeCountByTurn[turnID] >= e.maxBoardWakes {
		reason := fmt.Sprintf("协作自动唤醒次数已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardWakes, target.Name)
		e.triggerProjectCircuitBreakLocked(project, turnID, senderID, targetThreadID, parentTaskID, relayDepth, reason)
		return false, true
	}
	resolvedThreadID := e.projectThreadForBotLocked(project, target.ID, targetThreadID)
	dedupKey := fmt.Sprintf("wake:%s:%s:%s", turnID, parentTaskID, target.ID)
	wakeEntry := protocol.BoardEntry{
		Kind:     protocol.BoardEntryKindWake,
		TurnID:   turnID,
		From:     e.boardActorForBotLocked(senderID, ""),
		To:       e.boardActorForBotLocked(target.ID, resolvedThreadID),
		TaskID:   parentTaskID,
		Text:     truncateRunes(strings.TrimSpace(prompt), maxBoardEntryRunes),
		Depth:    relayDepth,
		DedupKey: dedupKey,
	}
	if wakeEntry.From == nil {
		wakeEntry.From = &protocol.BoardActor{BotID: protocol.BoardUserActorID, Name: boardSystemSenderName}
	}
	_, inserted, err := e.appendProjectBoardRawLocked(project, wakeEntry)
	if err != nil || !inserted {
		return false, false
	}

	now := e.clock().UTC()
	nowTS := protocol.NewTimestamp(now)
	summary := prompt
	task := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         target.ID,
		BotName:       target.Name,
		Prompt:        summary,
		DisplayPrompt: &summary,
		FromBotID:     fromBotID,
		SenderBotID:   nonEmptyStringPtr(senderID),
		ParentTaskID:  nonEmptyStringPtr(parentTaskID),
		ThreadID:      resolvedThreadID,
		TurnID:        turnID,
		RelayDepth:    relayDepth,
		CreatedAt:     nowTS,
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if fromBotID != nil && strings.TrimSpace(*fromBotID) != "" {
		ft := resolvedThreadID
		task.FromThreadID = &ft
	}
	if project.RootTaskID != nil {
		r := *project.RootTaskID
		task.RootTaskID = &r
	}
	if err := e.store.UpsertTask(task); err != nil {
		e.toastLocked(fmt.Sprintf("投递项目唤醒给「%s」失败：%v", target.Name, err), resolvedThreadID)
		return false, false
	}
	e.reloadTasksLocked(true)
	e.enqueueOrDeliverTaskLocked(task, target)
	return true, false
}

func nonEmptyStringPtr(v string) *string {
	trimmed := strings.TrimSpace(v)
	if trimmed == "" {
		return nil
	}
	return &trimmed
}

// triggerProjectCircuitBreakLocked 写 system 条目并通知 lead 一次、向用户呈现可接管阻塞卡片（幂等）。
func (e *Engine) triggerProjectCircuitBreakLocked(project protocol.Project, turnID, senderID, leadThreadID, parentTaskID string, depth int, reason string) {
	if project.Status != protocol.ProjectStatusActive {
		return
	}
	_, inserted, err := e.appendProjectBoardRawLocked(project, protocol.BoardEntry{
		Kind:     protocol.BoardEntryKindSystem,
		TurnID:   turnID,
		From:     &protocol.BoardActor{BotID: protocol.BoardUserActorID, Name: projectBoardSystemSenderName},
		TaskID:   parentTaskID,
		Text:     reason,
		Depth:    depth,
		DedupKey: protocol.BoardCircuitBreakDedupPrefix + turnID,
	})
	if err != nil || !inserted {
		return
	}
	lead, ok := e.findBotLocked(project.LeadBotID)
	if !ok || e.isBotArchivedLocked(lead) {
		return
	}
	leadThread := e.projectThreadForBotLocked(project, lead.ID, leadThreadID)
	if leadThread == "" {
		return
	}
	now := e.clock().UTC()
	nowTS := protocol.NewTimestamp(now)
	summary := reason
	task := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         lead.ID,
		BotName:       lead.Name,
		Prompt:        summary,
		DisplayPrompt: &summary,
		SenderBotID:   nonEmptyStringPtr(senderID),
		ParentTaskID:  nonEmptyStringPtr(parentTaskID),
		ThreadID:      leadThread,
		TurnID:        turnID,
		RelayDepth:    depth,
		CreatedAt:     nowTS,
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if project.RootTaskID != nil {
		r := *project.RootTaskID
		task.RootTaskID = &r
	}
	if err := e.store.UpsertTask(task); err == nil {
		e.reloadTasksLocked(true)
		e.enqueueOrDeliverTaskLocked(task, lead)
	}
	e.createProjectCircuitBreakSurfaceLocked(project, lead, leadThread, reason)
}

// createProjectCircuitBreakSurfaceLocked 为用户创建可接管的阻塞卡片。
func (e *Engine) createProjectCircuitBreakSurfaceLocked(project protocol.Project, lead protocol.Bot, threadID, reason string) {
	now := protocol.NewTimestamp(e.clock().UTC())
	title := "项目协作已熔断"
	components := []map[string]protocol.A2UIValue{
		{
			"id":        protocol.A2UIString("root"),
			"component": protocol.A2UIString("Column"),
			"children":  protocol.A2UIArray(protocol.A2UIString("msg"), protocol.A2UIString("btn")),
		},
		{
			"id":        protocol.A2UIString("msg"),
			"component": protocol.A2UIString("Text"),
			"text":      protocol.A2UIString(reason),
		},
		{
			"id":        protocol.A2UIString("btn"),
			"component": protocol.A2UIString("Button"),
			"child":     protocol.A2UIString("btn_text"),
			"variant":   protocol.A2UIString("primary"),
			"action": protocol.A2UIObject(map[string]protocol.A2UIValue{
				"event": protocol.A2UIObject(map[string]protocol.A2UIValue{
					"name": protocol.A2UIString("takeover"),
				}),
			}),
		},
		{
			"id":        protocol.A2UIString("btn_text"),
			"component": protocol.A2UIString("Text"),
			"text":      protocol.A2UIString("我来接管"),
		},
	}
	generation := 0
	if th, _, ok := e.findThreadLocked(threadID); ok {
		generation = th.Generation
	}
	surface := protocol.BotSurface{
		ID:         util.NewUUID(),
		BotID:      lead.ID,
		ThreadID:   threadID,
		Generation: generation,
		Mode:       protocol.SurfaceModeBlocking,
		Status:     protocol.SurfaceStatusActive,
		Title:      &title,
		Components: components,
		Data: map[string]protocol.A2UIValue{
			"projectId": protocol.A2UIString(project.ID),
			"reason":    protocol.A2UIString(reason),
		},
		CreatedAt: now,
		UpdatedAt: now,
	}
	e.surfaceStoreMu.Lock()
	err := e.store.UpsertSurface(surface)
	e.surfaceStoreMu.Unlock()
	if err == nil {
		e.reloadSurfacesLocked(true)
	}
}

// BoardPost 项目看板唯一写工具：写说明或按写前校验创建/更新卡片。
func (b *engineMCPBackend) BoardPost(_ context.Context, caller mcp.Caller, text string, card *protocol.BoardCard) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	body := strings.TrimSpace(text)
	if body == "" && card == nil {
		return "", mcp.ToolError{Message: "内容不能为空"}
	}
	var (
		result    string
		actionErr error
	)
	if !b.eng.doSync(func() {
		th, _, ok := b.eng.findThreadLocked(caller.ThreadID)
		if !ok {
			actionErr = mcp.ToolError{Message: "话题不存在"}
			return
		}
		project, ok := b.eng.resolveProjectForMCPCallerLocked(caller.Bot, th)
		if !ok {
			actionErr = mcp.ToolError{Message: "当前话题不属于任何项目，无法写项目看板"}
			return
		}
		if project.Status != protocol.ProjectStatusActive {
			actionErr = mcp.ToolError{Message: "项目已归档或正在归档，看板已冻结"}
			return
		}
		entry := protocol.BoardEntry{
			Kind:   protocol.BoardEntryKindNote,
			TurnID: b.eng.currentTurnIDForThreadLocked(th.ID),
			From:   &protocol.BoardActor{BotID: caller.Bot.ID, ThreadID: th.ID, Name: caller.Bot.Name},
			Text:   body,
		}
		if card != nil {
			entry.Kind = protocol.BoardEntryKindCard
			entry.Card = card
		}
		res, err := b.eng.appendProjectBoardEventLocked(project, entry)
		if err != nil {
			actionErr = mcp.ToolError{Message: err.Error()}
			return
		}
		if card != nil && res.Card != nil {
			result = fmt.Sprintf("已更新卡片 %s（rev %d，%s）", res.Card.ID, res.Card.Rev, res.Card.Status)
		} else {
			result = "已写入项目看板。"
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return "", actionErr
	}
	return result, nil
}

// BoardSnapshot 按调用者裁剪看板快照：成员只看自己的卡与相关未读，lead 看所有未完成卡与未读。
func (b *engineMCPBackend) BoardSnapshot(_ context.Context, caller mcp.Caller) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	var (
		result    string
		actionErr error
	)
	if !b.eng.doSync(func() {
		th, _, ok := b.eng.findThreadLocked(caller.ThreadID)
		if !ok {
			actionErr = mcp.ToolError{Message: "话题不存在"}
			return
		}
		project, ok := b.eng.resolveProjectForMCPCallerLocked(caller.Bot, th)
		if !ok {
			actionErr = mcp.ToolError{Message: "当前话题不属于任何项目"}
			return
		}
		state := b.eng.storeProjectBoardState(project.ID)
		entries, _ := b.eng.store.LoadProjectBoardEntries(project.ID)
		isLead := caller.Bot.ID == project.LeadBotID
		cardIDs := make([]string, 0, len(state.Cards))
		for id := range state.Cards {
			cardIDs = append(cardIDs, id)
		}
		sort.Strings(cardIDs)
		lines := make([]string, 0)
		for _, id := range cardIDs {
			card := state.Cards[id]
			if isLead {
				if card.Status == protocol.BoardCardDone {
					continue
				}
			} else if card.OwnerBotID != caller.Bot.ID {
				continue
			}
			line := fmt.Sprintf("- %s [%s] %s（负责人：%s）", card.ID, card.Status, card.Title, b.eng.botNameByID(card.OwnerBotID))
			if strings.TrimSpace(card.Result) != "" {
				line += "：" + truncateRunes(strings.TrimSpace(card.Result), projectBoardCardSummaryWidth)
			}
			lines = append(lines, line)
		}
		lastRead := state.ReadSeqByThread[th.ID]
		maxSeq := lastRead
		unreadLines := make([]string, 0)
		for _, entry := range entries {
			if entry.Seq > maxSeq {
				maxSeq = entry.Seq
			}
			if entry.Seq <= lastRead {
				continue
			}
			if entry.Kind == protocol.BoardEntryKindRead || entry.Kind == protocol.BoardEntryKindWake {
				continue
			}
			if entry.From != nil && entry.From.BotID == caller.Bot.ID {
				continue
			}
			if !isLead {
				relevant := entry.To != nil && entry.To.BotID == caller.Bot.ID
				if entry.Card != nil && entry.Card.OwnerBotID == caller.Bot.ID {
					relevant = true
				}
				if entry.Kind == protocol.BoardEntryKindSystem || entry.Kind == protocol.BoardEntryKindRoot {
					relevant = true
				}
				if !relevant {
					continue
				}
			}
			if len(unreadLines) >= projectBoardSnapUnreadLimit {
				unreadLines = unreadLines[1:]
			}
			fromName := projectBoardSystemSenderName
			if entry.From != nil && entry.From.Name != "" {
				fromName = entry.From.Name
			}
			unreadLines = append(unreadLines, fmt.Sprintf("#%d [%s] %s：%s", entry.Seq, entry.Kind, fromName, truncateRunes(entry.Text, maxBoardEntryRunes)))
		}
		if len(lines) == 0 && len(unreadLines) == 0 {
			result = "看板暂无内容。"
		} else {
			parts := make([]string, 0, 2)
			if len(lines) > 0 {
				parts = append(parts, "卡片：\n"+strings.Join(lines, "\n"))
			}
			if len(unreadLines) > 0 {
				parts = append(parts, "未读：\n"+strings.Join(unreadLines, "\n"))
			}
			result = strings.Join(parts, "\n")
		}
		actor := &protocol.BoardActor{BotID: caller.Bot.ID, ThreadID: th.ID, Name: caller.Bot.Name}
		b.eng.markProjectBoardReadLocked(project, th.ID, maxSeq, actor)
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return "", actionErr
	}
	return result, nil
}

// appendProjectBoardReplyLocked 将协作任务回复写入项目看板。
func (e *Engine) appendProjectBoardReplyLocked(project protocol.Project, task protocol.DispatchTask, caller protocol.Bot, body, dedupKey string) {
	trimmed := strings.TrimSpace(body)
	if trimmed == "" || project.Status != protocol.ProjectStatusActive {
		return
	}
	parentID := ptrValue(task.ParentTaskID)
	var target *protocol.BoardActor
	if task.FromBotID != nil && strings.TrimSpace(*task.FromBotID) != "" {
		target = e.boardActorForBotLocked(strings.TrimSpace(*task.FromBotID), ptrValue(task.FromThreadID))
	}
	_, _, _ = e.appendProjectBoardRawLocked(project, protocol.BoardEntry{
		Kind:         protocol.BoardEntryKindReply,
		TurnID:       task.TurnID,
		From:         &protocol.BoardActor{BotID: caller.ID, ThreadID: task.ThreadID, Name: caller.Name},
		To:           target,
		TaskID:       task.ID,
		ParentTaskID: parentID,
		Text:         trimmed,
		Depth:        task.RelayDepth,
		DedupKey:     dedupKey,
	})
}

// explicitProjectForTaskLocked 返回任务所属显式项目（非隐式）；隐式项目仍走旧按根任务协作板路由。
func (e *Engine) explicitProjectForTaskLocked(task protocol.DispatchTask) (protocol.Project, bool) {
	for _, threadID := range []string{task.ThreadID, ptrValue(task.FromThreadID)} {
		if strings.TrimSpace(threadID) == "" {
			continue
		}
		project, ok := e.projectForThreadLocked(threadID)
		if ok && !project.Implicit {
			return project, true
		}
	}
	return protocol.Project{}, false
}

func nonEmptyActor(botID, name string) *protocol.BoardActor {
	if strings.TrimSpace(botID) == "" && strings.TrimSpace(name) == "" {
		return nil
	}
	return &protocol.BoardActor{BotID: botID, Name: name}
}

// routeProjectCompletedTaskLocked 显式项目任务完成路由：只回传给发起方（星型拓扑内），不解析正文 @ 唤醒。
func (e *Engine) routeProjectCompletedTaskLocked(project protocol.Project, task protocol.DispatchTask) {
	if task.Reply == nil || task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" {
		return
	}
	caller, ok := e.findBotLocked(task.BotID)
	if !ok {
		return
	}
	requesterID := strings.TrimSpace(*task.FromBotID)
	requester, ok := e.findBotLocked(requesterID)
	if !ok {
		return
	}
	turnID := task.TurnID
	if turnID == "" {
		turnID = newTurnID(e.clock().UTC())
	}
	nextDepth := task.RelayDepth + 1
	preferredThread := ptrValue(task.FromThreadID)
	_, _ = e.enqueueOrDeliverProjectWakeLocked(
		project,
		requester,
		preferredThread,
		caller.ID,
		nil,
		task.ID,
		turnID,
		nextDepth,
		task.Reply.Text,
	)
}

// routeProjectFailedTaskLocked 显式项目任务失败或取消：写 system 条目并回传给发起方。
func (e *Engine) routeProjectFailedTaskLocked(project protocol.Project, task protocol.DispatchTask, isCancel bool, notice string) {
	statusTag := "failed"
	if isCancel {
		statusTag = "cancelled"
	}
	if project.Status != protocol.ProjectStatusActive {
		return
	}
	_, _, _ = e.appendProjectBoardRawLocked(project, protocol.BoardEntry{
		Kind:         protocol.BoardEntryKindSystem,
		TurnID:       task.TurnID,
		From:         &protocol.BoardActor{BotID: protocol.BoardUserActorID, Name: projectBoardSystemSenderName},
		TaskID:       task.ID,
		ParentTaskID: ptrValue(task.ParentTaskID),
		Text:         notice,
		Depth:        task.RelayDepth,
		DedupKey:     fmt.Sprintf("task-%s:%s", statusTag, task.ID),
	})
	if task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" {
		return
	}
	requester, ok := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
	if !ok || requester.ID == task.BotID {
		return
	}
	turnID := task.TurnID
	if turnID == "" {
		turnID = newTurnID(e.clock().UTC())
	}
	_, _ = e.enqueueOrDeliverProjectWakeLocked(
		project,
		requester,
		ptrValue(task.FromThreadID),
		task.BotID,
		nil,
		task.ID,
		turnID,
		task.RelayDepth+1,
		notice,
	)
}

func (e *Engine) explicitProjectForThreadIDLocked(threadID string) (protocol.Project, bool) {
	project, ok := e.projectForThreadLocked(threadID)
	if !ok || project.Implicit {
		return protocol.Project{}, false
	}
	return project, true
}
