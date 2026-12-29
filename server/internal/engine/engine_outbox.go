package engine

import (
	"context"
	"fmt"
	"log"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
	"github.com/maskzh/lulubot/server/internal/store"
)

// originAttrsForTaskLocked 基于内存镜像拼装来源属性（仅 runLoop 调用）。
func (e *Engine) originAttrsForTaskLocked(task protocol.DispatchTask) []envelope.Attr {
	return taskOriginAttrs(task, func(id string) string {
		if b, ok := e.findBotLocked(id); ok {
			return b.Name
		}
		return ""
	})
}

// buildTaskDeliveryPayloadLocked 在 runLoop 一次性构造不可变任务类投递载荷。
func (e *Engine) buildTaskDeliveryPayloadLocked(task protocol.DispatchTask, bot protocol.Bot, threadID, kind string, fu *protocol.TaskFollowUp, epoch int, token string) deliveryPayload {
	boardKey := ""
	isProject := false
	if th, _, ok := e.findThreadLocked(threadID); ok {
		if project, found := e.projectOfThreadLocked(th); found {
			boardKey = project.ID
			isProject = true
		}
	}
	if boardKey == "" {
		boardKey = ptrValue(task.RootTaskID)
	}
	var integration protocol.AgentIntegration
	if th, _, ok := e.findThreadLocked(threadID); ok {
		integration, _ = e.integrationForThreadLocked(th, bot)
	} else {
		integration = e.botIntegrationLocked(bot)
	}
	maxBoardSeq := 0
	ledgerSection, ledgerBoard, ledgerSeqs := e.buildLedgerBoardSectionLocked(task, threadID, boardKey)
	buildMsg := func(coldStart bool) string {
		boardSection := ""
		if ledgerSection != "" {
			boardSection = ledgerSection
		} else if boardKey != "" {
			owners := e.threadOwnerMapLocked()
			projects := e.threadProjectMapLocked()
			var seq int
			boardSection, seq = e.formatBoardContextForTask(task, bot, threadID, boardKey, owners, projects, coldStart)
			if seq > maxBoardSeq {
				maxBoardSeq = seq
			}
		}
		origin := e.originAttrsForTaskLocked(task)
		msg := ""
		switch kind {
		case deliveryKindDeliver:
			msg = formatDispatchEnvelopeWithBoard(task, origin, boardSection, token, epoch, integration)
		case deliveryKindFollowup:
			if fu != nil {
				msg = formatFollowUpEnvelope(*fu, task, origin, token, epoch)
			}
		case deliveryKindReminder:
			msg = formatReplyReminderEnvelope(task, origin, token, epoch)
		}
		if hint := e.sameTargetDirHintLocked(threadID); hint != "" {
			msg = hint + "\n\n" + msg
		}
		return msg
	}
	csKind := coldStartEnvelopeDispatch
	excludeFU := ""
	if kind == deliveryKindFollowup {
		csKind = coldStartEnvelopeFollowUp
		if fu != nil {
			excludeFU = fu.ID
		}
	} else if kind == deliveryKindReminder {
		csKind = coldStartEnvelopeReminder
	}
	msg := buildMsg(false)
	coldMsg := msg
	coldHistMsg := msg
	if boardKey != "" {
		coldMsg = buildMsg(true)
		coldHistMsg = coldMsg
	}
	history := e.coldStartHistoryInputForSend(task, csKind, excludeFU)
	if history.Allowed {
		coldHistMsg = e.augmentColdStartMessage(threadID, coldMsg, history)
	}
	payload := deliveryPayload{
		TaskID:                  task.ID,
		ThreadID:                threadID,
		Message:                 msg,
		ColdStartMessage:        coldMsg,
		ColdStartHistoryMessage: coldHistMsg,
		SendToken:               token,
		RetryEpoch:              epoch,
		BotID:                   bot.ID,
		BotName:                 bot.Name,
		BoardKey:                boardKey,
		IsProjectBoard:          isProject,
		BoardMaxSeq:             maxBoardSeq,
		BoardLedgerBoard:        ledgerBoard,
		BoardLedgerSeqs:         ledgerSeqs,
	}
	if fu != nil {
		cp := *fu
		payload.FollowUpID = fu.ID
		payload.FollowUp = &cp
	}
	return payload
}

