package engine

import (
	"context"
	"fmt"
	"log"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func (e *Engine) effectiveSubagentAutoWakeLimit() int {
	if e != nil && e.subagentMaxAutoWakes > 0 {
		return e.subagentMaxAutoWakes
	}
	return subagentAutoWakeLimit
}

func (e *Engine) updateSubagentWatchTx(s *txSession, rootID, subagentID string, mutate func(*store.SubagentWatch) bool) (bool, store.SubagentWatch, error) {
	var next store.SubagentWatch
	_, updated, err := s.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists {
			return false
		}
		if !mutate(&w) {
			return false
		}
		state.Subagents[subagentID] = w
		next = w
		return true
	})
	if err != nil {
		return false, store.SubagentWatch{}, err
	}
	return updated, next, nil
}

// prepareSubagentSendTx 在发送前原子登记 (launch_id, send_seq) 未决标记并刷新父任务/Turn 归属。
func (e *Engine) prepareSubagentSendTx(callerBotID, callerThreadID, subagentID, message string, turnBefore int, force bool) (rootID, token string, seq int, managed bool, err error) {
	token = newDeliveryToken()
	ref, ok, err := e.findWatchedSubagent(subagentID)
	if err != nil || !ok {
		return "", "", 0, false, err
	}
	if ref.Watch.Stopping {
		return "", "", 0, false, fmt.Errorf("子代理「%s」正在停止，无法发送", subagentID)
	}
	if ref.Watch.Starting {
		return "", "", 0, false, fmt.Errorf("子代理「%s」仍在启动中，请稍后再发送", subagentID)
	}
	if ref.Watch.PendingSend != nil {
		return "", "", 0, false, fmt.Errorf("子代理「%s」存在未决发送登记 (send_seq=%d)，请先解除后再发送", subagentID, ref.Watch.PendingSend.Seq)
	}
	if !force && ref.Watch.AwaitTurnAfter > ref.Watch.LastReportedTurn {
		return "", "", 0, false, fmt.Errorf("子代理「%s」上一轮（turn=%d）尚未汇报，不得覆盖未消费的旧归属；请等待汇报完成，或显式传 force=true 确认后重发", subagentID, ref.Watch.AwaitTurnAfter)
	}
	parentTaskID := ref.Watch.ParentTaskID
	newTurnID := ref.Watch.TurnID
	parent := e.uniqueActiveTaskForThread(callerBotID, callerThreadID)
	if parent != nil {
		parentTaskID = parent.ID
		if strings.TrimSpace(parent.TurnID) != "" {
			newTurnID = parent.TurnID
		}
	}
	if strings.TrimSpace(newTurnID) == "" && strings.TrimSpace(callerThreadID) != "" {
		var tid string
		if runErr := e.runOnLoop(func() { tid = e.currentTurnIDForThreadLocked(callerThreadID) }); runErr == nil {
			newTurnID = tid
		}
	}
	parentThreadID := ref.Watch.ParentThreadID
	if strings.TrimSpace(callerThreadID) != "" {
		parentThreadID = callerThreadID
	}
	rootID = ref.RootTaskID
	expectedSeq := ref.Watch.SendSeq + 1
	commitErr := e.commitOnLoop(func(s *txSession) error {
		ok, _, txErr := e.updateSubagentWatchTx(s, rootID, subagentID, func(w *store.SubagentWatch) bool {
			if w.Completed || w.Stopping || w.Starting {
				return false
			}
			if ref.Watch.LaunchID != "" && w.LaunchID != ref.Watch.LaunchID {
				return false
			}
			if w.PendingSend != nil {
				return false
			}
			if !force && w.AwaitTurnAfter > w.LastReportedTurn {
				return false
			}
			nextSeq := w.SendSeq + 1
			turnBase := turnBefore
			if w.AwaitTurnAfter > turnBase {
				turnBase = w.AwaitTurnAfter
			}
			w.PendingSend = &store.SubagentPendingSend{
				Seq:                  nextSeq,
				TurnBefore:           turnBefore,
				Token:                token,
				PrevAwaitTurnAfter:   w.AwaitTurnAfter,
				PrevLastReportedTurn: w.LastReportedTurn,
				PrevParentTaskID:     w.ParentTaskID,
				PrevParentThreadID:   w.ParentThreadID,
				PrevTurnID:           w.TurnID,
				ParentTaskID:         parentTaskID,
				ParentThreadID:       parentThreadID,
				TurnID:               newTurnID,
			}
			w.SendSeq = nextSeq
			w.AwaitTurnAfter = turnBase
			w.ParentTaskID = parentTaskID
			w.ParentThreadID = parentThreadID
			w.TurnID = newTurnID
			w.Completed = false
			w.LastBlockedNotified = false
			return true
		})
		if txErr != nil {
			return txErr
		}
		if !ok {
			return fmt.Errorf("子代理「%s」发送登记状态已变化，请重试", subagentID)
		}
		return nil
	})
	if commitErr != nil {
		return "", "", 0, false, commitErr
	}
	return rootID, token, expectedSeq, true, nil
}

