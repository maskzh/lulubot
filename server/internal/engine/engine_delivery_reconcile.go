package engine

import (
	"context"
	"log"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
)

const (
	// confirmReadLines 启动对账确认 send_token 时读取的终端末尾行数。
	confirmReadLines = 400
	// confirmQueryTimeout 单次启动对账终端查询/读取的独立超时。
	confirmQueryTimeout = 5 * time.Second
)

// startupConfirm 启动对账待确认发送结果的消息类投递。
type startupConfirm struct {
	delivery store.Delivery
	payload  deliveryPayload
}

// startupInterrupt 启动对账待查询终端后决定是否重放的 interrupt 投递。
type startupInterrupt struct {
	delivery store.Delivery
	payload  deliveryPayload
}

// prepareStartupReconcileBootstrap 在 bootstrap 扫描全部未决行：按键直接作废、stop 复位待重放，并收集后台确认任务。
func (e *Engine) prepareStartupReconcileBootstrap() error {
	e.startupConfirms = nil
	e.startupInterrupts = nil
	e.startupKickThreads = make(map[string]bool)
	nowMs := timeNowMs(e)
	legacyFlags, legacyErr := e.store.ListLegacyWakeFlags()
	if legacyErr != nil {
		return legacyErr
	}
	return e.commitBootstrap(func(s *txSession) error {
		if err := e.migrateLegacyBoardWakesTx(s, legacyFlags); err != nil {
			return err
		}
		if err := e.resumePendingBoardDeliveriesTx(s); err != nil {
			return err
		}
		open, err := s.ListOpenDeliveries("")
		if err != nil {
			return err
		}
		for _, d := range open {
			p := unmarshalDeliveryPayload(d.Payload)
			switch d.Kind {
			case deliveryKindKeys:
				if _, err := s.SetDeliveryState(d.ID, []string{deliveryStatePending, deliveryStateSending}, deliveryStateSuperseded, "重启绝不重放按键", nowMs); err != nil {
					return err
				}
			case deliveryKindStop:
				needReset := d.State == deliveryStateSending || p.NextRetryMs != 0
				if needReset {
					p.NextRetryMs = 0
					if err := s.tx.UpdateDeliveryPayload(d.ID, marshalDeliveryPayload(p), nowMs); err != nil {
						return err
					}
				}
				if d.State == deliveryStateSending {
					if _, err := s.SetDeliveryState(d.ID, []string{deliveryStateSending}, deliveryStatePending, "", nowMs); err != nil {
						return err
					}
				}
				e.startupKickThreads[d.ThreadID] = true
			case deliveryKindInterrupt:
				e.startupInterrupts = append(e.startupInterrupts, startupInterrupt{delivery: d, payload: p})
			default:
				if d.State == deliveryStateSending {
					e.startupConfirms = append(e.startupConfirms, startupConfirm{delivery: d, payload: p})
				} else {
					e.startupKickThreads[d.ThreadID] = true
				}
			}
		}
		return nil
	})
}

// launchStartupReconcile 在主循环启动后拉起后台确认与中断复验，并收口运行中任务不变量与排队任务。
func (e *Engine) launchStartupReconcile() {
	confirms := append([]startupConfirm(nil), e.startupConfirms...)
	interrupts := append([]startupInterrupt(nil), e.startupInterrupts...)
	e.startupConfirms = nil
	e.startupInterrupts = nil
	for _, item := range confirms {
		c := item
		e.spawn(func(ctx context.Context) { e.confirmDeliveryAttempt(ctx, c, 0) })
	}
	for _, item := range interrupts {
		it := item
		e.spawn(func(ctx context.Context) { e.reconcileInterruptAttempt(ctx, it, 0) })
	}
	e.doSync(func() {
		nowMs := timeNowMs(e)
		if err := e.commitLocked(func(s *txSession) error {
			return e.reconcileRunningTasksInvariantTx(s, nowMs)
		}); err != nil {
			log.Printf("[delivery] 启动对账不变量修复失败：%v", err)
		}
		for threadID := range e.startupKickThreads {
			e.kickThreadWorkerLocked(threadID)
		}
		flushed := make(map[string]bool)
		for _, tk := range e.tasks {
			if tk.Status == protocol.TaskStatusQueued {
				flushed[tk.ThreadID] = true
			}
		}
		for threadID := range flushed {
			e.flushThreadQueueLocked(threadID)
		}
	})
	e.startupKickThreads = nil
}

// reconcileDeliveryTerminalName 解析投递所属终端名：优先载荷记录，其次按话题代次推导。
func (e *Engine) reconcileDeliveryTerminalName(d store.Delivery, p deliveryPayload) string {
	if strings.TrimSpace(p.TerminalName) != "" {
		return p.TerminalName
	}
	var name string
	if e.doSync(func() {
		if th, _, ok := e.findThreadLocked(d.ThreadID); ok && th.Run != nil && th.Run.Generation == d.Generation {
			name = th.Run.TerminalName
		}
	}) && name != "" {
		return name
	}
	if d.Generation > 0 {
		return protocol.ThreadTerminalName(d.ThreadID, d.Generation)
	}
	return ""
}

