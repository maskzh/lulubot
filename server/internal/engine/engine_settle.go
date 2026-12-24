package engine

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 回合结算定时常量。
const (
	// turnSettleTimerPadding 空闲确认复查定时器额外增加的微小裕量。
	turnSettleTimerPadding = 100 * time.Millisecond
)

// --- 任务结束判定与回合结算 ---

func canCompleteImmediatelyOnReply(task protocol.DispatchTask) bool {
	return task.Reply != nil
}

func (e *Engine) completeRepliedTasksLocked() {
	var toComplete []protocol.DispatchTask
	for _, tk := range e.tasks {
		if tk.Status == protocol.TaskStatusRunning && canCompleteImmediatelyOnReply(tk) {
			toComplete = append(toComplete, tk)
		}
	}
	for _, tk := range toComplete {
		e.completeTaskLocked(tk)
	}
}

func (e *Engine) settlePendingTasksLocked(botID string, groupID *string, status protocol.BotRuntimeStatus) {
	now := e.clock()
	var running []protocol.DispatchTask
	for _, tk := range e.tasks {
		if tk.BotID == botID && equalStrPtr(tk.GroupID, groupID) && tk.Status == protocol.TaskStatusRunning {
			running = append(running, tk)
		}
	}
	for _, tk := range running {
		if canCompleteImmediatelyOnReply(tk) {
			e.completeTaskLocked(tk)
			continue
		}
		progress := evaluateTurnProgress(tk, status, now, e.turnSettleDuration)
		switch progress.Kind {
		case turnProgressInProgress:
			e.turnState.cancelSettle(tk.ID)
		case turnProgressSettling:
			if _, exists := e.turnState.settleChecks[tk.ID]; exists {
				continue
			}
			bot, ok := e.findBotLocked(botID)
			if !ok {
				continue
			}
			termName := e.sessionForTask(bot, groupID).HerdrSessionName
			taskID := tk.ID
			delay := progress.Remaining + turnSettleTimerPadding
			var timer *time.Timer
			timer = time.AfterFunc(delay, func() {
				matched := false
				if !e.doSync(func() {
					if e.turnState.settleChecks[taskID] == timer {
						delete(e.turnState.settleChecks, taskID)
						matched = true
					}
				}) {
					return
				}
				if !matched || e.ctx.Err() != nil {
					return
				}
				e.refreshBotStates(e.ctx, termName)
			})
			e.turnState.settleChecks[taskID] = timer
		case turnProgressEnded:
			var latest *protocol.DispatchTask
			for _, cur := range e.store.LoadTasks() {
				if cur.ID == tk.ID {
					cp := cur
					latest = &cp
					break
				}
			}
			if latest == nil || latest.Status != protocol.TaskStatusRunning {
				continue
			}
			if latest.Reply != nil {
				e.completeTaskLocked(*latest)
			} else if e.canSilentlyCompleteOnTurnEndLocked(*latest) {
				e.completeTaskLocked(*latest)
			} else if !latest.ReplyReminded {
				if bot, ok := e.findBotLocked(botID); ok {
					e.remindReplyLocked(*latest, bot)
				}
			} else {
				e.failTaskLocked(tk.ID, "Agent 结束了工作，但没有回复（可打开终端查看会话）")
			}
		case turnProgressAgentExited:
			e.failTaskLocked(tk.ID, "Agent 已退出，请重试")
		case turnProgressFailed:
			e.failTaskLocked(tk.ID, progress.Reason)
		}
	}
}

func (e *Engine) remindReplyLocked(task protocol.DispatchTask, bot protocol.Bot) {
	e.turnState.cancelSettle(task.ID)
	_, _ = e.mutateTask(task.ID, func(tk *protocol.DispatchTask) {
		tk.ReplyReminded = true
		tk.AwaitTurnAfter = nil
	})
	e.reloadTasksLocked(true)
	sess := e.sessionForTask(bot, task.GroupID)
	e.sendInBackground(task.ID, sess.HerdrSessionName, func(ctx context.Context) error {
		return e.deliverReplyReminderToRuntime(ctx, task, bot)
	})
}