func (e *Engine) findWatchedSubagent(subagentID string) (store.WatchedSubagentRef, bool, error) {
	watched, err := e.store.ListWatchedSubagents()
	if err != nil {
		return store.WatchedSubagentRef{}, false, fmt.Errorf("读取子代理登记失败：%w", err)
	}
	ref, ok := watched[subagentID]
	return ref, ok, nil
}

func (e *Engine) uniqueActiveTaskForThread(botID, threadID string) *protocol.DispatchTask {
	if strings.TrimSpace(threadID) == "" {
		return nil
	}
	var matched *protocol.DispatchTask
	count := 0
	if !e.doSync(func() {
		for _, tk := range e.tasks {
			if tk.BotID != botID || tk.ThreadID != threadID || tk.Status != protocol.TaskStatusRunning {
				continue
			}
			cp := tk
			matched = &cp
			count++
			if count > 1 {
				matched = nil
				return
			}
		}
	}) {
		return nil
	}
	if count == 1 {
		return matched
	}
	return nil
}

func (e *Engine) rollbackSubagentSendTx(rootID, subagentID, launchID string, seq int, token string) error {
	return e.commitOnLoop(func(s *txSession) error {
		ok, _, err := e.updateSubagentWatchTx(s, rootID, subagentID, func(w *store.SubagentWatch) bool {
			if w.PendingSend == nil || w.PendingSend.Seq != seq {
				return false
			}
			if token != "" && w.PendingSend.Token != token {
				return false
			}
			if launchID != "" && w.LaunchID != launchID {
				return false
			}
			p := w.PendingSend
			w.SendSeq = p.Seq - 1
			if w.SendSeq < 0 {
				w.SendSeq = 0
			}
			w.AwaitTurnAfter = p.PrevAwaitTurnAfter
			w.LastReportedTurn = p.PrevLastReportedTurn
			w.ParentTaskID = p.PrevParentTaskID
			w.ParentThreadID = p.PrevParentThreadID
			w.TurnID = p.PrevTurnID
			w.PendingSend = nil
			return true
		})
		if err != nil {
			return err
		}
		if !ok {
			return fmt.Errorf("撤销子代理未决发送登记失败：登记已变化")
		}
		return nil
	})
}

func (e *Engine) confirmSubagentSendTx(rootID, subagentID, launchID string, seq int, token string) error {
	return e.commitOnLoop(func(s *txSession) error {
		ok, _, err := e.updateSubagentWatchTx(s, rootID, subagentID, func(w *store.SubagentWatch) bool {
			if w.PendingSend == nil || w.PendingSend.Seq != seq {
				return false
			}
			if token != "" && w.PendingSend.Token != token {
				return false
			}
			if launchID != "" && w.LaunchID != launchID {
				return false
			}
			w.PendingSend = nil
			return true
		})
		if err != nil {
			return err
		}
		if !ok {
			return fmt.Errorf("确认子代理发送登记失败：登记已变化")
		}
		return nil
	})
}

