package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// MCP 头像与派单话题标题常量。
const (
	// maxAvatarBytes Bot 自定义图片头像允许的最大字节数（2 MiB）。
	maxAvatarBytes int64 = 2 * 1024 * 1024
	// maxEmojiRunes Bot 单个 emoji 头像允许的最大码点数量上限（兼容组合 emoji）。
	maxEmojiRunes = 8
	// avatarDirPerm 创建头像目录使用的默认权限。
	avatarDirPerm os.FileMode = 0o755
	// avatarFilePerm 复制头像文件使用的默认权限。
	avatarFilePerm os.FileMode = 0o644
	// dispatchThreadTitleMaxRunes 派单新话题自动标题的最大字符数。
	dispatchThreadTitleMaxRunes = 24
)

var allowedAvatarExts = map[string]struct{}{
	".png": {}, ".jpg": {}, ".jpeg": {}, ".heic": {}, ".webp": {}, ".gif": {},
}

// validateCallerLocked 在主循环内复核调用方会话：无终端名的调用方仅来自本机 CLI 用户命令，要求默认话题仍开放且归属该 Bot。
func (b *engineMCPBackend) validateCallerLocked(caller mcp.Caller) error {
	invalid := mcp.ToolError{Message: "当前话题会话已失效或已被新代次替换，已丢弃本次调用"}
	bot, ok := b.eng.findBotLocked(caller.Bot.ID)
	if !ok {
		return invalid
	}
	th, _, ok := b.eng.findThreadLocked(caller.ThreadID)
	if !ok {
		return invalid
	}
	if svcErr := b.eng.threadServiceErrLocked(th); svcErr != nil {
		return mcp.ToolError{Message: svcErr.Error()}
	}
	if project, found := b.eng.projectOfThreadLocked(th); found && !isBotProjectMember(project, bot) {
		return mcp.ToolError{Message: fmt.Sprintf("「%s」不是项目「%s」成员", bot.Name, project.Name)}
	}
	if caller.TerminalName == "" {
		if th.IsOpen() && th.BotID == caller.Bot.ID && th.Kind == protocol.ThreadKindDefault {
			return nil
		}
		return invalid
	}
	if !b.eng.callerThreadCurrentLocked(caller) {
		return invalid
	}
	return nil
}

// UpdateProfile 更新调用方 Bot 自身的名称、简介、头像或角色设定。
func (b *engineMCPBackend) UpdateProfile(_ context.Context, caller mcp.Caller, params mcp.ProfileUpdateParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	bots := b.eng.store.LoadBots()
	var target protocol.Bot
	found := false
	for _, bot := range bots {
		if bot.ID == caller.Bot.ID {
			target = bot
			found = true
			break
		}
	}
	if !found {
		return "", mcp.ToolError{Message: fmt.Sprintf("没有名为「%s」的 Bot", caller.Bot.Name)}
	}
	if params.Name != nil {
		trimmed := strings.TrimSpace(*params.Name)
		if trimmed != "" {
			for _, other := range bots {
				if other.ID != target.ID && other.Name == trimmed {
					return "", mcp.ToolError{Message: fmt.Sprintf("已有 Bot 叫「%s」", trimmed)}
				}
			}
			target.Name = trimmed
		}
	}
	if params.Summary != nil {
		trimmed := strings.TrimSpace(*params.Summary)
		if trimmed == "" {
			target.Summary = nil
		} else {
			target.Summary = &trimmed
		}
	}
	if params.Avatar != nil {
		trimmed := strings.TrimSpace(*params.Avatar)
		if trimmed != "" {
			av, err := b.storeAvatar(trimmed, target)
			if err != nil {
				return "", err
			}
			target.Avatar = &av
		}
	}
	if err := b.eng.store.UpsertBot(target); err != nil {
		return "", err
	}
	if params.Instructions != nil {
		if err := adapter.WriteCustomInstructions(*params.Instructions, target); err != nil {
			return "", err
		}
	}
	if err := b.eng.prepareWorkspace(target); err != nil {
		return "", err
	}
	b.notifyStoreChanged()
	if target.Summary != nil && *target.Summary != "" {
		return fmt.Sprintf("已更新：%s — %s", target.Name, *target.Summary), nil
	}
	return fmt.Sprintf("已更新：%s", target.Name), nil
}