// buildSchedulePayloadLocked 构造定时任务投递载荷。
func (e *Engine) buildSchedulePayloadLocked(sched protocol.BotSchedule, bot protocol.Bot, threadID, message, token, batchID string, pauseVersion int64, manual bool) deliveryPayload {
	autoDisabledEnd := !sched.Enabled && sched.NextFireAt == nil &&
		(sched.Kind.Type == protocol.ScheduleKindOnce || (sched.MaxRuns != nil && sched.FireCount >= *sched.MaxRuns))
	return deliveryPayload{
		ThreadID:         threadID,
		Message:          message,
		ColdStartMessage: message,
		SendToken:        token,
		BotID:            bot.ID,
		BotName:          bot.Name,
		ScheduleID:       sched.ID,
		BatchID:          batchID,
		PauseVersion:     pauseVersion,
		ScheduleManual:   manual,
		AutoDisabledEnd:  autoDisabledEnd,
	}
}

// withTx 在 runLoop 事务内执行（已处于事务则直接加入，否则新开事务）。
func (e *Engine) withTx(fn func(s *txSession) error) error {
	if s := e.activeTxOnLoop(); s != nil {
		return fn(s)
	}
	if gid := e.loopGID.Load(); gid != 0 && gid == currentGoroutineID() {
		return e.commitLocked(fn)
	}
	return e.commitOnLoop(fn)
}

// enqueueDeliverForTask 把 queued 任务置为 running 并在同一事务写入 deliver 行。
func (e *Engine) enqueueDeliverForTask(task protocol.DispatchTask, bot protocol.Bot) {
	if err := e.runOnLoop(func() { e.enqueueDeliverForTaskOnLoop(task, bot) }); err != nil {
		log.Printf("[outbox] 入队任务投递 %s 失败：%v", task.ID, err)
	}
}

// enqueueDeliverForTaskOnLoop 在 runLoop 内完成载荷构造与事务入箱。
func (e *Engine) enqueueDeliverForTaskOnLoop(task protocol.DispatchTask, bot protocol.Bot) {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || !th.IsOpen() || e.threadServiceErrLocked(th) != nil {
		return
	}
	if latestBot, ok := e.findBotLocked(bot.ID); ok {
		bot = latestBot
	}
	storedEpoch, err := e.store.TaskRetryEpoch(task.ID)
	if err != nil {
		log.Printf("[outbox] 读取任务重试轮次失败 %s：%v", task.ID, err)
		return
	}
	epoch := taskRetryEpochValue(storedEpoch)
	token := newDeliveryToken()
	payload := e.buildTaskDeliveryPayloadLocked(task, bot, threadID, deliveryKindDeliver, nil, epoch, token)
	commitErr := e.commitLocked(func(s *txSession) error {
		updated, ok, err := e.mutateTaskCondTx(s, task.ID, func(tk *protocol.DispatchTask) bool {
			if tk.Status == protocol.TaskStatusRunning {
				return false
			}
			tk.ThreadID = threadID
			tk.Status = protocol.TaskStatusRunning
			tk.ErrorMessage = nil
			tk.CompletedAt = nil
			tk.AwaitTurnAfter = nil
			tk.ReplyReminded = false
			if strings.TrimSpace(tk.TurnID) == "" {
				tk.TurnID = newTurnID(e.clock().UTC())
			}
			return true
		})
		if err != nil || !ok {
			return err
		}
		if err := s.SetTaskRetryEpoch(updated.ID, epoch); err != nil {
			return err
		}
		nowMs := timeNowMs(e)
		if _, err := s.InsertDelivery(store.Delivery{
			ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindDeliver, Priority: deliveryPriorityNormal,
			TaskID: updated.ID, RefID: strconv.Itoa(epoch),
			DedupKey:  fmt.Sprintf("%s:deliver:%s:%d", threadID, updated.ID, epoch),
			SendToken: token, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			CreatedMs: nowMs, UpdatedMs: nowMs,
		}); err != nil {
			return err
		}
		s.AfterCommit(func() {
			e.turnState.cancelPostReplyGrace(threadID)
			e.turnState.cancelSettle(task.ID)
			e.markWorkingLocked(threadID, bot)
			e.kickThreadWorkerLocked(threadID)
		})
		return nil
	})
	if commitErr != nil {
		log.Printf("[outbox] 入队任务投递 %s 失败：%v", task.ID, commitErr)
	}
}

