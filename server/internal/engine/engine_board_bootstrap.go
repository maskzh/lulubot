package engine

import (
	"log"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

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
			if rec, found, err := s.GetTask(*row.WakeTaskID); err != nil {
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