// ListBots 列出已开启协作能力的 Bot 列表。
func (b *engineMCPBackend) ListBots(ctx context.Context, caller mcp.Caller) (string, error) {
	bots := b.eng.store.LoadBots()
	threads := b.eng.store.LoadThreads()
	var lines []string
	for _, bot := range bots {
		if !mcp.IsToolGroupEnabled(bot, protocol.ToolGroupCollaboration) {
			continue
		}
		agentName := bot.AgentID
		if ag, ok := b.eng.findAgent(bot.AgentID); ok {
			agentName = ag.Name
		}
		stateTitle := "未启动"
		for _, th := range threads {
			if th.BotID == bot.ID && th.Kind == protocol.ThreadKindDefault && th.Run != nil && th.Run.TerminalName != "" && b.eng.runtime != nil && b.eng.runtime.IsAvailable() {
				stateTitle = botStateTitle(b.eng.runtime.QueryTerminalStatus(ctx, th.Run.TerminalName).State)
				break
			}
		}
		tags := []string{agentName, stateTitle}
		if bot.IsLead {
			tags = append(tags, "lead")
		}
		if bot.ID == caller.Bot.ID {
			tags = append(tags, "你自己")
		}
		summary := "暂无简介"
		if bot.Summary != nil && strings.TrimSpace(*bot.Summary) != "" {
			summary = *bot.Summary
		}
		lines = append(lines, fmt.Sprintf("- %s（%s）：%s", bot.Name, strings.Join(tags, " · "), summary))
	}
	if len(lines) == 0 {
		return "还没有 Bot", nil
	}
	return strings.Join(lines, "\n"), nil
}

// dispatchThreadTitle 从首条派单正文提取新话题标题。
func dispatchThreadTitle(body string) string {
	line := strings.TrimSpace(body)
	if idx := strings.IndexAny(line, "\r\n"); idx >= 0 {
		line = strings.TrimSpace(line[:idx])
	}
	if line == "" {
		return defaultUserThreadTitle
	}
	runes := []rune(line)
	if len(runes) > dispatchThreadTitleMaxRunes {
		return string(runes[:dispatchThreadTitleMaxRunes]) + boardTruncateSuffix
	}
	return line
}