// confirmDeliveryAttempt 在后台读取终端输出并按 send_token 判定送达；查询失败按独立限时退避重查。
func (e *Engine) confirmDeliveryAttempt(ctx context.Context, c startupConfirm, failures int) {
	if ctx.Err() != nil {
		return
	}
	token := strings.TrimSpace(c.delivery.SendToken)
	if token == "" {
		c.payload.SendToken = ""
		e.finishConfirmedDelivery(c, deliveryStateIndeterminate, indeterminateDeliveryMessage)
		return
	}
	if e.runtime == nil || !e.runtime.IsAvailable() {
		e.retryConfirmQuery(ctx, c, failures, nil)
		return
	}
	termName := e.reconcileDeliveryTerminalName(c.delivery, c.payload)
	if termName == "" {
		e.retryConfirmQuery(ctx, c, failures, nil)
		return
	}
	qctx, cancel := context.WithTimeout(ctx, confirmQueryTimeout)
	out, ok := e.runtime.ReadTerminalOutputChecked(qctx, termName, confirmReadLines)
	cancel()
	if !ok {
		e.retryConfirmQuery(ctx, c, failures, nil)
		return
	}
	if strings.Contains(out, token) {
		e.finishConfirmedDelivery(c, deliveryStateDone, "")
		return
	}
	e.finishConfirmedDelivery(c, deliveryStateIndeterminate, indeterminateDeliveryMessage)
}

// retryConfirmQuery 使用独立限时定时器重查终端，超过上限按 indeterminate 收口，不依赖调度器 tick。
func (e *Engine) retryConfirmQuery(ctx context.Context, c startupConfirm, failures int, _ error) {
	if failures >= confirmQueryMaxRetries {
		e.finishConfirmedDelivery(c, deliveryStateIndeterminate, indeterminateDeliveryMessage)
		return
	}
	delay := e.confirmRetryDelay
	if delay <= 0 {
		delay = defaultConfirmRetryDelay
	}
	delay <<= failures
	time.AfterFunc(delay, func() {
		e.spawn(func(inner context.Context) { e.confirmDeliveryAttempt(inner, c, failures+1) })
	})
}

// finishConfirmedDelivery 把发送中的消息类行按确认结果收口，并在同一事务执行对应任务/追问/基线副作用。
func (e *Engine) finishConfirmedDelivery(c startupConfirm, state, result string) {
	err := e.commitOnLoop(func(s *txSession) error {
		nowMs := timeNowMs(e)
		cur, found, err := s.GetDelivery(c.delivery.ID)
		if err != nil || !found {
			return err
		}
		if cur.State != deliveryStateSending {
			return nil
		}
		ok, err := s.AckDelivery(cur.ID, cur.Attempt, state, result, nowMs)
		if err != nil || !ok {
			return err
		}
		return e.applyDeliveryOutcomeTx(s, cur, c.payload, deliveryOutcome{State: state, Result: result}, nowMs)
	})
	if err != nil {
		log.Printf("[delivery] 启动对账确认投递 %s 落库失败：%v", c.delivery.ID, err)
	}
}

// reconcileInterruptAttempt 后台查询终端是否仍 working 后决定 interrupt 是否重放。
func (e *Engine) reconcileInterruptAttempt(ctx context.Context, item startupInterrupt, failures int) {
	if ctx.Err() != nil {
		return
	}
	if e.runtime == nil || !e.runtime.IsAvailable() {
		e.retryInterruptQuery(item, failures)
		return
	}
	termName := e.reconcileDeliveryTerminalName(item.delivery, item.payload)
	if termName == "" {
		e.retryInterruptQuery(item, failures)
		return
	}
	qctx, cancel := context.WithTimeout(ctx, confirmQueryTimeout)
	st, err := e.runtime.QueryTerminalStatusChecked(qctx, termName)
	cancel()
	if err != nil {
		e.retryInterruptQuery(item, failures)
		return
	}
	working := st.State == protocol.BotStateWorking || st.State == protocol.BotStateBlocked
	e.finishReconcileInterrupt(item, working)
}

func (e *Engine) retryInterruptQuery(item startupInterrupt, failures int) {
	if failures >= confirmQueryMaxRetries {
		e.finishReconcileInterrupt(item, false)
		return
	}
	delay := e.confirmRetryDelay
	if delay <= 0 {
		delay = defaultConfirmRetryDelay
	}
	delay <<= failures
	time.AfterFunc(delay, func() {
		e.spawn(func(inner context.Context) { e.reconcileInterruptAttempt(inner, item, failures+1) })
	})
}