// mergeFollowUpAndEnqueue 合并追问进运行中任务并在同一事务入队 followup 行。
func (e *Engine) mergeFollowUpAndEnqueue(taskID string, fu protocol.TaskFollowUp, turnID string, runningTask protocol.DispatchTask, bot protocol.Bot) (protocol.DispatchTask, bool, error) {
	var (
		updated protocol.DispatchTask
		merged  bool
		err     error
	)
	if runErr := e.runOnLoop(func() {
		updated, merged, err = e.mergeFollowUpAndEnqueueOnLoop(taskID, fu, turnID, runningTask, bot)
	}); runErr != nil {
		return protocol.DispatchTask{}, false, runErr
	}
	return updated, merged, err
}

func (e *Engine) mergeFollowUpAndEnqueueOnLoop(taskID string, fu protocol.TaskFollowUp, turnID string, runningTask protocol.DispatchTask, bot protocol.Bot) (protocol.DispatchTask, bool, error) {
	var (
		updated protocol.DispatchTask
		merged  bool
	)
	threadID := runningTask.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	if latestBot, ok := e.findBotLocked(bot.ID); ok {
		bot = latestBot
	}
	base := runningTask
	if latest, ok := e.findTaskLockedByID(taskID); ok {
		base = latest
	}
	if base.Status != protocol.TaskStatusRunning || base.Reply != nil {
		return protocol.DispatchTask{}, false, nil
	}
	taskCopy := cloneTaskSnapshot(base)
	taskCopy.FollowUps = append(taskCopy.FollowUps, fu)
	epoch, epochErr := e.store.TaskRetryEpoch(taskID)
	if epochErr != nil {
		return protocol.DispatchTask{}, false, epochErr
	}
	epoch = taskRetryEpochValue(epoch)
	token := newDeliveryToken()
	fuCopy := fu
	payload := e.buildTaskDeliveryPayloadLocked(taskCopy, bot, threadID, deliveryKindFollowup, &fuCopy, epoch, token)
	err := e.commitLocked(func(s *txSession) error {
		var txErr error
		updated, merged, txErr = e.mutateTaskCondTx(s, taskID, func(tk *protocol.DispatchTask) bool {
			if tk.Status != protocol.TaskStatusRunning || tk.Reply != nil {
				return false
			}
			tk.FollowUps = append(append([]protocol.TaskFollowUp(nil), tk.FollowUps...), fu)
			tk.AwaitTurnAfter = nil
			tk.TurnID = turnID
			return true
		})
		if txErr != nil || !merged {
			return txErr
		}
		nowMs := timeNowMs(e)
		if _, err := s.InsertDelivery(store.Delivery{
			ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindFollowup, Priority: deliveryPriorityNormal,
			TaskID: taskID, RefID: fu.ID,
			DedupKey:  fmt.Sprintf("%s:followup:%s:%s", threadID, taskID, fu.ID),
			SendToken: token, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			CreatedMs: nowMs, UpdatedMs: nowMs,
		}); err != nil {
			return err
		}
		s.AfterCommit(func() {
			e.turnState.cancelSettle(taskID)
			e.kickThreadWorkerLocked(threadID)
		})
		return nil
	})
	if err != nil {
		return protocol.DispatchTask{}, false, err
	}
	return updated, merged, nil
}

// enqueueReminderLocked 在同一事务写 ReplyReminded 并入队 reminder 行。
func (e *Engine) enqueueReminderLocked(task protocol.DispatchTask, bot protocol.Bot) {
	if err := e.runOnLoop(func() { e.enqueueReminderOnLoop(task, bot) }); err != nil {
		log.Printf("[outbox] 入队提醒 %s 失败：%v", task.ID, err)
	}
}

