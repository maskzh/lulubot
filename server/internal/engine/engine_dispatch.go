package engine

import (
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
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
	coldStartHistoryHeaderFormat = "【本话题最近的问答记录（原文节选）】\n%s\n\n【当前消息】\n%s"
	// coldStartHistoryTurnFormat 单轮历史问答的格式模板。
	coldStartHistoryTurnFormat = "%s：%s\n助手：%s"
	// coldStartHistoryPendingFormat 当前未答任务原文的格式模板。
	coldStartHistoryPendingFormat = "%s（当前未答任务，供参考）：%s"
	// coldStartHistoryTurnSeparator 多轮历史问答之间的分隔符。
	coldStartHistoryTurnSeparator = "\n\n"
	// sameTargetDirHintFormat 多话题共享同一目标目录时插入给后到话题的 worktree 建议提示。
	sameTargetDirHintFormat = "提示：话题「%s」正与当前话题共用同一目标目录 %s，同时写入可能互相干扰，建议改用独立 worktree（把 worktree 路径作为新话题的目标目录）。"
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

// mutateTaskCond 在任务写锁与文件锁下条件修改并持久化任务；mutate 返回 false 时放弃写入，落盘失败显式返回错误。
func (e *Engine) mutateTaskCond(taskID string, mutate func(tk *protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error) {
	e.taskStoreMu.Lock()
	defer e.taskStoreMu.Unlock()
	return e.store.UpdateTask(taskID, mutate)
}

// --- 话题任务投递 ---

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
	var stopping bool
	var resolveErr error
	e.doSync(func() {
		if latest, ok := e.findBotLocked(bot.ID); ok {
			targetBot = latest
		} else {
			targetBot = bot
		}
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.BotID != targetBot.ID {
			resolveErr = fmt.Errorf("话题不存在：%s", threadID)
			return
		}
		if !th.IsOpen() {
			resolveErr = fmt.Errorf("话题已关闭：%s", threadID)
			return
		}
		targetThread = th
		if e.isBotArchivedLocked(targetBot) {
			resolveErr = fmt.Errorf("Bot「%s」所属项目已归档或正在归档，已停服", targetBot.Name)
			return
		}
		if th.ProjectID != nil && strings.TrimSpace(*th.ProjectID) != "" {
			if project, ok := e.findProjectLocked(strings.TrimSpace(*th.ProjectID)); !ok || project.Status != protocol.ProjectStatusActive {
				resolveErr = fmt.Errorf("话题所属项目已归档或正在归档，不能发送消息")
				return
			}
		}
		if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
			stopping = true
			return
		}
		if imSource == nil {
			e.markConversationReadToLatestLocked(targetThread.ID)
		}
		e.reloadTasksLocked(true)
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
	if stopping {
		return fmt.Errorf("话题正在停止或重置，请稍后重试")
	}
	hasAttachments := attachments != nil && ((attachments.ScreenshotPath != nil && *attachments.ScreenshotPath != "") || len(attachments.Items) > 0)
	if displayPrompt == "" && !hasAttachments && len(segments) == 0 {
		displayPrompt = prompt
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
		updated, merged, _ := e.mutateTaskCond(runningTask.ID, func(tk *protocol.DispatchTask) bool {
			canMerge := tk.Status == protocol.TaskStatusRunning && tk.Reply == nil
			if !canMerge {
				return false
			}
			tk.FollowUps = append(append([]protocol.TaskFollowUp(nil), tk.FollowUps...), fu)
			tk.AwaitTurnAfter = nil
			tk.TurnID = turnID
			return true
		})
		if merged {
			if quotedRootID != "" {
				e.recordUserBoardFeedback(quotedRootID, fuID, quotedParentID, displayPrompt, now)
			}
			e.doSync(func() {
				e.turnState.cancelSettle(runningTask.ID)
				e.reloadTasksLocked(true)
				e.deliverFollowUpLocked(fu, updated, targetBot)
			})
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

// submitNewTask 在主循环内原子重验话题开放且非 stopping，再写盘任务、刷新并入队，避免归档附件期间话题关闭仍收下任务。
func (e *Engine) submitNewTask(task protocol.DispatchTask, bot protocol.Bot, afterStore func()) error {
	var submitErr error
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(task.ThreadID)
		if !ok || th.BotID != bot.ID {
			submitErr = fmt.Errorf("话题不存在：%s", task.ThreadID)
			return
		}
		if !th.IsOpen() {
			submitErr = fmt.Errorf("话题已关闭：%s", task.ThreadID)
			return
		}
		if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
			submitErr = fmt.Errorf("话题正在停止或重置，请稍后重试")
			return
		}
		if b, ok := e.findBotLocked(bot.ID); ok && e.isBotArchivedLocked(b) {
			submitErr = fmt.Errorf("Bot「%s」所属项目已归档或正在归档，已停服", b.Name)
			return
		}
		if th.ProjectID != nil && strings.TrimSpace(*th.ProjectID) != "" {
			if project, ok := e.findProjectLocked(strings.TrimSpace(*th.ProjectID)); !ok || project.Status != protocol.ProjectStatusActive {
				submitErr = fmt.Errorf("话题所属项目已归档或正在归档，不能投递")
				return
			}
		}
		if err := e.store.UpsertTask(task); err != nil {
			submitErr = err
			return
		}
		if task.FromBotID == nil && task.SenderBotID == nil && task.Label == nil && th.ProjectID != nil && strings.TrimSpace(*th.ProjectID) != "" {
			if project, ok := e.findProjectLocked(strings.TrimSpace(*th.ProjectID)); ok && !project.Implicit && project.Status == protocol.ProjectStatusActive {
				_, _, _ = e.appendProjectBoardRawLocked(project, protocol.BoardEntry{
					Timestamp: task.CreatedAt,
					Kind:      protocol.BoardEntryKindRoot,
					TurnID:    task.TurnID,
					From:      &protocol.BoardActor{BotID: protocol.BoardUserActorID, ThreadID: task.ThreadID, Name: boardUserSenderName},
					To:        &protocol.BoardActor{BotID: bot.ID, ThreadID: task.ThreadID, Name: bot.Name},
					TaskID:    task.ID,
					Text:      truncateRunes(strings.TrimSpace(task.UserFacingPrompt()), projectBoardRootEventMaxRunes),
					DedupKey:  "root-task:" + task.ID,
				})
			}
		}
		if afterStore != nil {
			afterStore()
		}
		e.reloadTasksLocked(true)
		e.enqueueOrDeliverTaskLocked(task, bot)
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	return submitErr
}

// enqueueOrDeliverTaskLocked 同话题串行：已有运行中或排队任务时保持排队，否则立即投递。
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

// flushThreadQueueLocked 当前话题空闲时拉起最早排队的任务。
func (e *Engine) flushThreadQueueLocked(threadID string) {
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
		if next == nil || tk.CreatedAt.Before(next.CreatedAt.Time) {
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
		if !found || !th.IsOpen() {
			return
		}
		if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
			return
		}
		e.reloadTasksLocked(true)
		var latest *protocol.DispatchTask
		for _, tk := range e.tasks {
			if tk.ID == task.ID {
				cp := tk
				latest = &cp
				break
			}
		}
		if latest == nil || protocol.IsPendingTaskStatus(latest.Status) || latest.Status == protocol.TaskStatusCompleted {
			return
		}
		latest.ThreadID = threadID
		if e.hasRunningTaskOnThreadLocked(threadID) || e.hasQueuedTaskOnThreadLocked(threadID, latest.ID) {
			_, _ = e.mutateTask(latest.ID, func(tk *protocol.DispatchTask) {
				tk.Status = protocol.TaskStatusQueued
				tk.CompletedAt = nil
				tk.ErrorMessage = nil
			})
			e.reloadTasksLocked(true)
			return
		}
		e.deliverTaskLocked(*latest, bot)
	})
}

func (e *Engine) cancelTask(task protocol.DispatchTask) {
	e.doSync(func() {
		e.cancelTaskLocked(task)
	})
}

func (e *Engine) cancelTaskLocked(task protocol.DispatchTask) {
	e.cancelTaskInternalLocked(task, true, "")
}

// cancelTaskInternalLocked 结束任务并统一走取消回流；运行中任务先完成中断再放行同话题下一条。
func (e *Engine) cancelTaskInternalLocked(task protocol.DispatchTask, flushWakes bool, reason string) {
	now := protocol.NewTimestamp(e.clock().UTC())
	threadID := task.ThreadID
	if threadID == "" {
		threadID = task.BotID
	}
	wasRunning := task.Status == protocol.TaskStatusRunning
	updated, ok := e.finishTaskLocked(task.ID, func(tk *protocol.DispatchTask) {
		tk.Status = protocol.TaskStatusCancelled
		tk.CompletedAt = &now
	})
	ended := task
	if ok {
		ended = updated
	}
	e.dismissActiveBlockingSurfacesForEndedTaskLocked(ended)
	if ok {
		e.routeFailedOrCancelledTaskLocked(ended, true, reason)
	}
	if wasRunning && ok {
		if th, _, found := e.findThreadLocked(threadID); found && th.Run != nil && th.Run.TerminalName != "" && e.runtime != nil && e.runtime.IsAvailable() {
			termName := th.Run.TerminalName
			e.spawn(func(ctx context.Context) {
				_ = e.runtime.InterruptTerminal(ctx, termName, 3)
				e.refreshThreadStateByTerminal(ctx, termName)
				e.doSync(func() {
					e.flushThreadQueueLocked(threadID)
					if flushWakes {
						e.flushPendingBoardWakesLocked(threadID)
					}
				})
			})
			return
		}
	}
	e.flushThreadQueueLocked(threadID)
	if flushWakes {
		e.flushPendingBoardWakesLocked(threadID)
	}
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
			e.cancelTaskInternalLocked(tk, i == len(pending)-1, "")
		}
	})
}

