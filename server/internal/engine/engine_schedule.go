package engine

import (
	"context"
	"fmt"
	"log"
	"reflect"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
)

type isolatedScheduleSession struct {
	sched   protocol.BotSchedule
	bot     protocol.Bot
	session protocol.Bot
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
			name := schedule.SessionName(bot.HerdrSessionName, sched.ID)
			_, ok := e.store.LoadAgentSessions()[name]
			return ok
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
				e.stopScheduleSessionLocked(sched, bot, forgetConversation)
			})
		},
		ClearSessionStatus: func(scheduleID string) {
			e.doSync(func() {
				if _, ok := e.scheduleSessionStatuses[scheduleID]; ok {
					delete(e.scheduleSessionStatuses, scheduleID)
					e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
						ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
					})
				}
			})
		},
		InterruptMainSession: func(sched protocol.BotSchedule, bot protocol.Bot) {
			e.doSync(func() {
				e.interruptMainScheduleSessionLocked(sched, bot)
			})
		},
		Deliver: func(ctx context.Context, req schedule.DeliveryRequest) error {
			if req.Rotated && req.PreviousSession != nil {
				termName := req.PreviousSession.HerdrSessionName
				cleanup := pendingTerminalCleanup{
					ForgetConversation: true,
					OwnerBotID:         req.Bot.ID,
					ExpectedSessionID:  adapter.EffectiveSessionID(*req.PreviousSession),
					ScheduleID:         req.Schedule.ID,
					ScheduleEpoch:      req.PreviousEpoch,
				}
				if !e.runtimeAvailable() {
					if e.sessionMappingExists(termName) {
						return fmt.Errorf("herdr 运行时不可用，无法确认轮换前定时会话终端 %s 已停止，请稍后重试", termName)
					}
				} else {
					lock := e.terminalOpMutex(termName)
					lock.Lock()
					stopErr := e.runtime.StopTerminal(ctx, termName)
					if stopErr != nil {
						e.recordFailedTerminalCleanup(ctx, termName, cleanup)
						lock.Unlock()
						return fmt.Errorf("停止轮换前定时会话终端 %s 失败：%w", termName, stopErr)
					}
					e.clearPendingTerminalCleanup(termName)
					// 确认旧终端已停止后再清除会话映射，避免新任务复用旧活终端
					_ = e.store.RemoveAgentSessions(func(name string) bool { return name == termName })
					lock.Unlock()
				}
				if !e.runtimeAvailable() {
					_ = e.store.RemoveAgentSessions(func(name string) bool { return name == termName })
				}
			}
			return e.deliverDirectMessage(ctx, req.Message, req.TargetSession)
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
			e.doAsync(func() {
				e.notifyLocked(bot, kind, nil)
			})
		},
		OnRefreshState: func(terminalName string) {
			e.refreshBotStates(e.ctx, terminalName)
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
	if reconcileExternal && e.scheduler != nil {
		// 外部（如 MCP schedule_update/schedule_delete）修改了 schedules.json，异步清理已暂停/删除的会话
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

func (e *Engine) isolatedScheduleSessionsLocked() []isolatedScheduleSession {
	botByID := make(map[string]protocol.Bot, len(e.bots))
	for _, b := range e.bots {
		botByID[b.ID] = b
	}
	out := make([]isolatedScheduleSession, 0)
	for _, sc := range e.schedules {
		if sc.SessionMode != protocol.ScheduleSessionIsolated {
			continue
		}
		bot, ok := botByID[sc.BotID]
		if !ok {
			continue
		}
		out = append(out, isolatedScheduleSession{
			sched:   sc,
			bot:     bot,
			session: schedule.ScheduleSession(bot, sc, false),
		})
	}
	return out
}

func (e *Engine) isScheduleStillRunningLocked(sched protocol.BotSchedule, bot protocol.Bot) bool {
	if sched.SessionMode == protocol.ScheduleSessionIsolated {
		st, ok := e.scheduleSessionStatuses[sched.ID]
		return ok && (st.State == protocol.BotStateWorking || st.State == protocol.BotStateBlocked)
	}
	st, ok := e.botStatuses[bot.ID]
	if !ok || (st.State != protocol.BotStateWorking && st.State != protocol.BotStateBlocked) {
		return false
	}
	activeID := e.activeMainScheduleIDs[bot.ID]
	if activeID == "" && st.ActiveScheduleID != nil {
		activeID = *st.ActiveScheduleID
	}
	return activeID == sched.ID
}

func (e *Engine) markScheduleActiveLocked(sched protocol.BotSchedule, bot protocol.Bot) {
	sid := sched.ID
	if sched.SessionMode == protocol.ScheduleSessionIsolated {
		st := e.scheduleSessionStatuses[sched.ID]
		st.State = protocol.BotStateWorking
		st.ActiveScheduleID = &sid
		e.scheduleSessionStatuses[sched.ID] = st
		e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
			ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
		})
		return
	}
	e.activeMainScheduleIDs[bot.ID] = sched.ID
	e.turnState.cancelPostReplyGrace(bot.ID)
	st := e.botStatuses[bot.ID]
	st.State = protocol.BotStateWorking
	st.ActiveScheduleID = &sid
	e.botStatuses[bot.ID] = st
	e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
}

