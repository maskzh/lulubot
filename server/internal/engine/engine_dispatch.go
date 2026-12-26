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
	// coldStartHistoryMaxRunes 补注最近问答原文的总字数预算（rune）。
	coldStartHistoryMaxRunes = 4000
	// coldStartHistoryHeaderFormat 冷启动首条消息前补注最近问答上下文的格式模板。
	coldStartHistoryHeaderFormat = "【本会话最近的问答记录（原文节选）】\n%s\n\n【当前消息】\n%s"
	// coldStartHistoryTurnFormat 单轮历史问答的格式模板。
	coldStartHistoryTurnFormat = "用户：%s\n助手：%s"
)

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
	e.doSync(func() {
		if latest, ok := e.findBotLocked(bot.ID); ok {
			targetBot = latest
		} else {
			targetBot = bot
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
	_, err := e.sendForTask(ctx, msg, task.ID, e.sessionForTask(bot, task.GroupID))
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
	receipt, err := e.sendForTask(ctx, msg, task.ID, e.sessionForTask(bot, task.GroupID))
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
	_, err := e.sendForTask(ctx, msg, task.ID, e.sessionForTask(bot, task.GroupID))
	return err
}

func (e *Engine) deliverDirectMessage(ctx context.Context, message string, target protocol.Bot) error {
	if _, err := e.dispatchMessageToRuntime(ctx, message, target); err != nil {
		return err
	}
	return e.markConversationStartedIfNeeded(target)
}

func (e *Engine) sendForTask(ctx context.Context, message, taskID string, target protocol.Bot) (rt.SendReceipt, error) {
	receipt, err := e.dispatchMessageToRuntime(ctx, message, target)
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

func (e *Engine) dispatchMessageToRuntime(ctx context.Context, message string, target protocol.Bot) (rt.SendReceipt, error) {
	receipt, err := e.dispatchOnceToRuntime(ctx, message, target)
	if err != nil && rt.IsFinishedError(err) {
		return e.dispatchOnceToRuntime(ctx, message, target)
	}
	return receipt, err
}

func (e *Engine) dispatchOnceToRuntime(ctx context.Context, message string, target protocol.Bot) (rt.SendReceipt, error) {
	didStart, err := e.ensureAgentSession(ctx, target)
	if err != nil {
		return rt.SendReceipt{}, err
	}
	if didStart {
		initialMessage := e.augmentColdStartMessage(target, message)
		turn, err := e.runtime.DispatchInitialTask(ctx, target.HerdrSessionName, initialMessage, target.WorkspacePath, target.Name)
		if err != nil {
			return rt.SendReceipt{}, err
		}
		return rt.SendReceipt{Turn: turn}, nil
	}
	return e.runtime.Dispatch(ctx, target, message)
}

// augmentColdStartMessage 为无真实外部会话记录的 Codex / AGY 冷启动首条消息注入本会话最近问答原文。
func (e *Engine) augmentColdStartMessage(bot protocol.Bot, message string) string {
	if !bot.HasConversation {
		return message
	}
	agent, ok := e.findAgent(bot.AgentID)
	if !ok || (agent.Integration != protocol.IntegrationCodex && agent.Integration != protocol.IntegrationAgy) {
		return message
	}
	if strings.TrimSpace(e.store.LoadAgentSessions()[bot.HerdrSessionName]) != "" {
		return message
	}
	history := e.recentHistoryQAText(bot.ID)
	if history == "" {
		return message
	}
	return fmt.Sprintf(coldStartHistoryHeaderFormat, history, message)
}

// recentHistoryQAText 按时间正序整理最近若干轮问答原文，并按字数预算从最新一轮向前截取。
func (e *Engine) recentHistoryQAText(conversationID string) string {
	page := e.store.LoadTaskHistory(conversationID, nil, coldStartHistoryFetchLimit)
	type qaTurn struct {
		user      string
		assistant string
	}
	turns := make([]qaTurn, 0, len(page.Tasks))
	for _, tk := range page.Tasks {
		if tk.IsSystemEvent || tk.Status == protocol.TaskStatusContextReset || tk.IsSubagentWake() || tk.Reply == nil {
			continue
		}
		user := strings.TrimSpace(tk.UserFacingPrompt())
		if user == "" {
			continue
		}
		prompts := []string{user}
		for _, fu := range tk.FollowUps {
			if p := strings.TrimSpace(fu.Prompt); p != "" {
				prompts = append(prompts, "补充："+p)
			}
		}
		assistant := strings.TrimSpace(tk.Reply.Text)
		if assistant == "" {
			continue
		}
		turns = append(turns, qaTurn{user: strings.Join(prompts, "\n"), assistant: assistant})
	}
	if len(turns) > coldStartHistoryMaxTurns {
		turns = turns[len(turns)-coldStartHistoryMaxTurns:]
	}
	chosen := make([]string, 0, len(turns))
	used := 0
	for i := len(turns) - 1; i >= 0; i-- {
		remaining := coldStartHistoryMaxRunes - used
		if remaining <= 0 {
			break
		}
		text := fmt.Sprintf(coldStartHistoryTurnFormat, turns[i].user, turns[i].assistant)
		if utf8.RuneCountInString(text) > remaining {
			text = truncateRunesToBudget(text, remaining)
		}
		chosen = append(chosen, text)
		used += utf8.RuneCountInString(text)
	}
	for i, j := 0, len(chosen)-1; i < j; i, j = i+1, j-1 {
		chosen[i], chosen[j] = chosen[j], chosen[i]
	}
	return strings.Join(chosen, "\n\n")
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

func (e *Engine) ensureAgentSession(ctx context.Context, bot protocol.Bot) (bool, error) {
	if e.runtime == nil {
		return false, fmt.Errorf("未配置 herdr 运行时")
	}
	agent, ok := e.findAgent(bot.AgentID)
	if !ok {
		return false, fmt.Errorf("未找到外部 Agent「%s」", bot.AgentID)
	}
	if exe := agent.ExecutableName(); exe != "" && !e.isAgentInstalledRechecked(ctx, exe) {
		return false, fmt.Errorf("本机未安装 %s", agent.Name)
	}
	if err := e.prepareWorkspace(bot); err != nil {
		return false, err
	}
	sessions := e.store.LoadAgentSessions()
	launchBot, convID := resolveSessionLaunch(bot, agent.Integration, sessions)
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

	trustPrompt := adapter.StartupTrustPromptFor(agent.Integration)
	didStart, err := e.runtime.EnsureSession(ctx, bot, buildCmd(launchBot, convID), trustPrompt, helpers.BuildID())
	if err != nil {
		return false, err
	}
	if bot.HasConversation && e.runtime.QueryTerminalStatus(ctx, bot.HerdrSessionName).State == protocol.BotStateOffline {
		fresh := bot
		fresh.HasConversation = false
		return e.runtime.EnsureSession(ctx, fresh, buildCmd(fresh, ""), trustPrompt, helpers.BuildID())
	}
	return didStart, nil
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
