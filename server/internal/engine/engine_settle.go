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

func (e *Engine) settlePendingTasksLocked(threadID string, status protocol.BotRuntimeStatus) {
	now := e.clock()
	var running []protocol.DispatchTask
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning {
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
				var terminal string
				e.doSync(func() {
					if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil {
						terminal = th.Run.TerminalName
					}
				})
				if terminal != "" {
					e.refreshBotStates(e.ctx, terminal)
				} else {
					e.refreshBotStates(e.ctx, "")
				}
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
				if bot, ok := e.findBotLocked(tk.BotID); ok {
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
	_, ok, err := e.mutateTaskCond(task.ID, func(tk *protocol.DispatchTask) bool {
		tk.ReplyReminded = true
		tk.AwaitTurnAfter = nil
		return true
	})
	if err != nil || !ok {
		return
	}
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	e.sendInBackground(task.ID, threadID, func(ctx context.Context) error {
		return e.deliverReplyReminderToRuntime(ctx, task, bot)
	})
}

func (e *Engine) completeTaskLocked(task protocol.DispatchTask) {
	now := protocol.NewTimestamp(e.clock().UTC())
	updated, ok, _ := e.finishTaskLocked(task.ID, func(tk *protocol.DispatchTask) {
		tk.Status = protocol.TaskStatusCompleted
		tk.CompletedAt = &now
	})
	if !ok {
		return
	}
	e.dismissActiveBlockingSurfacesForEndedTaskLocked(updated)
	e.routeCompletedTaskLocked(updated)
	e.forwardReplyToIMIfNeededLocked(updated)
	if updated.FromBotID == nil && updated.IMSource == nil && updated.Reply != nil && updated.Label == nil {
		if bot, found := e.findBotLocked(updated.BotID); found {
			summary := updated.Reply.Text
			var convID *string
			if updated.ThreadID != "" && updated.ThreadID != bot.ID {
				cid := updated.ThreadID
				convID = &cid
			}
			e.notifyLocked(bot, protocol.BotNotificationKind{
				Kind:    protocol.NotifyKindReply,
				Summary: &summary,
			}, convID)
		}
	}
	e.flushThreadQueueLocked(updated.ThreadID)
	e.flushPendingBoardWakesLocked(updated.ThreadID)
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
	targetThreadID := requester.ID
	if task.FromThreadID != nil && strings.TrimSpace(*task.FromThreadID) != "" {
		targetThreadID = *task.FromThreadID
	}
	forwarded := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         requester.ID,
		BotName:       requester.Name,
		Prompt:        summary,
		DisplayPrompt: &summary,
		SenderBotID:   &senderID,
		RootTaskID:    rootTaskID,
		ParentTaskID:  &parentTaskID,
		ThreadID:      targetThreadID,
		RelayDepth:    task.RelayDepth + 1,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if err := e.upsertTaskLocked(forwarded); err != nil {
		e.toastLocked(fmt.Sprintf("转交「%s」的回复失败：%v", task.BotName, err), targetThreadID)
		return
	}
	e.enqueueOrDeliverTaskLocked(forwarded, requester)
}

func (e *Engine) failTaskLocked(taskID, reason string) {
	now := protocol.NewTimestamp(e.clock().UTC())
	r := reason
	updated, ok, _ := e.finishTaskLocked(taskID, func(tk *protocol.DispatchTask) {
		tk.Status = protocol.TaskStatusFailed
		tk.CompletedAt = &now
		tk.ErrorMessage = &r
	})
	if !ok {
		return
	}
	e.dismissActiveBlockingSurfacesForEndedTaskLocked(updated)
	e.routeFailedOrCancelledTaskLocked(updated, false, reason)
	e.forwardFailureToIMIfNeededLocked(updated, reason)
	if bot, found := e.findBotLocked(updated.BotID); found {
		var convID *string
		if updated.ThreadID != "" && updated.ThreadID != bot.ID {
			cid := updated.ThreadID
			convID = &cid
		}
		e.notifyLocked(bot, protocol.BotNotificationKind{
			Kind:   protocol.NotifyKindTaskFailed,
			Reason: &r,
		}, convID)
	}
	e.flushThreadQueueLocked(updated.ThreadID)
	e.flushPendingBoardWakesLocked(updated.ThreadID)
}

func (e *Engine) finishTaskLocked(taskID string, mutate func(tk *protocol.DispatchTask)) (protocol.DispatchTask, bool, error) {
	e.turnState.cancelSettle(taskID)
	memSteps := e.taskStepsLocked(taskID)
	updated, ok, err := e.mutateTaskCond(taskID, func(tk *protocol.DispatchTask) bool {
		if !protocol.IsPendingTaskStatus(tk.Status) {
			return false
		}
		if memSteps != nil && len(memSteps) > 0 {
			tk.Steps = append([]protocol.TaskStep(nil), memSteps...)
		}
		mutate(tk)
		return true
	})
	if err != nil {
		return protocol.DispatchTask{}, false, err
	}
	if ok {
		e.archiveTopicTaskLocked(updated)
		e.clearWorkingBadgeIfIdleLocked(updated)
		return updated, true, nil
	}
	return protocol.DispatchTask{}, false, nil
}

func (e *Engine) clearWorkingBadgeIfIdleLocked(task protocol.DispatchTask) {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = task.BotID
	}
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
			return
		}
	}
	if _, ok := e.threadActivities[threadID]; ok {
		delete(e.threadActivities, threadID)
		e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
	}
	if task.Reply != nil && e.activeMainScheduleIDs[threadID] == "" {
		e.startPostReplyGraceLocked(threadID, task)
	}
	if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil && th.Run.TerminalName != "" {
		termName := th.Run.TerminalName
		e.spawn(func(ctx context.Context) {
			e.refreshBotStates(ctx, termName)
		})
	}
}