// SendBotMessage 异步向另一个 Bot（也可以是自己）派发协作任务；支持新建或指定已有话题，
// 同一发起方同话题的纠偏并入排队任务或作为追问投递。返回 JSON {taskId, threadId}。
func (b *engineMCPBackend) SendBotMessage(_ context.Context, caller mcp.Caller, targetBot, message, parentTaskID, thread string) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if !mcp.IsToolGroupEnabled(caller.Bot, protocol.ToolGroupCollaboration) {
		return "", mcp.ToolError{Message: "当前 Bot 未开启协作能力"}
	}
	target, err := b.findBotByNameOrID(targetBot)
	if err != nil {
		return "", err
	}
	if !mcp.IsToolGroupEnabled(target, protocol.ToolGroupCollaboration) {
		return "", mcp.ToolError{Message: fmt.Sprintf("Bot「%s」未开启协作能力", target.Name)}
	}
	body := strings.TrimSpace(message)
	if body == "" {
		return "", mcp.ToolError{Message: "消息不能为空"}
	}
	callerThreadID := caller.ThreadID
	if callerThreadID == "" {
		callerThreadID = caller.Bot.ID
	}
	threadSpec := strings.TrimSpace(thread)
	now := b.eng.clock().UTC()
	nowTS := protocol.NewTimestamp(now)
	var resultTaskID, resultThreadID string
	var actionErr error
	b.eng.doSync(func() {
		if b.eng.taskStore == nil {
			b.eng.reloadTasksLocked(false)
		}
		callerBot, ok := b.eng.findBotLocked(caller.Bot.ID)
		if !ok {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("找不到 Bot：%s", caller.Bot.Name)}
			return
		}
		if target, ok = b.eng.findBotLocked(target.ID); !ok {
			actionErr = mcp.ToolError{Message: "目标 Bot 已不存在"}
			return
		}
		callerThread, _, _ := b.eng.findThreadLocked(callerThreadID)
		callerProject, callerInProject := b.eng.projectOfThreadLocked(callerThread)
		var targetThread protocol.Thread
		var targetProject protocol.Project
		targetInProject := false
		creatingNewThread := threadSpec == "" || strings.EqualFold(threadSpec, "new")
		if creatingNewThread {
			if callerInProject {
				targetProject, targetInProject = callerProject, true
			} else if ptrValue(target.ProjectID) != "" {
				targetProject, targetInProject = b.eng.findProjectLocked(ptrValue(target.ProjectID))
			}
		} else {
			th, _, exists := b.eng.findThreadLocked(threadSpec)
			if !exists || !th.IsOpen() || th.BotID != target.ID {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("话题 %s 不存在或不属于「%s」", threadSpec, target.Name)}
				return
			}
			targetThread = th
			targetProject, targetInProject = b.eng.projectOfThreadLocked(th)
		}
		if targetInProject {
			if targetProject.Status != protocol.ProjectStatusActive {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("项目「%s」已归档或正在归档，不能派单", targetProject.Name)}
				return
			}
			if !callerInProject || callerProject.ID != targetProject.ID || !isBotProjectMember(targetProject, callerBot) {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("「%s」不是项目「%s」成员，不能派单", callerBot.Name, targetProject.Name)}
				return
			}
			if !isBotProjectMember(targetProject, target) {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("「%s」不是项目「%s」成员，不能派单", target.Name, targetProject.Name)}
				return
			}
			if callerBot.ID != targetProject.LeadBotID && target.ID != targetProject.LeadBotID && callerBot.ID != target.ID {
				actionErr = mcp.ToolError{Message: "成员之间不能直接派单，请经 lead"}
				return
			}
		} else if callerInProject {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("话题 %s 不属于项目「%s」", threadSpec, callerProject.Name)}
			return
		}
		parent := b.eng.resolveParentTaskForBotSend(callerBot.ID, callerThreadID, parentTaskID)
		currentParentID, turnID, relayDepth := "", "", 0
		if parent != nil {
			currentParentID, turnID, relayDepth = parent.ID, parent.TurnID, parent.RelayDepth+1
		}
		if turnID == "" {
			for _, tk := range b.eng.tasks {
				if tk.ThreadID == callerThreadID && protocol.IsPendingTaskStatus(tk.Status) && tk.TurnID != "" {
					turnID = tk.TurnID
					break
				}
			}
		}
		if turnID == "" {
			turnID = newTurnID(now)
		}
		if targetInProject {
			if guardErr := b.eng.guardProjectDispatchLocked(targetProject, turnID, callerBot.ID, currentParentID, relayDepth, target.Name); guardErr != nil {
				actionErr = guardErr
				return
			}
		}
		if creatingNewThread {
			var inheritedTarget *string
			if td := ptrValue(callerThread.TargetDir); callerThread.ID != "" && td != "" {
				inheritedTarget = &td
			}
			var projectPtr *string
			if targetInProject {
				projectPtr = &targetProject.ID
			}
			dispatchedBy := callerBot.ID
			created, createErr := b.eng.createThreadRecordLocked(target, dispatchThreadTitle(body), protocol.ThreadKindDispatch, inheritedTarget, nil, projectPtr, &dispatchedBy)
			if createErr != nil {
				actionErr = createErr
				return
			}
			b.eng.initializeReadCursorLocked(created.ID, now)
			targetThread = created
		}
		resultThreadID = targetThread.ID
		projectBoardKey := ""
		if targetInProject {
			projectBoardKey = targetProject.ID
		}
		var existing *protocol.DispatchTask
		for _, tk := range b.eng.tasks {
			if tk.ThreadID == targetThread.ID && tk.FromBotID != nil && *tk.FromBotID == callerBot.ID && tk.Reply == nil &&
				protocol.IsPendingTaskStatus(tk.Status) && ptrValue(tk.FromThreadID) == callerThreadID && ptrValue(tk.ParentTaskID) == currentParentID {
				cp := tk
				existing = &cp
				break
			}
		}
		dispatchEntry := func(key string, taskID, parentID string, depth int, dedupKey string, seedParent *protocol.DispatchTask) error {
			if key == "" {
				return nil
			}
			_, _, err := b.eng.appendDispatchEntryLocked(key, callerBot, callerThreadID, target, targetThread.ID, taskID, parentID, body, depth, turnID, dedupKey, seedParent)
			return err
		}
		if existing != nil {
			resultTaskID = existing.ID
			key := projectBoardKey
			if key == "" {
				key = strings.TrimSpace(ptrValue(existing.RootTaskID))
				if key == "" {
					key = existing.ID
				}
			}
			if existing.Status == protocol.TaskStatusQueued {
				if _, _, mergeErr := b.eng.mutateTaskCond(existing.ID, func(tk *protocol.DispatchTask) bool {
					tk.Prompt = strings.TrimSpace(tk.Prompt) + "\n\n" + body
					if tk.DisplayPrompt != nil {
						combined := strings.TrimSpace(*tk.DisplayPrompt) + "\n\n" + body
						tk.DisplayPrompt = &combined
					}
					tk.TurnID = turnID
					return true
				}); mergeErr != nil {
					actionErr = mergeErr
					return
				}
				if err := dispatchEntry(key, existing.ID, ptrValue(existing.ParentTaskID), existing.RelayDepth, fmt.Sprintf("dispatch-merge:%s:%d", existing.ID, now.UnixNano()), nil); err != nil {
					actionErr = mcp.ToolError{Message: fmt.Sprintf("写入协作看板失败：%v", err)}
					return
				}
				return
			}
			fuID := makeTaskID(now)
			fu := protocol.TaskFollowUp{ID: fuID, Prompt: body, DisplayPrompt: &body, CreatedAt: nowTS}
			updated, merged, mergeErr := b.eng.mutateTaskCond(existing.ID, func(tk *protocol.DispatchTask) bool {
				if tk.Status != protocol.TaskStatusRunning || tk.Reply != nil {
					return false
				}
				tk.FollowUps = append(append([]protocol.TaskFollowUp(nil), tk.FollowUps...), fu)
				tk.AwaitTurnAfter = nil
				tk.TurnID = turnID
				return true
			})
			if mergeErr != nil {
				actionErr = mergeErr
				return
			}
			if merged {
				if err := dispatchEntry(key, existing.ID, ptrValue(existing.ParentTaskID), existing.RelayDepth, "dispatch-followup:"+fuID, nil); err != nil {
					actionErr = mcp.ToolError{Message: fmt.Sprintf("写入协作看板失败：%v", err)}
					return
				}
				b.eng.turnState.cancelSettle(existing.ID)
				b.eng.deliverFollowUpLocked(fu, updated, target)
				return
			}
		}

		taskID := makeTaskID(now)
		var rootPtr, parentPtr *string
		parentIDStr := ""
		if parent != nil {
			parentIDStr = parent.ID
			parentPtr = &parent.ID
		}
		boardKey := projectBoardKey
		var seedParent *protocol.DispatchTask
		if boardKey == "" {
			rootID := taskID
			if parent != nil {
				rootID = ptrValue(parent.RootTaskID)
				if rootID == "" {
					rootID = parent.ID
					if _, _, rootErr := b.eng.mutateTaskCond(parent.ID, func(tk *protocol.DispatchTask) bool {
						if ptrValue(tk.RootTaskID) != "" {
							return false
						}
						r := rootID
						tk.RootTaskID = &r
						return true
					}); rootErr != nil {
						actionErr = rootErr
						return
					}
				}
				seedParent = parent
			}
			boardKey = rootID
			rootPtr = &rootID
		}
		fromID, senderID, fromThread, dp := callerBot.ID, callerBot.ID, callerThreadID, body
		task := protocol.DispatchTask{
			ID: taskID, BotID: target.ID, BotName: target.Name, Prompt: body, DisplayPrompt: &dp,
			FromBotID: &fromID, FromThreadID: &fromThread, SenderBotID: &senderID, RootTaskID: rootPtr, ParentTaskID: parentPtr,
			ThreadID: targetThread.ID, TurnID: turnID, RelayDepth: relayDepth, CreatedAt: nowTS, Status: protocol.TaskStatusQueued,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if err := dispatchEntry(boardKey, task.ID, parentIDStr, relayDepth, "dispatch:"+task.ID, seedParent); err != nil {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("写入协作看板失败：%v", err)}
			return
		}
		if !isProjectBoardKey(boardKey) {
			b.eng.ensureBoardCoordinator(boardKey, callerBot.ID)
		}
		if err := b.eng.upsertTaskLocked(task); err != nil {
			actionErr = err
			return
		}
		resultTaskID = task.ID
		b.eng.enqueueOrDeliverTaskLocked(task, target)
	})
	if actionErr != nil {
		return "", actionErr
	}
	payload, _ := json.Marshal(map[string]string{"taskId": resultTaskID, "threadId": resultThreadID})
	return string(payload), nil
}