func (e *Engine) markSubagentPendingUnknown(rootID, subagentID string, seq int) {
	changed := false
	_ = e.commitOnLoop(func(s *txSession) error {
		_, updated, err := e.updateSubagentWatchTx(s, rootID, subagentID, func(w *store.SubagentWatch) bool {
			if w.PendingSend == nil || w.PendingSend.Seq != seq || w.PendingSend.Unknown {
				return false
			}
			w.PendingSend.Unknown = true
			changed = true
			return true
		})
		if err != nil {
			return err
		}
		_ = updated
		return nil
	})
	if changed {
		msg := fmt.Sprintf("子代理「%s」存在结果不明的未决发送（send_seq=%d），已阻止后续发送；请检查终端确认，或显式使用 force 重发解除", subagentID, seq)
		log.Printf("[subagent] %s", msg)
		e.doSync(func() { e.toastLocked(msg, "") })
	}
}

// resolveSubagentPendingSend 按 (launch_id, send_seq) 恢复未决发送登记：确认未发才撤销，不明则告警并保留。
func (e *Engine) resolveSubagentPendingSend(ctx context.Context, subagentID string, ref store.WatchedSubagentRef, force bool) (cleared bool, resolvedSent bool, err error) {
	w := ref.Watch
	p := w.PendingSend
	if p == nil {
		return false, false, nil
	}
	if e.runtime == nil || !e.runtime.IsAvailable() {
		if force {
			if rbErr := e.rollbackSubagentSendTx(ref.RootTaskID, subagentID, w.LaunchID, p.Seq, p.Token); rbErr != nil {
				return false, false, rbErr
			}
			return true, false, nil
		}
		e.markSubagentPendingUnknown(ref.RootTaskID, subagentID, p.Seq)
		return false, false, fmt.Errorf("子代理「%s」未决发送(send_seq=%d)结果不明：herdr 不可用；请显式 force=true 解锁", subagentID, p.Seq)
	}
	qctx, cancel := context.WithTimeout(ctx, confirmQueryTimeout)
	out, ok := e.runtime.ReadTerminalOutputChecked(qctx, subagentID, confirmReadLines)
	cancel()
	if ok && strings.TrimSpace(p.Token) != "" {
		if strings.Contains(out, p.Token) {
			if cErr := e.confirmSubagentSendTx(ref.RootTaskID, subagentID, w.LaunchID, p.Seq, p.Token); cErr != nil {
				return false, false, cErr
			}
			return true, true, nil
		}
		info := e.runtime.GetSubagentInfo(ctx, subagentID)
		turnNow := 0
		if info != nil {
			turnNow = subagentEffectiveTurn(*info)
		}
		if turnNow <= p.TurnBefore {
			if rbErr := e.rollbackSubagentSendTx(ref.RootTaskID, subagentID, w.LaunchID, p.Seq, p.Token); rbErr != nil {
				return false, false, rbErr
			}
			log.Printf("[subagent] 未决发送 %s launch=%s send_seq=%d 经确认未发出，已安全撤销登记", subagentID, w.LaunchID, p.Seq)
			return true, false, nil
		}
	}
	if force {
		if rbErr := e.rollbackSubagentSendTx(ref.RootTaskID, subagentID, w.LaunchID, p.Seq, p.Token); rbErr != nil {
			return false, false, rbErr
		}
		log.Printf("[subagent] 已按 force 解除未决发送登记 %s launch=%s send_seq=%d", subagentID, w.LaunchID, p.Seq)
		return true, false, nil
	}
	e.markSubagentPendingUnknown(ref.RootTaskID, subagentID, p.Seq)
	return false, false, fmt.Errorf("子代理「%s」未决发送(send_seq=%d)结果不明，已保留登记并告警；请检查终端后显式 force=true 重发解锁", subagentID, p.Seq)
}