func (e *Engine) clearScheduleActiveLocked(sched protocol.BotSchedule, bot protocol.Bot) {
	if sched.SessionMode == protocol.ScheduleSessionIsolated {
		if st, ok := e.scheduleSessionStatuses[sched.ID]; ok {
			st.ActiveScheduleID = nil
			e.scheduleSessionStatuses[sched.ID] = st
			e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
				ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
			})
		}
		return
	}
	if e.activeMainScheduleIDs[bot.ID] == sched.ID {
		delete(e.activeMainScheduleIDs, bot.ID)
	}
	if st, ok := e.botStatuses[bot.ID]; ok && st.ActiveScheduleID != nil && *st.ActiveScheduleID == sched.ID {
		st.ActiveScheduleID = nil
		e.botStatuses[bot.ID] = st
		e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
	}
}

func (e *Engine) stopScheduleSessionLocked(sched protocol.BotSchedule, bot protocol.Bot, forgetConversation bool) {
	sess := schedule.ScheduleSession(bot, sched, false)
	prevStatus, hadStatus := e.scheduleSessionStatuses[sched.ID]
	if hadStatus {
		delete(e.scheduleSessionStatuses, sched.ID)
		e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
			ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
		})
	}
	if _, stopping := e.stoppingScheduleIDs[sched.ID]; stopping {
		return
	}
	e.stoppingScheduleIDs[sched.ID] = struct{}{}
	schedID := sched.ID
	termName := sess.HerdrSessionName
	schedEpoch := sched.SessionEpoch
	botID := bot.ID
	sessionID := adapter.EffectiveSessionID(sess)
	e.spawn(func(ctx context.Context) {
		var stopErr error
		cleanup := pendingTerminalCleanup{
			ForgetConversation: forgetConversation,
			OwnerBotID:         botID,
			ExpectedSessionID:  sessionID,
			ScheduleID:         schedID,
			ScheduleEpoch:      schedEpoch,
		}
		if e.runtimeAvailable() {
			lock := e.terminalOpMutex(termName)
			lock.Lock()
			stopErr = e.runtime.StopTerminal(ctx, termName)
			if stopErr != nil {
				log.Printf("[schedule] 停止独立定时会话终端 %s 失败，将在下次回收检查重试：%v", termName, stopErr)
				e.recordFailedTerminalCleanup(ctx, termName, cleanup)
			} else {
				e.clearPendingTerminalCleanup(termName)
				if forgetConversation {
					_ = e.store.RemoveAgentSessions(func(name string) bool { return name == termName })
				}
			}
			lock.Unlock()
		} else if e.sessionMappingExists(termName) {
			stopErr = fmt.Errorf("herdr 运行时不可用，无法确认独立定时会话终端 %s 已停止", termName)
			e.recordUnavailableTerminalCleanup(termName, cleanup)
		}
		e.doAsync(func() {
			if stopErr != nil && hadStatus && !forgetConversation && e.isScheduleStopTargetCurrentLocked(schedID, botID, schedEpoch) {
				if _, exists := e.scheduleSessionStatuses[schedID]; !exists {
					e.scheduleSessionStatuses[schedID] = prevStatus
					e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
						ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
					})
				}
			}
			delete(e.stoppingScheduleIDs, schedID)
		})
	})
}