func (e *Engine) deliverTaskLocked(task protocol.DispatchTask, bot protocol.Bot) {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || !th.IsOpen() {
		return
	}
	if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
		return
	}
	if b, ok := e.findBotLocked(bot.ID); ok && e.isBotArchivedLocked(b) {
		return
	}
	if th.ProjectID != nil && strings.TrimSpace(*th.ProjectID) != "" {
		if project, ok := e.findProjectLocked(strings.TrimSpace(*th.ProjectID)); !ok || project.Status != protocol.ProjectStatusActive {
			return
		}
	}
	e.turnState.cancelPostReplyGrace(threadID)
	e.turnState.cancelSettle(task.ID)
	_, updated, err := e.mutateTaskCond(task.ID, func(tk *protocol.DispatchTask) bool {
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
	if err != nil || !updated {
		return
	}
	e.markWorkingLocked(threadID, bot)
	e.sendInBackground(task.ID, threadID, func(ctx context.Context) error {
		return e.deliverTaskToRuntime(ctx, task, bot)
	})
}

func (e *Engine) deliverFollowUpLocked(fu protocol.TaskFollowUp, task protocol.DispatchTask, bot protocol.Bot) {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	e.turnState.cancelPostReplyGrace(threadID)
	e.turnState.cancelSettle(task.ID)
	e.markWorkingLocked(threadID, bot)
	e.sendInBackground(task.ID, threadID, func(ctx context.Context) error {
		return e.deliverFollowUpToRuntime(ctx, fu, task, bot)
	})
}

func (e *Engine) markWorkingLocked(threadID string, bot protocol.Bot) {
	e.reloadTasksLocked(true)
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
			if _, idx, ok := e.findThreadLocked(threadID); ok {
				e.threads[idx] = th
				_ = e.store.UpsertThread(th)
			}
		}
		e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
	}
}

