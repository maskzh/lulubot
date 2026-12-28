package engine

import (
	"context"
	"errors"
	"fmt"
	"log"
	"path/filepath"
	"reflect"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
	"github.com/maskzh/lulubot/server/internal/util"
)

// scheduleTargetThreadIDLocked 解析定时任务当前目标会话 ID：独立任务取当前 schedule.ThreadID，主任务取主会话。
func (e *Engine) scheduleTargetThreadIDLocked(sched protocol.BotSchedule, botID string) string {
	threadID := sched.ThreadID
	for _, sc := range e.schedules {
		if sc.ID == sched.ID {
			if sc.ThreadID != "" {
				threadID = sc.ThreadID
			}
			if sc.SessionMode != protocol.ScheduleSessionIsolated {
				return botID
			}
			break
		}
	}
	if sched.SessionMode != protocol.ScheduleSessionIsolated {
		return botID
	}
	if threadID == "" {
		return protocol.ScheduleThreadIDPrefix + sched.ID
	}
	return threadID
}

// createScheduleThreadRecordLocked 为独立定时任务创建新的 Kind=schedule 会话。
func (e *Engine) createScheduleThreadRecordLocked(sched protocol.BotSchedule, bot protocol.Bot, threadID string) (protocol.Thread, error) {
	now := protocol.NowTimestamp()
	agentID := effectiveScheduleAgentID(bot)
	agent, _ := e.findAgentLocked(agentID)
	integration := agent.Integration
	if integration == "" {
		integration = protocol.IntegrationCodex
	}
	if threadID == "" {
		threadID = util.NewUUID()
	}
	schedID := sched.ID
	var projectID *string
	if pid := sched.ProjectIDValue(); pid != "" {
		projectID = &pid
	}
	thread := protocol.Thread{
		ID:           threadID,
		BotID:        bot.ID,
		ProjectID:    projectID,
		Title:        sched.Name,
		Kind:         protocol.ThreadKindSchedule,
		Status:       protocol.ThreadStatusOpen,
		RunDir:       filepath.Join(e.store.ThreadsDir(), threadID),
		LaunchMode:   protocol.ThreadLaunchModeHosted,
		AgentID:      agentID,
		Session:      preallocatedSession(integration),
		ScheduleID:   &schedID,
		CreatedAt:    now,
		UpdatedAt:    now,
		LastActiveAt: now,
	}
	if err := e.insertThreadLocked(thread); err != nil {
		return protocol.Thread{}, err
	}
	if _, exists := e.readCursors[threadID]; !exists {
		e.readCursors[threadID] = EmptyConversationInitialCursor(e.clock().UTC())
		if tx := e.activeTxOnLoop(); tx != nil {
			tx.Broadcast(e.broadcastReadCursorsLocked)
			tx.AfterCommit(func() { _ = e.store.SaveReadCursors(e.readCursors) })
		} else {
			_ = e.store.SaveReadCursors(e.readCursors)
			e.broadcastReadCursorsLocked()
		}
	}
	return thread, nil
}

// updateScheduleThreadID 仅把调度任务最新记录的 ThreadID 写盘并刷新镜像广播，避免旧快照覆盖其它字段。
func (e *Engine) updateScheduleThreadID(scheduleID, threadID string) error {
	if e.scheduler == nil {
		return schedule.ErrScheduleNotFound
	}
	updated, err := e.scheduler.UpdateThreadID(scheduleID, threadID)
	if err != nil {
		return err
	}
	changed := false
	for i := range e.schedules {
		if e.schedules[i].ID == scheduleID {
			changed = e.schedules[i].ThreadID != updated.ThreadID
			e.schedules[i] = updated
			break
		}
	}
	if changed {
		e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
	}
	return nil
}