func (e *Engine) guardProjectDispatchLocked(project protocol.Project, turnID, senderID, parentTaskID string, relayDepth int, targetName string) error {
	if relayDepth > e.maxBoardRelayDepth {
		reason := fmt.Sprintf("协作接力深度已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardRelayDepth, targetName)
		if err := e.triggerBoardCircuitBreakLocked(project.ID, senderID, parentTaskID, turnID, relayDepth, reason); err != nil {
			return fmt.Errorf("触发看板熔断失败：%w", err)
		}
		return mcp.ToolError{Message: reason}
	}
	state, err := e.store.LoadBoardState(project.ID)
	if err != nil {
		return mcp.ToolError{Message: fmt.Sprintf("读取项目看板失败：%v", err)}
	}
	if state.CircuitBrokenByTurn[turnID] {
		return mcp.ToolError{Message: "当前回合项目协作已熔断，不能继续派单"}
	}
	return nil
}

func (e *Engine) appendDispatchEntryLocked(
	boardKey string, caller protocol.Bot, callerThreadID string, target protocol.Bot,
	targetThreadID, taskID, parentTaskID, body string, depth int, turnID, dedupKey string, seedParent *protocol.DispatchTask,
) (store.BoardEntry, bool, error) {
	entry := store.BoardEntry{
		Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindDispatch, TurnID: turnID,
		TaskID: taskID, ParentTaskID: parentTaskID, FromBotID: caller.ID, FromName: caller.Name, FromThreadID: callerThreadID,
		TargetBotID: target.ID, TargetName: target.Name, TargetThreadID: targetThreadID, Mentions: []string{target.Name},
		Text: body, Depth: depth, DedupKey: dedupKey,
	}
	if isProjectBoardKey(boardKey) {
		return e.appendBoardEntryLocked(boardKey, entry)
	}
	if seedParent != nil {
		if err := e.ensureRootBoardSeeded(*seedParent, boardKey); err != nil {
			return store.BoardEntry{}, false, err
		}
	}
	return e.appendBoardEntryRawLocked(boardKey, entry)
}

// CancelBotMessage 取消自己发起的一条派单：整段在主循环内基于 e.tasks 校验发起话题，排队/运行取消共用结束与回流入口。
func (b *engineMCPBackend) CancelBotMessage(_ context.Context, caller mcp.Caller, taskID, reason string) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	reasonTrim := strings.TrimSpace(reason)
	var (
		result    string
		actionErr error
	)
	if !b.eng.doSync(func() {
		if b.eng.taskStore == nil {
			b.eng.reloadTasksLocked(false)
		}
		var task *protocol.DispatchTask
		for _, tk := range b.eng.tasks {
			if tk.ID == taskID {
				cp := tk
				task = &cp
				break
			}
		}
		if task == nil {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", taskID)}
			return
		}
		if task.FromBotID == nil || *task.FromBotID != caller.Bot.ID {
			actionErr = mcp.ToolError{Message: "只有派单发起方可以取消该任务"}
			return
		}
		fromThread := ptrValue(task.FromThreadID)
		if fromThread == "" {
			fromThread = *task.FromBotID
		}
		if caller.ThreadID != "" && fromThread != caller.ThreadID {
			actionErr = mcp.ToolError{Message: "只有派单发起话题可以取消该任务"}
			return
		}
		if !protocol.IsPendingTaskStatus(task.Status) {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("任务 %s 已结束，无法取消", taskID)}
			return
		}
		wasRunning := task.Status == protocol.TaskStatusRunning
		targetThreadID := task.ConversationID()
		hasRun := false
		if th, _, ok := b.eng.findThreadLocked(targetThreadID); ok && th.Run != nil && th.Run.TerminalName != "" {
			hasRun = true
		}
		if cancelErr := b.eng.cancelTaskInternalLocked(*task, true, reasonTrim); cancelErr != nil {
			actionErr = cancelErr
			return
		}
		if wasRunning && hasRun {
			if reasonTrim != "" {
				result = fmt.Sprintf("已中断目标话题并取消派单（原因：%s）。", reasonTrim)
			} else {
				result = "已中断目标话题并取消派单。"
			}
			return
		}
		if wasRunning {
			if reasonTrim != "" {
				result = fmt.Sprintf("已取消派单（原因：%s）。", reasonTrim)
			} else {
				result = "已取消派单。"
			}
			return
		}
		if reasonTrim != "" {
			result = fmt.Sprintf("已取消排队中的派单（原因：%s）。", reasonTrim)
		} else {
			result = "已取消排队中的派单。"
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return "", actionErr
	}
	return result, nil
}

// CreateBot Lead 专属创建新 Bot。
func (b *engineMCPBackend) CreateBot(_ context.Context, caller mcp.Caller, params mcp.CreateBotParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	name := strings.TrimSpace(params.Name)
	if name == "" {
		return "", mcp.ToolError{Message: "名字不能为空"}
	}
	var (
		projectID  *string
		template   *protocol.Bot
		actionErr  error
		projectRef string
	)
	if !b.eng.doSync(func() {
		for _, existing := range b.eng.bots {
			if existing.Name == name {
				actionErr = mcp.ToolError{Message: "已存在同名 Bot"}
				return
			}
		}
		if params.ProjectID != nil && strings.TrimSpace(*params.ProjectID) != "" {
			key := strings.TrimSpace(*params.ProjectID)
			var project protocol.Project
			found := false
			for _, p := range b.eng.projects {
				if p.ID == key || strings.EqualFold(p.Name, key) {
					project = p
					found = true
					break
				}
			}
			if !found {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("项目不存在：%s", key)}
				return
			}
			if project.Status != protocol.ProjectStatusActive {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("项目「%s」已归档或正在归档", project.Name)}
				return
			}
			if caller.Bot.ID != project.LeadBotID {
				actionErr = mcp.ToolError{Message: "只有该项目 lead 可以创建项目角色"}
				return
			}
			pid := project.ID
			projectID = &pid
			projectRef = project.Name
		} else if !b.eng.isGlobalLeadLocked(caller.Bot.ID) {
			actionErr = mcp.ToolError{Message: "只有 lead Bot 可以管理其他 Bot"}
			return
		}
		if params.TemplateBot != nil && strings.TrimSpace(*params.TemplateBot) != "" {
			key := strings.TrimSpace(*params.TemplateBot)
			matched := false
			for _, cand := range b.eng.bots {
				if cand.ID == key || cand.Name == key || strings.EqualFold(cand.Name, key) {
					cp := cand
					template = &cp
					matched = true
					break
				}
			}
			if !matched {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("模板 Bot 不存在：%s", key)}
				return
			}
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return "", actionErr
	}
	agentID := strings.TrimSpace(params.AgentID)
	if agentID == "" && template != nil {
		agentID = template.AgentID
	}
	if agentID == "" {
		return "", mcp.ToolError{Message: "缺少参数 agent"}
	}
	instructions := params.Instructions
	if params.Persona != nil {
		instructions = params.Persona
	}
	bot, err := b.eng.createBotRecordSpec(botCreateSpec{
		Name:         name,
		Summary:      params.Summary,
		AgentID:      agentID,
		Instructions: instructions,
		ProjectID:    projectID,
		Template:     template,
	})
	if err != nil {
		return "", err
	}
	b.eng.doSync(func() {
		b.eng.reloadLocked(true)
		b.eng.initializeReadCursorLocked(bot.ID, b.eng.clock().UTC())
	})
	if projectRef != "" {
		return fmt.Sprintf("已在项目「%s」中创建角色「%s」，工作目录 %s", projectRef, bot.Name, bot.WorkspacePath), nil
	}
	if template != nil {
		return fmt.Sprintf("已按模板「%s」创建「%s」，工作目录 %s", template.Name, bot.Name, bot.WorkspacePath), nil
	}
	return fmt.Sprintf("已创建「%s」，工作目录 %s", bot.Name, bot.WorkspacePath), nil
}