func (e *Engine) sendInBackground(taskID, threadID string, sendFn func(ctx context.Context) error) {
	e.spawn(func(ctx context.Context) {
		if err := sendFn(ctx); err != nil {
			e.doSync(func() {
				e.failTaskLocked(taskID, err.Error())
			})
		} else {
			e.doSync(func() {
				e.reloadTasksLocked(true)
			})
		}
		e.refreshThreadStateByID(ctx, threadID)
	})
}

// --- 底层运行时投递（无锁后台执行） ---

func (e *Engine) originAttrsForTask(task protocol.DispatchTask) []envelope.Attr {
	bots := e.store.LoadBots()
	return taskOriginAttrs(task, func(id string) string {
		for _, b := range bots {
			if b.ID == id {
				return b.Name
			}
		}
		return ""
	})
}

// threadRuntimeTarget 返回话题当前有效的终端名、工作目录与 Bot 配置。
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

func (e *Engine) deliverTaskToRuntime(ctx context.Context, task protocol.DispatchTask, bot protocol.Bot) error {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	var boardSection string
	var maxBoardSeq int
	var project protocol.Project
	var projectOK bool
	e.doSync(func() {
		project, projectOK = e.projectForThreadLocked(threadID)
	})
	if projectOK && !project.Implicit {
		boardSection, maxBoardSeq = e.formatProjectBoardContextForTask(task, bot, threadID, project)
	} else {
		var threadOwners map[string]string
		if task.FromBotID == nil && task.RootTaskID != nil && strings.TrimSpace(*task.RootTaskID) != "" {
			threadOwners = e.threadOwnerSnapshot()
		}
		boardSection, maxBoardSeq = e.formatBoardContextForTask(task, bot, threadID, threadOwners)
	}
	msg := formatDispatchEnvelopeWithBoard(task, e.originAttrsForTask(task), boardSection)
	if hint := e.sameTargetDirHintForThread(threadID); hint != "" {
		msg = hint + "\n\n" + msg
	}
	history := e.coldStartHistoryInputForSend(task, coldStartEnvelopeDispatch, "")
	_, err := e.sendForTask(ctx, msg, task.ID, threadID, history)
	if err == nil && maxBoardSeq > 0 {
		if projectOK && !project.Implicit {
			e.doSync(func() {
				e.markProjectBoardReadLocked(project, threadID, maxBoardSeq, &protocol.BoardActor{BotID: bot.ID, ThreadID: threadID, Name: bot.Name})
			})
		} else if task.RootTaskID != nil && strings.TrimSpace(*task.RootTaskID) != "" {
			_ = e.store.MarkBoardRead(*task.RootTaskID, threadID, maxBoardSeq)
		}
	}
	return err
}