func (e *Engine) newScheduler() *schedule.Scheduler {
	hooks := schedule.Hooks{
		FindBot: func(botID string) (protocol.Bot, bool) {
			var found protocol.Bot
			var ok bool
			e.doSync(func() {
				found, ok = e.findBotLocked(botID)
			})
			return found, ok
		},
		Eligible: func(sched protocol.BotSchedule, _ protocol.Bot) (bool, string) {
			var eligible bool
			var reason string
			e.doSync(func() {
				eligible, reason = e.scheduleEligibleLocked(sched)
			})
			return eligible, reason
		},
		IsStillRunning: func(sched protocol.BotSchedule, bot protocol.Bot) bool {
			var running bool
			e.doSync(func() {
				running = e.isScheduleStillRunningLocked(sched, bot)
			})
			return running
		},
		HasConversation: func(sched protocol.BotSchedule, bot protocol.Bot) bool {
			var has bool
			e.doSync(func() {
				threadID := e.scheduleTargetThreadIDLocked(sched, bot.ID)
				if th, _, ok := e.findThreadLocked(threadID); ok {
					has = th.Session.State == protocol.ThreadSessionBound && strings.TrimSpace(th.Session.ExternalID) != ""
				}
			})
			return has
		},
		MarkActive: func(sched protocol.BotSchedule, bot protocol.Bot) {
			e.doSync(func() {
				e.markScheduleActiveLocked(sched, bot)
			})
		},
		ClearActive: func(sched protocol.BotSchedule, bot protocol.Bot) {
			e.doSync(func() {
				e.clearScheduleActiveLocked(sched, bot)
			})
		},
		StopSession: func(sched protocol.BotSchedule, bot protocol.Bot, forgetConversation bool) {
			e.doSync(func() {
				e.stopScheduleThreadLocked(sched, bot, forgetConversation)
			})
		},
		ClearSessionStatus: func(scheduleID string) {
			e.doSync(func() {
				e.clearScheduleStatusByIDLocked(scheduleID)
			})
		},
		InterruptMainSession: func(sched protocol.BotSchedule, bot protocol.Bot) {
			e.doSync(func() {
				e.interruptMainScheduleSessionLocked(sched, bot)
			})
		},
		Deliver: func(ctx context.Context, req schedule.DeliveryRequest) error {
			return e.deliverScheduleRequest(ctx, req)
		},
		OnSchedulesChanged: func() {
			e.doSync(func() {
				e.reloadSchedulesLocked(true, false)
			})
		},
		OnToast: func(message, conversationID string) {
			e.doAsync(func() {
				e.toastLocked(message, conversationID)
			})
		},
		OnNotify: func(bot protocol.Bot, kind protocol.BotNotificationKind) {
			e.doSync(func() {
				var convID *string
				if kind.ScheduleID != nil {
					for _, sc := range e.schedules {
						if sc.ID == *kind.ScheduleID && sc.ThreadID != "" && sc.ThreadID != bot.ID {
							cid := sc.ThreadID
							convID = &cid
							break
						}
					}
				}
				e.notifyLocked(bot, kind, convID)
			})
		},
		OnRefreshState: func(threadID string) {
			e.refreshThreadStateByID(e.ctx, threadID)
		},
	}
	return schedule.NewScheduler(
		engineSchedulerStore{Store: e.store, e: e},
		hooks,
		schedule.WithClock(e.clock),
		schedule.WithCheckInterval(e.scheduleCheckInterval),
	)
}

func (e *Engine) startScheduleLoop() {
	e.spawn(func(ctx context.Context) {
		e.scheduler.CheckDue(ctx)
		ticker := time.NewTicker(e.scheduleCheckInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				e.doSync(func() {
					now := e.clock()
					e.reloadSchedulesLocked(true, true)
					e.reclaimIdleSessionsIfDueLocked(now)
					e.maybeCleanupTerminalDeliveriesLocked(now.UTC().UnixMilli())
				})
				e.scheduler.CheckDue(ctx)
			}
		}
	})
}

func (e *Engine) reloadSchedulesLocked(broadcast, reconcileExternal bool) {
	prev := e.schedules
	next := e.store.LoadSchedules()
	if reflect.DeepEqual(prev, next) {
		return
	}
	e.schedules = next
	e.handleSchedulePauseTransitionsLocked(prev, next)
	if broadcast {
		e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
	}
	if reconcileExternal && e.scheduler != nil {
		prevCopy := append([]protocol.BotSchedule(nil), prev...)
		nextCopy := append([]protocol.BotSchedule(nil), next...)
		e.spawn(func(_ context.Context) {
			e.scheduler.ReconcileExternalDeactivations(prevCopy, nextCopy)
		})
	}
}

