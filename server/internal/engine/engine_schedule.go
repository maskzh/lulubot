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
		return scheduleThreadIDPrefix + sched.ID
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
	if err := e.store.UpsertThread(thread); err != nil {
		return protocol.Thread{}, err
	}
	e.threads = append(e.threads, thread)
	e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{thread}, RemovedIDs: []string{}})
	if _, exists := e.readCursors[threadID]; !exists {
		e.readCursors[threadID] = EmptyConversationInitialCursor(e.clock().UTC())
		_ = e.store.SaveReadCursors(e.readCursors)
		e.broadcastReadCursorsLocked()
	}
	return thread, nil
}

// updateScheduleThreadID 将调度任务引用的当前话题 ID 持久化并广播。
func (e *Engine) updateScheduleThreadID(scheduleID, threadID string) {
	changed := false
	for i := range e.schedules {
		if e.schedules[i].ID == scheduleID {
			if e.schedules[i].ThreadID != threadID {
				e.schedules[i].ThreadID = threadID
				_ = e.store.UpsertSchedule(e.schedules[i])
				changed = true
			}
			break
		}
	}
	if changed {
		e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
	}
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
		e.store,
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
	e.normalizeThreadsStateLocked()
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

// stopScheduleThreadLocked 停止定时任务话题终端；forgetConversation 时关闭话题并作废会话绑定。
func (e *Engine) stopScheduleThreadLocked(sched protocol.BotSchedule, bot protocol.Bot, forgetConversation bool) {
	threadID := e.scheduleTargetThreadIDLocked(sched, bot.ID)
	th, idx, ok := e.findThreadLocked(threadID)
	if !ok {
		return
	}
	if st, exists := e.threadStatuses[threadID]; exists {
		st.ActiveScheduleID = nil
		e.threadStatuses[threadID] = st
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
	if forgetConversation && th.Kind == protocol.ThreadKindSchedule {
		th.Status = protocol.ThreadStatusClosed
		th.Session = preallocatedSession(agentIntegrationForID(e, th.AgentID, bot.AgentID))
		th.UpdatedAt = protocol.NowTimestamp()
		e.threads[idx] = th
		_ = e.store.UpsertThread(th)
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{}, RemovedIDs: []string{th.ID}})
	}
	if th.Run != nil && th.Run.TerminalName != "" {
		e.stopThreadTerminalAsync(threadID)
	}
}

// stopScheduleSessionsForDeleteLocked 删除 Bot 时关闭其独立定时任务话题并停止终端。
func (e *Engine) stopScheduleSessionsForDeleteLocked(sc protocol.BotSchedule, bot protocol.Bot) error {
	if sc.SessionMode != protocol.ScheduleSessionIsolated {
		return nil
	}
	e.stopScheduleThreadLocked(sc, bot, true)
	return nil
}

func (e *Engine) clearScheduleStatusByIDLocked(scheduleID string) {
	threadID := scheduleThreadIDPrefix + scheduleID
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
		changed := false
		for i := range e.schedules {
			if e.schedules[i].ID == sc.ID && e.schedules[i].ThreadID != "" {
				e.schedules[i].ThreadID = ""
				_ = e.store.UpsertSchedule(e.schedules[i])
				changed = true
			}
		}
		if changed {
			e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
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
			var createErr error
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
				e.updateScheduleThreadID(createSched.ID, threadID)
			})
			if createErr != nil {
				return createErr
			}
		} else if req.Rotated || threadID != req.Schedule.ThreadID {
			e.doSync(func() {
				e.updateScheduleThreadID(createSched.ID, threadID)
			})
		}
	} else if threadID == "" {
		threadID = req.Bot.ID
	}
	return e.deliverDirectMessage(ctx, req.Message, threadID, req.Bot)
}

// closeScheduleThreadForRotation 轮换时先写 stopping 意图并确认旧定时话题终端停止，再关闭旧话题。
func (e *Engine) closeScheduleThreadForRotation(ctx context.Context, threadID string) error {
	var (
		termName string
		gen      int
		hasRun   bool
	)
	e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || !th.IsOpen() {
			return
		}
		if th.Run != nil && th.Run.TerminalName != "" {
			termName = th.Run.TerminalName
			gen = th.Run.Generation
			hasRun = true
			e.markThreadRunStateLocked(threadID, gen, protocol.ThreadRunStopping)
		}
	})
	if hasRun {
		if e.runtime == nil || !e.runtime.IsAvailable() {
			return fmt.Errorf("herdr 运行时不可用，无法确认轮换前定时话题终端 %s 已停止", termName)
		}
		lock := e.terminalOpMutex("thread:" + threadID)
		lock.Lock()
		err := e.runtime.StopTerminal(ctx, termName)
		lock.Unlock()
		if err != nil {
			log.Printf("[schedule] 停止轮换前定时话题终端 %s 失败，将在下次回收重试：%v", termName, err)
			return fmt.Errorf("停止轮换前定时话题终端 %s 失败：%w", termName, err)
		}
	}
	e.doSync(func() {
		th, idx, ok := e.findThreadLocked(threadID)
		if !ok {
			return
		}
		th.Run = nil
		th.Status = protocol.ThreadStatusClosed
		th.UpdatedAt = protocol.NowTimestamp()
		e.threads[idx] = th
		_ = e.store.UpsertThread(th)
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{}, RemovedIDs: []string{th.ID}})
	})
	return nil
}
