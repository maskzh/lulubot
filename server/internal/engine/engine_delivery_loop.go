package engine

import (
	"context"
	"errors"
	"fmt"
	"log"
	"sort"
	"strings"
	"time"

	"path/filepath"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// errDeliveryInvalid Worker 侧复验失败（不重发、由主循环作废该行）。
var errDeliveryInvalid = errors.New("投递已失效")

// claimAndMarkSending 把 claim 与 markSending 合并到同一事务（仅 runLoop 执行）。
func (e *Engine) claimAndMarkSending(w *threadWorkerState) claimResult {
	var res claimResult
	if !e.doSync(func() { res = e.claimAndMarkSendingLocked(w) }) {
		return claimResult{exit: true}
	}
	return res
}

func (e *Engine) claimAndMarkSendingLocked(w *threadWorkerState) claimResult {
	if e.workers[w.threadID] != w {
		return claimResult{exit: true}
	}
	// 上一轮 needEnsure 成功后在主循环内回收旧 attempt ctx，避免额外 doSync 往返拖延投递
	if at := e.activeAttempts[w.threadID]; at != nil && at.workerID == w.id {
		if at.cancel != nil {
			at.cancel()
		}
		delete(e.activeAttempts, w.threadID)
	}
	var res claimResult
	changedOpen := false
	err := e.commitLocked(func(s *txSession) error {
		type candidate struct {
			d       store.Delivery
			payload deliveryPayload
			rank    int
		}
		nowMs := e.clock().UTC().UnixMilli()
		for pass := 0; pass < 4; pass++ {
			open, err := s.ListOpenDeliveries(w.threadID)
			if err != nil {
				return err
			}
			candidates := make([]candidate, 0, len(open))
			for _, d := range open {
				if d.State != deliveryStatePending {
					continue
				}
				p := unmarshalDeliveryPayload(d.Payload)
				candidates = append(candidates, candidate{d: d, payload: p, rank: deliveryKindRank(d.Kind, p)})
			}
			sort.SliceStable(candidates, func(i, j int) bool {
				if candidates[i].rank != candidates[j].rank {
					return candidates[i].rank > candidates[j].rank
				}
				return candidates[i].d.Seq < candidates[j].d.Seq
			})
			retryAfterIdleStop := false
			for _, c := range candidates {
				if c.payload.NextRetryMs > nowMs {
					if c.d.Kind == deliveryKindStop && c.payload.Mode == "force" {
						// 强停退避期间保持屏障，不得放行普通消息
						return nil
					}
					continue
				}
				decision, err := e.validateDeliveryLocked(txDeliveryValidateReader{s: s}, s, c.d, c.payload, nowMs)
				if err != nil {
					return err
				}
				switch decision {
				case claimSupersede, claimDone:
					changedOpen = true
					continue
				case claimWait:
					// stop(ifIdle) 绝不抢占普通消息：先复验作废阻塞中的 ifIdle 行，再重试本轮 claim
					if isMessageDeliveryKind(c.d.Kind) {
						for _, sd := range open {
							if sd.Kind != deliveryKindStop || sd.State != deliveryStatePending || sd.ID == c.d.ID {
								continue
							}
							sp := unmarshalDeliveryPayload(sd.Payload)
							if sp.Mode == "force" {
								continue
							}
							dec, err := e.validateDeliveryLocked(txDeliveryValidateReader{s: s}, s, sd, sp, nowMs)
							if err != nil {
								return err
							}
							if dec == claimSupersede || dec == claimDone {
								changedOpen = true
								retryAfterIdleStop = true
								break
							}
						}
					}
					if retryAfterIdleStop {
						break
					}
					// 等待当前停机完成，不能在停机屏障内放行其他行
					return nil
				case claimRun:
				}
				if isMessageDeliveryKind(c.d.Kind) {
					th, _, ok := e.findThreadLocked(w.threadID)
					if !ok {
						if _, err := s.SetDeliveryState(c.d.ID, []string{deliveryStatePending}, deliveryStateSuperseded, "会话不存在", nowMs); err != nil {
							return err
						}
						continue
					}
					if th.Run == nil || th.Run.State != protocol.ThreadRunRunning {
						timeout := deliveryKindTimeout(c.d.Kind, c.payload)
						job := &deliveryJob{Delivery: c.d, Payload: c.payload, WorkerID: w.id, timeout: timeout}
						s.AfterCommit(func() {
							ctx, cancel := context.WithTimeout(e.ctx, timeout)
							job.ctx = ctx
							e.activeAttempts[w.threadID] = &deliveryAttemptState{
								workerID: w.id, deliveryID: c.d.ID, attempt: c.d.Attempt, generation: th.Generation, cancel: cancel,
							}
						})
						res.needEnsure = true
						res.job = job
						return nil
					}
				}
				th, _, ok := e.findThreadLocked(w.threadID)
				if !ok {
					return nil
				}
				turnBefore := intPtrCopy(e.threadStatuses[w.threadID].Turn)
				updated, ok, err := s.MarkDeliverySending(c.d.ID, th.Generation, turnBefore, nowMs)
				if err != nil {
					return err
				}
				if !ok {
					continue
				}
				timeout := deliveryKindTimeout(updated.Kind, c.payload)
				job := &deliveryJob{Delivery: updated, Payload: c.payload, WorkerID: w.id, timeout: timeout}
				s.AfterCommit(func() {
					ctx, cancel := context.WithTimeout(e.ctx, timeout)
					job.ctx = ctx
					e.activeAttempts[w.threadID] = &deliveryAttemptState{
						workerID: w.id, deliveryID: updated.ID, attempt: updated.Attempt, generation: updated.Generation, cancel: cancel,
					}
				})
				res.job = job
				return nil
			}
			if !retryAfterIdleStop {
				return nil
			}
		}
		return nil
	})
	if err != nil {
		log.Printf("[delivery] claim 会话 %s 失败：%v", w.threadID, err)
		if e.workers[w.threadID] == w {
			delete(e.workers, w.threadID)
		}
		return claimResult{exit: true}
	}
	if res.job == nil {
		if changedOpen {
			return claimResult{}
		}
		if e.workers[w.threadID] == w {
			delete(e.workers, w.threadID)
		}
		return claimResult{exit: true}
	}
	return res
}

func intPtrCopy(v *int) *int {
	if v == nil {
		return nil
	}
	cp := *v
	return &cp
}

func isMessageDeliveryKind(kind string) bool {
	return kind == deliveryKindDeliver || kind == deliveryKindFollowup || kind == deliveryKindReminder || kind == deliveryKindSchedule
}

// deliveryKindRank 返回控制优先级排序值：stop(force) > interrupt > keys > 普通消息/ifIdle。
func deliveryKindRank(kind string, p deliveryPayload) int {
	switch kind {
	case deliveryKindStop:
		if p.Mode == "force" {
			return 4
		}
		return 0
	case deliveryKindInterrupt:
		return 3
	case deliveryKindKeys:
		return 2
	default:
		return 1
	}
}

// kickThreadWorkerLocked 确保指定会话存在唯一 Worker（仅 runLoop 调用）。
func (e *Engine) kickThreadWorkerLocked(threadID string) {
	if strings.TrimSpace(threadID) == "" {
		return
	}
	if e.workers == nil {
		e.workers = make(map[string]*threadWorkerState)
	}
	if _, ok := e.workers[threadID]; ok {
		return
	}
	e.workerSeq++
	w := &threadWorkerState{id: e.workerSeq, threadID: threadID}
	e.workers[threadID] = w
	e.spawn(func(ctx context.Context) { e.runThreadWorker(w) })
}

// spawnPreemptWatch 控制抢占取消 attempt 后启动 3s 退让计时，超时隔离旧代。
func (e *Engine) spawnPreemptWatch(threadID string, workerID int64, deliveryID string, attempt int) {
	timeout := e.preemptTimeout
	if timeout <= 0 {
		timeout = controlPreemptTimeout
	}
	time.AfterFunc(timeout, func() {
		e.doSync(func() { e.enforcePreemptTimeoutLocked(threadID, workerID, deliveryID, attempt) })
	})
}

// enforcePreemptTimeoutLocked 旧 Worker 未在退让上限内收回写权时隔离旧代并强制 stop(force)。
func (e *Engine) enforcePreemptTimeoutLocked(threadID string, workerID int64, deliveryID string, attempt int) {
	at := e.activeAttempts[threadID]
	if at == nil || at.workerID != workerID || at.deliveryID != deliveryID || at.attempt != attempt {
		return
	}
	if at.cancel != nil {
		at.cancel()
	}
	delete(e.activeAttempts, threadID)
	if cur := e.workers[threadID]; cur != nil && cur.id == workerID {
		delete(e.workers, threadID)
	}
	if err := e.commitLocked(func(s *txSession) error {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.Run == nil {
			return nil
		}
		return e.enqueueStopTxLocked(s, threadID, th.Run.Generation, true, "isolate", timeNowMs(e))
	}); err != nil {
		log.Printf("[delivery] 隔离旧代强停入队失败 %s：%v", threadID, err)
	}
	e.kickThreadWorkerLocked(threadID)
}

// cancelActiveAttempt 取消会话当前在途 attempt（由控制类 afterCommit 调用）。
func (e *Engine) cancelActiveAttempt(threadID string) {
	at := e.activeAttempts[threadID]
	if at == nil {
		return
	}
	if at.cancel != nil {
		at.cancel()
	}
	e.spawnPreemptWatch(threadID, at.workerID, at.deliveryID, at.attempt)
}

// cancelActiveAttemptIf 仅当话题当前在途 attempt 属于本事务作废的行时才取消并启动抢占退让计时。
func (e *Engine) cancelActiveAttemptIf(threadID string, ids []string) {
	at := e.activeAttempts[threadID]
	if at == nil {
		return
	}
	matched := false
	for _, id := range ids {
		if id == at.deliveryID {
			matched = true
			break
		}
	}
	if !matched {
		return
	}
	if at.cancel != nil {
		at.cancel()
	}
	e.spawnPreemptWatch(threadID, at.workerID, at.deliveryID, at.attempt)
}

func timeNowMs(e *Engine) int64 { return e.clock().UTC().UnixMilli() }

func (e *Engine) finishDeliveryJob(job *deliveryJob, outcome deliveryOutcome) {
	// ack 写 SQLite 失败仅重试落库 ack，绝不重发终端 IO
	for {
		err := e.ackDelivery(job, outcome)
		if err == nil {
			return
		}
		log.Printf("[delivery] ack %s attempt=%d 落库失败，仅重试落库：%v", job.Delivery.ID, job.Delivery.Attempt, err)
		if errors.Is(err, errEngineStopped) || e.ctx.Err() != nil {
			return
		}
		timer := time.NewTimer(10 * time.Millisecond)
		select {
		case <-e.ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
	}
}

func (e *Engine) ackDelivery(job *deliveryJob, outcome deliveryOutcome) error {
	return e.commitOnLoop(func(s *txSession) error {
		nowMs := e.clock().UTC().UnixMilli()
		d, found, err := s.GetDelivery(job.Delivery.ID)
		if err != nil {
			return err
		}
		cleanupAttempt := func() {
			if at := e.activeAttempts[job.Delivery.ThreadID]; at != nil && at.deliveryID == job.Delivery.ID && at.attempt == job.Delivery.Attempt {
				if at.cancel != nil {
					at.cancel()
				}
				delete(e.activeAttempts, job.Delivery.ThreadID)
			}
		}
		if !found || d.Attempt != job.Delivery.Attempt || d.State != deliveryStateSending {
			s.AfterCommit(cleanupAttempt)
			return nil
		}
		// 取消/强停要求禁止再发且仅待对账的发送中追问：保持 sending 供重启确认
		dbPayload := unmarshalDeliveryPayload(d.Payload)
		if d.Kind == deliveryKindFollowup && (job.Payload.ReconcileOnly || dbPayload.ReconcileOnly) && outcome.State == "" {
			s.AfterCommit(cleanupAttempt)
			return nil
		}
		// 引擎停机/放弃结果：保持 sending 供重启对账
		if outcome.State == "" {
			s.AfterCommit(cleanupAttempt)
			return nil
		}
		ok, err := s.AckDelivery(d.ID, d.Attempt, outcome.State, outcome.Result, nowMs)
		if err != nil {
			return err
		}
		if !ok {
			s.AfterCommit(cleanupAttempt)
			return nil
		}
		if job.Payload.TaskID != "" && job.Payload.RetryEpoch > 0 {
			curEpoch, err := taskCurrentRetryEpochTx(s, job.Payload.TaskID)
			if err != nil {
				return err
			}
			if job.Payload.RetryEpoch < curEpoch {
				s.AfterCommit(cleanupAttempt)
				return nil
			}
		}
		if err := e.applyDeliveryOutcomeTx(s, d, job.Payload, outcome, nowMs); err != nil {
			return err
		}
		s.AfterCommit(cleanupAttempt)
		return nil
	})
}

// failTaskIfLatestMessageTx 仅当投递是任务最新有效消息类行时才将任务置为失败。
func (e *Engine) failTaskIfLatestMessageTx(s *txSession, d store.Delivery, reason string, nowMs int64) error {
	latest, err := e.isLatestMessageDeliveryTx(s, d)
	if err != nil || !latest {
		return err
	}
	_, _, err = e.failTaskInTx(s, d.TaskID, reason, nowMs)
	return err
}

// applyDeliveryOutcomeTx 在 ack 同一事务内处理各类 kind 的任务副作用与后续动作。
func (e *Engine) applyDeliveryOutcomeTx(s *txSession, d store.Delivery, p deliveryPayload, outcome deliveryOutcome, nowMs int64) error {
	switch d.Kind {
	case deliveryKindDeliver:
		switch outcome.State {
		case deliveryStateDone:
			if outcome.Generation > 0 {
				if err := s.SetTaskAttemptGeneration(d.TaskID, outcome.Generation); err != nil {
					return err
				}
			}
			if err := e.finishBoardLedgerDeliveryTx(s, d, p, nowMs); err != nil {
				return err
			}
			if err := e.applyAwaitBaselineIfLatestTx(s, d, p, outcome, nowMs); err != nil {
				return err
			}
			if p.BoardLedgerBoard == "" && p.BoardMaxSeq > 0 && p.BoardKey != "" {
				s.AfterCommit(func() { e.markBoardReadAfterDeliveryLocked(p) })
			}
		case deliveryStateFailed, deliveryStateIndeterminate:
			reason := outcome.Result
			if outcome.State == deliveryStateIndeterminate && reason == "" {
				reason = indeterminateDeliveryMessage
			}
			if err := e.failTaskIfLatestMessageTx(s, d, reason, nowMs); err != nil {
				return err
			}
		}
	case deliveryKindFollowup:
		switch outcome.State {
		case deliveryStateDone:
			if err := e.finishBoardLedgerDeliveryTx(s, d, p, nowMs); err != nil {
				return err
			}
			if err := e.applyAwaitBaselineIfLatestTx(s, d, p, outcome, nowMs); err != nil {
				return err
			}
		case deliveryStateFailed:
			if err := e.failTaskIfLatestMessageTx(s, d, outcome.Result, nowMs); err != nil {
				return err
			}
		case deliveryStateIndeterminate:
			latest, err := e.isLatestMessageDeliveryTx(s, d)
			if err != nil {
				return err
			}
			if latest {
				if err := e.handleUnsentFollowupTx(s, d, p, true, "", nowMs); err != nil {
					return err
				}
			}
		}
	case deliveryKindReminder:
		switch outcome.State {
		case deliveryStateDone:
			if err := e.finishBoardLedgerDeliveryTx(s, d, p, nowMs); err != nil {
				return err
			}
			if err := e.applyAwaitBaselineIfLatestTx(s, d, p, outcome, nowMs); err != nil {
				return err
			}
		case deliveryStateFailed:
			if err := e.failTaskIfLatestMessageTx(s, d, outcome.Result, nowMs); err != nil {
				return err
			}
		case deliveryStateIndeterminate:
			latest, err := e.isLatestMessageDeliveryTx(s, d)
			if err != nil {
				return err
			}
			if !latest {
				break
			}
			restored := false
			if p.PreviousAwait != nil {
				_, _, err := e.mutateTaskCondTx(s, d.TaskID, func(tk *protocol.DispatchTask) bool {
					if !protocol.IsPendingTaskStatus(tk.Status) || tk.Reply != nil {
						return false
					}
					v := *p.PreviousAwait
					tk.AwaitTurnAfter = &v
					restored = true
					return true
				})
				if err != nil {
					return err
				}
			}
			if !restored {
				if _, _, err := e.failTaskInTx(s, d.TaskID, deliveryLostMessage, nowMs); err != nil {
					return err
				}
			}
		}
	case deliveryKindSchedule:
		if outcome.State == deliveryStateIndeterminate {
			s.AfterCommit(func() {
				log.Printf("[schedule] 定时任务 %s 批次 %s 投递状态不明，不重放", p.ScheduleID, p.BatchID)
				e.toastLocked("定时任务投递状态不明，请检查终端后手动重跑", "")
			})
		}
	case deliveryKindInterrupt:
		if outcome.State != deliveryStateDone {
			// interrupt 失败：隔离旧代（强制入队 stop(force)）
			s.AfterCommit(func() {
				th, _, ok := e.findThreadLocked(d.ThreadID)
				if !ok || th.Run == nil {
					return
				}
				_ = e.commitOnLoop(func(tx *txSession) error {
					return e.enqueueStopTxLocked(tx, d.ThreadID, th.Run.Generation, true, "interrupt-failed", e.clock().UTC().UnixMilli())
				})
			})
		}
	case deliveryKindStop:
		if outcome.State == deliveryStateDone {
			gen := p.Generation
			_, changed, err := e.mutateThreadTxLocked(s, d.ThreadID, func(cur *protocol.Thread) bool {
				if cur.Run == nil || cur.Run.Generation != gen {
					return false
				}
				cur.Run = nil
				return true
			})
			if err != nil {
				return err
			}
			s.AfterCommit(func() {
				if changed {
					e.notifyThreadStoppedLocked(d.ThreadID, gen, nil)
				}
				e.flushThreadQueueLocked(d.ThreadID)
				e.kickThreadWorkerLocked(d.ThreadID)
			})
		} else if outcome.State == deliveryStateFailed {
			// 保留 stopping 屏障，回退 pending 后按退避时间在高优队列独立重试
			delay := e.stopRetryDelay(d.Attempt)
			p.NextRetryMs = nowMs + delay.Milliseconds()
			if err := s.UpdateDeliveryPayload(d.ID, marshalDeliveryPayload(p), nowMs); err != nil {
				return err
			}
			if _, err := s.SetDeliveryState(d.ID, []string{deliveryStateFailed}, deliveryStatePending, "", nowMs); err != nil {
				return err
			}
			s.AfterCommit(func() {
				e.notifyThreadStoppedLocked(d.ThreadID, p.Generation, errors.New(outcome.Result))
				time.AfterFunc(delay, func() {
					e.doSync(func() { e.kickThreadWorkerLocked(d.ThreadID) })
				})
			})
		}
	case deliveryKindKeys:
		if outcome.State == deliveryStateDone {
			s.AfterCommit(func() {
				e.markConversationReadToLatestLocked(d.ThreadID)
				e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: d.ThreadID})
			})
		}
	}
	if outcome.TerminalName != "" && d.Kind != deliveryKindStop && d.Kind != deliveryKindInterrupt {
		term := outcome.TerminalName
		s.AfterCommit(func() { e.scheduleBotStateRefresh(term) })
	}
	return nil
}

