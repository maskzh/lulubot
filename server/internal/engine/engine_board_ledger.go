package engine

import (
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// buildLedgerBoardSectionLocked 按 board_deliveries 台账为唤醒任务构造分批看板正文，仅返回本次实际渲染的事件 seq。
func (e *Engine) buildLedgerBoardSectionLocked(task protocol.DispatchTask, threadID, boardKey string) (string, string, []int) {
	if strings.TrimSpace(task.ID) == "" || strings.TrimSpace(threadID) == "" {
		return "", "", nil
	}
	rows, err := e.store.ListBoardDeliveriesByWakeTask(task.ID)
	if err != nil || len(rows) == 0 {
		return "", "", nil
	}
	chosenBoard := ""
	pendingRows := make([]store.BoardDelivery, 0, len(rows))
	for _, row := range rows {
		if row.TargetThreadID != threadID {
			continue
		}
		if row.State != "pending" && row.State != "enqueued" {
			continue
		}
		if boardKey != "" && row.BoardKey != boardKey {
			continue
		}
		if chosenBoard == "" {
			chosenBoard = row.BoardKey
		}
		if row.BoardKey != chosenBoard {
			continue
		}
		pendingRows = append(pendingRows, row)
	}
	if len(pendingRows) == 0 || chosenBoard == "" {
		return "", "", nil
	}
	entries, err := e.store.LoadBoardEntries(chosenBoard)
	if err != nil {
		return "", "", nil
	}
	bySeq := make(map[int]store.BoardEntry, len(entries))
	for _, entry := range entries {
		bySeq[entry.Seq] = entry
	}
	type candidate struct {
		row   store.BoardDelivery
		entry store.BoardEntry
	}
	candidates := make([]candidate, 0, len(pendingRows))
	coveredSeqs := make([]int, 0)
	for _, row := range pendingRows {
		entry, ok := bySeq[row.EventSeq]
		if !ok {
			// 事件缺失的行交由启动对账清理，不在正文渲染
			continue
		}
		if isSelfPromptBoardEntry(entry, task) {
			// 事件正文已由任务 Prompt 承载，避免 envelope 与 <board> 重复，同时照常标记消费。
			coveredSeqs = append(coveredSeqs, row.EventSeq)
			continue
		}
		candidates = append(candidates, candidate{row: row, entry: entry})
	}
	if len(candidates) == 0 {
		if len(coveredSeqs) > 0 {
			return "", chosenBoard, coveredSeqs
		}
		return "", "", nil
	}
	shown := make([]candidate, 0, len(candidates))
	usedRunes := 0
	for i, cand := range candidates {
		cost := utf8.RuneCountInString(strings.TrimSpace(cand.entry.Text))
		if i > 0 && (len(shown) >= maxBoardEnvelopeEntries || usedRunes+cost > maxBoardEnvelopeRunes) {
			break
		}
		shown = append(shown, cand)
		usedRunes += cost
	}
	remaining := candidates[len(shown):]
	lines := make([]string, 0, len(shown)+1)
	if len(remaining) > 0 {
		lines = append(lines, envelope.FormatElement(boardOmittedTag, []envelope.Attr{
			envelope.AttrString("count", strconv.Itoa(len(remaining))),
			envelope.AttrString(boardAttrFromSeq, strconv.Itoa(remaining[0].row.EventSeq)),
			envelope.AttrString(boardAttrToSeq, strconv.Itoa(remaining[len(remaining)-1].row.EventSeq)),
		}, ""))
	}
	seqs := make([]int, 0, len(shown)+len(coveredSeqs))
	seqs = append(seqs, coveredSeqs...)
	for _, cand := range shown {
		entry := cand.entry
		attrs := []envelope.Attr{
			envelope.AttrString("seq", strconv.Itoa(entry.Seq)),
			envelope.AttrString("kind", entry.Kind),
			envelope.AttrString("from", entry.FromName),
		}
		if entry.TargetName != "" {
			attrs = append(attrs, envelope.AttrString("to", entry.TargetName))
		}
		body := escapeBoardClosingTags(strings.TrimSpace(entry.Text))
		lines = append(lines, envelope.FormatElement(boardEntryTag, attrs, body))
		seqs = append(seqs, cand.row.EventSeq)
	}
	attrs := []envelope.Attr{
		envelope.AttrString("root", chosenBoard),
		envelope.AttrString("path", e.store.BoardFilePath(chosenBoard)),
		envelope.AttrString(boardAttrFromSeq, strconv.Itoa(shown[0].row.EventSeq)),
	}
	if len(remaining) > 0 {
		attrs = append(attrs, envelope.AttrString(boardAttrTruncated, "true"))
	}
	if task.FromBotID == nil {
		owners := e.threadOwnerMapLocked()
		projects := e.threadProjectMapLocked()
		coordinatorID := e.boardCoordinatorBotIDLocked(chosenBoard, "")
		if pendingNames := e.pendingBoardDownstreamNames(chosenBoard, task.ID, threadID, task.BotID, owners, projects); len(pendingNames) > 0 {
			_ = coordinatorID
			attrs = append(attrs, envelope.AttrString(boardAttrPending, strings.Join(pendingNames, ", ")))
		}
	}
	return envelope.FormatElement(boardEnvelopeTag, attrs, strings.Join(lines, "\n")), chosenBoard, seqs
}

// finishBoardLedgerDeliveryTx 投递成功后仅把实际渲染事件标 delivered，并为剩余事件创建下一批 queued 唤醒任务。
func (e *Engine) finishBoardLedgerDeliveryTx(s *txSession, d store.Delivery, p deliveryPayload, nowMs int64) error {
	if strings.TrimSpace(p.BoardLedgerBoard) == "" || len(p.BoardLedgerSeqs) == 0 {
		return nil
	}
	boardKey := p.BoardLedgerBoard
	maxSeq := 0
	for _, seq := range p.BoardLedgerSeqs {
		if seq > maxSeq {
			maxSeq = seq
		}
		if _, err := s.SetBoardDeliveryState(boardKey, seq, d.ThreadID, []string{"pending", "enqueued"}, "delivered", nil, nowMs); err != nil {
			return err
		}
	}
	if maxSeq > 0 {
		if _, _, err := s.UpdateBoardState(boardKey, func(st *store.BoardState) bool {
			if maxSeq <= st.ReadSeqByThread[d.ThreadID] {
				return false
			}
			st.ReadSeqByThread[d.ThreadID] = maxSeq
			return true
		}); err != nil {
			return err
		}
	}
	openRows, err := s.ListBoardDeliveries(boardKey, d.ThreadID, []string{"pending", "enqueued"})
	if err != nil {
		return err
	}
	remaining := make([]store.BoardDelivery, 0)
	for _, row := range openRows {
		if row.WakeTaskID != nil && *row.WakeTaskID == d.TaskID {
			remaining = append(remaining, row)
		}
	}
	if len(remaining) == 0 {
		return nil
	}
	rec, found, err := s.tx.GetTask(d.TaskID)
	if err != nil || !found {
		return err
	}
	cur := rec.Task
	now := e.clock().UTC()
	nowTS := protocol.NewTimestamp(now)
	nextID := makeTaskID(now)
	prompt := formatMergedWakePrompt(len(remaining))
	next := cloneTaskSnapshot(cur)
	next.ID = nextID
	next.Prompt = prompt
	next.DisplayPrompt = &prompt
	next.CreatedAt = nowTS
	next.Status = protocol.TaskStatusQueued
	next.CompletedAt = nil
	next.ErrorMessage = nil
	next.Reply = nil
	next.PostReplies = []protocol.TaskReply{}
	next.FollowUps = []protocol.TaskFollowUp{}
	next.Steps = []protocol.TaskStep{}
	next.ReplyReminded = false
	next.AwaitTurnAfter = nil
	put, putErr := s.PutTask(next)
	if putErr != nil {
		return putErr
	}
	e.applyTaskUpsertMemoryLocked(next, put.Seq)
	for _, row := range remaining {
		wakeTaskID := nextID
		if _, err := s.SetBoardDeliveryState(boardKey, row.EventSeq, d.ThreadID, []string{"pending", "enqueued"}, "enqueued", &wakeTaskID, nowMs); err != nil {
			return err
		}
	}
	// 下一批任务保持 queued，等当前任务结束后由 flush 自动拉起
	s.AfterCommit(func() { e.flushThreadQueueLocked(d.ThreadID) })
	return nil
}