func (e *Engine) completeTaskLocked(task protocol.DispatchTask) {
	now := protocol.NewTimestamp(e.clock().UTC())
	updated, ok := e.finishTaskLocked(task.ID, func(tk *protocol.DispatchTask) {
		tk.Status = protocol.TaskStatusCompleted
		tk.CompletedAt = &now
	})
	if !ok {
		return
	}
	e.dismissActiveBlockingSurfacesForEndedTaskLocked(updated)
	if updated.GroupID != nil && *updated.GroupID != "" {
		e.finishGroupTaskLocked(updated)
	} else {
		e.routeCompletedTaskLocked(updated)
		e.forwardReplyToIMIfNeededLocked(updated)
	}
	if updated.FromBotID == nil && updated.IMSource == nil && updated.Reply != nil && updated.Label == nil {
		if bot, found := e.findBotLocked(updated.BotID); found {
			summary := updated.Reply.Text
			e.notifyLocked(bot, protocol.BotNotificationKind{
				Kind:    protocol.NotifyKindReply,
				Summary: &summary,
			}, updated.GroupID)
		}
	}
	if updated.GroupID == nil {
		e.flushPendingBoardWakesLocked(updated.BotID)
	}
}

func (e *Engine) forwardReplyIfNeededLocked(task protocol.DispatchTask) {
	if task.FromBotID == nil || *task.FromBotID == "" || task.Reply == nil {
		return
	}
	requester, ok := e.findBotLocked(*task.FromBotID)
	if !ok {
		return
	}
	now := e.clock().UTC()
	summary := task.Reply.Text
	senderID := task.BotID
	var rootTaskID *string
	if task.RootTaskID != nil && *task.RootTaskID != "" {
		r := *task.RootTaskID
		rootTaskID = &r
	}
	parentTaskID := task.ID
	forwarded := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         requester.ID,
		BotName:       requester.Name,
		Prompt:        summary,
		DisplayPrompt: &summary,
		SenderBotID:   &senderID,
		RootTaskID:    rootTaskID,
		ParentTaskID:  &parentTaskID,
		RelayDepth:    task.RelayDepth + 1,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if err := e.store.UpsertTask(forwarded); err != nil {
		e.toastLocked(fmt.Sprintf("转交「%s」的回复失败：%v", task.BotName, err), requester.ID)
		return
	}
	e.deliverTaskLocked(forwarded, requester)
}

func (e *Engine) failTaskLocked(taskID, reason string) {
	now := protocol.NewTimestamp(e.clock().UTC())
	r := reason
	updated, ok := e.finishTaskLocked(taskID, func(tk *protocol.DispatchTask) {
		tk.Status = protocol.TaskStatusFailed
		tk.CompletedAt = &now
		tk.ErrorMessage = &r
	})
	if !ok {
		return
	}
	e.dismissActiveBlockingSurfacesForEndedTaskLocked(updated)
	if updated.GroupID != nil && *updated.GroupID != "" {
		e.finishGroupTaskLocked(updated)
	} else {
		e.routeFailedOrCancelledTaskLocked(updated, false, reason)
		e.forwardFailureToIMIfNeededLocked(updated, reason)
	}
	if bot, found := e.findBotLocked(updated.BotID); found {
		e.notifyLocked(bot, protocol.BotNotificationKind{
			Kind:   protocol.NotifyKindTaskFailed,
			Reason: &r,
		}, updated.GroupID)
	}
	if updated.GroupID == nil {
		e.flushPendingBoardWakesLocked(updated.BotID)
	}
}

func (e *Engine) finishTaskLocked(taskID string, mutate func(tk *protocol.DispatchTask)) (protocol.DispatchTask, bool) {
	e.turnState.cancelSettle(taskID)
	updated, ok, err := e.mutateTaskCond(taskID, func(tk *protocol.DispatchTask) bool {
		// 已进入终态（cancelled / completed / failed）的任务不再被旧异步回调覆盖
		if !protocol.IsPendingTaskStatus(tk.Status) {
			return false
		}
		mutate(tk)
		if bot, found := e.findBotLocked(tk.BotID); found {
			e.captureTerminalAgentBindingLocked(tk, bot)
		}
		return true
	})
	e.reloadTasksLocked(true)
	if err == nil && ok {
		e.archiveTopicTaskLocked(updated)
		e.clearWorkingBadgeIfIdleLocked(updated)
		return updated, true
	}
	return protocol.DispatchTask{}, false
}