func (e *Engine) stopRetryDelay(attempt int) time.Duration {
	base := e.stopRetryBaseDelay
	if base <= 0 {
		base = defaultStopRetryBaseDelay
	}
	if attempt < 1 {
		attempt = 1
	}
	if attempt > stopMaxAttempts {
		attempt = stopMaxAttempts
	}
	delay := base * time.Duration(1<<(attempt-1))
	if delay > stopRetryMaxDelay {
		delay = stopRetryMaxDelay
	}
	return delay
}

// isLatestMessageDeliveryTx 判断该投递是否为任务最新有效消息类行（旧行迟到 ack 不得覆盖新行基线）。
func (e *Engine) isLatestMessageDeliveryTx(s *txSession, d store.Delivery) (bool, error) {
	latest, found, err := latestMessageDeliveryRowTx(s.TaskTx, d.TaskID)
	if err != nil {
		return false, err
	}
	return !found || latest.Seq <= d.Seq, nil
}

// applyAwaitBaselineIfLatestTx 仅在该投递是任务最新有效消息类行时更新 AwaitTurnAfter。
func (e *Engine) applyAwaitBaselineIfLatestTx(s *txSession, d store.Delivery, p deliveryPayload, outcome deliveryOutcome, nowMs int64) error {
	latest, found, err := latestMessageDeliveryRowTx(s.TaskTx, d.TaskID)
	if err != nil {
		return err
	}
	if !found || latest.Seq != d.Seq {
		return nil
	}
	baseline := 0
	if outcome.Baseline != nil {
		baseline = *outcome.Baseline
	} else if d.TurnBefore != nil {
		baseline = *d.TurnBefore
	}
	_, _, err = e.mutateTaskCondTx(s, d.TaskID, func(tk *protocol.DispatchTask) bool {
		if !protocol.IsPendingTaskStatus(tk.Status) || tk.Reply != nil {
			return false
		}
		if tk.Status != protocol.TaskStatusRunning {
			return false
		}
		b := baseline
		tk.AwaitTurnAfter = &b
		return true
	})
	return err
}