func (e *Engine) enqueueReminderOnLoop(task protocol.DispatchTask, bot protocol.Bot) {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	if latestBot, ok := e.findBotLocked(bot.ID); ok {
		bot = latestBot
	}
	base := task
	if latest, ok := e.findTaskLockedByID(task.ID); ok {
		base = latest
	}
	if !protocol.IsPendingTaskStatus(base.Status) {
		return
	}
	taskCopy := cloneTaskSnapshot(base)
	taskCopy.ReplyReminded = true
	taskCopy.AwaitTurnAfter = nil
	prevAwait := intPtrCopy(base.AwaitTurnAfter)
	storedEpoch, epochErr := e.store.TaskRetryEpoch(base.ID)
	if epochErr != nil {
		log.Printf("[outbox] 读取任务重试轮次失败 %s：%v", base.ID, epochErr)
		return
	}
	epoch := taskRetryEpochValue(storedEpoch)
	token := newDeliveryToken()
	payload := e.buildTaskDeliveryPayloadLocked(taskCopy, bot, threadID, deliveryKindReminder, nil, epoch, token)
	payload.PreviousAwait = prevAwait
	err := e.commitLocked(func(s *txSession) error {
		updated, ok, err := e.mutateTaskCondTx(s, base.ID, func(tk *protocol.DispatchTask) bool {
			if !protocol.IsPendingTaskStatus(tk.Status) {
				return false
			}
			tk.ReplyReminded = true
			tk.AwaitTurnAfter = nil
			return true
		})
		if err != nil || !ok {
			return err
		}
		nowMs := timeNowMs(e)
		if _, err := s.InsertDelivery(store.Delivery{
			ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindReminder, Priority: deliveryPriorityNormal,
			TaskID: updated.ID, RefID: strconv.Itoa(epoch),
			DedupKey:  fmt.Sprintf("%s:reminder:%s:%d", threadID, updated.ID, epoch),
			SendToken: token, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			CreatedMs: nowMs, UpdatedMs: nowMs,
		}); err != nil {
			return err
		}
		s.AfterCommit(func() { e.kickThreadWorkerLocked(threadID) })
		return nil
	})
	if err != nil {
		log.Printf("[outbox] 入队提醒 %s 失败：%v", task.ID, err)
	}
}

// enqueueInterruptTxLocked 在同一事务写入中断控制行。
func (e *Engine) enqueueInterruptTxLocked(s *txSession, threadID, taskID, scheduleID, batchID string, generation, retryEpoch int, reason string, nowMs int64) error {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || th.Run == nil || th.Run.Generation != generation || th.Run.TerminalName == "" {
		return nil
	}
	open, err := s.ListOpenDeliveries(threadID)
	if err != nil {
		return err
	}
	for _, d := range open {
		if d.Kind != deliveryKindInterrupt {
			continue
		}
		p := unmarshalDeliveryPayload(d.Payload)
		if p.TaskID == taskID && p.ScheduleID == scheduleID && p.RetryEpoch == retryEpoch && (d.State == deliveryStatePending || d.State == deliveryStateSending) {
			return nil
		}
	}
	targetKey := taskID
	if targetKey == "" {
		targetKey = "schedule-" + scheduleID
	}
	payload := deliveryPayload{
		ThreadID: threadID, TaskID: taskID, ScheduleID: scheduleID, BatchID: batchID,
		Generation: generation, RetryEpoch: retryEpoch, Reason: reason, TerminalName: th.Run.TerminalName,
	}
	_, err = s.InsertDelivery(store.Delivery{
		ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindInterrupt, Priority: deliveryPriorityControl,
		TaskID: taskID, RefID: reason,
		DedupKey:   fmt.Sprintf("%s:interrupt:%d:%s:%d", threadID, generation, targetKey, retryEpoch),
		Generation: generation, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
		CreatedMs: nowMs, UpdatedMs: nowMs,
	})
	if err != nil {
		return err
	}
	s.AfterCommit(func() { e.kickThreadWorkerLocked(threadID) })
	return nil
}

