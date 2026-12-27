package engine

import (
	"log"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// migrateLegacyBoardWakesTx 将旧版看板挂起唤醒标记转换为 queued 唤醒任务与 board_deliveries 台账并清空旧标记。
func (e *Engine) migrateLegacyBoardWakesTx(s *txSession, flags []store.LegacyWakeFlag) error {
	if len(flags) == 0 {
		return nil
	}
	touched := make(map[string]bool)
	for _, flag := range flags {
		touched[flag.BoardKey] = true
		boardKey, threadID := flag.BoardKey, flag.ThreadID
		expire := func() {
			if _, _, err := s.UpdateBoardState(boardKey, func(st *store.BoardState) bool { return true }); err != nil {
				log.Printf("[board] 清理旧挂起唤醒状态 %s 失败：%v", boardKey, err)
			}
		}
		th, _, thOK := e.findThreadLocked(threadID)
		if !thOK || strings.TrimSpace(threadID) == "" {
			log.Printf("[board] 旧挂起唤醒异常：看板 %s 话题 %s 不存在，丢弃标记", boardKey, threadID)
			expire()
			continue
		}
		owner, botOK := e.findBotLocked(th.BotID)
		if !botOK {
			log.Printf("[board] 旧挂起唤醒异常：话题 %s 所属 Bot %s 不存在，丢弃标记", threadID, th.BotID)
			expire()
			continue
		}
		if !th.IsOpen() {
			log.Printf("[board] 旧挂起唤醒目标话题 %s 已关闭，保持关闭并丢弃标记", threadID)
			expire()
			continue
		}
		if err := e.threadServiceErrLocked(th); err != nil {
			log.Printf("[board] 旧挂起唤醒目标话题 %s 不可用（%v），丢弃标记", threadID, err)
			expire()
			continue
		}
		now := e.clock().UTC()
		nowMs := now.UnixMilli()
		if strings.TrimSpace(flag.TaskID) != "" {
			entries, err := s.LoadBoardEntries(boardKey)
			if err != nil {
				return err
			}
			var wakeEntry *store.BoardEntry
			for i := range entries {
				if entries[i].Kind == store.BoardEntryKindWake && entries[i].TaskID == flag.TaskID {
					cp := entries[i]
					wakeEntry = &cp
					break
				}
			}
			var existingTask protocol.DispatchTask
			taskExists := false
			if rec, found, getErr := s.tx.GetTask(flag.TaskID); getErr != nil {
				return getErr
			} else if found {
				existingTask, taskExists = rec.Task, true
			}
			if taskExists && !protocol.IsPendingTaskStatus(existingTask.Status) {
				log.Printf("[board] 旧挂起唤醒任务 %s 已处于终态 %s，异常丢弃标记", flag.TaskID, existingTask.Status)
				expire()
				continue
			}
			if existingTask.ID != "" && existingTask.ThreadID != threadID {
				log.Printf("[board] 旧挂起唤醒任务 %s 归属话题 %s 与标记 %s 不一致，异常丢弃标记", flag.TaskID, existingTask.ThreadID, threadID)
				expire()
				continue
			}
			var seq int
			if wakeEntry != nil {
				seq = wakeEntry.Seq
			} else {
				res, _, appendErr := e.appendBoardEntryTx(s, boardKey, store.BoardEntry{
					Timestamp: protocol.NewTimestamp(now), Kind: store.BoardEntryKindWake, TaskID: flag.TaskID,
					TargetBotID: owner.ID, TargetName: owner.Name, TargetThreadID: threadID,
					Text: "恢复旧版挂起的协作唤醒", DedupKey: "migrate-wake:" + flag.TaskID,
				})
				if appendErr != nil {
					return appendErr
				}
				seq = res.Seq
			}
			if !taskExists {
				turnID := ""
				parentTaskID := ""
				depth := 0
				prompt := "恢复旧版挂起的协作唤醒"
				senderID := ""
				if wakeEntry != nil {
					turnID = wakeEntry.TurnID
					parentTaskID = wakeEntry.ParentTaskID
					depth = wakeEntry.Depth
					prompt = wakeEntry.Text
					if wakeEntry.FromBotID != "" && wakeEntry.FromBotID != protocol.BoardUserActorID {
						senderID = wakeEntry.FromBotID
					}
				}
				var fromPtr *string
				if req := strings.TrimSpace(flag.RequesterBotID); req != "" && req != owner.ID {
					r := req
					fromPtr = &r
				}
				task := e.newBoardWakeTaskTx(boardKey, owner, threadID, senderID, fromPtr, parentTaskID, turnID, depth, prompt, flag.TaskID, now)
				rec, putErr := s.PutTask(task)
				if putErr != nil {
					return putErr
				}
				e.applyTaskUpsertMemoryLocked(task, rec.Seq)
				if !s.bootstrap {
					s.AfterCommit(func() { e.flushThreadQueueLocked(threadID) })
				}
			} else if existingTask.Status == protocol.TaskStatusQueued {
				if !s.bootstrap {
					s.AfterCommit(func() { e.flushThreadQueueLocked(threadID) })
				}
			}
			wakeTaskID := flag.TaskID
			if _, err := s.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: boardKey, EventSeq: seq, TargetThreadID: threadID, WakeTaskID: &wakeTaskID,
				State: "enqueued", CreatedMs: nowMs, UpdatedMs: nowMs,
			}); err != nil {
				return err
			}
			expire()
			continue
		}
		// 无任务 ID 的旧挂起标记（非项目协作板）：按旧 flush 语义挑选未读事件并合并为单条 queued 唤醒任务。
		entries, err := s.LoadBoardEntries(boardKey)
		if err != nil {
			return err
		}
		state, _, err := s.LoadBoardState(boardKey)
		if err != nil {
			return err
		}
		coordinatorID := state.CoordinatorBotID
		if coordinatorID == "" {
			coordinatorID = flag.RequesterBotID
		}
		lastRead := state.ReadSeqByThread[threadID]
		unread := make([]store.BoardEntry, 0)
		for _, entry := range entries {
			if entry.Seq <= lastRead || entry.Kind == store.BoardEntryKindRead || entry.Kind == store.BoardEntryKindWake {
				continue
			}
			if isProjectBoardKey(boardKey) && !store.IsProjectBoardEntryVisible(entry) {
				continue
			}
			if entry.FromBotID == owner.ID {
				continue
			}
			if isIrrelevantBoardDispatch(entry, owner.ID, coordinatorID) {
				continue
			}
			unread = append(unread, entry)
		}
		if len(unread) == 0 {
			log.Printf("[board] 旧挂起唤醒 %s/%s 无对应未读事件，异常丢弃标记", boardKey, threadID)
			expire()
			continue
		}
		latest := unread[len(unread)-1]
		prompt := latest.Text
		parentTaskID := latest.TaskID
		if len(unread) > 1 {
			prompt = formatMergedWakePrompt(len(unread))
			parentTaskID = ""
		}
		senderID := strings.TrimSpace(latest.FromBotID)
		if senderID == "" {
			senderID = coordinatorID
		}
		var fromPtr *string
		if req := strings.TrimSpace(flag.RequesterBotID); req != "" && req != owner.ID {
			r := req
			fromPtr = &r
		}
		taskID := makeTaskID(now)
		task := e.newBoardWakeTaskTx(boardKey, owner, threadID, senderID, fromPtr, parentTaskID, latest.TurnID, latest.Depth+1, prompt, taskID, now)
		rec, putErr := s.PutTask(task)
		if putErr != nil {
			return putErr
		}
		e.applyTaskUpsertMemoryLocked(task, rec.Seq)
		for _, entry := range unread {
			wakeTaskID := taskID
			if _, err := s.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: boardKey, EventSeq: entry.Seq, TargetThreadID: threadID, WakeTaskID: &wakeTaskID,
				State: "enqueued", CreatedMs: nowMs, UpdatedMs: nowMs,
			}); err != nil {
				return err
			}
		}
		if !s.bootstrap {
			s.AfterCommit(func() { e.flushThreadQueueLocked(threadID) })
		}
		expire()
	}
	return nil
}