func latestMessageDeliveryRowTx(tx store.TaskTx, taskID string) (store.Delivery, bool, error) {
	if strings.TrimSpace(taskID) == "" {
		return store.Delivery{}, false, nil
	}
	rows, err := tx.ListDeliveriesForTask(taskID)
	if err != nil {
		return store.Delivery{}, false, err
	}
	var best store.Delivery
	found := false
	for _, d := range rows {
		if d.Kind != deliveryKindDeliver && d.Kind != deliveryKindFollowup && d.Kind != deliveryKindReminder {
			continue
		}
		if d.State == deliveryStateSuperseded {
			continue
		}
		if !found || d.Seq > best.Seq {
			best = d
			found = true
		}
	}
	return best, found, nil
}

func (e *Engine) markBoardReadAfterDeliveryLocked(p deliveryPayload) {
	if p.BoardKey == "" || p.BoardMaxSeq <= 0 || p.ThreadID == "" {
		return
	}
	_ = e.store.MarkBoardRead(p.BoardKey, p.ThreadID, p.BoardMaxSeq)
}

// notifyThreadStoppedLocked 唤醒等待指定代次停机的调用方。
func (e *Engine) notifyThreadStoppedLocked(threadID string, generation int, err error) {
	waiters := e.stopWaiters[threadID]
	if len(waiters) == 0 {
		return
	}
	kept := waiters[:0]
	for _, w := range waiters {
		if w.generation == generation {
			select {
			case w.ch <- err:
			default:
			}
			continue
		}
		kept = append(kept, w)
	}
	if len(kept) == 0 {
		delete(e.stopWaiters, threadID)
	} else {
		e.stopWaiters[threadID] = kept
	}
}