func (e *Engine) runScheduleNow(sched protocol.BotSchedule) error {
	if e.scheduler == nil {
		return nil
	}
	return e.scheduler.RunNow(e.ctx, sched.ID)
}

func (e *Engine) toggleScheduleEnabled(sched protocol.BotSchedule) error {
	if e.scheduler == nil {
		return nil
	}
	_, err := e.scheduler.ToggleEnabled(sched.ID)
	return err
}

// scheduleEligibleLocked 校验项目定时任务前置不变量：项目处于 active 且执行 Bot 仍是项目成员。
func (e *Engine) scheduleEligibleLocked(sched protocol.BotSchedule) (bool, string) {
	projectID := sched.ProjectIDValue()
	if projectID == "" {
		return true, ""
	}
	project, ok := e.findProjectLocked(projectID)
	if !ok {
		return false, fmt.Sprintf("所属项目不存在（%s）", projectID)
	}
	if project.Status != protocol.ProjectStatusActive {
		return false, fmt.Sprintf("所属项目「%s」已归档或正在归档", project.Name)
	}
	bot, ok := e.findBotLocked(sched.BotID)
	if !ok {
		return false, "执行 Bot 不存在"
	}
	if !isBotProjectMember(project, bot) {
		return false, fmt.Sprintf("执行 Bot「%s」已不在项目「%s」中", bot.Name, project.Name)
	}
	return true, ""
}

// enabledProjectScheduleIDsLocked 返回指定项目下启用中的定时任务 ID（botID 为空表示全部执行 Bot）。
func (e *Engine) enabledProjectScheduleIDsLocked(projectID, botID string) []string {
	var ids []string
	for _, sc := range e.schedules {
		if sc.ProjectIDValue() != projectID || !sc.Enabled || (botID != "" && sc.BotID != botID) {
			continue
		}
		ids = append(ids, sc.ID)
	}
	return ids
}

// applySchedulePausesTx 在事务内为暂停的任务递增暂停版本并作废未决 schedule 投递。
func (e *Engine) applySchedulePausesTx(s *txSession, ids []string, reason string, nowMs int64) error {
	if len(ids) == 0 {
		return nil
	}
	open, err := s.ListOpenDeliveries("")
	if err != nil {
		return err
	}
	idSet := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		if _, err := s.BumpSchedulePauseVersion(id, nowMs); err != nil {
			return err
		}
		idSet[id] = struct{}{}
	}
	type cancelledAttempt struct {
		threadID   string
		deliveryID string
	}
	var cancelled []cancelledAttempt
	for _, d := range open {
		if d.Kind != deliveryKindSchedule {
			continue
		}
		p := unmarshalDeliveryPayload(d.Payload)
		if _, ok := idSet[p.ScheduleID]; !ok {
			continue
		}
		switch d.State {
		case deliveryStatePending:
			if _, err := s.SetDeliveryState(d.ID, []string{deliveryStatePending}, deliveryStateSuperseded, reason, nowMs); err != nil {
				return err
			}
		case deliveryStateSending:
			if _, err := s.SetDeliveryState(d.ID, []string{deliveryStateSending}, deliveryStateSuperseded, reason, nowMs); err != nil {
				return err
			}
			cancelled = append(cancelled, cancelledAttempt{threadID: d.ThreadID, deliveryID: d.ID})
		}
	}
	if len(cancelled) > 0 {
		s.AfterCommit(func() {
			for _, item := range cancelled {
				e.cancelActiveAttemptIf(item.threadID, []string{item.deliveryID})
			}
		})
	}
	return nil
}