// startPostReplyGraceLocked 在 reply 结单时启动静默窗口并立即将 working 暂隐为 idle。
func (e *Engine) startPostReplyGraceLocked(threadID string, task protocol.DispatchTask) {
	e.turnState.cancelPostReplyGrace(threadID)
	now := e.clock().UTC()
	var turnCopy *int
	lastFgCmd := ""
	if st, ok := e.threadStatuses[threadID]; ok {
		if st.Turn != nil {
			v := *st.Turn
			turnCopy = &v
		}
		if st.ForegroundCommand != nil {
			lastFgCmd = strings.TrimSpace(*st.ForegroundCommand)
		}
		if st.State == protocol.BotStateWorking {
			st.State = protocol.BotStateIdle
			e.threadStatuses[threadID] = st
			e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
		}
	}
	// 迟到的旧刷新可能把状态回合写回旧值，静默基线取状态与任务等待回合的较大值
	if task.AwaitTurnAfter != nil && (turnCopy == nil || *task.AwaitTurnAfter > *turnCopy) {
		v := *task.AwaitTurnAfter
		turnCopy = &v
	}

	termName := ""
	if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil {
		termName = th.Run.TerminalName
	}
	grace := &postReplyGrace{
		turn:      turnCopy,
		until:     now.Add(e.postReplyGraceDuration),
		lastFgCmd: lastFgCmd,
	}
	grace.timer = time.AfterFunc(e.postReplyGraceDuration, func() {
		expired := false
		if !e.doSync(func() {
			if e.turnState.postReplyGraces[threadID] == grace {
				delete(e.turnState.postReplyGraces, threadID)
				expired = true
			}
		}) {
			return
		}
		if !expired || e.ctx.Err() != nil {
			return
		}
		if termName != "" {
			e.refreshBotStates(e.ctx, termName)
		}
	})
	e.turnState.postReplyGraces[threadID] = grace
}

// breakPostReplyGraceLocked 在静默窗口内检测到新工具调用时提前结束隐藏，立即恢复 working 并同步真实运行态。
func (e *Engine) breakPostReplyGraceLocked(threadID string) {
	if _, ok := e.turnState.postReplyGraces[threadID]; !ok {
		return
	}
	e.turnState.cancelPostReplyGrace(threadID)
	if st, ok := e.threadStatuses[threadID]; ok && st.State == protocol.BotStateIdle {
		nowTS := protocol.NewTimestamp(e.clock().UTC())
		st.State = protocol.BotStateWorking
		st.StatusSince = &nowTS
		e.threadStatuses[threadID] = st
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
	if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil && th.Run.TerminalName != "" {
		termName := th.Run.TerminalName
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