func (e *Engine) waitThreadStop(ctx context.Context, threadID string, generation int) error {
	ch := make(chan error, 1)
	alreadyCleared := false
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.Run == nil || th.Run.Generation != generation {
			alreadyCleared = true
			return
		}
		e.stopWaiters[threadID] = append(e.stopWaiters[threadID], &threadStopWaiter{generation: generation, ch: ch})
	}) {
		return errEngineStopped
	}
	if alreadyCleared {
		return nil
	}
	select {
	case err := <-ch:
		return err
	case <-ctx.Done():
		return ctx.Err()
	case <-e.stopCh:
		return errEngineStopped
	}
}

// blockedFingerprint 计算当前 blocked 权限/提问请求的稳定指纹。
func blockedFingerprint(st protocol.BotRuntimeStatus) string {
	if st.Blocked == nil || st.State != protocol.BotStateBlocked {
		return ""
	}
	msg := ""
	if st.Blocked.Message != nil {
		msg = *st.Blocked.Message
	}
	since, turn := int64(0), 0
	if st.StatusSince != nil {
		since = st.StatusSince.UnixMilli()
	}
	if st.Turn != nil {
		turn = *st.Turn
	}
	return fmt.Sprintf("%s|%s|%d|%d", st.Blocked.Kind, msg, turn, since)
}

// taskRetryEpochValue 返回任务有效重试轮次：tasks.retry_epoch 唯一真相源，0 视为首次投递轮次 1。
func taskRetryEpochValue(epoch int) int {
	if epoch < 1 {
		return 1
	}
	return epoch
}

// taskCurrentRetryEpochTx 返回任务当前重试轮次（来自 tasks.retry_epoch 列）。
func taskCurrentRetryEpochTx(s *txSession, taskID string) (int, error) {
	epoch, err := s.TaskRetryEpoch(taskID)
	if err != nil {
		return 0, err
	}
	return taskRetryEpochValue(epoch), nil
}

// deliveryValidateReader 校验投递时的只读数据源：claim 走事务会话，发送前复验走引擎镜像与只读池。
type deliveryValidateReader interface {
	getDelivery(id string) (store.Delivery, bool, error)
	getTask(id string) (protocol.DispatchTask, bool, error)
	listDeliveriesForTask(taskID string) ([]store.Delivery, error)
	taskRetryEpoch(taskID string) (int, error)
	getSchedule(id string) (protocol.BotSchedule, bool, error)
	schedulePauseVersion(scheduleID string) (int64, error)
	listOpenDeliveries(threadID string) ([]store.Delivery, error)
}

type txDeliveryValidateReader struct{ s *txSession }

func (r txDeliveryValidateReader) getDelivery(id string) (store.Delivery, bool, error) {
	return r.s.GetDelivery(id)
}
func (r txDeliveryValidateReader) getTask(id string) (protocol.DispatchTask, bool, error) {
	rec, found, err := r.s.GetTask(id)
	return rec.Task, found, err
}
func (r txDeliveryValidateReader) listDeliveriesForTask(taskID string) ([]store.Delivery, error) {
	return r.s.ListDeliveriesForTask(taskID)
}
func (r txDeliveryValidateReader) taskRetryEpoch(taskID string) (int, error) {
	return r.s.TaskRetryEpoch(taskID)
}
func (r txDeliveryValidateReader) getSchedule(id string) (protocol.BotSchedule, bool, error) {
	return r.s.GetSchedule(id)
}
func (r txDeliveryValidateReader) schedulePauseVersion(scheduleID string) (int64, error) {
	return r.s.SchedulePauseVersion(scheduleID)
}
func (r txDeliveryValidateReader) listOpenDeliveries(threadID string) ([]store.Delivery, error) {
	return r.s.ListOpenDeliveries(threadID)
}

type mirrorDeliveryValidateReader struct{ e *Engine }

func (r mirrorDeliveryValidateReader) getDelivery(id string) (store.Delivery, bool, error) {
	return r.e.store.GetDelivery(id)
}
func (r mirrorDeliveryValidateReader) getTask(id string) (protocol.DispatchTask, bool, error) {
	for _, tk := range r.e.tasks {
		if tk.ID == id {
			return cloneTaskSnapshot(tk), true, nil
		}
	}
	return protocol.DispatchTask{}, false, nil
}
func (r mirrorDeliveryValidateReader) listDeliveriesForTask(taskID string) ([]store.Delivery, error) {
	return r.e.store.ListDeliveriesForTask(taskID)
}
func (r mirrorDeliveryValidateReader) taskRetryEpoch(taskID string) (int, error) {
	return r.e.store.TaskRetryEpoch(taskID)
}
func (r mirrorDeliveryValidateReader) getSchedule(id string) (protocol.BotSchedule, bool, error) {
	for _, sc := range r.e.schedules {
		if sc.ID == id {
			return sc, true, nil
		}
	}
	return protocol.BotSchedule{}, false, nil
}
func (r mirrorDeliveryValidateReader) schedulePauseVersion(scheduleID string) (int64, error) {
	return r.e.store.LoadSchedulePauseVersion(scheduleID), nil
}
func (r mirrorDeliveryValidateReader) listOpenDeliveries(threadID string) ([]store.Delivery, error) {
	return r.e.store.ListOpenDeliveries(threadID)
}