func formatMergedWakePrompt(n int) string {
	return strings.Replace(boardMergedWakePromptFmt, "%d", itoa(n), 1)
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	neg := n < 0
	if neg {
		n = -n
	}
	var buf [20]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}

// resumePendingBoardDeliveriesTx 启动时核对看板消费台账：把失去归属的 pending 事件按 (target_thread_id,event_seq) 合并唤醒。
func (e *Engine) resumePendingBoardDeliveriesTx(s *txSession) error {
	nowMs := timeNowMs(e)
	all, err := s.ListAllBoardDeliveries([]string{"pending", "enqueued"})
	if err != nil {
		return err
	}
	for _, row := range all {
		if row.State != "enqueued" {
			continue
		}
		alive := false
		if row.WakeTaskID != nil && strings.TrimSpace(*row.WakeTaskID) != "" {
			if rec, found, err := s.tx.GetTask(*row.WakeTaskID); err != nil {
				return err
			} else if found && protocol.IsPendingTaskStatus(rec.Task.Status) {
				alive = true
			}
		}
		if alive {
			continue
		}
		empty := ""
		if _, err := s.SetBoardDeliveryState(row.BoardKey, row.EventSeq, row.TargetThreadID, []string{"enqueued"}, "pending", &empty, nowMs); err != nil {
			return err
		}
		row.State = "pending"
	}
	all, err = s.ListAllBoardDeliveries([]string{"pending"})
	if err != nil {
		return err
	}
	entriesByBoard := make(map[string]map[int]store.BoardEntry)
	stateByBoard := make(map[string]store.BoardState)
	for _, row := range all {
		th, _, ok := e.findThreadLocked(row.TargetThreadID)
		if !ok || !th.IsOpen() || e.threadServiceErrLocked(th) != nil {
			log.Printf("[board] 启动恢复：看板 %s 事件 #%d 目标话题 %s 不可达，标记 dropped", row.BoardKey, row.EventSeq, row.TargetThreadID)
			if _, err := s.SetBoardDeliveryState(row.BoardKey, row.EventSeq, row.TargetThreadID, []string{"pending"}, "dropped", nil, nowMs); err != nil {
				return err
			}
			continue
		}
		owner, ok := e.findBotLocked(th.BotID)
		if !ok {
			if _, err := s.SetBoardDeliveryState(row.BoardKey, row.EventSeq, row.TargetThreadID, []string{"pending"}, "dropped", nil, nowMs); err != nil {
				return err
			}
			continue
		}
		entries, cached := entriesByBoard[row.BoardKey]
		if !cached {
			loaded, loadErr := s.LoadBoardEntries(row.BoardKey)
			if loadErr != nil {
				return loadErr
			}
			entries = make(map[int]store.BoardEntry, len(loaded))
			for _, entry := range loaded {
				entries[entry.Seq] = entry
			}
			entriesByBoard[row.BoardKey] = entries
		}
		entry, exists := entries[row.EventSeq]
		if !exists {
			if _, err := s.SetBoardDeliveryState(row.BoardKey, row.EventSeq, row.TargetThreadID, []string{"pending"}, "dropped", nil, nowMs); err != nil {
				return err
			}
			continue
		}
		if isProjectBoardKey(row.BoardKey) && entry.TurnID != "" {
			state, cached := stateByBoard[row.BoardKey]
			if !cached {
				loadedState, _, loadErr := s.LoadBoardState(row.BoardKey)
				if loadErr != nil {
					return loadErr
				}
				state = loadedState
				stateByBoard[row.BoardKey] = state
			}
			if state.CircuitBrokenByTurn[entry.TurnID] {
				if _, err := s.SetBoardDeliveryState(row.BoardKey, row.EventSeq, row.TargetThreadID, []string{"pending"}, "dropped", nil, nowMs); err != nil {
					return err
				}
				continue
			}
		}
		senderID := strings.TrimSpace(entry.FromBotID)
		if senderID == protocol.BoardUserActorID {
			senderID = ""
		}
		subagentWake := entry.Kind == store.BoardEntryKindSubagent || strings.HasPrefix(entry.DedupKey, "wake:subagent-") || strings.HasPrefix(entry.FromName, subagentBoardSenderPrefix)
		_, wakeErr := e.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: row.BoardKey, Target: owner, TargetThreadID: row.TargetThreadID, StrictRoute: false,
			SenderID: senderID, ParentTaskID: entry.ParentTaskID, TurnID: entry.TurnID, RelayDepth: entry.Depth,
			Prompt: entry.Text, CountWake: false, Subagent: subagentWake, EventSeq: row.EventSeq,
			DedupKey: "resume-wake:" + row.BoardKey + ":" + itoa(row.EventSeq) + ":" + owner.ID,
		})
		if wakeErr != nil {
			if errorsIsRouteUnavailable(wakeErr) {
				log.Printf("[board] 启动恢复唤醒不可达：%v，标记 dropped", wakeErr)
				if _, err := s.SetBoardDeliveryState(row.BoardKey, row.EventSeq, row.TargetThreadID, []string{"pending"}, "dropped", nil, nowMs); err != nil {
					return err
				}
				continue
			}
			return wakeErr
		}
	}
	return nil
}
