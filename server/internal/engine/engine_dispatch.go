package engine

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/group"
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
	coldStartHistoryHeaderFormat = "【本会话最近的问答记录（原文节选）】\n%s\n\n【当前消息】\n%s"
	// coldStartHistoryTurnFormat 单轮历史问答的格式模板。
	coldStartHistoryTurnFormat = "%s：%s\n助手：%s"
	// coldStartHistoryPendingFormat 当前未答任务原文的格式模板。
	coldStartHistoryPendingFormat = "%s（当前未答任务，供参考）：%s"
	// coldStartHistoryTurnSeparator 多轮历史问答之间的分隔符。
	coldStartHistoryTurnSeparator = "\n\n"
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

// coldStartHistoryInput 冷启动补注历史所需的投递上下文；Allowed 仅在主聊单会话投递时为 true。
type coldStartHistoryInput struct {
	Allowed        bool
	PendingSpeaker string
	PendingPrompts []string
	// DedupePendingInMessage 兼容旧调用入口时，按当前消息文本过滤已包含的待答原文，避免重复或丢失。
	DedupePendingInMessage bool
	// PendingAfterMessage 当前信封已包含原题（重试任务）时，把未包含的历史追问追加到当前消息之后，保持原题在前。
	PendingAfterMessage bool
}