// validateDeliveryLocked 统一的投递校验口径：claim 与发送前复验共用；s 为 nil 时只做只读判定不改库。
func (e *Engine) validateDeliveryLocked(r deliveryValidateReader, s *txSession, d store.Delivery, p deliveryPayload, nowMs int64) (claimDecision, error) {
	supersede := func(reason string) (claimDecision, error) {
		if s == nil {
			return claimSupersede, nil
		}
		_, err := s.SetDeliveryState(d.ID, []string{deliveryStatePending, deliveryStateSending}, deliveryStateSuperseded, reason, nowMs)
		if err != nil {
			return claimSupersede, err
		}
		return claimSupersede, nil
	}
	rejectTask := func(taskID, reason string) (claimDecision, error) {
		if s != nil && strings.TrimSpace(taskID) != "" {
			if _, _, err := e.failTaskInTx(s, taskID, reason, nowMs); err != nil {
				return claimSupersede, err
			}
		}
		return supersede(reason)
	}
	validateTaskPartiesEpoch := func(th protocol.Thread, task protocol.DispatchTask) (claimDecision, error, bool) {
		if err := e.deliveryTaskPartiesErrLocked(th, task); err != nil {
			dec, rejectErr := rejectTask(task.ID, err.Error())
			return dec, rejectErr, false
		}
		epoch, err := r.taskRetryEpoch(p.TaskID)
		if err != nil {
			return claimSupersede, err, false
		}
		if taskRetryEpochValue(epoch) != p.RetryEpoch {
			dec, rejectErr := rejectTask(task.ID, "任务重试轮次已变化")
			return dec, rejectErr, false
		}
		return claimRun, nil, true
	}
	th, _, thOK := e.findThreadLocked(d.ThreadID)
	if isMessageDeliveryKind(d.Kind) {
		if thOK && th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
			return claimWait, nil
		}
		if err := e.deliveryThreadTargetErrLocked(th, thOK); err != nil {
			return rejectTask(p.TaskID, err.Error())
		}
	}
	switch d.Kind {
	case deliveryKindDeliver:
		task, found, err := r.getTask(p.TaskID)
		if err != nil {
			return claimSupersede, err
		}
		if !found || task.Status != protocol.TaskStatusRunning || task.ConversationID() != d.ThreadID {
			return supersede("任务已取消或结束")
		}
		if dec, err, ok := validateTaskPartiesEpoch(th, task); !ok {
			return dec, err
		}
		rows, err := r.listDeliveriesForTask(p.TaskID)
		if err != nil {
			return claimSupersede, err
		}
		for _, row := range rows {
			if row.Kind == deliveryKindDeliver && row.State != deliveryStateSuperseded && row.Seq > d.Seq {
				return supersede("存在更新的投递行")
			}
		}
		return claimRun, nil
	case deliveryKindFollowup:
		task, found, err := r.getTask(p.TaskID)
		if err != nil {
			return claimSupersede, err
		}
		if !found {
			return supersede("任务不存在")
		}
		if err := e.deliveryTaskPartiesErrLocked(th, task); err != nil {
			return rejectTask(task.ID, err.Error())
		}
		if !taskHasFollowUp(task, p.FollowUpID) {
			return supersede("追问已被处理")
		}
		switch {
		case task.Status == protocol.TaskStatusCancelled:
			if s == nil {
				return claimSupersede, nil
			}
			if _, err := supersede("原任务已取消"); err != nil {
				return claimSupersede, err
			}
			if err := e.handleUnsentFollowupTx(s, d, p, false, "", nowMs); err != nil {
				return claimSupersede, err
			}
			return claimDone, nil
		case task.Status == protocol.TaskStatusCompleted || task.Reply != nil:
			if s == nil {
				return claimSupersede, nil
			}
			if _, err := supersede("原任务已回复"); err != nil {
				return claimSupersede, err
			}
			if err := e.handleUnsentFollowupTx(s, d, p, false, "", nowMs); err != nil {
				return claimSupersede, err
			}
			return claimDone, nil
		case task.Status != protocol.TaskStatusRunning:
			return supersede("原任务已结束")
		}
		epoch, err := r.taskRetryEpoch(p.TaskID)
		if err != nil {
			return claimSupersede, err
		}
		if taskRetryEpochValue(epoch) != p.RetryEpoch {
			return supersede("任务重试轮次已变化")
		}
		return claimRun, nil
	case deliveryKindReminder:
		task, found, err := r.getTask(p.TaskID)
		if err != nil {
			return claimSupersede, err
		}
		if !found || task.Status != protocol.TaskStatusRunning || task.Reply != nil {
			return supersede("任务已结束或已回复")
		}
		if dec, err, ok := validateTaskPartiesEpoch(th, task); !ok {
			return dec, err
		}
		return claimRun, nil
	case deliveryKindSchedule:
		sched, found, err := r.getSchedule(p.ScheduleID)
		if err != nil {
			return claimSupersede, err
		}
		if !found {
			return supersede("定时任务已删除")
		}
		curPause, err := r.schedulePauseVersion(p.ScheduleID)
		if err != nil {
			return claimSupersede, err
		}
		if curPause != p.PauseVersion {
			return supersede("定时任务暂停版本已变化")
		}
		if p.BatchID != "" && p.BatchID != fmt.Sprintf("%s:%d:%d", sched.ID, sched.FireCount, sched.SessionEpoch) {
			return supersede("定时任务批次已变化")
		}
		if !p.ScheduleManual && !sched.Enabled && !p.AutoDisabledEnd {
			return supersede("定时任务已暂停")
		}
		if !thOK || !th.IsOpen() {
			return supersede("目标会话已关闭")
		}
		return claimRun, nil
	case deliveryKindInterrupt:
		if !thOK || th.Run == nil || th.Run.Generation != p.Generation || d.Generation != p.Generation {
			return supersede("运行代次已变化")
		}
		if p.TaskID != "" {
			_, found, err := r.getTask(p.TaskID)
			if err != nil {
				return claimSupersede, err
			}
			if !found {
				return supersede("目标任务不存在")
			}
			epoch, err := r.taskRetryEpoch(p.TaskID)
			if err != nil {
				return claimSupersede, err
			}
			if taskRetryEpochValue(epoch) != p.RetryEpoch {
				return supersede("目标轮次已变化")
			}
		}
		return claimRun, nil
	case deliveryKindStop:
		if !thOK || th.Run == nil || th.Run.Generation != p.Generation || d.Generation != p.Generation {
			if s != nil {
				s.AfterCommit(func() { e.notifyThreadStoppedLocked(d.ThreadID, p.Generation, nil) })
			}
			return supersede("运行代次已清空")
		}
		if p.Mode == "ifIdle" {
			invalid := false
			for _, tk := range e.tasks {
				if tk.ThreadID == d.ThreadID && protocol.IsPendingTaskStatus(tk.Status) {
					invalid = true
					break
				}
			}
			if !invalid {
				open, err := r.listOpenDeliveries(d.ThreadID)
				if err != nil {
					return claimSupersede, err
				}
				for _, row := range open {
					if row.Seq > d.Seq && (row.State == deliveryStatePending || row.State == deliveryStateSending) {
						invalid = true
						break
					}
				}
			}
			if !invalid {
				st, ok := e.threadStatuses[d.ThreadID]
				if !ok || st.StatusSince == nil || st.StatusSince.UnixMilli() != p.StatusSinceMs {
					invalid = true
				}
			}
			if invalid {
				if _, err := supersede("ifIdle 条件已失效"); err != nil {
					return claimSupersede, err
				}
				if s != nil {
					_, _, err := e.mutateThreadTxLocked(s, d.ThreadID, func(cur *protocol.Thread) bool {
						if cur.Run == nil || cur.Run.Generation != p.Generation || cur.Run.State != protocol.ThreadRunStopping {
							return false
						}
						run := *cur.Run
						run.State = protocol.ThreadRunRunning
						cur.Run = &run
						return true
					})
					if err != nil {
						return claimSupersede, err
					}
				}
				return claimDone, nil
			}
		}
		return claimRun, nil
	case deliveryKindKeys:
		if !thOK || th.Run == nil || th.Run.Generation != p.Generation || d.Generation != p.Generation {
			return supersede("运行代次已变化")
		}
		if p.BlockedPrint == "" || blockedFingerprint(e.threadStatuses[d.ThreadID]) != p.BlockedPrint {
			return supersede("阻塞请求指纹已变化")
		}
		return claimRun, nil
	}
	return supersede("未知投递类型")
}