// enqueueStopTxLocked 在同一事务写 stopping 意图并入队 stop 控制行。
func (e *Engine) enqueueStopTxLocked(s *txSession, threadID string, generation int, force bool, reason string, nowMs int64) error {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || th.Run == nil || th.Run.Generation != generation {
		return nil
	}
	mode := "ifIdle"
	priority := deliveryPriorityNormal
	if force {
		mode = "force"
		priority = deliveryPriorityForce
	}
	open, err := s.ListOpenDeliveries(threadID)
	if err != nil {
		return err
	}
	for _, d := range open {
		if d.Kind != deliveryKindStop {
			continue
		}
		p := unmarshalDeliveryPayload(d.Payload)
		if p.Generation != generation || (d.State != deliveryStatePending && d.State != deliveryStateSending) {
			continue
		}
		if p.Mode == "force" || !force {
			return nil
		}
		if _, err := s.SetDeliveryState(d.ID, []string{deliveryStatePending}, deliveryStateSuperseded, "被强停替代", nowMs); err != nil {
			return err
		}
	}
	if _, _, err := e.mutateThreadTxLocked(s, threadID, func(cur *protocol.Thread) bool {
		if cur.Run == nil || cur.Run.Generation != generation || cur.Run.State == protocol.ThreadRunStopping {
			return false
		}
		run := *cur.Run
		run.State = protocol.ThreadRunStopping
		cur.Run = &run
		return true
	}); err != nil {
		return err
	}
	statusSince := int64(0)
	if st, ok := e.threadStatuses[threadID]; ok && st.StatusSince != nil {
		statusSince = st.StatusSince.UnixMilli()
	}
	payload := deliveryPayload{
		ThreadID: threadID, Mode: mode, Reason: reason, Generation: generation,
		TerminalName: th.Run.TerminalName, StatusSinceMs: statusSince,
	}
	_, err = s.InsertDelivery(store.Delivery{
		ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindStop, Priority: priority,
		RefID: reason, DedupKey: fmt.Sprintf("%s:stop:%d:%s:%s", threadID, generation, mode, reason),
		Generation: generation, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
		CreatedMs: nowMs, UpdatedMs: nowMs,
	})
	if err != nil {
		return err
	}
	if force {
		if err := e.supersedeThreadRowsForControlTx(s, threadID, nowMs); err != nil {
			return err
		}
		s.AfterCommit(func() { e.cancelActiveAttempt(threadID) })
	}
	s.AfterCommit(func() { e.kickThreadWorkerLocked(threadID) })
	return nil
}

// supersedeThreadRowsForControlTx 强停/取消时作废受影响未决行；sending 追问保留待对账标记。
func (e *Engine) supersedeThreadRowsForControlTx(s *txSession, threadID string, nowMs int64) error {
	open, err := s.ListOpenDeliveries(threadID)
	if err != nil {
		return err
	}
	for _, d := range open {
		if d.Kind == deliveryKindStop {
			continue
		}
		if _, err := e.supersedeControlAffectedRowTx(s, d, "控制操作作废", nowMs); err != nil {
			return err
		}
	}
	return nil
}

// supersedeTaskRowsForCancelTx 取消任务时仅作废该任务的未决消息行并返回被作废的行 ID；sending 追问保留待对账标记不计入。
func (e *Engine) supersedeTaskRowsForCancelTx(s *txSession, threadID, taskID string, nowMs int64) ([]string, error) {
	open, err := s.ListOpenDeliveries(threadID)
	if err != nil {
		return nil, err
	}
	superseded := make([]string, 0)
	for _, d := range open {
		if d.TaskID != taskID {
			continue
		}
		if d.Kind != deliveryKindDeliver && d.Kind != deliveryKindFollowup && d.Kind != deliveryKindReminder {
			continue
		}
		ok, err := e.supersedeControlAffectedRowTx(s, d, "任务已取消", nowMs)
		if err != nil {
			return nil, err
		}
		if ok {
			superseded = append(superseded, d.ID)
		}
	}
	return superseded, nil
}

