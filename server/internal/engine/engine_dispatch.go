package engine

import (
	"fmt"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 冷启动历史问答补注相关常量。
const (
	// coldStartHistoryFetchLimit 补注前最多拉取的最近历史任务条数。
	coldStartHistoryFetchLimit = 20
	// coldStartHistoryMaxTurns 补注最多包含的最近问答轮数。
	coldStartHistoryMaxTurns = 6
	// coldStartHistoryMaxRunes 补注最近问答原文的总字数预算（rune，含轮次分隔符）。
	coldStartHistoryMaxRunes = 4000
	// coldStartHistoryHeaderFormat 冷启动首条消息前补注最近问答上下文的格式模板。
	coldStartHistoryHeaderFormat = "【本会话最近的问答记录（原文节选）】\n%s\n\n【当前消息】\n%s"
	// coldStartHistoryTurnFormat 单轮历史问答的格式模板。
	coldStartHistoryTurnFormat = "%s：%s\n助手：%s"
	// coldStartHistoryPendingFormat 当前未答任务原文的格式模板。
	coldStartHistoryPendingFormat = "%s（当前未答任务，供参考）：%s"
	// coldStartHistoryTurnSeparator 多轮历史问答之间的分隔符。
	coldStartHistoryTurnSeparator = "\n\n"
	// sameTargetDirHintFormat 多会话共享同一目标目录时插入给后到会话的 worktree 建议提示。
	sameTargetDirHintFormat = "提示：会话「%s」正与当前会话共用同一目标目录 %s，同时写入可能互相干扰，建议改用独立 worktree（把 worktree 路径作为新会话的目标目录）。"
)

// coldStartEnvelopeKind 当前投递信封已包含的提问内容种类，用于决定冷启动补注哪些未答原文。
type coldStartEnvelopeKind int

const (
	// coldStartEnvelopeDispatch 任务信封已包含原问题，补注只需追加历史追问。
	coldStartEnvelopeDispatch coldStartEnvelopeKind = iota
	// coldStartEnvelopeReminder 提醒信封只含提醒正文，需要补注未答原问题与全部追问。
	coldStartEnvelopeReminder
	// coldStartEnvelopeFollowUp 追问信封只含本次追问，需要补注原问题与历史追问（排除本次）。
	coldStartEnvelopeFollowUp
)

// coldStartHistoryInput 冷启动补注历史所需的投递上下文。
type coldStartHistoryInput struct {
	Allowed                bool
	PendingSpeaker         string
	PendingPrompts         []string
	DedupePendingInMessage bool
	PendingAfterMessage    bool
}

// ensureSessionResult 描述确保外部 Agent 会话运行的结果，用于判定是否需要冷启动补注历史。
type ensureSessionResult struct {
	DidStart     bool
	ColdStart    bool
	ColdStartOld bool
}

// mutateTask 在任务写锁与文件锁下原子读取、修改并保存指定任务，返回更新后的任务快照。
func (e *Engine) mutateTask(taskID string, mutate func(tk *protocol.DispatchTask)) (protocol.DispatchTask, bool) {
	updated, ok, err := e.mutateTaskCond(taskID, func(tk *protocol.DispatchTask) bool {
		mutate(tk)
		return true
	})
	if err != nil || !ok {
		return protocol.DispatchTask{}, false
	}
	return updated, true
}

// mutateTaskCond 在单事务内条件修改并持久化任务，提交后按 CommitSeq 局部应用镜像；写盘失败显式返回错误。
func (e *Engine) mutateTaskCond(taskID string, mutate func(tk *protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error) {
	if tx := e.activeTxOnLoop(); tx != nil {
		return e.mutateTaskCondTx(tx, taskID, mutate)
	}
	var updated protocol.DispatchTask
	var ok bool
	var err error
	if runErr := e.runOnLoop(func() {
		err = e.commitLocked(func(s *txSession) error {
			var txErr error
			updated, ok, txErr = e.mutateTaskCondTx(s, taskID, mutate)
			return txErr
		})
	}); runErr != nil {
		return protocol.DispatchTask{}, false, runErr
	}
	if err != nil {
		return protocol.DispatchTask{}, false, err
	}
	return updated, ok, nil
}

// mutateTaskCondTx 在给定事务会话内条件修改任务并更新内存镜像。
func (e *Engine) mutateTaskCondTx(s *txSession, taskID string, mutate func(tk *protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error) {
	rec, found, getErr := s.GetTask(taskID)
	if getErr != nil || !found {
		return protocol.DispatchTask{}, false, getErr
	}
	cand := rec.Task
	if !mutate(&cand) {
		return rec.Task, false, nil
	}
	put, putErr := s.PutTask(cand)
	if putErr != nil {
		return protocol.DispatchTask{}, false, putErr
	}
	e.applyTaskUpsertMemoryLocked(cand, put.Seq)
	return cand, true, nil
}

// --- 会话任务投递 ---

func (e *Engine) dispatchUserMessage(
	threadID string,
	bot protocol.Bot,
	prompt string,
	displayPrompt string,
	segments []protocol.MessageSegment,
	attachments *protocol.MessageAttachments,
	sendNow bool,
) error {
	return e.dispatchUserMessageWithIMSource(threadID, bot, prompt, displayPrompt, segments, attachments, sendNow, nil)
}

func (e *Engine) dispatchUserMessageWithIMSource(
	threadID string,
	bot protocol.Bot,
	prompt string,
	displayPrompt string,
	segments []protocol.MessageSegment,
	attachments *protocol.MessageAttachments,
	sendNow bool,
	imSource *protocol.IMMessageSource,
) error {
	if strings.TrimSpace(threadID) == "" {
		threadID = bot.ID
	}
	var targetBot protocol.Bot
	var targetThread protocol.Thread
	var runningTask *protocol.DispatchTask
	var resolveErr error
	e.doSync(func() {
		if latest, ok := e.findBotLocked(bot.ID); ok {
			targetBot = latest
		} else {
			targetBot = bot
		}
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.BotID != targetBot.ID {
			resolveErr = fmt.Errorf("会话不存在：%s", threadID)
			return
		}
		if !th.IsOpen() {
			resolveErr = fmt.Errorf("会话已关闭：%s", threadID)
			return
		}
		targetThread = th
		if svcErr := e.threadServiceErrLocked(th); svcErr != nil {
			resolveErr = svcErr
			return
		}
		if imSource == nil {
			e.markConversationReadToLatestLocked(targetThread.ID)
		}
		e.completeRepliedTasksLocked()
		for i := range e.tasks {
			tk := e.tasks[i]
			if tk.ThreadID != targetThread.ID || tk.Status != protocol.TaskStatusRunning ||
				tk.FromBotID != nil || tk.Reply != nil {
				continue
			}
			if imSource == nil {
				if tk.IMSource != nil {
					continue
				}
			} else {
				if tk.IMSource == nil || tk.IMSource.ChannelID != imSource.ChannelID || tk.IMSource.ChatID != imSource.ChatID {
					continue
				}
			}
			cp := tk
			runningTask = &cp
			break
		}
	})
	if resolveErr != nil {
		return resolveErr
	}
	hasAttachments := attachments != nil && ((attachments.ScreenshotPath != nil && *attachments.ScreenshotPath != "") || len(attachments.Items) > 0)
	if displayPrompt == "" && !hasAttachments && len(segments) == 0 {
		displayPrompt = prompt
	}
	// 新会话首条用户消息到达时，立即用内容首句作为占位标题。
	if canAutoTitleThread(targetThread) && isDefaultUserThreadTitle(targetThread.Title) {
		titleSource := displayPrompt
		if strings.TrimSpace(titleSource) == "" {
			titleSource = prompt
		}
		e.applyFirstPromptAutoTitle(targetThread.ID, titleSource)
	}
	now := e.clock().UTC()
	turnID := newTurnID(now)

	quotedRootID, quotedParentID := e.resolveQuotedBoardRoute(targetBot.ID, attachments, segments)
	canMergeRunning := runningTask != nil
	if canMergeRunning && quotedRootID != "" {
		if runningTask.RootTaskID == nil || *runningTask.RootTaskID != quotedRootID {
			canMergeRunning = false
		}
	}

	if canMergeRunning {
		fuID := makeTaskID(now)
		archived, persistedSegs, err := envelope.ArchiveAttachments(attachments, fuID, targetBot.WorkspacePath, segments)
		if err != nil {
			return err
		}
		dp := displayPrompt
		fu := protocol.TaskFollowUp{
			ID:            fuID,
			Prompt:        prompt,
			DisplayPrompt: &dp,
			Segments:      persistedSegs,
			Attachments:   archived,
			CreatedAt:     protocol.NewTimestamp(now),
			SendNow:       sendNow,
		}
		turnCopy := turnID
		updated, merged, mergeErr := e.mergeFollowUpAndEnqueue(runningTask.ID, fu, turnCopy, *runningTask, targetBot)
		if mergeErr != nil {
			_ = os.RemoveAll(filepath.Join(targetBot.WorkspacePath, "inbox", fuID))
			return mergeErr
		}
		if merged {
			_ = updated
			if quotedRootID != "" {
				e.recordUserBoardFeedback(quotedRootID, fuID, quotedParentID, displayPrompt, now)
			}
			return nil
		}
		_ = os.RemoveAll(filepath.Join(targetBot.WorkspacePath, "inbox", fuID))
	}

	taskID := makeTaskID(now)
	archived, persistedSegs, err := envelope.ArchiveAttachments(attachments, taskID, targetBot.WorkspacePath, segments)
	if err != nil {
		return err
	}
	dp := displayPrompt
	var rootPtr *string
	var parentPtr *string
	if quotedRootID != "" {
		r := quotedRootID
		rootPtr = &r
		if quotedParentID != "" {
			p := quotedParentID
			parentPtr = &p
		}
	}
	task := protocol.DispatchTask{
		ID:            taskID,
		BotID:         targetBot.ID,
		BotName:       targetBot.Name,
		Prompt:        prompt,
		DisplayPrompt: &dp,
		Segments:      persistedSegs,
		RootTaskID:    rootPtr,
		ParentTaskID:  parentPtr,
		ThreadID:      targetThread.ID,
		TurnID:        turnID,
		IMSource:      imSource,
		Attachments:   archived,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	var afterStore func()
	if quotedRootID != "" {
		afterStore = func() {
			e.recordUserBoardFeedback(quotedRootID, task.ID, quotedParentID, displayPrompt, now)
		}
	}
	if err := e.submitNewTask(task, targetBot, afterStore); err != nil {
		_ = os.RemoveAll(filepath.Join(targetBot.WorkspacePath, "inbox", task.ID))
		return err
	}
	return nil
}

// submitNewTask 在主循环内原子重验会话开放且非 stopping，再写盘任务、刷新并入队，避免归档附件期间会话关闭仍收下任务。
func (e *Engine) submitNewTask(task protocol.DispatchTask, bot protocol.Bot, afterStore func()) error {
	var submitErr error
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(task.ThreadID)
		if !ok || th.BotID != bot.ID {
			submitErr = fmt.Errorf("会话不存在：%s", task.ThreadID)
			return
		}
		if !th.IsOpen() {
			submitErr = fmt.Errorf("会话已关闭：%s", task.ThreadID)
			return
		}
		if svcErr := e.threadServiceErrLocked(th); svcErr != nil {
			submitErr = svcErr
			return
		}
		if err := e.upsertTaskLocked(task); err != nil {
			submitErr = err
			return
		}
		if afterStore != nil {
			afterStore()
		}
		e.enqueueOrDeliverTaskLocked(task, bot)
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	return submitErr
}

// enqueueOrDeliverTaskLocked 同会话串行：已有运行中或排队任务时保持排队，否则立即投递。
func (e *Engine) enqueueOrDeliverTaskLocked(task protocol.DispatchTask, bot protocol.Bot) {
	if task.ThreadID == "" {
		task.ThreadID = bot.ID
	}
	if e.hasRunningTaskOnThreadLocked(task.ThreadID) || e.hasQueuedTaskOnThreadLocked(task.ThreadID, task.ID) {
		return
	}
	e.deliverTaskLocked(task, bot)
}

func (e *Engine) hasRunningTaskOnThreadLocked(threadID string) bool {
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning {
			return true
		}
	}
	return false
}

func (e *Engine) hasQueuedTaskOnThreadLocked(threadID, excludeTaskID string) bool {
	for _, tk := range e.tasks {
		if tk.ID == excludeTaskID || tk.ThreadID != threadID || tk.Status != protocol.TaskStatusQueued {
			continue
		}
		return true
	}
	return false
}

// flushThreadQueueLocked 当前会话空闲时拉起最早排队的任务。
func (e *Engine) flushThreadQueueLocked(threadID string) {
	if s := e.activeTxOnLoop(); s != nil {
		s.AfterCommit(func() { e.flushThreadQueueLocked(threadID) })
		return
	}
	if strings.TrimSpace(threadID) == "" || e.hasRunningTaskOnThreadLocked(threadID) {
		return
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || !th.IsOpen() {
		return
	}
	if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
		return
	}
	bot, ok := e.findBotLocked(th.BotID)
	if !ok {
		return
	}
	var next *protocol.DispatchTask
	for i := range e.tasks {
		tk := e.tasks[i]
		if tk.ThreadID != threadID || tk.Status != protocol.TaskStatusQueued {
			continue
		}
		if next == nil || e.taskLessForDequeueLocked(tk, *next) {
			cp := tk
			next = &cp
		}
	}
	if next != nil {
		e.deliverTaskLocked(*next, bot)
	}
}

func (e *Engine) isThreadRunningLocked(threadID string) bool {
	return e.hasRunningTaskOnThreadLocked(threadID)
}

// resetForRetry 清空上一次尝试的陈旧字段并回到排队状态；保留 PostReplies 与追问历史。
func resetForRetry(tk *protocol.DispatchTask) {
	tk.Status = protocol.TaskStatusQueued
	tk.Reply = nil
	tk.ErrorMessage = nil
	tk.CompletedAt = nil
	tk.AwaitTurnAfter = nil
	tk.ReplyReminded = false
	tk.Steps = []protocol.TaskStep{}
}

// resetForRetryTx 同一事务递增任务级 RetryEpoch、清空旧代次归属并重置任务字段。
func (e *Engine) resetForRetryTx(s *txSession, taskID string) (int, error) {
	curEpoch, err := s.TaskRetryEpoch(taskID)
	if err != nil {
		return 0, err
	}
	nextEpoch := curEpoch + 1
	if err := s.SetTaskRetryEpoch(taskID, nextEpoch); err != nil {
		return 0, err
	}
	if err := s.SetTaskAttemptGeneration(taskID, 0); err != nil {
		return 0, err
	}
	return nextEpoch, nil
}

// retryTask 仅允许重试 failed/cancelled 任务：先隔离旧终端，再递增重试轮次排队拉起。
func (e *Engine) retryTask(task protocol.DispatchTask) {
	e.doSync(func() {
		bot, ok := e.findBotLocked(task.BotID)
		if !ok {
			return
		}
		threadID := task.ThreadID
		if threadID == "" {
			threadID = bot.ID
		}
		th, _, found := e.findThreadLocked(threadID)
		if !found || th.BotID != bot.ID || !th.IsOpen() {
			return
		}
		if project, ok := e.projectOfThreadLocked(th); ok && project.Status != protocol.ProjectStatusActive {
			return
		}
		err := e.commitLocked(func(s *txSession) error {
			rec, found, err := s.GetTask(task.ID)
			if err != nil {
				return err
			}
			if !found {
				return nil
			}
			latest := rec.Task
			if latest.BotID != bot.ID || latest.ConversationID() != threadID {
				return nil
			}
			if latest.Status != protocol.TaskStatusFailed && latest.Status != protocol.TaskStatusCancelled {
				return nil
			}
			// 旧终端仍在运行且没有后续运行任务时，先强制 stop(force) 隔离旧代，重试行等停机后拉起。
			if cur, _, ok := e.findThreadLocked(threadID); ok && cur.Run != nil && !e.hasRunningTaskOnThreadLocked(threadID) {
				if err := e.enqueueStopTxLocked(s, threadID, cur.Run.Generation, true, "retry-isolate", timeNowMs(e)); err != nil {
					return err
				}
			}
			if _, err := e.resetForRetryTx(s, latest.ID); err != nil {
				return err
			}
			_, changed, err := e.mutateTaskCondTx(s, latest.ID, func(tk *protocol.DispatchTask) bool {
				if tk.Status != protocol.TaskStatusFailed && tk.Status != protocol.TaskStatusCancelled {
					return false
				}
				resetForRetry(tk)
				tk.TurnID = newTurnID(e.clock().UTC())
				return true
			})
			if err != nil {
				return err
			}
			if !changed {
				return nil
			}
			s.AfterCommit(func() { e.flushThreadQueueLocked(threadID) })
			return nil
		})
		if err != nil {
			log.Printf("[engine] 重试任务 %s 失败：%v", task.ID, err)
		}
	})
}

func (e *Engine) cancelTask(task protocol.DispatchTask) error {
	var cancelErr error
	if !e.doSync(func() {
		cancelErr = e.cancelTaskLocked(task)
	}) {
		return errEngineStopped
	}
	return cancelErr
}

func (e *Engine) cancelTaskLocked(task protocol.DispatchTask) error {
	return e.cancelTaskInternalLocked(task, true, "")
}

// cancelTaskInternalLocked 在同一事务完成裁决：已回复中间态以 completed 结单，否则取消并入队 interrupt。
func (e *Engine) cancelTaskInternalLocked(task protocol.DispatchTask, flushWakes bool, reason string) error {
	err := e.withTx(func(s *txSession) error {
		rec, found, err := s.GetTask(task.ID)
		if err != nil {
			return err
		}
		if !found {
			return nil
		}
		latest := rec.Task
		if !protocol.IsPendingTaskStatus(latest.Status) {
			// 已完成/已取消/已失败：幂等返回，绝不打断同会话下一单。
			return nil
		}
		threadID := latest.ConversationID()
		nowMs := timeNowMs(e)
		nowTS := protocol.NewTimestamp(time.UnixMilli(nowMs).UTC())
		if latest.Status == protocol.TaskStatusRunning && latest.Reply != nil {
			// 历史中间态 running+Reply：以回复为准结单 completed，先排 interrupt 再 flush 下一单。
			superseded, err := e.supersedeTaskRowsForCancelTx(s, threadID, latest.ID, nowMs)
			if err != nil {
				return err
			}
			epoch, err := taskCurrentRetryEpochTx(s, latest.ID)
			if err != nil {
				return err
			}
			if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil && th.Run.TerminalName != "" {
				if err := e.enqueueInterruptTxLocked(s, threadID, latest.ID, "", "", th.Run.Generation, epoch, reason, nowMs); err != nil {
					return err
				}
			}
			s.AfterCommit(func() { e.cancelActiveAttemptIf(threadID, superseded) })
			if _, _, _, err := e.completeTaskInTx(s, latest.ID, 0); err != nil {
				return err
			}
			return nil
		}
		memSteps := e.taskStepsLocked(latest.ID)
		updated, changed, err := e.mutateTaskCondTx(s, latest.ID, func(tk *protocol.DispatchTask) bool {
			if !protocol.IsPendingTaskStatus(tk.Status) {
				return false
			}
			if len(memSteps) > 0 {
				tk.Steps = append([]protocol.TaskStep(nil), memSteps...)
			}
			tk.Status = protocol.TaskStatusCancelled
			tk.CompletedAt = &nowTS
			return true
		})
		if err != nil {
			return err
		}
		if !changed {
			return nil
		}
		e.dismissActiveBlockingSurfacesForEndedTaskLocked(updated)
		superseded, err := e.supersedeTaskRowsForCancelTx(s, threadID, latest.ID, nowMs)
		if err != nil {
			return err
		}
		if latest.Status == protocol.TaskStatusRunning {
			epoch, err := taskCurrentRetryEpochTx(s, latest.ID)
			if err != nil {
				return err
			}
			if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil && th.Run.TerminalName != "" {
				if err := e.enqueueInterruptTxLocked(s, threadID, latest.ID, "", "", th.Run.Generation, epoch, reason, nowMs); err != nil {
					return err
				}
			}
			s.AfterCommit(func() { e.cancelActiveAttemptIf(threadID, superseded) })
		}
		if err := e.routeFailedOrCancelledTaskTx(s, updated, true, reason); err != nil {
			return err
		}
		s.AfterCommit(func() {
			e.turnState.cancelSettle(latest.ID)
			e.archiveTopicTaskLocked(updated)
			e.clearWorkingBadgeIfIdleLocked(updated)
			e.flushThreadQueueLocked(threadID)
			_ = flushWakes
		})
		return nil
	})
	if err != nil {
		return err
	}
	return nil
}

func (e *Engine) stopConversation(threadID string) {
	e.doSync(func() {
		var pending []protocol.DispatchTask
		for _, tk := range e.tasks {
			if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
				pending = append(pending, tk)
			}
		}
		for i, tk := range pending {
			_ = e.cancelTaskInternalLocked(tk, i == len(pending)-1, "")
		}
	})
}

func (e *Engine) deliverTaskLocked(task protocol.DispatchTask, bot protocol.Bot) {
	e.enqueueDeliverForTask(task, bot)
}

func (e *Engine) deliverFollowUpLocked(fu protocol.TaskFollowUp, task protocol.DispatchTask, bot protocol.Bot) {
	_, _, _ = e.mergeFollowUpAndEnqueue(task.ID, fu, task.TurnID, task, bot)
}

func (e *Engine) markWorkingLocked(threadID string, bot protocol.Bot) {
	st, ok := e.threadStatuses[threadID]
	if !ok {
		st = protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
	}
	st.State = protocol.BotStateWorking
	if schedID, exists := e.activeMainScheduleIDs[threadID]; exists {
		s := schedID
		st.ActiveScheduleID = &s
	} else {
		st.ActiveScheduleID = nil
	}
	if prev, exists := e.threadStatuses[threadID]; !exists || !reflect.DeepEqual(prev, st) {
		e.threadStatuses[threadID] = st
		if th, _, found := e.findThreadLocked(threadID); found {
			th.LastActiveAt = protocol.NowTimestamp()
			if s := e.activeTxOnLoop(); s != nil {
				_ = s.PutThread(th)
			} else {
				_ = e.commitOnLoop(func(s *txSession) error { return s.PutThread(th) })
			}
		}
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
}

// --- 底层运行时投递（Worker 专用快照查询） ---

// threadRuntimeTarget 返回会话当前有效的终端名、工作目录与 Bot 配置。
func (e *Engine) threadRuntimeTarget(threadID string) (protocol.Thread, protocol.Bot, protocol.ExternalAgent, bool) {
	var (
		thread protocol.Thread
		bot    protocol.Bot
		agent  protocol.ExternalAgent
		found  bool
	)
	e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok {
			return
		}
		b, ok := e.findBotLocked(th.BotID)
		if !ok {
			return
		}
		ag, ok := e.threadAgentLocked(th, b)
		if !ok {
			return
		}
		thread, bot, agent, found = th, b, ag, true
	})
	return thread, bot, agent, found
}

// followUpPromptText 返回追问面向模型的原文（优先 Prompt，其次 DisplayPrompt）。
func followUpPromptText(fu protocol.TaskFollowUp) string {
	text := strings.TrimSpace(fu.Prompt)
	if text == "" && fu.DisplayPrompt != nil {
		text = strings.TrimSpace(*fu.DisplayPrompt)
	}
	return text
}

func (e *Engine) coldStartHistoryInputForSend(task protocol.DispatchTask, kind coldStartEnvelopeKind, excludeFollowUpID string) coldStartHistoryInput {
	pending := make([]string, 0, 1+len(task.FollowUps))
	if kind == coldStartEnvelopeReminder || kind == coldStartEnvelopeFollowUp {
		if p := strings.TrimSpace(task.UserFacingPrompt()); p != "" {
			pending = append(pending, p)
		}
	}
	for _, fu := range task.FollowUps {
		if kind == coldStartEnvelopeFollowUp && excludeFollowUpID != "" && fu.ID == excludeFollowUpID {
			break
		}
		if text := followUpPromptText(fu); text != "" {
			pending = append(pending, text)
		}
	}
	if task.Reply != nil {
		pending = nil
	}
	return coldStartHistoryInput{
		Allowed:             true,
		PendingSpeaker:      e.speakerLabelForTask(task),
		PendingPrompts:      pending,
		PendingAfterMessage: kind == coldStartEnvelopeDispatch && len(pending) > 0,
	}
}

func (e *Engine) coldStartHistoryInputForTask(task protocol.DispatchTask, excludeFollowUpID string) coldStartHistoryInput {
	if excludeFollowUpID != "" {
		return e.coldStartHistoryInputForSend(task, coldStartEnvelopeFollowUp, excludeFollowUpID)
	}
	pending := make([]string, 0, 1+len(task.FollowUps))
	if p := strings.TrimSpace(task.UserFacingPrompt()); p != "" {
		pending = append(pending, p)
	}
	for _, fu := range task.FollowUps {
		if text := followUpPromptText(fu); text != "" {
			pending = append(pending, text)
		}
	}
	if task.Reply != nil {
		pending = nil
	}
	return coldStartHistoryInput{
		Allowed:                true,
		PendingSpeaker:         e.speakerLabelForTask(task),
		PendingPrompts:         pending,
		DedupePendingInMessage: true,
	}
}

// speakerLabelForTask 返回任务提问方的展示标签，区分用户与 Bot 间派单。
func (e *Engine) speakerLabelForTask(task protocol.DispatchTask) string {
	if task.FromBotID != nil && strings.TrimSpace(*task.FromBotID) != "" {
		return "Bot「" + e.botNameByID(*task.FromBotID) + "」"
	}
	if task.SenderBotID != nil && strings.TrimSpace(*task.SenderBotID) != "" {
		return "其他 Bot"
	}
	return "用户"
}

// augmentColdStartMessage 为未绑定会话的冷启动首条消息注入本会话最近问答原文。
func (e *Engine) augmentColdStartMessage(threadID string, message string, history coldStartHistoryInput) string {
	if history.DedupePendingInMessage && len(history.PendingPrompts) > 0 {
		filtered := make([]string, 0, len(history.PendingPrompts))
		for _, prompt := range history.PendingPrompts {
			if prompt != "" && !strings.Contains(message, prompt) {
				filtered = append(filtered, prompt)
			}
		}
		history.PendingPrompts = filtered
	}
	var pendingSuffix string
	if history.PendingAfterMessage && len(history.PendingPrompts) > 0 {
		speaker := strings.TrimSpace(history.PendingSpeaker)
		if speaker == "" {
			speaker = "用户"
		}
		pendingSuffix = fmt.Sprintf(coldStartHistoryPendingFormat, speaker, strings.Join(history.PendingPrompts, "\n"))
		history.PendingPrompts = nil
	}
	historyText := e.recentHistoryQATextWithPending(threadID, history)
	body := message
	if historyText != "" {
		body = fmt.Sprintf(coldStartHistoryHeaderFormat, historyText, message)
	}
	if pendingSuffix != "" {
		return body + coldStartHistoryTurnSeparator + pendingSuffix
	}
	return body
}

// recentHistoryQAText 按时间正序整理最近若干轮问答原文，并按字数预算从最新一轮向前截取。
func (e *Engine) recentHistoryQAText(threadID string) string {
	return e.recentHistoryQATextWithPending(threadID, coldStartHistoryInput{})
}

// recentHistoryQATextWithPending 在历史问答之外附带当前未答任务原文，并严格控制总预算。
func (e *Engine) recentHistoryQATextWithPending(threadID string, input coldStartHistoryInput) string {
	page := e.store.LoadTaskHistory(threadID, nil, coldStartHistoryFetchLimit)
	type qaTurn struct {
		speaker   string
		user      string
		assistant string
	}
	turns := make([]qaTurn, 0, len(page.Tasks))
	for _, tk := range page.Tasks {
		if tk.Status == protocol.TaskStatusContextReset {
			turns = turns[:0]
			continue
		}
		if tk.IsSystemMessage() || tk.IsSubagentWake() || tk.Label != nil || tk.Reply == nil {
			continue
		}
		user := strings.TrimSpace(tk.UserFacingPrompt())
		assistant := strings.TrimSpace(tk.Reply.Text)
		if user == "" || assistant == "" {
			continue
		}
		prompts := []string{user}
		for _, fu := range tk.FollowUps {
			text := strings.TrimSpace(fu.Prompt)
			if text == "" && fu.DisplayPrompt != nil {
				text = strings.TrimSpace(*fu.DisplayPrompt)
			}
			if text != "" {
				prompts = append(prompts, text)
			}
		}
		turns = append(turns, qaTurn{
			speaker:   e.speakerLabelForTask(tk),
			user:      strings.Join(prompts, "\n"),
			assistant: assistant,
		})
	}
	if len(input.PendingPrompts) > 0 {
		speaker := strings.TrimSpace(input.PendingSpeaker)
		if speaker == "" {
			speaker = "用户"
		}
		turns = append(turns, qaTurn{speaker: speaker, user: strings.Join(input.PendingPrompts, "\n")})
	}
	if len(turns) > coldStartHistoryMaxTurns {
		turns = turns[len(turns)-coldStartHistoryMaxTurns:]
	}
	formatTurn := func(t qaTurn) string {
		if t.assistant == "" {
			return fmt.Sprintf(coldStartHistoryPendingFormat, t.speaker, t.user)
		}
		return fmt.Sprintf(coldStartHistoryTurnFormat, t.speaker, t.user, t.assistant)
	}
	separatorRunes := utf8.RuneCountInString(coldStartHistoryTurnSeparator)
	chosen := make([]string, 0, len(turns))
	used := 0
	for i := len(turns) - 1; i >= 0; i-- {
		separatorCost := 0
		if len(chosen) > 0 {
			separatorCost = separatorRunes
		}
		remaining := coldStartHistoryMaxRunes - used - separatorCost
		if remaining <= 0 {
			break
		}
		text := formatTurn(turns[i])
		if utf8.RuneCountInString(text) > remaining {
			text = truncateRunesToBudget(text, remaining)
		}
		if text == "" {
			break
		}
		chosen = append(chosen, text)
		used += separatorCost + utf8.RuneCountInString(text)
	}
	for i, j := 0, len(chosen)-1; i < j; i, j = i+1, j-1 {
		chosen[i], chosen[j] = chosen[j], chosen[i]
	}
	return strings.Join(chosen, coldStartHistoryTurnSeparator)
}

// truncateRunesToBudget 将文本截断到不超过 limit 个 rune（含省略号）。
func truncateRunesToBudget(text string, limit int) string {
	if limit <= 0 {
		return ""
	}
	runes := []rune(strings.TrimSpace(text))
	if len(runes) <= limit {
		return string(runes)
	}
	suffix := []rune(boardTruncateSuffix)
	if len(suffix) >= limit {
		return string(suffix[:limit])
	}
	return string(runes[:limit-len(suffix)]) + boardTruncateSuffix
}

// syncThreadSession 同步会话绑定到引擎状态与磁盘。
func (e *Engine) syncThreadSession(threadID string, session protocol.ThreadSession) error {
	var writeErr error
	if !e.doSync(func() {
		_, writeErr = e.updateThreadSessionLocked(threadID, session)
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	return writeErr
}

// sameTargetDirHintForThread 若其他活跃会话与当前会话解析到同一目标目录，返回 worktree 建议提示。
func (e *Engine) sameTargetDirHintForThread(threadID string) string {
	var hint string
	e.doSync(func() {
		hint = e.sameTargetDirHintLocked(threadID)
	})
	return hint
}

func (e *Engine) sameTargetDirHintLocked(threadID string) string {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || th.TargetDir == nil || strings.TrimSpace(*th.TargetDir) == "" {
		return ""
	}
	if project, ok := e.projectOfThreadLocked(th); ok && ptrValue(project.Dir) == *th.TargetDir {
		return ""
	}
	target := normalizePathForMatch(*th.TargetDir)
	if target == "" {
		return ""
	}
	for _, other := range e.threads {
		if other.ID == threadID || !other.IsOpen() || other.TargetDir == nil || strings.TrimSpace(*other.TargetDir) == "" {
			continue
		}
		if normalizePathForMatch(*other.TargetDir) != target {
			continue
		}
		if !e.threadIsActiveLocked(other) {
			continue
		}
		return fmt.Sprintf(sameTargetDirHintFormat, other.Title, target)
	}
	return ""
}

func (e *Engine) threadIsActiveLocked(thread protocol.Thread) bool {
	if thread.Run != nil {
		return true
	}
	for _, tk := range e.tasks {
		if tk.ThreadID == thread.ID && protocol.IsPendingTaskStatus(tk.Status) {
			return true
		}
	}
	return false
}