// deliveryTaskPartiesErrLocked 校验项目内协作任务双方（上游/直接发送方与目标 Bot）仍为活跃项目成员。
func (e *Engine) deliveryTaskPartiesErrLocked(th protocol.Thread, task protocol.DispatchTask) error {
	projectID := ptrValue(th.ProjectID)
	if projectID == "" {
		return nil
	}
	project, found := e.findProjectLocked(projectID)
	if !found || project.Status != protocol.ProjectStatusActive {
		return fmt.Errorf("会话所属项目已归档或正在归档")
	}
	target, ok := e.findBotLocked(task.BotID)
	if !ok || !isBotProjectMember(project, target) {
		return fmt.Errorf("目标 Bot 已不是项目成员")
	}
	for _, id := range []string{ptrValue(task.FromBotID), ptrValue(task.SenderBotID)} {
		if id == "" || id == task.BotID {
			continue
		}
		bot, exists := e.findBotLocked(id)
		if !exists || !isBotProjectMember(project, bot) {
			return fmt.Errorf("协作上游已不是项目成员")
		}
	}
	return nil
}

func (e *Engine) deliveryThreadTargetErrLocked(th protocol.Thread, ok bool) error {
	if !ok {
		return fmt.Errorf("会话不存在")
	}
	if !th.IsOpen() {
		return fmt.Errorf("会话已关闭")
	}
	if projectID := ptrValue(th.ProjectID); projectID != "" {
		project, found := e.findProjectLocked(projectID)
		if !found || project.Status != protocol.ProjectStatusActive {
			return fmt.Errorf("会话所属项目已归档或正在归档")
		}
		if bot, found := e.findBotLocked(th.BotID); !found || !isBotProjectMember(project, bot) {
			return fmt.Errorf("会话成员已不在项目中")
		}
	}
	return nil
}

func taskHasFollowUp(tk protocol.DispatchTask, id string) bool {
	for _, fu := range tk.FollowUps {
		if fu.ID == id {
			return true
		}
	}
	return false
}

// failTaskInTx 在同一事务内标记任务失败，并把回流/通知等外部副作用推迟到提交后。
func (e *Engine) failTaskInTx(s *txSession, taskID, reason string, nowMs int64) (protocol.DispatchTask, bool, error) {
	if strings.TrimSpace(taskID) == "" {
		return protocol.DispatchTask{}, false, nil
	}
	memSteps := e.taskStepsLocked(taskID)
	nowTS := protocol.NewTimestamp(time.UnixMilli(nowMs).UTC())
	updated, ok, err := e.mutateTaskCondTx(s, taskID, func(tk *protocol.DispatchTask) bool {
		if !protocol.IsPendingTaskStatus(tk.Status) {
			return false
		}
		if len(memSteps) > 0 {
			tk.Steps = append([]protocol.TaskStep(nil), memSteps...)
		}
		tk.Status = protocol.TaskStatusFailed
		tk.CompletedAt = &nowTS
		r := reason
		tk.ErrorMessage = &r
		return true
	})
	if err != nil || !ok {
		return updated, ok, err
	}
	if err := e.routeFailedOrCancelledTaskTx(s, updated, false, reason); err != nil {
		return protocol.DispatchTask{}, false, err
	}
	s.AfterCommit(func() {
		e.archiveTopicTaskLocked(updated)
		e.clearWorkingBadgeIfIdleLocked(updated)
		e.forwardFailureToIMIfNeededLocked(updated, reason)
		if bot, found := e.findBotLocked(updated.BotID); found {
			r := reason
			var convID *string
			if updated.ThreadID != "" && updated.ThreadID != bot.ID {
				cid := updated.ThreadID
				convID = &cid
			}
			e.notifyLocked(bot, protocol.BotNotificationKind{Kind: protocol.NotifyKindTaskFailed, Reason: &r}, convID)
		}
		e.flushThreadQueueLocked(updated.ThreadID)
	})
	return updated, true, nil
}

// createFollowupTaskTx 依据原任务与追问生成新的任务（保留附件与来源）。
func (e *Engine) createFollowupTaskTx(s *txSession, orig protocol.DispatchTask, fu protocol.TaskFollowUp, status string, errMsg string, now time.Time) (protocol.DispatchTask, error) {
	ts := protocol.NewTimestamp(now)
	task := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         orig.BotID,
		BotName:       orig.BotName,
		Prompt:        fu.Prompt,
		DisplayPrompt: fu.DisplayPrompt,
		Segments:      append([]protocol.MessageSegment(nil), fu.Segments...),
		Attachments:   fu.Attachments,
		FromBotID:     orig.FromBotID,
		SenderBotID:   orig.SenderBotID,
		FromThreadID:  orig.FromThreadID,
		RootTaskID:    orig.RootTaskID,
		ParentTaskID:  orig.ParentTaskID,
		RelayDepth:    orig.RelayDepth,
		ThreadID:      orig.ThreadID,
		TurnID:        newTurnID(now),
		IMSource:      orig.IMSource,
		CreatedAt:     ts,
		Status:        status,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if status == protocol.TaskStatusFailed {
		task.CompletedAt = &ts
		msg := errMsg
		task.ErrorMessage = &msg
	}
	rec, err := s.PutTask(task)
	if err != nil {
		return protocol.DispatchTask{}, err
	}
	e.applyTaskUpsertMemoryLocked(task, rec.Seq)
	return task, nil
}

// handleUnsentFollowupTx 按原任务当前终态处置未发出/结果不明的追问。
func (e *Engine) handleUnsentFollowupTx(s *txSession, d store.Delivery, p deliveryPayload, indeterminate bool, reason string, nowMs int64) error {
	rec, found, err := s.GetTask(p.TaskID)
	if err != nil || !found {
		return err
	}
	orig := rec.Task
	if p.FollowUpID != "" {
		kept := make([]protocol.TaskFollowUp, 0, len(orig.FollowUps))
		removed := false
		for _, fu := range orig.FollowUps {
			if fu.ID == p.FollowUpID {
				removed = true
				continue
			}
			kept = append(kept, fu)
		}
		if removed {
			updated, _, err := e.mutateTaskCondTx(s, orig.ID, func(tk *protocol.DispatchTask) bool {
				next := make([]protocol.TaskFollowUp, 0, len(tk.FollowUps))
				changed := false
				for _, fu := range tk.FollowUps {
					if fu.ID == p.FollowUpID {
						changed = true
						continue
					}
					next = append(next, fu)
				}
				if !changed {
					return false
				}
				tk.FollowUps = next
				return true
			})
			if err != nil {
				return err
			}
			if updated.ID != "" {
				orig = updated
			}
		}
	}
	fu := protocol.TaskFollowUp{}
	if p.FollowUp != nil {
		fu = *p.FollowUp
	} else {
		now := time.UnixMilli(nowMs).UTC()
		fu = protocol.TaskFollowUp{ID: p.FollowUpID, Prompt: p.Message, CreatedAt: protocol.NewTimestamp(now)}
	}
	now := time.UnixMilli(nowMs).UTC()
	msg := reason
	if indeterminate && msg == "" {
		msg = indeterminateDeliveryMessage
	}
	switch {
	case orig.Status == protocol.TaskStatusCancelled:
		if indeterminate {
			if _, err := e.createFollowupTaskTx(s, orig, fu, protocol.TaskStatusFailed, msg, now); err != nil {
				return err
			}
		}
	case orig.Status == protocol.TaskStatusCompleted || orig.Reply != nil:
		status := protocol.TaskStatusQueued
		if indeterminate {
			status = protocol.TaskStatusFailed
		}
		newTask, err := e.createFollowupTaskTx(s, orig, fu, status, msg, now)
		if err != nil {
			return err
		}
		if status == protocol.TaskStatusQueued {
			threadID := newTask.ThreadID
			s.AfterCommit(func() {
				e.completeRepliedTasksLocked()
				e.flushThreadQueueLocked(threadID)
			})
		}
	case orig.Status == protocol.TaskStatusRunning && orig.Reply == nil:
		if indeterminate {
			if _, err := e.createFollowupTaskTx(s, orig, fu, protocol.TaskStatusFailed, msg, now); err != nil {
				return err
			}
			_, _, err := e.mutateTaskCondTx(s, orig.ID, func(tk *protocol.DispatchTask) bool {
				if tk.Status != protocol.TaskStatusRunning || tk.Reply != nil || tk.AwaitTurnAfter != nil {
					return false
				}
				b := 0
				if d.TurnBefore != nil {
					b = *d.TurnBefore
				}
				tk.AwaitTurnAfter = &b
				return true
			})
			if err != nil {
				return err
			}
		}
	default:
		if indeterminate {
			if _, err := e.createFollowupTaskTx(s, orig, fu, protocol.TaskStatusFailed, msg, now); err != nil {
				return err
			}
		}
	}
	return nil
}