// pauseSchedules 独立暂停路径：写盘暂停指定定时任务，递增暂停版本、作废未决投递并停掉后台会话。
func (e *Engine) pauseSchedules(ids []string, reason string) error {
	if len(ids) == 0 || e.scheduler == nil {
		return nil
	}
	var paused []protocol.BotSchedule
	for _, id := range ids {
		prev, updated, err := e.scheduler.UpdateWithoutNotify(id, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
			cur.Enabled = false
			cur.NextFireAt = nil
			return cur, nil
		})
		if err != nil {
			if errors.Is(err, schedule.ErrScheduleNotFound) {
				continue
			}
			return err
		}
		if prev.Enabled {
			paused = append(paused, updated)
		}
	}
	if len(paused) == 0 {
		return nil
	}
	pausedIDs := make([]string, len(paused))
	for i, sc := range paused {
		pausedIDs[i] = sc.ID
	}
	if err := e.commitOnLoop(func(s *txSession) error {
		return e.applySchedulePausesTx(s, pausedIDs, reason, timeNowMs(e))
	}); err != nil {
		return err
	}
	if !e.doSync(func() {
		byID := make(map[string]protocol.BotSchedule, len(paused))
		for _, sc := range paused {
			byID[sc.ID] = sc
		}
		for i := range e.schedules {
			if next, ok := byID[e.schedules[i].ID]; ok {
				e.schedules[i] = next
			}
		}
		e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
	}) {
		return errEngineStopped
	}
	e.scheduler.DeactivateSchedules(paused)
	return nil
}

func (e *Engine) deleteSchedule(sched protocol.BotSchedule) {
	if e.scheduler == nil {
		return
	}
	_, _ = e.scheduler.Delete(sched.ID)
}

func (e *Engine) isScheduleStillRunningLocked(sched protocol.BotSchedule, bot protocol.Bot) bool {
	threadID := e.scheduleTargetThreadIDLocked(sched, bot.ID)
	st, ok := e.threadStatuses[threadID]
	if !ok {
		return false
	}
	if sched.SessionMode == protocol.ScheduleSessionIsolated {
		return st.State == protocol.BotStateWorking || st.State == protocol.BotStateBlocked
	}
	if st.State != protocol.BotStateWorking && st.State != protocol.BotStateBlocked {
		return false
	}
	activeID := e.activeMainScheduleIDs[threadID]
	if activeID == "" && st.ActiveScheduleID != nil {
		activeID = *st.ActiveScheduleID
	}
	return activeID == sched.ID
}

func (e *Engine) markScheduleActiveLocked(sched protocol.BotSchedule, bot protocol.Bot) {
	sid := sched.ID
	threadID := e.scheduleTargetThreadIDLocked(sched, bot.ID)
	if sched.SessionMode != protocol.ScheduleSessionIsolated {
		e.activeMainScheduleIDs[threadID] = sched.ID
		e.turnState.cancelPostReplyGrace(threadID)
	}
	st := e.threadStatuses[threadID]
	st.State = protocol.BotStateWorking
	st.ActiveScheduleID = &sid
	e.threadStatuses[threadID] = st
	e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
}

func (e *Engine) clearScheduleActiveLocked(sched protocol.BotSchedule, bot protocol.Bot) {
	threadID := e.scheduleTargetThreadIDLocked(sched, bot.ID)
	if sched.SessionMode == protocol.ScheduleSessionIsolated {
		if st, ok := e.threadStatuses[threadID]; ok {
			st.ActiveScheduleID = nil
			e.threadStatuses[threadID] = st
			e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
		}
		return
	}
	if e.activeMainScheduleIDs[threadID] == sched.ID {
		delete(e.activeMainScheduleIDs, threadID)
	}
	if st, ok := e.threadStatuses[threadID]; ok && st.ActiveScheduleID != nil && *st.ActiveScheduleID == sched.ID {
		st.ActiveScheduleID = nil
		e.threadStatuses[threadID] = st
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
}

// stopScheduleThreadLocked 停止定时任务会话终端；forgetConversation 时先写盘关闭会话并作废会话绑定，再统一停止终端。
func (e *Engine) stopScheduleThreadLocked(sched protocol.BotSchedule, bot protocol.Bot, forgetConversation bool) {
	threadID := e.scheduleTargetThreadIDLocked(sched, bot.ID)
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return
	}
	if st, exists := e.threadStatuses[threadID]; exists {
		st.ActiveScheduleID = nil
		e.threadStatuses[threadID] = st
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
	if forgetConversation && th.Kind == protocol.ThreadKindSchedule {
		integration := agentIntegrationForID(e, th.AgentID, bot.AgentID)
		updated, _, writeErr := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			cur.Status = protocol.ThreadStatusClosed
			cur.Session = preallocatedSession(integration)
			return true
		})
		if writeErr != nil {
			log.Printf("[schedule] 关闭定时任务会话 %s 失败：%v", threadID, writeErr)
			return
		}
		th = updated
	}
	if th.Run != nil && th.Run.TerminalName != "" {
		e.requestStopThread(threadID, th.Run.Generation, "schedule-stop")
	}
}