// finishReconcileInterrupt 终端活跃且目标仍匹配时复位 pending 重放，否则标 done 收口。
func (e *Engine) finishReconcileInterrupt(item startupInterrupt, terminalWorking bool) {
	var kick bool
	err := e.commitOnLoop(func(s *txSession) error {
		nowMs := timeNowMs(e)
		cur, found, err := s.GetDelivery(item.delivery.ID)
		if err != nil || !found {
			return err
		}
		if cur.State != deliveryStatePending && cur.State != deliveryStateSending {
			return nil
		}
		canReplay := terminalWorking
		th, _, ok := e.findThreadLocked(cur.ThreadID)
		if !ok || th.Run == nil || th.Run.Generation != item.payload.Generation || cur.Generation != item.payload.Generation {
			canReplay = false
		}
		if canReplay && item.payload.TaskID != "" {
			_, found, err := s.tx.GetTask(item.payload.TaskID)
			if err != nil {
				return err
			}
			if !found {
				canReplay = false
			} else {
				rows, err := s.tx.ListDeliveriesForTask(item.payload.TaskID)
				if err != nil {
					return err
				}
				metaEpoch, err := s.TaskRetryEpoch(item.payload.TaskID)
				if err != nil {
					return err
				}
				if maxInt(taskRetryEpochRows(rows), metaEpoch) != item.payload.RetryEpoch {
					canReplay = false
				}
			}
		}
		if !canReplay {
			_, err := s.SetDeliveryState(cur.ID, []string{deliveryStatePending, deliveryStateSending}, deliveryStateDone, "重启后中断目标已不活跃", nowMs)
			return err
		}
		p := item.payload
		p.NextRetryMs = 0
		if err := s.tx.UpdateDeliveryPayload(cur.ID, marshalDeliveryPayload(p), nowMs); err != nil {
			return err
		}
		if cur.State == deliveryStateSending {
			if _, err := s.SetDeliveryState(cur.ID, []string{deliveryStateSending}, deliveryStatePending, "", nowMs); err != nil {
				return err
			}
		}
		kick = true
		return nil
	})
	if err != nil {
		log.Printf("[delivery] 启动对账中断复验 %s 落库失败：%v", item.delivery.ID, err)
		return
	}
	if kick {
		e.doSync(func() { e.kickThreadWorkerLocked(item.delivery.ThreadID) })
	}
}

// reconcileRunningTasksInvariantTx 保证每条 running 任务都有未决有效投递或清晰基线，彻底杜绝永久 running。
func (e *Engine) reconcileRunningTasksInvariantTx(s *txSession, nowMs int64) error {
	ids := make([]string, 0)
	for _, tk := range e.tasks {
		if tk.Status == protocol.TaskStatusRunning {
			ids = append(ids, tk.ID)
		}
	}
	for _, id := range ids {
		rec, found, err := s.tx.GetTask(id)
		if err != nil {
			return err
		}
		if !found || rec.Task.Status != protocol.TaskStatusRunning {
			continue
		}
		tk := rec.Task
		if tk.Reply != nil || tk.AwaitTurnAfter != nil {
			continue
		}
		rows, err := s.tx.ListDeliveriesForTask(id)
		if err != nil {
			return err
		}
		hasOpen := false
		var latest *store.Delivery
		for i := range rows {
			d := rows[i]
			if d.Kind != deliveryKindDeliver && d.Kind != deliveryKindFollowup && d.Kind != deliveryKindReminder {
				continue
			}
			if d.State == deliveryStateSuperseded {
				continue
			}
			if d.State == deliveryStatePending || d.State == deliveryStateSending {
				hasOpen = true
			}
			latest = &d
		}
		if hasOpen {
			continue
		}
		if latest != nil && latest.TurnBefore != nil {
			baseline := *latest.TurnBefore
			_, _, err := e.mutateTaskCondTx(s, id, func(cur *protocol.DispatchTask) bool {
				if cur.Status != protocol.TaskStatusRunning || cur.Reply != nil || cur.AwaitTurnAfter != nil {
					return false
				}
				cur.AwaitTurnAfter = &baseline
				return true
			})
			if err != nil {
				return err
			}
			continue
		}
		if _, _, err := e.failTaskInTx(s, id, deliveryLostMessage, nowMs); err != nil {
			return err
		}
	}
	return nil
}

// reconcileOrphanTerminals 停止运行时中已无话题归属的线程终端（含删除 Bot 后遗留终端）。
func (e *Engine) reconcileOrphanTerminals(ctx context.Context) {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	if ctx == nil {
		ctx = e.ctx
	}
	states, err := e.runtime.ListTerminalStates(ctx)
	if err != nil {
		log.Printf("[engine] 孤儿终端对账读取终端列表失败：%v", err)
		return
	}
	owned := make(map[string]struct{})
	if !e.doSync(func() {
		for _, th := range e.threads {
			if th.Run != nil && th.Run.TerminalName != "" {
				owned[th.Run.TerminalName] = struct{}{}
			}
		}
	}) {
		return
	}
	prefix := protocol.ThreadTerminalPrefix()
	for name, state := range states {
		if state != rt.TerminalStateLive {
			continue
		}
		if _, ok := owned[name]; ok {
			continue
		}
		if strings.HasPrefix(name, prefix) {
			if err := e.runtime.StopTerminal(ctx, name); err != nil {
				log.Printf("[engine] 回收旧代次或已关闭话题终端 %s 失败：%v", name, err)
			}
			continue
		}
		if strings.HasPrefix(name, subagentTerminalPrefix) {
			continue
		}
		log.Printf("[engine] 启动对账发现无法判定归属的存活终端，予以保留：%s", name)
	}
}