func (e *Engine) ensureSessionForJob(job *deliveryJob) (protocol.Thread, protocol.Bot, protocol.ExternalAgent, ensureSessionResult, error) {
	if job == nil {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, errDeliveryInvalid
	}
	ctx := job.ctx
	if ctx == nil {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(e.ctx, deliveryIOTimeout)
		defer cancel()
	}
	validate := func() error { return e.validateAttemptBeforeIO(job) }
	thread, bot, agent, res, err := e.ensureThreadSessionForWorker(ctx, job.Delivery.ThreadID, validate)
	ctxCanceled := errors.Is(ctx.Err(), context.Canceled)
	if err != nil {
		e.clearDeliveryAttempt(job)
		if ctxCanceled {
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, context.Canceled
		}
	}
	return thread, bot, agent, res, err
}

// clearDeliveryAttempt 清理指定 job 注册的在途 attempt 状态（确保冷启动结束或失败后不残留）。
func (e *Engine) clearDeliveryAttempt(job *deliveryJob) {
	if job == nil {
		return
	}
	e.doSync(func() {
		at := e.activeAttempts[job.Delivery.ThreadID]
		if at == nil || at.workerID != job.WorkerID || at.deliveryID != job.Delivery.ID || at.attempt != job.Delivery.Attempt {
			return
		}
		if at.cancel != nil {
			at.cancel()
		}
		delete(e.activeAttempts, job.Delivery.ThreadID)
	})
}

func (e *Engine) validateAttemptBeforeIO(job *deliveryJob) error {
	if job == nil {
		return errDeliveryInvalid
	}
	invalid := false
	if !e.doSync(func() {
		reader := mirrorDeliveryValidateReader{e: e}
		cur, ok, err := reader.getDelivery(job.Delivery.ID)
		if err != nil || !ok {
			invalid = true
			return
		}
		dec, err := e.validateDeliveryLocked(reader, nil, cur, job.Payload, timeNowMs(e))
		if err != nil || dec != claimRun {
			invalid = true
		}
	}) {
		return errDeliveryInvalid
	}
	if invalid {
		return errDeliveryInvalid
	}
	return nil
}

func (e *Engine) supersedeSendingDelivery(job *deliveryJob, reason string) {
	_ = e.commitOnLoop(func(s *txSession) error {
		_, err := s.SetDeliveryState(job.Delivery.ID, []string{deliveryStateSending}, deliveryStateSuperseded, reason, e.clock().UTC().UnixMilli())
		return err
	})
}

func (e *Engine) failPendingDelivery(job *deliveryJob, cause error) {
	if job == nil {
		return
	}
	_ = e.commitOnLoop(func(s *txSession) error {
		nowMs := e.clock().UTC().UnixMilli()
		ok, err := s.SetDeliveryState(job.Delivery.ID, []string{deliveryStatePending}, deliveryStateFailed, cause.Error(), nowMs)
		if err != nil || !ok {
			return err
		}
		p := job.Payload
		switch job.Delivery.Kind {
		case deliveryKindDeliver, deliveryKindFollowup, deliveryKindReminder:
			if _, _, err := e.failTaskInTx(s, p.TaskID, cause.Error(), nowMs); err != nil {
				return err
			}
		case deliveryKindSchedule:
			s.AfterCommit(func() { e.toastLocked(fmt.Sprintf("定时任务启动失败：%v", cause), "") })
		}
		return nil
	})
}