// UpdateBot Lead 专属更新指定 Bot。
func (b *engineMCPBackend) UpdateBot(_ context.Context, caller mcp.Caller, params mcp.UpdateBotParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if err := b.requireLead(caller.Bot); err != nil {
		return "", err
	}
	bot, err := b.findBotByNameOrID(params.BotName)
	if err != nil {
		return "", err
	}
	if params.NewName != nil && strings.TrimSpace(*params.NewName) != "" {
		bot.Name = strings.TrimSpace(*params.NewName)
	}
	if params.Summary != nil {
		trimmed := strings.TrimSpace(*params.Summary)
		if trimmed == "" {
			bot.Summary = nil
		} else {
			bot.Summary = &trimmed
		}
	}
	if err := b.eng.store.UpsertBot(bot); err != nil {
		return "", err
	}
	if params.Instructions != nil {
		if err := adapter.WriteCustomInstructions(*params.Instructions, bot); err != nil {
			return "", err
		}
	}
	if err := b.eng.prepareWorkspace(bot); err != nil {
		return "", err
	}
	b.notifyStoreChanged()
	return fmt.Sprintf("已更新「%s」", bot.Name), nil
}

// DeleteBot Lead 专属删除指定 Bot（不可删除自己）。
func (b *engineMCPBackend) DeleteBot(_ context.Context, caller mcp.Caller, botName string, purgeData bool) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if err := b.requireLead(caller.Bot); err != nil {
		return "", err
	}
	bot, err := b.findBotByNameOrID(botName)
	if err != nil {
		return "", err
	}
	if bot.ID == caller.Bot.ID {
		return "", mcp.ToolError{Message: "lead 不能删除自己"}
	}
	if err := b.eng.deleteBot(bot, purgeData); err != nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("删除 Bot 失败：%v", err)}
	}
	if purgeData {
		return fmt.Sprintf("已彻底删除「%s」（已一并清理工作目录与专属长期记忆）", bot.Name), nil
	}
	return fmt.Sprintf("已删除「%s」（工作目录与长期记忆保留）", bot.Name), nil
}

