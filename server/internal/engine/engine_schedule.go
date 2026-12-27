package engine

import (
	"context"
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

// scheduleTargetThreadIDLocked 解析定时任务当前目标话题 ID：独立任务取当前 schedule.ThreadID，主任务取默认话题。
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

// createScheduleThreadRecordLocked 为独立定时任务创建新的 Kind=schedule 话题。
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
	thread := protocol.Thread{
		ID:           threadID,
		BotID:        bot.ID,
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
		_ = e.store.SaveReadCursors(e.readCursors)
		e.broadcastReadCursorsLocked()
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
					e.reloadSchedulesLocked(true, true)
					e.reclaimIdleSessionsIfDueLocked(e.clock())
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

func (e *Engine) runScheduleNow(sched protocol.BotSchedule) {
	if e.scheduler == nil {
		return
	}
	_ = e.scheduler.RunNow(e.ctx, sched.ID)
}

func (e *Engine) toggleScheduleEnabled(sched protocol.BotSchedule) {
	if e.scheduler == nil {
		return
	}
	_, _ = e.scheduler.ToggleEnabled(sched.ID)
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

// stopScheduleThreadLocked 停止定时任务话题终端；forgetConversation 时先写盘关闭话题并作废会话绑定，再统一停止终端。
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
			log.Printf("[schedule] 关闭定时任务话题 %s 失败：%v", threadID, writeErr)
			return
		}
		th = updated
	}
	if th.Run != nil && th.Run.TerminalName != "" {
		e.spawnStopThreadRun(threadID, th.Run.Generation)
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
			log.Printf("[schedule] 清空定时任务 %s 话题 ID 失败：%v", sc.ID, err)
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
	if !found || th.Run == nil || th.Run.TerminalName == "" || e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	if e.hasPendingThreadTaskLocked(threadID) {
		return
	}
	termName := th.Run.TerminalName
	e.spawn(func(ctx context.Context) {
		_ = e.runtime.InterruptTerminal(ctx, termName, 3)
		e.refreshBotStates(ctx, termName)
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

// deliverScheduleRequest 执行调度器投递：轮换时关闭旧话题开新话题，按话题投递触发消息。
func (e *Engine) deliverScheduleRequest(ctx context.Context, req schedule.DeliveryRequest) error {
	if req.Rotated && req.PreviousThreadID != "" {
		if err := e.closeScheduleThreadForRotation(ctx, req.PreviousThreadID); err != nil {
			return err
		}
	}
	threadID := req.ThreadID
	if req.Schedule.SessionMode == protocol.ScheduleSessionIsolated {
		var needCreate bool
		var createBot protocol.Bot
		var createSched protocol.BotSchedule
		e.doSync(func() {
			bot, ok := e.findBotLocked(req.Bot.ID)
			if !ok {
				return
			}
			createBot = bot
			createSched = req.Schedule
			if threadID == "" {
				needCreate = true
				return
			}
			th, _, exists := e.findThreadLocked(threadID)
			if !exists || !th.IsOpen() || th.Kind != protocol.ThreadKindSchedule {
				needCreate = true
			}
		})
		if needCreate {
			var createErr, writeErr error
			e.doSync(func() {
				if createBot.ID == "" {
					createErr = fmt.Errorf("目标 Bot 不存在")
					return
				}
				th, err := e.createScheduleThreadRecordLocked(createSched, createBot, "")
				if err != nil {
					createErr = err
					return
				}
				threadID = th.ID
				writeErr = e.updateScheduleThreadID(createSched.ID, threadID)
			})
			if createErr != nil {
				return createErr
			}
			if writeErr != nil {
				return writeErr
			}
		} else if req.Rotated || threadID != req.Schedule.ThreadID {
			var writeErr error
			e.doSync(func() {
				writeErr = e.updateScheduleThreadID(createSched.ID, threadID)
			})
			if writeErr != nil {
				return writeErr
			}
		}
	} else if threadID == "" {
		threadID = req.Bot.ID
	}
	return e.deliverDirectMessage(ctx, req.Message, threadID, req.Bot)
}

// closeScheduleThreadForRotation 轮换时在话题锁内确认旧定时话题终端停止，再写盘关闭旧话题。
func (e *Engine) closeScheduleThreadForRotation(ctx context.Context, threadID string) error {
	lock := e.threadOpMutex(threadID)
	lock.Lock()
	var (
		open     bool
		gen      int
		writeErr error
	)
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || !th.IsOpen() {
			return
		}
		open = true
		if th.Run != nil && th.Run.TerminalName != "" {
			gen = th.Run.Generation
		}
	}) {
		lock.Unlock()
		return fmt.Errorf("引擎正在停止")
	}
	if !open {
		lock.Unlock()
		return nil
	}
	if gen > 0 {
		if err := e.stopThreadRunLocked(ctx, threadID, gen); err != nil {
			lock.Unlock()
			return fmt.Errorf("停止轮换前定时话题终端 %s 失败：%w", threadID, err)
		}
	}
	if !e.doSync(func() {
		_, _, writeErr = e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			cur.Run = nil
			cur.Status = protocol.ThreadStatusClosed
			return true
		})
	}) {
		lock.Unlock()
		return fmt.Errorf("引擎正在停止")
	}
	lock.Unlock()
	if writeErr != nil {
		return writeErr
	}
	e.cleanupClosedThreadMutex(threadID)
	return nil
}