// ensureThreadSessionForWorker 确保会话终端运行（仅由该会话唯一 Worker 调用）：
// 仅开放且 Run 为空的会话启动新一代；启动后按代次 CAS 推进 running，失败立即回收新终端；仅确认外部会话恢复失败才清空绑定冷启动。
func (e *Engine) ensureThreadSessionForWorker(ctx context.Context, threadID string, validate func() error) (protocol.Thread, protocol.Bot, protocol.ExternalAgent, ensureSessionResult, error) {
	if e.runtime == nil {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("未配置 herdr 运行时")
	}
	thread, bot, agent, found := e.threadRuntimeTarget(threadID)
	if !found {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("会话不存在：%s", threadID)
	}
	if exe := agent.ExecutableName(); exe != "" && !e.isAgentInstalledRechecked(ctx, exe) {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("本机未安装 %s", agent.Name)
	}
	// Run 为空时按下一代预准备运行目录，使新代次终端启动前配置已带上新 TerminalName
	preparedKey := ""
	if thread.Run == nil {
		next := thread
		next.Generation = thread.Generation + 1
		if err := e.prepareThreadWorkspace(next, bot, agent); err != nil {
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
		}
		preparedKey = protocol.ThreadTerminalName(next.ID, max(next.Generation, 1))
	}
	if thread.Run != nil {
		switch thread.Run.State {
		case protocol.ThreadRunStopping:
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("会话正在停止或重置，请稍后重试")
		case protocol.ThreadRunStarting:
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("会话 %s 正在启动，请稍后重试", threadID)
		case protocol.ThreadRunRunning:
			st, err := e.runtime.QueryTerminalStatusChecked(ctx, thread.Run.TerminalName)
			if err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("查询终端状态失败：%w", err)
			}
			if st.State != protocol.BotStateOffline {
				if err := e.prepareThreadWorkspace(thread, bot, agent); err != nil {
					return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
				}
				return thread, bot, agent, ensureSessionResult{DidStart: false}, nil
			}
			var clearErr error
			if !e.doSync(func() {
				_, clearErr = e.clearThreadRunLocked(threadID, thread.Run.Generation)
			}) {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("引擎正在停止")
			}
			if clearErr != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, clearErr
			}
			latest, _, _, ok := e.threadRuntimeTarget(threadID)
			if !ok {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("会话不存在：%s", threadID)
			}
			thread = latest
		default:
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("会话 %s 执行意图状态无效", threadID)
		}
	}
	integration := agent.Integration
	coldStart := false
	newSession := false
	session := thread.Session
	switch integration {
	case protocol.IntegrationClaudeCode, protocol.IntegrationPi:
		if session.State != protocol.ThreadSessionBound || strings.TrimSpace(session.ExternalID) == "" {
			session = preallocatedSession(integration)
			coldStart = true
			newSession = true
			if err := e.syncThreadSession(threadID, session); err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
			}
		} else {
			newSession = thread.Generation == 0
		}
	case protocol.IntegrationCodex, protocol.IntegrationAgy:
		if session.State != protocol.ThreadSessionBound || strings.TrimSpace(session.ExternalID) == "" {
			session = protocol.ThreadSession{Integration: string(integration), State: protocol.ThreadSessionPending}
			coldStart = true
			newSession = true
			if err := e.syncThreadSession(threadID, session); err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
			}
		}
	default:
		newSession = session.State != protocol.ThreadSessionBound
		coldStart = newSession
	}
	thread.Session = session
	helpers := e.currentHelpers()
	sharedWS := filepath.Join(e.store.RootDir(), "bots", store.BotsSharedDirName)
	trustPrompt := adapter.StartupTrustPromptFor(integration)

	launch := func(isNew bool) (protocol.Thread, error) {
		if validate != nil {
			if err := validate(); err != nil {
				return protocol.Thread{}, err
			}
		}
		var started protocol.Thread
		var beginErr error
		if !e.doSync(func() {
			started, beginErr = e.beginThreadRunStartingLocked(threadID)
		}) {
			return protocol.Thread{}, fmt.Errorf("引擎正在停止")
		}
		if beginErr != nil {
			return protocol.Thread{}, beginErr
		}
		if started.Run == nil {
			return protocol.Thread{}, fmt.Errorf("会话 %s 启动意图未写入", threadID)
		}
		// 恢复失败降级冷启动等代次变化的二次启动需按新代次补写配置
		if started.Run.TerminalName != preparedKey {
			if err := e.prepareThreadWorkspace(started, bot, agent); err != nil {
				e.doSync(func() {
					_, _ = e.clearThreadRunLocked(threadID, started.Run.Generation)
				})
				return protocol.Thread{}, err
			}
		}
		cmdThread := started
		cmdThread.Session = session
		raw := adapter.LaunchCommand(cmdThread, bot, agent, helpers, adapter.LaunchOptions{
			SharedWorkspacePath: sharedWS,
			HomeDir:             e.store.RootDir(),
			NewSession:          isNew,
		})
		wrapped := adapter.Wrap(raw, "")
		cwd := adapter.ThreadCWD(started, integration)
		termName := started.Run.TerminalName
		generation := started.Run.Generation
		if err := e.workerStartTerminal(ctx, termName, cwd, wrapped, trustPrompt, helpers.BuildID()); err != nil {
			e.doSync(func() {
				_, _ = e.clearThreadRunLocked(threadID, generation)
			})
			return protocol.Thread{}, err
		}
		var confirmed protocol.Thread
		var marked bool
		var markErr error
		if !e.doSync(func() {
			confirmed, marked, markErr = e.markThreadRunRunningLocked(threadID, generation)
		}) {
			_ = e.workerStopTerminal(ctx, termName)
			return protocol.Thread{}, fmt.Errorf("引擎正在停止")
		}
		if markErr != nil || !marked {
			if stopErr := e.workerStopTerminal(ctx, termName); stopErr != nil {
				log.Printf("[thread] 启动后状态提交失败，回收新终端 %s 失败：%v", termName, stopErr)
			}
			if markErr != nil {
				return protocol.Thread{}, markErr
			}
			return protocol.Thread{}, fmt.Errorf("会话 %s 终端启动后状态已变化", threadID)
		}
		return confirmed, nil
	}

	startedThread, launchErr := launch(newSession)
	if launchErr != nil {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, launchErr
	}
	if !newSession {
		st, queryErr := e.runtime.QueryTerminalStatusChecked(ctx, startedThread.Run.TerminalName)
		if queryErr != nil {
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("查询外部会话恢复状态失败：%w", queryErr)
		}
		if st.State == protocol.BotStateOffline {
			// 已确认恢复的外部会话不可用：清空旧 Run 与绑定后冷启动，持久化失败直接返回不吞错
			var clearErr error
			if !e.doSync(func() {
				_, clearErr = e.clearThreadRunLocked(threadID, startedThread.Run.Generation)
			}) {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("引擎正在停止")
			}
			if clearErr != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, clearErr
			}
			var fresh protocol.ThreadSession
			if integration == protocol.IntegrationClaudeCode || integration == protocol.IntegrationPi {
				fresh = preallocatedSession(integration)
			} else {
				fresh = protocol.ThreadSession{Integration: string(integration), State: protocol.ThreadSessionPending}
			}
			session = fresh
			thread.Session = fresh
			coldStart = true
			if err := e.syncThreadSession(threadID, fresh); err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
			}
			startedThread, launchErr = launch(true)
			if launchErr != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, launchErr
			}
		}
	}
	return startedThread, bot, agent, ensureSessionResult{DidStart: true, ColdStart: coldStart}, nil
}

// cleanupTerminalDeliveries 清理超过保留期的终态 deliveries 与 board_deliveries 行。
func (e *Engine) cleanupTerminalDeliveries(nowMs int64) {
	removed, err := e.store.CleanupTerminalDeliveries(nowMs, int64(deliveryRetention/time.Millisecond))
	if err != nil {
		log.Printf("[delivery] 清理过期终态投递失败：%v", err)
		return
	}
	e.lastDeliveryCleanupMs = nowMs
	if removed > 0 {
		log.Printf("[delivery] 已清理过期终态发件箱/看板台账行 %d 条", removed)
	}
}

// maybeCleanupTerminalDeliveriesLocked 在周期维护循环中按最小间隔触发终态发件箱清理。
func (e *Engine) maybeCleanupTerminalDeliveriesLocked(nowMs int64) {
	intervalMs := int64(deliveryCleanupInterval / time.Millisecond)
	if e.lastDeliveryCleanupMs > 0 && nowMs-e.lastDeliveryCleanupMs < intervalMs {
		return
	}
	e.cleanupTerminalDeliveries(nowMs)
}

// confirmTimedOutMessageOutcome 消息类 IO 超时后按 send_token 核对终端输出：已送达判 done，否则判 indeterminate。
func (e *Engine) confirmTimedOutMessageOutcome(job *deliveryJob, termName string) deliveryOutcome {
	indeterminate := deliveryOutcome{State: deliveryStateIndeterminate, Result: deliveryTimeoutIndeterminateMessage}
	if job == nil {
		return indeterminate
	}
	token := strings.TrimSpace(job.Payload.SendToken)
	if token == "" {
		return indeterminate
	}
	if strings.TrimSpace(termName) == "" {
		termName = e.reconcileDeliveryTerminalName(job.Delivery, job.Payload)
	}
	if strings.TrimSpace(termName) == "" {
		return indeterminate
	}
	found, queried := e.queryTerminalToken(e.ctx, termName, token)
	if !queried || !found {
		return indeterminate
	}
	// 超时后查询到的 turn 不能作为基线：留空让 applyAwaitBaselineIfLatestTx 回落到发送前记录的 TurnBefore
	return deliveryOutcome{State: deliveryStateDone, TerminalName: termName}
}

// queryTerminalToken 读取终端末尾输出确认 send_token 是否已出现；queried=false 表示查询失败或运行时不可用。
func (e *Engine) queryTerminalToken(parent context.Context, termName, token string) (found, queried bool) {
	if e.runtime == nil || !e.runtime.IsAvailable() || strings.TrimSpace(termName) == "" || strings.TrimSpace(token) == "" {
		return false, false
	}
	qctx, cancel := context.WithTimeout(parent, confirmQueryTimeout)
	defer cancel()
	out, ok := e.runtime.ReadTerminalOutputChecked(qctx, termName, confirmReadLines)
	if !ok {
		return false, false
	}
	return strings.Contains(out, token), true
}