// supersedeControlAffectedRowTx 作废单行未决投递；sending 追问仅标记待对账并返回 false。
func (e *Engine) supersedeControlAffectedRowTx(s *txSession, d store.Delivery, reason string, nowMs int64) (bool, error) {
	switch d.State {
	case deliveryStatePending:
		return s.SetDeliveryState(d.ID, []string{deliveryStatePending}, deliveryStateSuperseded, reason, nowMs)
	case deliveryStateSending:
		if d.Kind == deliveryKindFollowup {
			p := unmarshalDeliveryPayload(d.Payload)
			p.ReconcileOnly = true
			if err := s.UpdateDeliveryPayload(d.ID, marshalDeliveryPayload(p), nowMs); err != nil {
				return false, err
			}
			return false, nil
		}
		return s.SetDeliveryState(d.ID, []string{deliveryStateSending}, deliveryStateSuperseded, reason, nowMs)
	}
	return false, nil
}

// requestStopThread 异步入队强停（不阻塞调用方）。
func (e *Engine) requestStopThread(threadID string, generation int, reason string) {
	if err := e.enqueueStopThread(threadID, generation, true, reason); err != nil {
		log.Printf("[outbox] 入队停止会话 %s 失败：%v", threadID, err)
	}
}

func (e *Engine) enqueueStopThread(threadID string, generation int, force bool, reason string) error {
	nowMs := timeNowMs(e)
	if s := e.activeTxOnLoop(); s != nil {
		return e.enqueueStopTxLocked(s, threadID, generation, force, reason, nowMs)
	}
	return e.commitOnLoop(func(s *txSession) error {
		return e.enqueueStopTxLocked(s, threadID, generation, force, reason, nowMs)
	})
}

// stopThreadRun 入队强停并等待指定代次 Run 停机完成（调用须在主循环外等待）。
func (e *Engine) stopThreadRun(ctx context.Context, threadID string, generation int) error {
	if err := e.enqueueStopThread(threadID, generation, true, "stop"); err != nil {
		return err
	}
	if gid := e.loopGID.Load(); gid != 0 && gid == currentGoroutineID() {
		return nil
	}
	return e.waitThreadStop(ctx, threadID, generation)
}

// enqueueKeysDelivery 入队权限确认/作答按键行。
func (e *Engine) enqueueKeysDelivery(threadID, mode string, keys []string, answer string) {
	err := e.withTx(func(s *txSession) error {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.Run == nil || th.Run.TerminalName == "" {
			return nil
		}
		bot, ok := e.findBotLocked(th.BotID)
		if !ok {
			return nil
		}
		agent, ok := e.threadAgentLocked(th, bot)
		if !ok {
			return nil
		}
		st, has := e.threadStatuses[threadID]
		if !has {
			return nil
		}
		fp := blockedFingerprint(st)
		if fp == "" {
			return nil
		}
		cwd := adapter.ThreadCWD(th, agent.Integration)
		payload := deliveryPayload{
			ThreadID: threadID, Generation: th.Run.Generation, TerminalName: th.Run.TerminalName,
			CWD: cwd, Mode: mode, Keys: keys, Answer: answer, BlockedPrint: fp,
		}
		nowMs := timeNowMs(e)
		_, err := s.InsertDelivery(store.Delivery{
			ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindKeys, Priority: deliveryPriorityControl,
			RefID: fp, DedupKey: fmt.Sprintf("%s:keys:%d:%s", threadID, th.Run.Generation, fp),
			Generation: th.Run.Generation, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			CreatedMs: nowMs, UpdatedMs: nowMs,
		})
		if err != nil {
			return err
		}
		s.AfterCommit(func() { e.kickThreadWorkerLocked(threadID) })
		return nil
	})
	if err != nil {
		log.Printf("[outbox] 入队按键投递失败：%v", err)
	}
}