// submitSubagentReportWithWakeTx 在同一事务内写汇报事件、更新 watch、写 board_deliveries 并创建 queued 唤醒任务。
func (e *Engine) submitSubagentReportWithWakeTx(rootID string, entry store.BoardEntry, mutate func(*store.BoardState) bool, ownerID, subagentID string, countAutoWake bool) (inserted, updated bool, err error) {
	if isProjectBoardKey(rootID) {
		project, ok := e.findProjectLocked(rootID)
		if !ok || project.Status != protocol.ProjectStatusActive {
			return false, false, nil
		}
	}
	var captured store.SubagentWatch
	limitExceeded := false
	alreadyWarned := false
	err = e.withTx(func(s *txSession) error {
		wrapped := func(state *store.BoardState) bool {
			if !mutate(state) {
				return false
			}
			w, exists := state.Subagents[subagentID]
			if !exists {
				return true
			}
			captured = w
			if countAutoWake {
				limit := e.effectiveSubagentAutoWakeLimit()
				if w.AutoWakeCount >= limit {
					if !w.WakeLimitWarned {
						w.WakeLimitWarned = true
						state.Subagents[subagentID] = w
						captured = w
						limitExceeded = true
					} else {
						alreadyWarned = true
					}
				} else {
					w.AutoWakeCount++
					state.Subagents[subagentID] = w
					captured = w
				}
			}
			return true
		}
		res, ins, upd, appendErr := s.AppendSubagentBoardReport(rootID, entry, wrapped)
		if appendErr != nil {
			return appendErr
		}
		inserted, updated = ins, upd
		if !ins {
			return nil
		}
		if limitExceeded {
			alert := fmt.Sprintf("子代理「%s」连续自动唤醒已达上限（%d），已保留本次汇报但停止继续自动唤醒，请人工介入。", subagentID, e.effectiveSubagentAutoWakeLimit())
			_, _, alertErr := e.appendBoardEntryTx(s, rootID, store.BoardEntry{
				Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindSystem,
				TaskID: subagentID, FromBotID: protocol.BoardUserActorID, FromName: boardSystemSenderName,
				Text: alert, DedupKey: fmt.Sprintf("subagent-wake-limit:%s", captured.LaunchID),
			})
			if alertErr != nil {
				return alertErr
			}
			s.AfterCommit(func() { e.toastLocked(alert, "") })
			return nil
		}
		if alreadyWarned || !countAutoWake {
			return nil
		}
		owner, ok := e.findBotLocked(ownerID)
		if !ok {
			return nil
		}
		targetThreadID := strings.TrimSpace(captured.ParentThreadID)
		strict := targetThreadID != ""
		if targetThreadID == "" {
			targetThreadID = owner.ID
		}
		parentTaskID := subagentID
		turnID := ""
		if isProjectBoardKey(rootID) {
			parentTaskID = captured.ParentTaskID
			turnID = captured.TurnID
			if turnID == "" && parentTaskID != "" {
				if parentTask, found := e.findTaskInTxLocked(s, parentTaskID); found {
					turnID = parentTask.TurnID
				}
			}
			if turnID == "" {
				turnID = e.currentTurnIDForThreadLocked(targetThreadID)
			}
		} else if captured.TurnID != "" {
			turnID = captured.TurnID
		}
		_, wakeErr := e.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: rootID, Target: owner, TargetThreadID: targetThreadID, StrictRoute: strict,
			SenderID: owner.ID, ParentTaskID: parentTaskID, TurnID: turnID, RelayDepth: 0, Prompt: entry.Text,
			CountWake: false, Subagent: true, EventSeq: res.Seq,
			DedupKey: "wake:" + entry.DedupKey + ":" + owner.ID,
		})
		if wakeErr != nil {
			if errorsIsRouteUnavailable(wakeErr) {
				msg := fmt.Sprintf("子代理「%s」汇报已保留，但唤醒目标不可达：%v", subagentID, wakeErr)
				log.Printf("[subagent] %s", msg)
				s.AfterCommit(func() { e.toastLocked(msg, "") })
				return nil
			}
			return wakeErr
		}
		return nil
	})
	return inserted, updated, err
}

func errorsIsRouteUnavailable(err error) bool {
	for err != nil {
		if err == ErrRouteUnavailable {
			return true
		}
		unwrapper, ok := err.(interface{ Unwrap() error })
		if !ok {
			return false
		}
		err = unwrapper.Unwrap()
	}
	return false
}