func (e *Engine) clearScheduleStatusByIDLocked(scheduleID string) {
	threadID := protocol.ScheduleThreadIDPrefix + scheduleID
	for _, sc := range e.schedules {
		if sc.ID == scheduleID && sc.ThreadID != "" {
			threadID = sc.ThreadID
			break
		}
	}
	if _, ok := e.threadStatuses[threadID]; ok {
		delete(e.threadStatuses, threadID)
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
}

func (e *Engine) stopScheduleSessionsLocked(bot protocol.Bot) {
	for _, sc := range e.schedules {
		if sc.BotID != bot.ID || sc.SessionMode != protocol.ScheduleSessionIsolated {
			continue
		}
		e.stopScheduleThreadLocked(sc, bot, true)
		if sc.ThreadID == "" {
			continue
		}
		if err := e.updateScheduleThreadID(sc.ID, ""); err != nil {
			log.Printf("[schedule] 清空定时任务 %s 会话 ID 失败：%v", sc.ID, err)
		}
	}
}

func (e *Engine) interruptMainScheduleSessionLocked(sched protocol.BotSchedule, bot protocol.Bot) {
	threadID := bot.ID
	st, ok := e.threadStatuses[threadID]
	explicit := e.activeMainScheduleIDs[threadID] == sched.ID || (ok && st.ActiveScheduleID != nil && *st.ActiveScheduleID == sched.ID)
	if !explicit {
		return
	}
	delete(e.activeMainScheduleIDs, threadID)
	if ok {
		st.ActiveScheduleID = nil
		e.threadStatuses[threadID] = st
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
	th, _, found := e.findThreadLocked(threadID)
	if !found || th.Run == nil || th.Run.TerminalName == "" {
		return
	}
	if e.hasPendingThreadTaskLocked(threadID) {
		return
	}
	_ = e.withTx(func(s *txSession) error {
		return e.enqueueInterruptTxLocked(s, threadID, "", sched.ID, "", th.Run.Generation, 0, "schedule-interrupt", timeNowMs(e))
	})
}

// agentIntegrationForID 返回 Agent ID 对应的接入类型（未知时回退给定 ID）。
func agentIntegrationForID(e *Engine, agentID, fallbackID string) protocol.AgentIntegration {
	if ag, ok := e.findAgentLocked(agentID); ok {
		return ag.Integration
	}
	if ag, ok := e.findAgentLocked(fallbackID); ok {
		return ag.Integration
	}
	return protocol.IntegrationCodex
}

// deliverScheduleRequest 执行调度器投递：轮换/独立会话维护与入箱在同一事务完成。
func (e *Engine) deliverScheduleRequest(_ context.Context, req schedule.DeliveryRequest) error {
	return e.enqueueScheduleDelivery(req)
}

// handleSchedulePauseTransitionsLocked 显式暂停定时任务时递增暂停版本并作废旧批次未决投递。
func (e *Engine) handleSchedulePauseTransitionsLocked(prev, next []protocol.BotSchedule) {
	if e.loopGID.Load() == 0 || e.activeTxOnLoop() != nil {
		return
	}
	nextByID := make(map[string]protocol.BotSchedule, len(next))
	for _, sc := range next {
		nextByID[sc.ID] = sc
	}
	var paused []string
	for _, old := range prev {
		cur, exists := nextByID[old.ID]
		if exists && old.Enabled && !cur.Enabled && old.FireCount == cur.FireCount {
			paused = append(paused, cur.ID)
		}
	}
	if len(paused) == 0 {
		return
	}
	_ = e.withTx(func(s *txSession) error {
		return e.applySchedulePausesTx(s, paused, "定时任务已暂停", timeNowMs(e))
	})
}