// isScheduleStopTargetCurrentLocked 核对失败回填前的计划与 Bot 归属、模式、代次是否与停止时一致。
func (e *Engine) isScheduleStopTargetCurrentLocked(schedID, botID string, epoch int) bool {
	if _, ok := e.findBotLocked(botID); !ok {
		return false
	}
	for _, sc := range e.schedules {
		if sc.ID != schedID {
			continue
		}
		return sc.BotID == botID && sc.SessionMode == protocol.ScheduleSessionIsolated && sc.SessionEpoch == epoch
	}
	return false
}

func (e *Engine) stopScheduleSessionsLocked(bot protocol.Bot) {
	for _, sc := range e.schedules {
		if sc.BotID == bot.ID && sc.SessionMode == protocol.ScheduleSessionIsolated {
			e.stopScheduleSessionLocked(sc, bot, true)
		}
	}
}

func (e *Engine) interruptMainScheduleSessionLocked(sched protocol.BotSchedule, bot protocol.Bot) {
	st, ok := e.botStatuses[bot.ID]
	explicit := e.activeMainScheduleIDs[bot.ID] == sched.ID || (ok && st.ActiveScheduleID != nil && *st.ActiveScheduleID == sched.ID)
	if !explicit {
		return
	}
	delete(e.activeMainScheduleIDs, bot.ID)
	if ok {
		st.ActiveScheduleID = nil
		e.botStatuses[bot.ID] = st
		e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
	}
	if !e.hasPendingMainTaskLocked(bot.ID) && e.runtime != nil && e.runtime.IsAvailable() {
		termName := bot.HerdrSessionName
		e.spawn(func(ctx context.Context) {
			_ = e.runtime.InterruptTerminal(ctx, termName, 3)
			e.refreshBotStates(ctx, termName)
		})
	}
}

func (e *Engine) applyScheduleSessionStatusLocked(snapshot protocol.BotRuntimeStatus, sched protocol.BotSchedule, bot protocol.Bot, notifyTransition bool) {
	st := snapshot
	st.Title = nil
	isActiveOrAlert := schedule.HasActiveScheduleStatus(st)
	if !sched.Enabled && st.State == protocol.BotStateIdle && !isActiveOrAlert {
		e.stopScheduleSessionLocked(sched, bot, false)
		return
	}
	if st.State == protocol.BotStateOffline {
		if _, ok := e.scheduleSessionStatuses[sched.ID]; ok {
			delete(e.scheduleSessionStatuses, sched.ID)
			e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
				ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
			})
		}
		return
	}
	if isActiveOrAlert {
		sid := sched.ID
		st.ActiveScheduleID = &sid
	} else {
		st.ActiveScheduleID = nil
	}
	prev, hasPrev := e.scheduleSessionStatuses[sched.ID]
	var prevPtr *protocol.BotRuntimeStatus
	if hasPrev {
		cp := prev
		prevPtr = &cp
	}
	if !hasPrev || !reflect.DeepEqual(prev, st) {
		e.scheduleSessionStatuses[sched.ID] = st
		e.broadcastLocked(protocol.EventScheduleSessionStatuses, protocol.ScheduleSessionStatusesEventData{
			ScheduleSessionStatuses: copyMap(e.scheduleSessionStatuses),
		})
	}
	if !notifyTransition {
		return
	}
	alert := schedule.SessionAlertTransition(prevPtr, st)
	if alert == nil {
		return
	}
	switch alert.Kind {
	case schedule.SessionAlertBlocked:
		e.notifyLocked(bot, protocol.BotNotificationKind{
			Kind:   protocol.NotifyKindScheduleSessionBlocked,
			Prompt: alert.Blocked,
		}, nil)
	case schedule.SessionAlertError:
		msg := alert.ErrorMessage
		e.notifyLocked(bot, protocol.BotNotificationKind{
			Kind:    protocol.NotifyKindScheduleSessionError,
			Message: &msg,
		}, nil)
	}
}