// ensureSessionResult 描述确保外部 Agent 会话运行的结果，用于判定是否需要冷启动补注历史。
type ensureSessionResult struct {
	DidStart       bool
	ColdStartCodex bool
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

// --- 单聊任务投递 ---

func (e *Engine) dispatchUserMessage(
	bot protocol.Bot,
	prompt string,
	displayPrompt string,
	segments []protocol.MessageSegment,
	attachments *protocol.MessageAttachments,
	sendNow bool,
) error {
	return e.dispatchUserMessageWithIMSource(bot, prompt, displayPrompt, segments, attachments, sendNow, nil)
}

func (e *Engine) dispatchUserMessageWithIMSource(
	bot protocol.Bot,
	prompt string,
	displayPrompt string,
	segments []protocol.MessageSegment,
	attachments *protocol.MessageAttachments,
	sendNow bool,
	imSource *protocol.IMMessageSource,
) error {
	var targetBot protocol.Bot
	var runningTask *protocol.DispatchTask
	var stopping bool
	e.doSync(func() {
		if latest, ok := e.findBotLocked(bot.ID); ok {
			targetBot = latest
		} else {
			targetBot = bot
		}
		if _, busy := e.stoppingBotIDs[targetBot.ID]; busy {
			stopping = true
			return
		}
		if imSource == nil {
			e.markConversationReadToLatestLocked(targetBot.ID)
		}
		e.reloadTasksLocked(true)
		e.completeRepliedTasksLocked()
		for i := range e.tasks {
			tk := e.tasks[i]
			if tk.BotID != targetBot.ID || tk.Status != protocol.TaskStatusRunning ||
				tk.FromBotID != nil || tk.GroupID != nil ||
				tk.Reply != nil {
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

	if stopping {
		return fmt.Errorf("Bot 正在停止或重置会话，请稍后重试")
	}
	hasAttachments := attachments != nil && ((attachments.ScreenshotPath != nil && *attachments.ScreenshotPath != "") || len(attachments.Items) > 0)
	if displayPrompt == "" && !hasAttachments && len(segments) == 0 {
		displayPrompt = prompt
	}
	now := e.clock().UTC()

	// 若用户引用了归属某块已有协作板的历史消息，自动路由回该协作板；
	// 当目标 Bot 当前正在跑其他无关任务时，绝不把本次反馈合并进无关任务的 FollowUps，改为独立排队出队。
	quotedRootID, quotedParentID := e.resolveQuotedBoardRoute(targetBot.ID, attachments, segments)
	canMergeRunning := runningTask != nil
	if canMergeRunning && quotedRootID != "" {
		if runningTask.RootTaskID == nil || *runningTask.RootTaskID != quotedRootID {
			canMergeRunning = false
		}
	}

	if canMergeRunning {
		fuID := makeTaskID(now)
		archived, persistedSegs, err := group.ArchiveAttachments(attachments, fuID, targetBot.WorkspacePath, segments)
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
			// 清除上一轮结算基线，防止旧空闲复查定时器在补充消息送达前误判结束
			tk.AwaitTurnAfter = nil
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
		// 并发合并窗口内原任务已结束：清理本次归档的 inbox 目录，退回创建新任务
		_ = os.RemoveAll(filepath.Join(targetBot.WorkspacePath, "inbox", fuID))
	}

	taskID := makeTaskID(now)
	archived, persistedSegs, err := group.ArchiveAttachments(attachments, taskID, targetBot.WorkspacePath, segments)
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
		IMSource:      imSource,
		Attachments:   archived,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if err := e.store.UpsertTask(task); err != nil {
		return err
	}
	if quotedRootID != "" {
		e.recordUserBoardFeedback(quotedRootID, task.ID, quotedParentID, displayPrompt, now)
	}
	e.doSync(func() {
		e.reloadTasksLocked(true)
		if quotedRootID != "" && e.isBotRunningSingleChatLocked(targetBot.ID) {
			return
		}
		e.deliverTaskLocked(task, targetBot)
	})
	return nil
}

func (e *Engine) retryTask(task protocol.DispatchTask) {
	e.doSync(func() {
		bot, ok := e.findBotLocked(task.BotID)
		if !ok {
			return
		}
		if _, stopping := e.stoppingBotIDs[bot.ID]; stopping {
			return
		}
		var latest *protocol.DispatchTask
		for _, tk := range e.tasks {
			if tk.ID == task.ID {
				cp := tk
				latest = &cp
				break
			}
		}
		// 仅允许重试真实存在且已失败/已取消的任务，防止双击重试或误重跑已完成任务
		if latest == nil || protocol.IsPendingTaskStatus(latest.Status) || latest.Status == protocol.TaskStatusCompleted {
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
	e.cancelTaskInternalLocked(task, true)
}

func (e *Engine) cancelTaskInternalLocked(task protocol.DispatchTask, flushWakes bool) {
	now := protocol.NewTimestamp(e.clock().UTC())
	updated, ok := e.finishTaskLocked(task.ID, func(tk *protocol.DispatchTask) {
		tk.Status = protocol.TaskStatusCancelled
		tk.CompletedAt = &now
	})
	ended := task
	if ok {
		ended = updated
	}
	e.dismissActiveBlockingSurfacesForEndedTaskLocked(ended)
	if ok && ended.GroupID == nil {
		e.routeFailedOrCancelledTaskLocked(ended, true, "")
	}

	shouldFlush := flushWakes && ended.GroupID == nil
	if bot, found := e.findBotLocked(task.BotID); found {
		sess := e.sessionForTask(bot, task.GroupID)
		if e.runtime != nil && e.runtime.IsAvailable() {
			termName := sess.HerdrSessionName
			botID := ended.BotID
			e.spawn(func(ctx context.Context) {
				_ = e.runtime.InterruptTerminal(ctx, termName, 3)
				e.refreshBotStates(ctx, termName)
				if shouldFlush {
					e.doSync(func() {
						e.flushPendingBoardWakesLocked(botID)
					})
				}
			})
			return
		}
	}
	if shouldFlush {
		e.flushPendingBoardWakesLocked(ended.BotID)
	}
}

func (e *Engine) stopConversation(conversationID string) {
	e.doSync(func() {
		var pending []protocol.DispatchTask
		for _, tk := range e.tasks {
			if tk.ConversationID() == conversationID && protocol.IsPendingTaskStatus(tk.Status) {
				pending = append(pending, tk)
			}
		}
		for i, tk := range pending {
			e.cancelTaskInternalLocked(tk, i == len(pending)-1)
		}
	})
}

func (e *Engine) deliverTaskLocked(task protocol.DispatchTask, bot protocol.Bot) {
	if task.GroupID == nil {
		delete(e.activeMainScheduleIDs, bot.ID)
		e.turnState.cancelPostReplyGrace(bot.ID)
	}
	e.turnState.cancelSettle(task.ID)
	_, updated, err := e.mutateTaskCond(task.ID, func(tk *protocol.DispatchTask) bool {
		if tk.Status == protocol.TaskStatusRunning {
			return false
		}
		tk.Status = protocol.TaskStatusRunning
		tk.ErrorMessage = nil
		tk.CompletedAt = nil
		tk.AwaitTurnAfter = nil
		tk.ReplyReminded = false
		return true
	})
	if err != nil || !updated {
		return
	}
	e.markWorkingLocked(bot)
	sess := e.sessionForTask(bot, task.GroupID)
	e.sendInBackground(task.ID, sess.HerdrSessionName, func(ctx context.Context) error {
		return e.deliverTaskToRuntime(ctx, task, bot)
	})
}

func (e *Engine) deliverFollowUpLocked(fu protocol.TaskFollowUp, task protocol.DispatchTask, bot protocol.Bot) {
	e.turnState.cancelSettle(task.ID)
	if task.GroupID == nil {
		e.turnState.cancelPostReplyGrace(bot.ID)
	}
	e.markWorkingLocked(bot)
	sess := e.sessionForTask(bot, task.GroupID)
	e.sendInBackground(task.ID, sess.HerdrSessionName, func(ctx context.Context) error {
		return e.deliverFollowUpToRuntime(ctx, fu, task, bot)
	})
}

func (e *Engine) markWorkingLocked(bot protocol.Bot) {
	e.reloadTasksLocked(true)
	st, ok := e.botStatuses[bot.ID]
	if !ok {
		st = protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
	}
	st.State = protocol.BotStateWorking
	if schedID, exists := e.activeMainScheduleIDs[bot.ID]; exists {
		s := schedID
		st.ActiveScheduleID = &s
	} else {
		st.ActiveScheduleID = nil
	}
	if prev, exists := e.botStatuses[bot.ID]; !exists || !reflect.DeepEqual(prev, st) {
		e.botStatuses[bot.ID] = st
		e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
	}
}

func (e *Engine) sendInBackground(taskID, terminalName string, sendFn func(ctx context.Context) error) {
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
		e.refreshBotStates(ctx, terminalName)
	})
}

// --- 底层运行时投递（无锁后台执行） ---

func (e *Engine) sessionForTask(bot protocol.Bot, groupID *string) protocol.Bot {
	if groupID == nil || *groupID == "" {
		return bot
	}
	name := group.SessionName(bot.HerdrSessionName, *groupID)
	_, hasConv := e.store.LoadAgentSessions()[name]
	return group.GroupSession(bot, *groupID, hasConv)
}

func (e *Engine) originAttrsForTask(task protocol.DispatchTask) []group.Attr {
	bots := e.store.LoadBots()
	groups := e.store.LoadGroups()
	return taskOriginAttrs(
		task,
		func(id string) string {
			for _, b := range bots {
				if b.ID == id {
					return b.Name
				}
			}
			return ""
		},
		func(id string) string {
			for _, g := range groups {
				if g.ID == id {
					return g.Name
				}
			}
			return ""
		},
	)
}

func (e *Engine) deliverTaskToRuntime(ctx context.Context, task protocol.DispatchTask, bot protocol.Bot) error {
	boardSection, maxBoardSeq := e.formatBoardContextForTask(task, bot)
	msg := formatDispatchEnvelopeWithBoard(task, e.originAttrsForTask(task), boardSection)
	history := e.coldStartHistoryInputForSend(task, coldStartEnvelopeDispatch, "")
	_, err := e.sendForTask(ctx, msg, task.ID, e.sessionForTask(bot, task.GroupID), history)
	if err == nil && maxBoardSeq > 0 && task.GroupID == nil && task.RootTaskID != nil && strings.TrimSpace(*task.RootTaskID) != "" {
		_ = e.store.MarkBoardRead(*task.RootTaskID, bot.ID, maxBoardSeq)
	}
	return err
}

func (e *Engine) deliverFollowUpToRuntime(ctx context.Context, fu protocol.TaskFollowUp, task protocol.DispatchTask, bot protocol.Bot) error {
	wantsSendNow := fu.SendNow && (task.GroupID == nil || *task.GroupID == "")
	var preSendState string
	if wantsSendNow && e.runtime != nil {
		preSendState = e.runtime.QueryTerminalStatus(ctx, bot.HerdrSessionName).State
	}
	msg := formatFollowUpEnvelope(fu, task, e.originAttrsForTask(task))
	history := e.coldStartHistoryInputForSend(task, coldStartEnvelopeFollowUp, fu.ID)
	receipt, err := e.sendForTask(ctx, msg, task.ID, e.sessionForTask(bot, task.GroupID), history)
	if err != nil {
		return err
	}
	if !wantsSendNow || e.runtime == nil {
		return nil
	}
	agent, ok := e.findAgent(bot.AgentID)
	if !ok {
		return nil
	}
	wasWorking := preSendState == protocol.BotStateWorking
	if receipt.Status != "" {
		wasWorking = receipt.Status == protocol.BotStateWorking
	}
	if wasWorking {
		e.runtime.SendNow(ctx, bot, agent.Integration)
	}
	return nil
}

func (e *Engine) deliverReplyReminderToRuntime(ctx context.Context, task protocol.DispatchTask, bot protocol.Bot) error {
	msg := formatReplyReminderEnvelope(task, e.originAttrsForTask(task))
	history := e.coldStartHistoryInputForSend(task, coldStartEnvelopeReminder, "")
	_, err := e.sendForTask(ctx, msg, task.ID, e.sessionForTask(bot, task.GroupID), history)
	return err
}

func (e *Engine) deliverDirectMessage(ctx context.Context, message string, target protocol.Bot) error {
	var stopping bool
	e.doSync(func() {
		_, stopping = e.stoppingBotIDs[target.ID]
	})
	if stopping {
		return fmt.Errorf("Bot 正在停止或重置会话，请稍后重试")
	}
	if _, err := e.dispatchMessageToRuntime(ctx, message, target, coldStartHistoryInput{}); err != nil {
		return err
	}
	return e.markConversationStartedIfNeeded(target)
}

// followUpPromptText 返回追问面向模型的原文（优先 Prompt，其次 DisplayPrompt）。
func followUpPromptText(fu protocol.TaskFollowUp) string {
	text := strings.TrimSpace(fu.Prompt)
	if text == "" && fu.DisplayPrompt != nil {
		text = strings.TrimSpace(*fu.DisplayPrompt)
	}
	return text
}

// coldStartHistoryInputForSend 按当前投递信封种类构造冷启动补注上下文：只补注信封未包含的原问题/追问。
func (e *Engine) coldStartHistoryInputForSend(task protocol.DispatchTask, kind coldStartEnvelopeKind, excludeFollowUpID string) coldStartHistoryInput {
	allowed := task.GroupID == nil || strings.TrimSpace(*task.GroupID) == ""
	if !allowed {
		return coldStartHistoryInput{}
	}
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

// coldStartHistoryInputForTask 兼容既有调用与测试入口：无法获知信封种类时返回可能缺失的原问题与追问，由补注时按消息文本去重。
func (e *Engine) coldStartHistoryInputForTask(task protocol.DispatchTask, excludeFollowUpID string) coldStartHistoryInput {
	if excludeFollowUpID != "" {
		return e.coldStartHistoryInputForSend(task, coldStartEnvelopeFollowUp, excludeFollowUpID)
	}
	allowed := task.GroupID == nil || strings.TrimSpace(*task.GroupID) == ""
	if !allowed {
		return coldStartHistoryInput{}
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

func (e *Engine) sendForTask(ctx context.Context, message, taskID string, target protocol.Bot, history coldStartHistoryInput) (rt.SendReceipt, error) {
	receipt, err := e.dispatchMessageToRuntime(ctx, message, target, history)
	if err != nil {
		return rt.SendReceipt{}, err
	}
	baseline := 0
	if receipt.Turn != nil {
		baseline = *receipt.Turn
	} else if e.runtime != nil {
		if st := e.runtime.QueryTerminalStatus(ctx, target.HerdrSessionName); st.Turn != nil {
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
	_ = e.markConversationStartedIfNeeded(target)
	return receipt, nil
}

func (e *Engine) dispatchMessageToRuntime(ctx context.Context, message string, target protocol.Bot, history coldStartHistoryInput) (rt.SendReceipt, error) {
	receipt, err := e.dispatchOnceToRuntime(ctx, message, target, history)
	if err != nil && rt.IsFinishedError(err) {
		return e.dispatchOnceToRuntime(ctx, message, target, history)
	}
	return receipt, err
}

func (e *Engine) dispatchOnceToRuntime(ctx context.Context, message string, target protocol.Bot, history coldStartHistoryInput) (rt.SendReceipt, error) {
	lock := e.terminalOpMutex(target.HerdrSessionName)
	lock.Lock()
	defer lock.Unlock()
	if err := e.verifyBotSendOwnership(target); err != nil {
		return rt.SendReceipt{}, err
	}
	outcome, err := e.ensureAgentSession(ctx, target)
	if err != nil {
		return rt.SendReceipt{}, err
	}
	if outcome.DidStart {
		initialMessage := message
		if outcome.ColdStartCodex && history.Allowed {
			initialMessage = e.augmentColdStartMessage(target, message, history)
		}
		turn, err := e.runtime.DispatchInitialTask(ctx, target.HerdrSessionName, initialMessage, target.WorkspacePath, target.Name)
		if err != nil {
			return rt.SendReceipt{}, err
		}
		return rt.SendReceipt{Turn: turn}, nil
	}
	return e.runtime.Dispatch(ctx, target, message)
}

// augmentColdStartMessage 为无真实外部会话记录的 Codex / AGY 冷启动首条消息注入本会话最近问答原文。
func (e *Engine) augmentColdStartMessage(bot protocol.Bot, message string, history coldStartHistoryInput) string {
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
	historyText := e.recentHistoryQATextWithPending(bot.ID, history)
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
func (e *Engine) recentHistoryQAText(conversationID string) string {
	return e.recentHistoryQATextWithPending(conversationID, coldStartHistoryInput{})
}

// recentHistoryQATextWithPending 在历史问答之外附带当前未答任务原文，并严格控制总预算。
func (e *Engine) recentHistoryQATextWithPending(conversationID string, input coldStartHistoryInput) string {
	page := e.store.LoadTaskHistory(conversationID, nil, coldStartHistoryFetchLimit)
	type qaTurn struct {
		speaker   string
		user      string
		assistant string
	}
	turns := make([]qaTurn, 0, len(page.Tasks))
	for _, tk := range page.Tasks {
		// 重置上下文标记会清空其之前累积的旧话题问答，严格尊重重置与换 Agent 边界
		if tk.Status == protocol.TaskStatusContextReset {
			turns = turns[:0]
			continue
		}
		if tk.GroupID != nil && strings.TrimSpace(*tk.GroupID) != "" {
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

// verifyBotSendOwnership 在真正启动/投递前复核目标 Bot 未处于停止中且会话归属仍与当前配置一致。
func (e *Engine) verifyBotSendOwnership(target protocol.Bot) error {
	var verifyErr error
	e.doSync(func() {
		if _, stopping := e.stoppingBotIDs[target.ID]; stopping {
			verifyErr = fmt.Errorf("Bot 正在停止或重置会话，请稍后重试")
			return
		}
		latest, ok := e.findBotLocked(target.ID)
		if !ok {
			verifyErr = fmt.Errorf("Bot 已不存在，取消本次投递")
			return
		}
		if target.HerdrSessionName == latest.HerdrSessionName {
			if adapter.EffectiveSessionID(latest) != adapter.EffectiveSessionID(target) {
				verifyErr = fmt.Errorf("Bot 会话已变更，取消本次投递")
			}
			return
		}
		if adapter.IsScheduleSessionName(target.HerdrSessionName, latest.HerdrSessionName) {
			for _, sc := range e.schedules {
				if adapter.ScheduleSessionName(latest.HerdrSessionName, sc.ID) != target.HerdrSessionName {
					continue
				}
				if adapter.EffectiveSessionID(adapter.ScheduleSession(latest, sc, false)) == adapter.EffectiveSessionID(target) {
					return
				}
				break
			}
			verifyErr = fmt.Errorf("定时任务会话已轮换或失效，取消本次投递")
			return
		}
		if strings.HasPrefix(target.HerdrSessionName, latest.HerdrSessionName+group.GroupSessionMarker) {
			for _, grp := range e.groups {
				sess := group.GroupSession(latest, grp.ID, false)
				if sess.HerdrSessionName == target.HerdrSessionName && adapter.EffectiveSessionID(sess) == adapter.EffectiveSessionID(target) {
					return
				}
			}
			verifyErr = fmt.Errorf("群会话已失效，取消本次投递")
			return
		}
		verifyErr = fmt.Errorf("无法确认目标会话归属，取消本次投递")
	})
	return verifyErr
}

// ensureAgentSession 确保外部 Agent 会话运行（调用方必须持有该终端的 terminalOpMutex）。
func (e *Engine) ensureAgentSession(ctx context.Context, bot protocol.Bot) (ensureSessionResult, error) {
	if e.runtime == nil {
		return ensureSessionResult{}, fmt.Errorf("未配置 herdr 运行时")
	}
	agent, ok := e.findAgent(bot.AgentID)
	if !ok {
		return ensureSessionResult{}, fmt.Errorf("未找到外部 Agent「%s」", bot.AgentID)
	}
	if exe := agent.ExecutableName(); exe != "" && !e.isAgentInstalledRechecked(ctx, exe) {
		return ensureSessionResult{}, fmt.Errorf("本机未安装 %s", agent.Name)
	}
	if err := e.prepareWorkspace(bot); err != nil {
		return ensureSessionResult{}, err
	}
	sessions := e.store.LoadAgentSessions()
	launchBot, convID := resolveSessionLaunch(bot, agent.Integration, sessions)
	coldStartCodex := isCodexAgyIntegration(agent.Integration) && strings.TrimSpace(convID) == ""
	helpers := e.currentHelpers()
	sharedWS := filepath.Join(e.store.RootDir(), "bots", store.BotsSharedDirName)

	buildCmd := func(b protocol.Bot, cid string) []string {
		raw := adapter.LaunchCommand(b, agent, helpers, adapter.LaunchOptions{
			ConversationID:      cid,
			SharedWorkspacePath: sharedWS,
			HomeDir:             e.store.RootDir(),
		})
		return adapter.Wrap(raw, "")
	}

	if err := e.flushPendingTerminalCleanupLocked(ctx, bot.HerdrSessionName); err != nil {
		return ensureSessionResult{}, err
	}
	trustPrompt := adapter.StartupTrustPromptFor(agent.Integration)
	didStart, err := e.runtime.EnsureSession(ctx, bot, buildCmd(launchBot, convID), trustPrompt, helpers.BuildID())
	if err != nil {
		return ensureSessionResult{}, err
	}
	if bot.HasConversation && e.runtime.QueryTerminalStatus(ctx, bot.HerdrSessionName).State == protocol.BotStateOffline {
		fresh := bot
		fresh.HasConversation = false
		freshStarted, err := e.runtime.EnsureSession(ctx, fresh, buildCmd(fresh, ""), trustPrompt, helpers.BuildID())
		if err != nil {
			return ensureSessionResult{}, err
		}
		if isCodexAgyIntegration(agent.Integration) {
			// 恢复失败转 fresh 同样属于无有效恢复会话的冷启动
			coldStartCodex = true
		}
		return ensureSessionResult{DidStart: didStart || freshStarted, ColdStartCodex: coldStartCodex}, nil
	}
	return ensureSessionResult{DidStart: didStart, ColdStartCodex: coldStartCodex}, nil
}

// isCodexAgyIntegration 判断 Agent 是否为需要精确外部会话 ID 才能恢复的 Codex / AGY。
func isCodexAgyIntegration(integration protocol.AgentIntegration) bool {
	return integration == protocol.IntegrationCodex || integration == protocol.IntegrationAgy
}

func resolveSessionLaunch(bot protocol.Bot, integration protocol.AgentIntegration, sessions map[string]string) (protocol.Bot, string) {
	if cid, ok := sessions[bot.HerdrSessionName]; ok && cid != "" {
		return bot, cid
	}
	if !bot.HasConversation || integration == protocol.IntegrationClaudeCode {
		return bot, ""
	}
	groupPrefix := bot.HerdrSessionName + group.GroupSessionMarker
	for k := range sessions {
		if strings.HasPrefix(k, groupPrefix) || adapter.IsScheduleSessionName(k, bot.HerdrSessionName) {
			fresh := bot
			fresh.HasConversation = false
			return fresh, ""
		}
	}
	return bot, ""
}

func (e *Engine) markConversationStartedIfNeeded(bot protocol.Bot) error {
	if bot.HasConversation {
		return nil
	}
	for _, latest := range e.store.LoadBots() {
		if latest.ID == bot.ID && latest.HerdrSessionName == bot.HerdrSessionName && !latest.HasConversation {
			latest.HasConversation = true
			if err := e.store.UpsertBot(latest); err != nil {
				return err
			}
			e.doAsync(func() {
				e.reloadLocked(true)
			})
			return nil
		}
	}
	return nil
}
