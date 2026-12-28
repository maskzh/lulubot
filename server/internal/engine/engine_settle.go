package engine

import (
	"context"
	"errors"
	"log"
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
			if latest, ok := e.store.FindTaskByID(tk.ConversationID(), tk.ID); ok && latest.Status == protocol.TaskStatusRunning {
				if latest.Reply != nil {
					e.completeTaskLocked(latest)
				} else if e.canSilentlyCompleteOnTurnEndLocked(latest) {
					e.completeTaskLocked(latest)
				} else if !latest.ReplyReminded {
					if bot, ok := e.findBotLocked(tk.BotID); ok {
						e.remindReplyLocked(latest, bot)
					}
				} else {
					e.failTaskLocked(tk.ID, "Agent 结束了工作，但没有回复（可打开终端查看会话）")
				}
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
	e.enqueueReminderLocked(task, bot)
}

func (e *Engine) completeTaskLocked(task protocol.DispatchTask) {
	if err := e.withTx(func(s *txSession) error {
		_, _, _, txErr := e.completeTaskInTx(s, task.ID, 0)
		return txErr
	}); err != nil {
		log.Printf("[engine] 完成任务 %s 失败：%v", task.ID, err)
	}
}

// completeTaskInTx 在同一事务内完成任务、写看板回复事件并执行回传路由与唤醒任务创建。
// 永久不可达路由不报错、照常结单并返回 routeNotice；仅瞬态存储失败返回 error 触发回滚。
func (e *Engine) completeTaskInTx(s *txSession, taskID string, replyEventSeq int) (protocol.DispatchTask, bool, string, error) {
	nowTS := protocol.NewTimestamp(e.clock().UTC())
	memSteps := e.taskStepsLocked(taskID)
	e.turnState.cancelSettle(taskID)
	updated, ok, err := e.mutateTaskCondTx(s, taskID, func(tk *protocol.DispatchTask) bool {
		if !protocol.IsPendingTaskStatus(tk.Status) {
			return false
		}
		if len(memSteps) > 0 {
			tk.Steps = append([]protocol.TaskStep(nil), memSteps...)
		}
		tk.Status = protocol.TaskStatusCompleted
		if tk.CompletedAt == nil {
			tk.CompletedAt = &nowTS
		}
		return true
	})
	if err != nil || !ok {
		return updated, ok, "", err
	}
	if _, err := e.dismissActiveBlockingSurfacesTx(s, func(sf protocol.BotSurface) bool {
		hasOtherPending := false
		for _, tk := range e.tasks {
			if tk.BotID == updated.BotID && tk.ID != updated.ID && protocol.IsPendingTaskStatus(tk.Status) {
				hasOtherPending = true
				break
			}
		}
		if sf.TaskID != nil && *sf.TaskID == updated.ID {
			return true
		}
		return !hasOtherPending && sf.TaskID == nil && sf.BotID == updated.BotID
	}); err != nil {
		return protocol.DispatchTask{}, false, "", err
	}
	boardEventSeq := replyEventSeq
	routeNotice := ""
	if updated.Reply != nil {
		if caller, ok := e.findBotLocked(updated.BotID); ok {
			dedupKey := "reply:" + updated.ID
			event, _, appendErr := e.appendBoardReplyTx(s, updated, caller, updated.Reply.Text, dedupKey)
			if appendErr != nil {
				if !errors.Is(appendErr, ErrRouteUnavailable) {
					return protocol.DispatchTask{}, false, "", appendErr
				}
				// 项目归档/归档中看板已冻结：跳过兜底写板，直接结单并保留 dropped 台账与提示
				boardFrozen := false
				if project, ok := e.projectForTaskLocked(updated); ok && project.Status != protocol.ProjectStatusActive {
					boardFrozen = true
				}
				if !boardFrozen {
					// 永久不可达仍保留看板回复事件、系统记录与 dropped 台账，避免结论丢失
					if fallbackEntry, fallbackInserted, fallbackErr := e.appendBoardReplyEntryCoreTx(s, updated, caller, updated.Reply.Text, dedupKey); fallbackErr != nil {
						return protocol.DispatchTask{}, false, "", fallbackErr
					} else if fallbackInserted || fallbackEntry.Seq > 0 {
						event = fallbackEntry
						boardEventSeq = fallbackEntry.Seq
					}
				}
				notice, noticeErr := e.recordCompletedRouteUnavailableTx(s, updated, boardEventSeq, appendErr)
				if noticeErr != nil {
					return protocol.DispatchTask{}, false, "", noticeErr
				}
				routeNotice = notice
			} else if boardEventSeq == 0 {
				boardEventSeq = event.Seq
			}
		}
	}
	if routeNotice == "" {
		notice, routeErr := e.routeCompletedTaskTx(s, updated, boardEventSeq)
		if routeErr != nil {
			return protocol.DispatchTask{}, false, "", routeErr
		}
		routeNotice = notice
	}
	s.AfterCommit(func() {
		e.archiveTopicTaskLocked(updated)
		e.clearWorkingBadgeIfIdleLocked(updated)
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
	})
	return updated, true, routeNotice, nil
}

func (e *Engine) failTaskLocked(taskID, reason string) {
	if err := e.withTx(func(s *txSession) error {
		_, _, txErr := e.failTaskInTx(s, taskID, reason, timeNowMs(e))
		return txErr
	}); err != nil {
		log.Printf("[engine] 标记任务 %s 失败出错：%v", taskID, err)
	}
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

// invalidateThreadRefreshLocked 推进指定会话的刷新序号，作废此前已发起的在途 refreshBotStates 响应。
func (e *Engine) invalidateThreadRefreshLocked(threadID string) {
	e.threadRefreshSeq++
	if e.threadLatestRequestedSeq == nil {
		e.threadLatestRequestedSeq = make(map[string]uint64)
	}
	e.threadLatestRequestedSeq[threadID] = e.threadRefreshSeq
}

// startPostReplyGraceLocked 在 reply 结单时启动静默窗口并立即将 working/running 暂隐为 idle。
func (e *Engine) startPostReplyGraceLocked(threadID string, task protocol.DispatchTask) {
	e.turnState.cancelPostReplyGrace(threadID)
	e.invalidateThreadRefreshLocked(threadID)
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
		if st.State == protocol.BotStateWorking || st.State == protocol.BotStateRunning {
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
	e.invalidateThreadRefreshLocked(threadID)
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