func (b *engineMCPBackend) forwardBotSupplement(caller, requester protocol.Bot, origTask protocol.DispatchTask, body string) error {
	now := b.eng.clock().UTC()
	senderID := caller.ID
	dp := body
	var rootTaskID *string
	if origTask.RootTaskID != nil && strings.TrimSpace(*origTask.RootTaskID) != "" {
		r := *origTask.RootTaskID
		rootTaskID = &r
	}
	parentID := origTask.ID
	targetThreadID := ""
	if origTask.FromThreadID != nil {
		targetThreadID = strings.TrimSpace(*origTask.FromThreadID)
	}
	if targetThreadID == "" {
		targetThreadID = requester.ID
	}
	task := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         requester.ID,
		BotName:       requester.Name,
		Prompt:        body,
		DisplayPrompt: &dp,
		SenderBotID:   &senderID,
		RootTaskID:    rootTaskID,
		ParentTaskID:  &parentID,
		ThreadID:      targetThreadID,
		RelayDepth:    origTask.RelayDepth + 1,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusQueued,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if rootTaskID != nil {
		if _, _, err := b.eng.appendBoardEntryRawLocked(*rootTaskID, store.BoardEntry{
			Timestamp:    protocol.NewTimestamp(now),
			Kind:         store.BoardEntryKindReply,
			TaskID:       task.ID,
			ParentTaskID: origTask.ID,
			FromBotID:    caller.ID,
			FromName:     caller.Name,
			TargetBotID:  requester.ID,
			TargetName:   requester.Name,
			Text:         body,
			Depth:        origTask.RelayDepth,
			DedupKey:     "supplement:" + task.ID,
		}); err != nil {
			return err
		}
	}
	if err := b.eng.upsertTaskLocked(task); err != nil {
		return err
	}
	b.eng.doSync(func() {
		b.eng.enqueueOrDeliverTaskLocked(task, requester)
	})
	return nil
}