func (e *Engine) deliverFollowUpToRuntime(ctx context.Context, fu protocol.TaskFollowUp, task protocol.DispatchTask, bot protocol.Bot) error {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	wantsSendNow := fu.SendNow
	var preSendState string
	thread, _, _, found := e.threadRuntimeTarget(threadID)
	if !found {
		return fmt.Errorf("话题不存在：%s", threadID)
	}
	if thread.Run != nil && thread.Run.TerminalName != "" && e.runtime != nil {
		preSendState = e.runtime.QueryTerminalStatus(ctx, thread.Run.TerminalName).State
	}
	msg := formatFollowUpEnvelope(fu, task, e.originAttrsForTask(task))
	history := e.coldStartHistoryInputForSend(task, coldStartEnvelopeFollowUp, fu.ID)
	sent, err := e.sendForTask(ctx, msg, task.ID, threadID, history)
	if err != nil {
		return err
	}
	if !wantsSendNow || e.runtime == nil || sent.Thread.Run == nil || sent.Thread.Run.TerminalName == "" {
		return nil
	}
	wasWorking := preSendState == protocol.BotStateWorking
	if sent.Receipt.Status != "" {
		wasWorking = sent.Receipt.Status == protocol.BotStateWorking
	}
	if wasWorking {
		cwd := adapter.ThreadCWD(sent.Thread, sent.Agent.Integration)
		e.runtime.SendNow(ctx, sent.Thread.Run.TerminalName, cwd, sent.Agent.Integration)
	}
	return nil
}

func (e *Engine) deliverReplyReminderToRuntime(ctx context.Context, task protocol.DispatchTask, bot protocol.Bot) error {
	threadID := task.ThreadID
	if threadID == "" {
		threadID = bot.ID
	}
	msg := formatReplyReminderEnvelope(task, e.originAttrsForTask(task))
	history := e.coldStartHistoryInputForSend(task, coldStartEnvelopeReminder, "")
	_, err := e.sendForTask(ctx, msg, task.ID, threadID, history)
	return err
}