func (e *Engine) clearWorkingBadgeIfIdleLocked(task protocol.DispatchTask) {
	botID := task.BotID
	for _, tk := range e.tasks {
		if tk.BotID == botID && protocol.IsPendingTaskStatus(tk.Status) {
			return
		}
	}
	if _, ok := e.botActivities[botID]; ok {
		delete(e.botActivities, botID)
		e.broadcastLocked(protocol.EventBotActivities, protocol.BotActivitiesEventData{BotActivities: copyMap(e.botActivities)})
	}
	// 收到 reply 结单后先隐藏 loading 一段静默窗口（默认 10s）；
	// 期间若触发新工具调用或满窗仍在工作，再恢复显示 working。
	if task.Reply != nil && task.GroupID == nil && e.activeMainScheduleIDs[botID] == "" {
		e.startPostReplyGraceLocked(botID, task)
	}
	if bot, ok := e.findBotLocked(botID); ok {
		termName := bot.HerdrSessionName
		e.spawn(func(ctx context.Context) {
			e.refreshBotStates(ctx, termName)
		})
	}
}

// startPostReplyGraceLocked 在 reply 结单时启动静默窗口并立即将 working 暂隐为 idle。
func (e *Engine) startPostReplyGraceLocked(botID string, task protocol.DispatchTask) {
	e.turnState.cancelPostReplyGrace(botID)
	now := e.clock().UTC()
	var turnCopy *int
	lastFgCmd := ""
	if st, ok := e.botStatuses[botID]; ok {
		if st.Turn != nil {
			v := *st.Turn
			turnCopy = &v
		}
		if st.ForegroundCommand != nil {
			lastFgCmd = strings.TrimSpace(*st.ForegroundCommand)
		}
		if st.State == protocol.BotStateWorking {
			st.State = protocol.BotStateIdle
			e.botStatuses[botID] = st
			e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
		}
	}
	if turnCopy == nil && task.AwaitTurnAfter != nil {
		v := *task.AwaitTurnAfter
		turnCopy = &v
	}

	termName := ""
	if bot, ok := e.findBotLocked(botID); ok {
		termName = bot.HerdrSessionName
	}
	grace := &postReplyGrace{
		turn:      turnCopy,
		until:     now.Add(e.postReplyGraceDuration),
		lastFgCmd: lastFgCmd,
	}
	grace.timer = time.AfterFunc(e.postReplyGraceDuration, func() {
		expired := false
		if !e.doSync(func() {
			if e.turnState.postReplyGraces[botID] == grace {
				delete(e.turnState.postReplyGraces, botID)
				expired = true
			}
		}) {
			return
		}
		if !expired || e.ctx.Err() != nil {
			return
		}
		e.refreshBotStates(e.ctx, termName)
	})
	e.turnState.postReplyGraces[botID] = grace
}

// breakPostReplyGraceLocked 在静默窗口内检测到新工具调用时提前结束隐藏，立即恢复 working 并同步真实运行态。
func (e *Engine) breakPostReplyGraceLocked(botID string) {
	if _, ok := e.turnState.postReplyGraces[botID]; !ok {
		return
	}
	e.turnState.cancelPostReplyGrace(botID)
	if st, ok := e.botStatuses[botID]; ok && st.State == protocol.BotStateIdle {
		nowTS := protocol.NewTimestamp(e.clock().UTC())
		st.State = protocol.BotStateWorking
		st.StatusSince = &nowTS
		e.botStatuses[botID] = st
		e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
	}
	if bot, ok := e.findBotLocked(botID); ok {
		termName := bot.HerdrSessionName
		e.spawn(func(ctx context.Context) {
			e.refreshBotStates(ctx, termName)
		})
	}
}

func equalStrPtr(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}