func (b *engineMCPBackend) storeAvatar(raw string, bot protocol.Bot) (string, error) {
	expanded := expandHomePath(raw)
	if !strings.HasPrefix(expanded, "/") {
		if !isValidEmojiAvatar(raw) {
			return "", mcp.ToolError{Message: "头像需要是一个 emoji，或图片文件的绝对路径"}
		}
		return raw, nil
	}
	ext := strings.ToLower(filepath.Ext(expanded))
	if _, ok := allowedAvatarExts[ext]; !ok {
		return "", mcp.ToolError{Message: "头像图片需要是 png / jpg / heic / webp / gif"}
	}
	info, err := os.Stat(expanded)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > maxAvatarBytes {
		return "", mcp.ToolError{Message: "头像图片不存在或超过 2 MB"}
	}
	if err := os.MkdirAll(b.eng.store.AvatarsDir(), avatarDirPerm); err != nil {
		return "", err
	}
	dst := filepath.Join(b.eng.store.AvatarsDir(), fmt.Sprintf("%s-%d%s", bot.ID, b.eng.clock().Unix(), ext))
	srcFile, err := os.Open(expanded)
	if err != nil {
		return "", err
	}
	defer srcFile.Close()
	dstFile, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, avatarFilePerm)
	if err != nil {
		return "", err
	}
	if _, err := io.Copy(dstFile, srcFile); err != nil {
		_ = dstFile.Close()
		_ = os.Remove(dst)
		return "", err
	}
	if err := dstFile.Close(); err != nil {
		return "", err
	}
	return dst, nil
}