func (e *Engine) deliverDirectMessage(ctx context.Context, message, threadID string, target protocol.Bot) error {
	if strings.TrimSpace(threadID) == "" {
		threadID = target.ID
	}
	if _, err := e.dispatchMessageToRuntime(ctx, message, "", threadID, coldStartHistoryInput{}); err != nil {
		return err
	}
	return nil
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

// deliveredMessage 一次运行时投递的确认结果（含已确认话题快照，供后台协程避免回读主循环状态）。
type deliveredMessage struct {
	Receipt rt.SendReceipt
	Thread  protocol.Thread
	Bot     protocol.Bot
	Agent   protocol.ExternalAgent
}

func (e *Engine) sendForTask(ctx context.Context, message, taskID, threadID string, history coldStartHistoryInput) (deliveredMessage, error) {
	sent, err := e.dispatchMessageToRuntime(ctx, message, taskID, threadID, history)
	if err != nil {
		return deliveredMessage{}, err
	}
	baseline := 0
	if sent.Receipt.Turn != nil {
		baseline = *sent.Receipt.Turn
	} else if e.runtime != nil && sent.Thread.Run != nil {
		if st := e.runtime.QueryTerminalStatus(ctx, sent.Thread.Run.TerminalName); st.Turn != nil {
			baseline = *st.Turn
		}
	}
	e.mutateTask(taskID, func(tk *protocol.DispatchTask) {
		if !protocol.IsPendingTaskStatus(tk.Status) {
			return
		}
		b := baseline
		tk.AwaitTurnAfter = &b
	})
	return sent, nil
}

func (e *Engine) dispatchMessageToRuntime(ctx context.Context, message, taskID, threadID string, history coldStartHistoryInput) (deliveredMessage, error) {
	sent, err := e.dispatchOnceToRuntime(ctx, message, taskID, threadID, history)
	if err != nil && rt.IsFinishedError(err) {
		return e.dispatchOnceToRuntime(ctx, message, taskID, threadID, history)
	}
	return sent, err
}

func (e *Engine) dispatchOnceToRuntime(ctx context.Context, message, taskID, threadID string, history coldStartHistoryInput) (deliveredMessage, error) {
	lock := e.threadOpMutex(threadID)
	lock.Lock()
	defer lock.Unlock()
	if err := e.verifyThreadSendOwnershipForTask(threadID, taskID); err != nil {
		return deliveredMessage{}, err
	}
	thread, bot, agent, outcome, err := e.ensureThreadAgentSession(ctx, taskID, threadID)
	if err != nil {
		return deliveredMessage{}, err
	}
	if err := e.verifyThreadSendOwnershipForTask(threadID, taskID); err != nil {
		return deliveredMessage{}, err
	}
	if thread.Run == nil || thread.Run.TerminalName == "" {
		return deliveredMessage{}, fmt.Errorf("话题 %s 未启动终端", threadID)
	}
	cwd := adapter.ThreadCWD(thread, agent.Integration)
	result := deliveredMessage{Thread: thread, Bot: bot, Agent: agent}
	if outcome.DidStart {
		initialMessage := message
		if outcome.ColdStart && history.Allowed {
			initialMessage = e.augmentColdStartMessage(threadID, message, history)
		}
		turn, err := e.runtime.DispatchInitialTask(ctx, thread.Run.TerminalName, initialMessage, cwd, bot.Name)
		if err != nil {
			return deliveredMessage{}, err
		}
		result.Receipt = rt.SendReceipt{Turn: turn}
		return result, nil
	}
	result.Receipt, err = e.runtime.Dispatch(ctx, thread.Run.TerminalName, cwd, bot.Name, message)
	if err != nil {
		return deliveredMessage{}, err
	}
	return result, nil
}

// augmentColdStartMessage 为未绑定会话的冷启动首条消息注入本话题最近问答原文。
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

// verifyThreadSendOwnership 在真正启动/投递前复核目标话题仍开放且未处于停止中。
func (e *Engine) verifyThreadSendOwnership(threadID string) error {
	return e.verifyThreadSendOwnershipForTask(threadID, "")
}

// verifyThreadSendOwnershipForTask 额外核对任务仍是本话题当前的 running 任务，已取消或已结束则跳过投递。
func (e *Engine) verifyThreadSendOwnershipForTask(threadID, taskID string) error {
	var verifyErr error
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok {
			verifyErr = fmt.Errorf("话题不存在，取消本次投递")
			return
		}
		if !th.IsOpen() {
			verifyErr = fmt.Errorf("话题已关闭，取消本次投递")
			return
		}
		if th.Run != nil && th.Run.State == protocol.ThreadRunStopping {
			verifyErr = fmt.Errorf("话题正在停止或重置，请稍后重试")
			return
		}
		if b, ok := e.findBotLocked(th.BotID); ok && e.isBotArchivedLocked(b) {
			verifyErr = fmt.Errorf("Bot「%s」所属项目已归档或正在归档，已停服", b.Name)
			return
		}
		if th.ProjectID != nil && strings.TrimSpace(*th.ProjectID) != "" {
			if project, ok := e.findProjectLocked(strings.TrimSpace(*th.ProjectID)); !ok || project.Status != protocol.ProjectStatusActive {
				verifyErr = fmt.Errorf("话题所属项目已归档或正在归档，取消本次投递")
				return
			}
		}
		if taskID == "" {
			return
		}
		for _, tk := range e.tasks {
			if tk.ID != taskID {
				continue
			}
			if tk.Status != protocol.TaskStatusRunning || tk.ConversationID() != threadID {
				verifyErr = fmt.Errorf("任务已取消或结束，跳过本次投递")
			}
			return
		}
		verifyErr = fmt.Errorf("任务已取消或结束，跳过本次投递")
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	return verifyErr
}

// ensureThreadAgentSession 确保话题终端运行（调用方必须持有该话题锁）：
// 仅开放且 Run 为空的话题启动新一代；启动后按代次 CAS 推进 running，失败立即回收新终端；仅确认外部会话恢复失败才清空绑定冷启动。
func (e *Engine) ensureThreadAgentSession(ctx context.Context, taskID, threadID string) (protocol.Thread, protocol.Bot, protocol.ExternalAgent, ensureSessionResult, error) {
	if e.runtime == nil {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("未配置 herdr 运行时")
	}
	thread, bot, agent, found := e.threadRuntimeTarget(threadID)
	if !found {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("话题不存在：%s", threadID)
	}
	if exe := agent.ExecutableName(); exe != "" && !e.isAgentInstalledRechecked(ctx, exe) {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("本机未安装 %s", agent.Name)
	}
	if err := e.prepareThreadWorkspace(thread, bot, agent); err != nil {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
	}
	if thread.Run != nil {
		switch thread.Run.State {
		case protocol.ThreadRunStopping:
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("话题正在停止或重置，请稍后重试")
		case protocol.ThreadRunStarting:
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("话题 %s 正在启动，请稍后重试", threadID)
		case protocol.ThreadRunRunning:
			st, err := e.runtime.QueryTerminalStatusChecked(ctx, thread.Run.TerminalName)
			if err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("查询终端状态失败：%w", err)
			}
			if st.State != protocol.BotStateOffline {
				return thread, bot, agent, ensureSessionResult{DidStart: false}, nil
			}
			var clearErr error
			if !e.doSync(func() {
				_, clearErr = e.clearThreadRunLocked(threadID, thread.Run.Generation)
			}) {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("引擎正在停止")
			}
			if clearErr != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, clearErr
			}
			latest, _, _, ok := e.threadRuntimeTarget(threadID)
			if !ok {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("话题不存在：%s", threadID)
			}
			thread = latest
		default:
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("话题 %s 执行意图状态无效", threadID)
		}
	}
	integration := agent.Integration
	coldStart := false
	newSession := false
	session := thread.Session
	switch integration {
	case protocol.IntegrationClaudeCode, protocol.IntegrationPi:
		if session.State != protocol.ThreadSessionBound || strings.TrimSpace(session.ExternalID) == "" {
			session = preallocatedSession(integration)
			coldStart = true
			newSession = true
			if err := e.syncThreadSession(threadID, session); err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
			}
		} else {
			newSession = thread.Generation == 0
		}
	case protocol.IntegrationCodex, protocol.IntegrationAgy:
		if session.State != protocol.ThreadSessionBound || strings.TrimSpace(session.ExternalID) == "" {
			session = protocol.ThreadSession{Integration: string(integration), State: protocol.ThreadSessionPending}
			coldStart = true
			newSession = true
			if err := e.syncThreadSession(threadID, session); err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
			}
		}
	default:
		newSession = session.State != protocol.ThreadSessionBound
		coldStart = newSession
	}
	thread.Session = session
	helpers := e.currentHelpers()
	sharedWS := filepath.Join(e.store.RootDir(), "bots", store.BotsSharedDirName)
	trustPrompt := adapter.StartupTrustPromptFor(integration)

	launch := func(isNew bool) (protocol.Thread, error) {
		if err := e.verifyThreadSendOwnershipForTask(threadID, taskID); err != nil {
			return protocol.Thread{}, err
		}
		var started protocol.Thread
		var beginErr error
		if !e.doSync(func() {
			started, beginErr = e.beginThreadRunStartingLocked(threadID)
		}) {
			return protocol.Thread{}, fmt.Errorf("引擎正在停止")
		}
		if beginErr != nil {
			return protocol.Thread{}, beginErr
		}
		if started.Run == nil {
			return protocol.Thread{}, fmt.Errorf("话题 %s 启动意图未写入", threadID)
		}
		cmdThread := started
		cmdThread.Session = session
		raw := adapter.LaunchCommand(cmdThread, bot, agent, helpers, adapter.LaunchOptions{
			SharedWorkspacePath: sharedWS,
			HomeDir:             e.store.RootDir(),
			NewSession:          isNew,
		})
		wrapped := adapter.Wrap(raw, "")
		cwd := adapter.ThreadCWD(started, integration)
		termName := started.Run.TerminalName
		generation := started.Run.Generation
		if err := e.runtime.StartTerminal(ctx, termName, cwd, wrapped, trustPrompt, helpers.BuildID()); err != nil {
			e.doSync(func() {
				_, _ = e.clearThreadRunLocked(threadID, generation)
			})
			return protocol.Thread{}, err
		}
		var confirmed protocol.Thread
		var marked bool
		var markErr error
		if !e.doSync(func() {
			confirmed, marked, markErr = e.markThreadRunRunningLocked(threadID, generation)
		}) {
			_ = e.runtime.StopTerminal(ctx, termName)
			return protocol.Thread{}, fmt.Errorf("引擎正在停止")
		}
		if markErr != nil || !marked {
			if stopErr := e.runtime.StopTerminal(ctx, termName); stopErr != nil {
				log.Printf("[thread] 启动后状态提交失败，回收新终端 %s 失败：%v", termName, stopErr)
			}
			if markErr != nil {
				return protocol.Thread{}, markErr
			}
			return protocol.Thread{}, fmt.Errorf("话题 %s 终端启动后状态已变化", threadID)
		}
		return confirmed, nil
	}

	startedThread, launchErr := launch(newSession)
	if launchErr != nil {
		return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, launchErr
	}
	if !newSession {
		st, queryErr := e.runtime.QueryTerminalStatusChecked(ctx, startedThread.Run.TerminalName)
		if queryErr != nil {
			return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("查询外部会话恢复状态失败：%w", queryErr)
		}
		if st.State == protocol.BotStateOffline {
			// 已确认恢复的外部会话不可用：清空旧 Run 与绑定后冷启动，持久化失败直接返回不吞错
			var clearErr error
			if !e.doSync(func() {
				_, clearErr = e.clearThreadRunLocked(threadID, startedThread.Run.Generation)
			}) {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, fmt.Errorf("引擎正在停止")
			}
			if clearErr != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, clearErr
			}
			var fresh protocol.ThreadSession
			if integration == protocol.IntegrationClaudeCode || integration == protocol.IntegrationPi {
				fresh = preallocatedSession(integration)
			} else {
				fresh = protocol.ThreadSession{Integration: string(integration), State: protocol.ThreadSessionPending}
			}
			session = fresh
			thread.Session = fresh
			coldStart = true
			if err := e.syncThreadSession(threadID, fresh); err != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, err
			}
			startedThread, launchErr = launch(true)
			if launchErr != nil {
				return protocol.Thread{}, protocol.Bot{}, protocol.ExternalAgent{}, ensureSessionResult{}, launchErr
			}
		}
	}
	return startedThread, bot, agent, ensureSessionResult{DidStart: true, ColdStart: coldStart}, nil
}

// syncThreadSession 同步话题会话绑定到引擎状态与磁盘。
func (e *Engine) syncThreadSession(threadID string, session protocol.ThreadSession) error {
	var writeErr error
	if !e.doSync(func() {
		_, writeErr = e.updateThreadSessionLocked(threadID, session)
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	return writeErr
}

// sameTargetDirHintForThread 若其他活跃话题与当前话题解析到同一目标目录，返回 worktree 建议提示。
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