// enqueueScheduleDelivery 在同一事务完成轮换/独立会话创建与定时触发行入队。
func (e *Engine) enqueueScheduleDelivery(req schedule.DeliveryRequest) error {
	now := e.clock().UTC()
	nowMs := now.UnixMilli()
	token := newDeliveryToken()
	message := strings.Replace(req.Message, "<lulubot ", fmt.Sprintf("<lulubot send=\"%s\" ", token), 1)
	err := e.commitOnLoop(func(s *txSession) error {
		bot, ok := e.findBotLocked(req.Bot.ID)
		if !ok {
			return fmt.Errorf("目标 Bot 不存在")
		}
		sched, found, err := s.GetSchedule(req.Schedule.ID)
		if err != nil {
			return err
		}
		if !found {
			return nil
		}
		threadID := req.ThreadID
		if sched.SessionMode == protocol.ScheduleSessionIsolated {
			needCreate := false
			if threadID == "" {
				needCreate = true
			} else if th, _, exists := e.findThreadLocked(threadID); !exists || !th.IsOpen() || th.Kind != protocol.ThreadKindSchedule {
				needCreate = true
			}
			if needCreate {
				th, err := e.createScheduleThreadRecordLocked(sched, bot, "")
				if err != nil {
					return err
				}
				threadID = th.ID
			} else if req.Rotated {
				if err := e.resetScheduleThreadSessionTx(s, threadID, nowMs); err != nil {
					return err
				}
			}
			if sched.ThreadID != threadID {
				sched.ThreadID = threadID
				if err := s.UpsertSchedule(sched); err != nil {
					return err
				}
			}
		} else {
			if threadID == "" {
				threadID = bot.ID
			}
		}
		if strings.TrimSpace(threadID) == "" {
			return nil
		}
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || !th.IsOpen() {
			return nil
		}
		pauseVersion, err := s.SchedulePauseVersion(sched.ID)
		if err != nil {
			return err
		}
		batchID := fmt.Sprintf("%s:%d:%d", sched.ID, sched.FireCount, sched.SessionEpoch)
		payload := e.buildSchedulePayloadLocked(sched, bot, threadID, message, token, batchID, pauseVersion, req.Manual)
		_, err = s.InsertDelivery(store.Delivery{
			ID: newDeliveryID(), ThreadID: threadID, Kind: deliveryKindSchedule, Priority: deliveryPriorityNormal,
			RefID: batchID, DedupKey: fmt.Sprintf("%s:schedule:%s:%s", threadID, sched.ID, batchID),
			SendToken: token, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			CreatedMs: nowMs, UpdatedMs: nowMs,
		})
		if err != nil {
			return err
		}
		s.AfterCommit(func() {
			if sched.ThreadID != "" {
				e.updateScheduleMirrorThreadIDLocked(sched.ID, sched.ThreadID)
			}
			e.kickThreadWorkerLocked(threadID)
		})
		return nil
	})
	if err != nil {
		return err
	}
	return nil
}

func (e *Engine) updateScheduleMirrorThreadIDLocked(scheduleID, threadID string) {
	changed := false
	for i := range e.schedules {
		if e.schedules[i].ID != scheduleID {
			continue
		}
		if e.schedules[i].ThreadID != threadID {
			e.schedules[i].ThreadID = threadID
			changed = true
		}
		break
	}
	if changed {
		e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
	}
}

// resetScheduleThreadSessionTx 轮换时原地清空上下文：停旧终端并作废底层 Agent 会话，保留会话 ID、开放状态与历史消息。
func (e *Engine) resetScheduleThreadSessionTx(s *txSession, threadID string, nowMs int64) error {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return nil
	}
	if th.Run != nil && th.Run.Generation > 0 {
		if err := e.enqueueStopTxLocked(s, threadID, th.Run.Generation, true, "rotation", nowMs); err != nil {
			return err
		}
	}
	_, _, err := e.mutateThreadTxLocked(s, threadID, func(cur *protocol.Thread) bool {
		if cur.Session.State == protocol.ThreadSessionNone && strings.TrimSpace(cur.Session.ExternalID) == "" {
			return false
		}
		cur.Session = protocol.ThreadSession{State: protocol.ThreadSessionNone}
		return true
	})
	return err
}

// enqueueKeysForRPC 供 RPC 入口入队按键投递。
func (e *Engine) answerBlockedEnqueue(threadID, text string) {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return
	}
	e.enqueueKeysDelivery(threadID, "answer", nil, trimmed)
}

func (e *Engine) respondToPermissionEnqueue(threadID string, allow bool) {
	key := "esc"
	if allow {
		key = "enter"
	}
	e.enqueueKeysDelivery(threadID, "permission", []string{key}, "")
}