func botStateTitle(state string) string {
	switch state {
	case protocol.BotStateIdle:
		return "空闲"
	case protocol.BotStateWorking:
		return "工作中"
	case protocol.BotStateBlocked:
		return "等待确认"
	case protocol.BotStateRunning:
		return "运行中"
	default:
		return "未启动"
	}
}

func isValidEmojiAvatar(raw string) bool {
	runes := []rune(strings.TrimSpace(raw))
	if len(runes) == 0 || len(runes) > maxEmojiRunes {
		return false
	}
	hasEmoji := false
	for _, r := range runes {
		if isEmojiScalar(r) {
			hasEmoji = true
		} else if r != '‍' && r != '️' && r != '︎' && r != '⃣' && !(r >= 0x1F3FB && r <= 0x1F3FF) {
			return false
		}
	}
	return hasEmoji
}

func isEmojiScalar(r rune) bool {
	switch {
	case r >= 0x1F300 && r <= 0x1FAFF:
		return true
	case r >= 0x2600 && r <= 0x27BF:
		return true
	case r >= 0x2300 && r <= 0x23FF:
		return true
	case r >= 0x1F1E6 && r <= 0x1F1FF:
		return true
	case r == 0x203C || r == 0x2049 || r == 0x2122 || r == 0x2139 ||
		(r >= 0x2194 && r <= 0x21AA) || (r >= 0x25AA && r <= 0x25FE) ||
		r == 0x2B05 || r == 0x2B06 || r == 0x2B07 || r == 0x2B1B || r == 0x2B1C || r == 0x2B50 || r == 0x2B55 ||
		r == 0x3030 || r == 0x303D || r == 0x3297 || r == 0x3299:
		return true
	default:
		return false
	}
}

func expandHomePath(raw string) string {
	if raw == "~" || strings.HasPrefix(raw, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if raw == "~" {
				return home
			}
			return filepath.Join(home, raw[2:])
		}
	}
	return raw
}
