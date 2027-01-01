package engine

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/magpie"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// MCP 回复提示常量。
const (
	// alreadyRepliedMessage 同一任务重复调用 reply 时的标准提示文案。
	alreadyRepliedMessage = "这个任务已经回复过，用户已看到，不需要再次回复。"
	// closedThreadAfterReplyNotice reply 成功关闭派单会话后追加的提示文案。
	closedThreadAfterReplyNotice = "已关闭本会话。"
	// ignoredCloseNoticePrefix 显式 close=true 但不满足关闭条件时的提示前缀。
	ignoredCloseNoticePrefix = "本会话不满足关闭条件，已忽略 close："
	// requesterSupplementHint 回传给发起方后，仅在会话保持开放时追加的更正补充引导。
	requesterSupplementHint = " 之后需要更正或补充时，对同一任务再调用一次 reply。"
)

// ResolveMCPSession 供本机 Streamable HTTP MCP 处理器按 botID 与 sessionKey 动态解析 MCP 服务端规格。
func (e *Engine) ResolveMCPSession(_ context.Context, botID, sessionKey string) *mcp.ServerSpec {
	session := e.handleMCPSession(botID, nil, sessionKey)
	if session == nil {
		return nil
	}
	callerID := session.Caller.ID
	return &mcp.ServerSpec{
		Name:         mcp.ServerName,
		Instructions: session.Instructions,
		ToolsJSON:    session.Tools,
		Call: func(callCtx context.Context, name, argumentsJSON string) (string, error) {
			return e.handleMCPCall(callCtx, callerID, sessionKey, name, argumentsJSON)
		},
	}
}

func (e *Engine) handleMCPSession(botID string, cwds []string, sessionKey string) *protocol.MCPSession {
	var tb *mcp.Toolbox
	e.doSync(func() {
		bot, ok := e.resolveCallerLocked(botID, cwds)
		if !ok {
			return
		}
		thread, _, ok := e.resolveMCPCallerThreadLocked(bot.ID, sessionKey)
		if !ok {
			return
		}
		tb = e.buildToolboxLocked(bot, thread)
	})
	if tb == nil {
		return nil
	}
	return &protocol.MCPSession{
		Caller:       tb.Caller(),
		Instructions: tb.Instructions(),
		Tools:        tb.ListingJSON(),
	}
}

func (e *Engine) handleMCPCall(ctx context.Context, botID, sessionKey, toolName, argumentsJSON string) (string, error) {
	var tb *mcp.Toolbox
	var rejectErr error
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			rejectErr = mcp.ToolError{Message: fmt.Sprintf("找不到 Bot：%s", botID)}
			return
		}
		thread, _, ok := e.resolveMCPCallerThreadLocked(botID, sessionKey)
		if !ok {
			rejectErr = mcp.ToolError{Message: "当前会话已失效或已被新代次替换，已丢弃本次调用"}
			return
		}
		// 主会话在 reply 静默窗口内触发任意非 reply 的 MCP 工具调用时，提前恢复显示 loading
		if toolName != "reply" {
			e.breakPostReplyGraceLocked(thread.ID)
		}
		tb = e.buildToolboxLocked(bot, thread)
	})
	if rejectErr != nil {
		return "", rejectErr
	}
	if tb == nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("找不到 Bot：%s", botID)}
	}
	return tb.Call(ctx, toolName, argumentsJSON)
}

// projectMemoryAccess 实时判定调用方对项目记忆命名空间的读写权限，供 memory.Client 兜底。
func (e *Engine) projectMemoryAccess(caller protocol.Bot, namespace string) (canRead, canWrite bool) {
	if !strings.HasPrefix(namespace, protocol.ProjectMemoryNamespacePrefix) {
		return false, false
	}
	if !e.doSync(func() {
		canRead, canWrite = e.projectMemoryAccessLocked(caller, namespace)
	}) {
		return false, false
	}
	return canRead, canWrite
}

// projectMemoryAccessLocked 判定项目记忆权限：本项目成员与全局 Lead 可读，仅活跃项目可写，不存在的项目一律拒绝。
func (e *Engine) projectMemoryAccessLocked(caller protocol.Bot, namespace string) (canRead, canWrite bool) {
	projectID := strings.TrimPrefix(namespace, protocol.ProjectMemoryNamespacePrefix)
	project, ok := e.findProjectLocked(projectID)
	if !ok {
		return false, false
	}
	bot, ok := e.findBotLocked(caller.ID)
	if !ok {
		return false, false
	}
	if !e.isGlobalLeadLocked(bot.ID) && !isBotProjectMember(project, bot) {
		return false, false
	}
	return true, project.Status == protocol.ProjectStatusActive
}

func (e *Engine) buildToolboxLocked(caller protocol.Bot, thread protocol.Thread) *mcp.Toolbox {
	installedSet := make(map[string]struct{}, len(e.installedAgentIDs))
	for _, id := range e.installedAgentIDs {
		installedSet[id] = struct{}{}
	}
	agentOpts := make([]mcp.AgentOption, 0, len(e.agents))
	for _, ag := range e.agents {
		_, inst := installedSet[ag.ID]
		agentOpts = append(agentOpts, mcp.AgentOption{
			ID:          ag.ID,
			Name:        ag.Name,
			IsInstalled: inst,
		})
	}
	var memBackend mcp.MemoryBackend
	terminalName := ""
	if thread.Run != nil {
		terminalName = thread.Run.TerminalName
	}
	projectID := ""
	projectMemoryNamespace := ""
	projectMemoryWritable := false
	if project, ok := e.projectOfThreadLocked(thread); ok {
		projectID = project.ID
		// 项目记忆命名空间仅对项目成员或全局 Lead 有效；真正读写权限由 memory.Client 命名空间级回调实时兜底
		if caller.IsLead || isBotProjectMember(project, caller) {
			projectMemoryNamespace = project.MemoryNamespace()
		}
		// 活跃项目所有成员可写，归档/归档中项目只读
		projectMemoryWritable = project.Status == protocol.ProjectStatusActive
	}
	if e.memoryClient != nil && e.memoryClient.Available() {
		memBackend = &memoryBackendAdapter{
			client:                  e.memoryClient,
			defaultProjectNamespace: projectMemoryNamespace,
		}
	}
	var providers *mcp.ProviderRegistry
	if e.serverSettings.MagpieEnabled {
		eng := e
		magpieCfg := &mcp.MagpieProviderConfig{
			BaseURL: magpie.GatewayBaseURL(e.serverSettings.MagpieBaseURL),
			APIKey: func() string {
				if eng.secrets == nil {
					return ""
				}
				value, _ := eng.secrets.Value(secrets.MagpieAPIKey)
				return value
			},
		}
		providers = mcp.NewProviderRegistry()
		providers.RegisterGeneration(mcp.NewMagpieGenerationProvider(magpieCfg))
		providers.RegisterSearch(mcp.NewMagpieSearchProvider(magpieCfg))
	}
	// 项目 Lead 标记只用于暴露 project_* 管理与创建项目角色工具（单聊中也能为某项目建角色），
	// 与项目记忆权限无关；项目记忆权限统一由 memory.Client 的命名空间级回调按实时项目状态判定。
	isProjectLead := e.isProjectLeadBotLocked(caller.ID)
	return mcp.NewToolbox(mcp.ToolboxConfig{
		Caller:                 caller,
		ThreadID:               thread.ID,
		TerminalName:           terminalName,
		Generation:             thread.Generation,
		ThreadKind:             thread.Kind,
		ProjectID:              projectID,
		IsProjectLead:          isProjectLead,
		ProjectMemoryNamespace: projectMemoryNamespace,
		ProjectMemoryWritable:  projectMemoryWritable,
		Agents:                 agentOpts,
		Backend:                &engineMCPBackend{eng: e},
		Artifacts:              e.store.ArtifactStore(),
		ArtifactBaseURL:        e.currentArtifactBaseURL(),
		OnArtifactsChanged:     func() { e.broadcastArtifacts() },
		Memory:                 memBackend,
		Providers:              providers,
	})
}

// engineMCPBackend 实现 mcp.Backend 全部业务方法。
type engineMCPBackend struct {
	eng *Engine
}

func (b *engineMCPBackend) notifyStoreChanged() {
	b.eng.doSync(func() {
		b.eng.reloadStateLocked(true, false)
		b.eng.completeRepliedTasksLocked()
	})
}

func (b *engineMCPBackend) notifyTasksChanged() {
	b.eng.doSync(func() {
		b.eng.completeRepliedTasksLocked()
	})
}

func (b *engineMCPBackend) snapshotTaskSteps(taskID string) []protocol.TaskStep {
	var steps []protocol.TaskStep
	b.eng.doSync(func() {
		steps = b.eng.taskStepsLocked(taskID)
	})
	return steps
}

// callerThreadCurrentLocked 校验 MCP 调用方仍是当前开放会话的当前代次终端（Bot、终端名与代次精确匹配）。
func (e *Engine) callerThreadCurrentLocked(caller mcp.Caller) bool {
	if caller.ThreadID == "" || caller.TerminalName == "" {
		return false
	}
	th, _, ok := e.findThreadLocked(caller.ThreadID)
	if !ok || !th.IsOpen() || th.BotID != caller.Bot.ID || th.Generation != caller.Generation {
		return false
	}
	if th.Run == nil || th.Run.Generation != caller.Generation || th.Run.TerminalName != caller.TerminalName {
		return false
	}
	return th.Run.State == protocol.ThreadRunStarting || th.Run.State == protocol.ThreadRunRunning
}

// resolveMCPCallerThreadLocked 解析 MCP 调用会话：显式 sessionKey 必须精确匹配当前 Run；
// 空 sessionKey 仅用于本机 CLI 用户命令，回退到 Bot 主会话。
func (e *Engine) resolveMCPCallerThreadLocked(botID, sessionKey string) (protocol.Thread, int, bool) {
	bot, ok := e.findBotLocked(botID)
	if !ok {
		return protocol.Thread{}, 0, false
	}
	if strings.TrimSpace(sessionKey) != "" {
		th, gen, valid := e.resolveCallerThreadLocked(botID, sessionKey)
		if !valid || e.threadServiceErrLocked(th) != nil {
			return protocol.Thread{}, 0, false
		}
		return th, gen, true
	}
	th, ok := e.defaultThreadForBotLocked(bot.ID)
	if !ok || !th.IsOpen() || e.threadServiceErrLocked(th) != nil {
		return protocol.Thread{}, 0, false
	}
	return th, th.Generation, true
}

// validateCaller 在 MCP 工具写盘前复核调用方会话代次，旧代次或跨 Bot 一律拒绝。
func (b *engineMCPBackend) validateCaller(caller mcp.Caller) error {
	var err error
	if !b.eng.doSync(func() {
		err = b.validateCallerLocked(caller)
	}) {
		return mcp.ToolError{Message: "引擎正在停止"}
	}
	return err
}

func (b *engineMCPBackend) findBotByNameOrID(key string) (protocol.Bot, error) {
	trimmed := strings.TrimSpace(key)
	bots := b.eng.store.LoadBots()
	for _, bot := range bots {
		if bot.Name == trimmed || bot.ID == trimmed {
			return bot, nil
		}
	}
	for _, bot := range bots {
		if strings.EqualFold(bot.Name, trimmed) {
			return bot, nil
		}
	}
	return protocol.Bot{}, mcp.ToolError{Message: fmt.Sprintf("没有名为「%s」的 Bot，先用 bot_list 查看", trimmed)}
}

func (b *engineMCPBackend) requireLead(caller protocol.Bot) error {
	lead := false
	if !b.eng.doSync(func() {
		lead = b.eng.isGlobalLeadLocked(caller.ID)
	}) {
		return mcp.ToolError{Message: "引擎正在停止"}
	}
	if !lead {
		return mcp.ToolError{Message: "只有 lead Bot 可以管理其他 Bot"}
	}
	return nil
}

// validateTaskAttemptTx 校验任务当前执行轮次有效：排队/重试等待回执的任务与旧代次终端回调一律拒绝。
func (e *Engine) validateTaskAttemptTx(s *txSession, task protocol.DispatchTask, caller mcp.Caller) error {
	if task.Status == protocol.TaskStatusQueued {
		return mcp.ToolError{Message: fmt.Sprintf("任务 %s 尚未开始执行或正在等待重试", task.ID)}
	}
	attemptGen, err := s.TaskAttemptGeneration(task.ID)
	if err != nil {
		return err
	}
	if attemptGen > 0 && caller.Generation != 0 && caller.Generation != attemptGen {
		return mcp.ToolError{Message: fmt.Sprintf("任务 %s 属于旧的执行轮次，本次调用已丢弃", task.ID)}
	}
	return nil
}

// taskBelongsToCaller 校验任务归属调用方 Bot 及当前会话，旧会话/跨会话回调全部拒绝。
func taskBelongsToCaller(task protocol.DispatchTask, caller mcp.Caller) error {
	if task.BotID != caller.Bot.ID {
		return mcp.ToolError{Message: fmt.Sprintf("任务 %s 不属于你", task.ID)}
	}
	if caller.ThreadID != "" && task.ThreadID != "" && task.ThreadID != caller.ThreadID {
		return mcp.ToolError{Message: fmt.Sprintf("任务 %s 不属于当前会话，已丢弃", task.ID)}
	}
	return nil
}

// Reply 完成任务并回传结论；任务完成、看板事件、board_deliveries 与 queued 回传任务在同一事务落地。
// closeThread 为三态：nil 默认在满足四条件时关闭派单会话，&true 显式关闭（不满足时提示忽略），&false 保持开放。
func (b *engineMCPBackend) Reply(_ context.Context, caller mcp.Caller, taskID, text, title string, closeThread *bool) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	body := strings.TrimSpace(text)
	now := b.eng.clock().UTC()
	nowTS := protocol.NewTimestamp(now)

	var (
		replyResult        string
		replyErr           error
		completedTask      protocol.DispatchTask
		supplementUser     bool
		didComplete        bool
		repliedToRequester bool
	)
	if !b.eng.doSync(func() {
		replyErr = b.eng.commitLocked(func(s *txSession) error {
			if err := b.validateCallerLocked(caller); err != nil {
				return err
			}
			rec, found, getErr := s.GetTask(taskID)
			if getErr != nil {
				return getErr
			}
			if !found {
				return mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", taskID)}
			}
			task := rec.Task
			if err := taskBelongsToCaller(task, caller); err != nil {
				return err
			}
			if task.Status == protocol.TaskStatusCancelled {
				return mcp.ToolError{Message: fmt.Sprintf("任务已停止：%s", taskID)}
			}
			if err := b.eng.validateTaskAttemptTx(s, task, caller); err != nil {
				return err
			}
			var requester *protocol.Bot
			if task.FromBotID != nil {
				if cand, ok := b.eng.findBotLocked(strings.TrimSpace(*task.FromBotID)); ok {
					cp := cand
					requester = &cp
				}
			}
			if task.Reply != nil {
				if task.FromBotID == nil && len(task.FollowUps) > 0 {
					if body == "" {
						replyResult = alreadyRepliedMessage
						return nil
					}
					surfaces, surfErr := s.LoadSurfaces()
					if surfErr != nil {
						return surfErr
					}
					var allInteractive []string
					for _, sf := range surfaces {
						if sf.Mode == protocol.SurfaceModeInteractive && sf.TaskID != nil && *sf.TaskID == taskID {
							allInteractive = append(allInteractive, sf.ID)
						}
					}
					updated, replaced, repErr := b.eng.mutateTaskCondTx(s, taskID, func(tk *protocol.DispatchTask) bool {
						if tk.Reply == nil || tk.Status == protocol.TaskStatusCancelled || tk.Status == protocol.TaskStatusFailed {
							return false
						}
						tk.PostReplies = append(tk.PostReplies, *tk.Reply)
						sortTaskRepliesByTime(tk.PostReplies)
						usedSurfaces := make(map[string]struct{})
						for _, pr := range tk.PostReplies {
							for _, sid := range pr.SurfaceIDs {
								usedSurfaces[sid] = struct{}{}
							}
						}
						var newSurfaces []string
						for _, sid := range allInteractive {
							if _, used := usedSurfaces[sid]; !used {
								newSurfaces = append(newSurfaces, sid)
							}
						}
						tk.Reply = &protocol.TaskReply{Text: body, CreatedAt: nowTS, SurfaceIDs: newSurfaces}
						return true
					})
					if repErr != nil {
						return repErr
					}
					if !replaced {
						replyResult = alreadyRepliedMessage
						return nil
					}
					if _, _, appendErr := b.eng.appendBoardReplyTx(s, updated, caller.Bot, body, fmt.Sprintf("reply-followup:%s:%d", taskID, now.UnixNano())); appendErr != nil {
						return appendErr
					}
					replyResult = "补充回复已送达用户。"
					supplementUser = true
					return nil
				}
				if requester == nil || body == "" {
					replyResult = alreadyRepliedMessage
					return nil
				}
				if suppErr := b.eng.forwardBotSupplementTx(s, caller.Bot, *requester, task, body, now); suppErr != nil {
					return suppErr
				}
				replyResult = fmt.Sprintf("补充已转交给「%s」，原任务已完成。", requester.Name)
				return nil
			}
			if !protocol.IsPendingTaskStatus(task.Status) {
				return mcp.ToolError{Message: fmt.Sprintf("任务已停止：%s", taskID)}
			}
			if body == "" {
				return mcp.ToolError{Message: "回复不能为空"}
			}
			surfaces, surfErr := s.LoadSurfaces()
			if surfErr != nil {
				return surfErr
			}
			var linkedSurfaces []string
			for _, sf := range surfaces {
				if sf.Mode == protocol.SurfaceModeInteractive && sf.TaskID != nil && *sf.TaskID == taskID {
					linkedSurfaces = append(linkedSurfaces, sf.ID)
				}
			}
			stopped := false
			already := false
			memSteps := b.eng.taskStepsLocked(taskID)
			_, setOK, setErr := b.eng.mutateTaskCondTx(s, taskID, func(tk *protocol.DispatchTask) bool {
				if tk.Reply != nil {
					already = true
					return false
				}
				if !protocol.IsPendingTaskStatus(tk.Status) {
					stopped = true
					return false
				}
				if len(memSteps) > 0 {
					tk.Steps = append([]protocol.TaskStep(nil), memSteps...)
				}
				tk.Reply = &protocol.TaskReply{Text: body, CreatedAt: nowTS, SurfaceIDs: linkedSurfaces}
				return true
			})
			if setErr != nil {
				return setErr
			}
			if stopped {
				return mcp.ToolError{Message: fmt.Sprintf("任务已停止：%s", taskID)}
			}
			if already || !setOK {
				replyResult = alreadyRepliedMessage
				return nil
			}
			updated, ok, routeNotice, completeErr := b.eng.completeTaskInTx(s, taskID, 0)
			if completeErr != nil {
				return completeErr
			}
			if !ok {
				replyResult = alreadyRepliedMessage
				return nil
			}
			completedTask = updated
			didComplete = true
			if routeNotice != "" {
				replyResult = routeNotice
			} else if requester != nil {
				replyResult = fmt.Sprintf("已回传给「%s」，任务已完成。", requester.Name)
				repliedToRequester = true
			} else if len(task.FollowUps) > 0 {
				replyResult = "已送达用户。如还有尚未处理的补充消息，处理完后再调用一次 reply。"
			} else {
				replyResult = "已送达用户，任务已完成。不需要再次调用 reply。"
			}
			return nil
		})
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if replyErr != nil {
		if errors.Is(replyErr, ErrRouteUnavailable) {
			return "", fmt.Errorf("%w：原任务保持运行可重试：%v", ErrRouteUnavailable, replyErr)
		}
		return "", replyErr
	}
	if didComplete {
		b.notifyTasksChanged()
		titleThreadID := completedTask.ThreadID
		if strings.TrimSpace(titleThreadID) == "" {
			titleThreadID = caller.ThreadID
		}
		if strings.TrimSpace(title) != "" {
			b.eng.upgradeAutoThreadTitle(titleThreadID, title, autoTitleReplyMaxRunes)
		} else {
			b.eng.tryUpgradeTitleFromClaudeSession(titleThreadID)
		}
		closed := false
		notice := ""
		if closeThread == nil || *closeThread {
			explicit := closeThread != nil && *closeThread
			var closeErr error
			notice, closed, closeErr = b.eng.closeDispatchThreadAfterReply(caller, completedTask, explicit)
			if closeErr != nil {
				return "", closeErr
			}
		}
		if repliedToRequester && !closed {
			replyResult += requesterSupplementHint
		}
		if notice != "" {
			replyResult += "\n" + notice
		}
	} else if supplementUser {
		b.notifyTasksChanged()
	}
	return replyResult, nil
}

// ignoredCloseResult 构造关闭条件不满足时的返回值：显式 close=true 才返回忽略提示，默认关闭静默返回空文案。
func ignoredCloseResult(explicit bool, reason string) (string, bool, error) {
	if !explicit {
		return "", false, nil
	}
	return ignoredCloseNoticePrefix + reason, false, nil
}

// closeDispatchThreadAfterReply 在 reply 已落盘后按 ADR §5.2 条件校验并关闭派单会话：
// 不取消任务、不停止终端，仅置 Status=closed 并广播 threads.removedIds；explicit 透传决定不满足时是否提示忽略。
func (e *Engine) closeDispatchThreadAfterReply(caller mcp.Caller, task protocol.DispatchTask, explicit bool) (string, bool, error) {
	var (
		notice   string
		closed   bool
		closeErr error
	)
	if !e.doSync(func() {
		notice, closed, closeErr = e.closeDispatchThreadAfterReplyWithErrLocked(caller, task, explicit)
	}) {
		return ignoredCloseResult(explicit, "引擎正在停止")
	}
	return notice, closed, closeErr
}

func (e *Engine) closeDispatchThreadAfterReplyLocked(caller mcp.Caller, task protocol.DispatchTask) string {
	msg, _, _ := e.closeDispatchThreadAfterReplyWithErrLocked(caller, task, true)
	return msg
}

func (e *Engine) closeDispatchThreadAfterReplyWithErrLocked(caller mcp.Caller, task protocol.DispatchTask, explicit bool) (string, bool, error) {
	ignore := func(reason string) (string, bool, error) {
		return ignoredCloseResult(explicit, reason)
	}
	if task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" {
		return ignore("用户发起的任务不能被 Bot 关闭")
	}
	threadID := strings.TrimSpace(task.ThreadID)
	if threadID == "" {
		threadID = caller.Bot.ID
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return ignore("会话不存在")
	}
	if th.Kind != protocol.ThreadKindDispatch {
		return ignore("只有派单会话可以由 Bot 关闭")
	}
	if th.BotID != caller.Bot.ID {
		return ignore("只能关闭自己的派单会话")
	}
	if !th.IsOpen() {
		return ignore("会话不是开放状态")
	}
	if !e.projectThreadActiveLocked(th) {
		return ignore("会话所属项目已归档或正在归档")
	}
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && tk.ID != task.ID && protocol.IsPendingTaskStatus(tk.Status) {
			return ignore("会话上还有其他未完成任务")
		}
	}
	if e.threadHasLiveSubagentLocked(threadID) {
		return ignore("会话上还有运行中的子代理")
	}
	if _, _, err := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		if !cur.IsOpen() {
			return false
		}
		cur.Status = protocol.ThreadStatusClosed
		return true
	}); err != nil {
		return "", false, fmt.Errorf("关闭会话失败：%w", err)
	}
	return closedThreadAfterReplyNotice, true, nil
}

// Post 发送不结束任务的过程消息（带 task_id）或主动推送（不带 task_id）。
func (b *engineMCPBackend) Post(_ context.Context, caller mcp.Caller, taskID, text, label string) (string, error) {
	body := strings.TrimSpace(text)
	if body == "" {
		return "", mcp.ToolError{Message: "内容不能为空"}
	}
	now := b.eng.clock().UTC()
	if strings.TrimSpace(taskID) == "" {
		var postErr error
		if !b.eng.doSync(func() {
			if postErr = b.validateCallerLocked(caller); postErr != nil {
				return
			}
			threadID := b.eng.proactiveDeliveryThreadIDLocked(caller)
			proactive := newProactiveTask(caller.Bot, threadID, body, label, now)
			if err := b.eng.upsertTaskLocked(proactive); err != nil {
				postErr = err
				return
			}
			b.eng.completeRepliedTasksLocked()
			var labelPtr *string
			if trimmed := strings.TrimSpace(label); trimmed != "" {
				labelPtr = &trimmed
			}
			summary := body
			var convID *string
			if threadID != caller.Bot.ID {
				cid := threadID
				convID = &cid
			}
			b.eng.notifyLocked(caller.Bot, protocol.BotNotificationKind{
				Kind:    protocol.NotifyKindProactivePost,
				Label:   labelPtr,
				Summary: &summary,
			}, convID)
		}) {
			return "", mcp.ToolError{Message: "引擎正在停止"}
		}
		if postErr != nil {
			return "", postErr
		}
		return "已发给用户。", nil
	}
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}

	nowTS := protocol.NewTimestamp(now)
	var postErr error
	result := ""
	appended := false
	if !b.eng.doSync(func() {
		postErr = b.eng.commitLocked(func(s *txSession) error {
			if err := b.validateCallerLocked(caller); err != nil {
				return err
			}
			rec, found, err := s.GetTask(taskID)
			if err != nil {
				return err
			}
			if !found {
				return mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", taskID)}
			}
			tk := rec.Task
			if err := taskBelongsToCaller(tk, caller); err != nil {
				return err
			}
			if tk.FromBotID != nil && *tk.FromBotID != "" {
				result = "其他 Bot 的请求不要调用 post，结论直接 reply。"
				return nil
			}
			if err := b.eng.validateTaskAttemptTx(s, tk, caller); err != nil {
				return err
			}
			_, inserted, err := b.eng.mutateTaskCondTx(s, taskID, func(t *protocol.DispatchTask) bool {
				canLateFollowUp := t.FromBotID == nil && t.Reply != nil && len(t.FollowUps) > 0 &&
					t.Status != protocol.TaskStatusCancelled && t.Status != protocol.TaskStatusFailed
				if !canLateFollowUp && (!protocol.IsPendingTaskStatus(t.Status) || t.Reply != nil) {
					return false
				}
				t.PostReplies = append(t.PostReplies, protocol.TaskReply{Text: body, CreatedAt: nowTS})
				return true
			})
			if err != nil {
				return err
			}
			if !inserted {
				return mcp.ToolError{Message: fmt.Sprintf("任务 %s 已结束（已 reply 或已停止），post 不会再显示", taskID)}
			}
			result = "已显示给用户。最终 reply 中不要重复已说过的内容。"
			appended = true
			return nil
		})
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if postErr != nil {
		return "", postErr
	}
	if appended {
		b.notifyTasksChanged()
	}
	return result, nil
}

// deliveryTargetErrLocked 校验投递目标会话（空表示主会话），返回 nil 表示可投递。
func (e *Engine) deliveryTargetErrLocked(botID, target string) error {
	target = strings.TrimSpace(target)
	if target == "" {
		return nil
	}
	th, _, ok := e.findThreadLocked(target)
	switch {
	case !ok:
		return mcp.ToolError{Message: fmt.Sprintf("投递目标会话「%s」不存在", target)}
	case th.BotID != botID:
		return mcp.ToolError{Message: fmt.Sprintf("投递目标会话「%s」不属于当前 Bot", target)}
	case !th.IsOpen():
		return mcp.ToolError{Message: fmt.Sprintf("投递目标会话「%s」已关闭", target)}
	case th.IsSystemBackground():
		return mcp.ToolError{Message: fmt.Sprintf("投递目标会话「%s」是系统后台会话，不能作为投递目标", target)}
	case th.Kind == protocol.ThreadKindSchedule:
		return mcp.ToolError{Message: fmt.Sprintf("投递目标会话「%s」是定时任务会话，不能作为投递目标", target)}
	case !e.projectThreadActiveLocked(th):
		return mcp.ToolError{Message: fmt.Sprintf("投递目标会话「%s」所属项目已归档", target)}
	}
	return nil
}

// proactiveDeliveryThreadIDLocked 解析主动 post 的唯一投递目标：项目定时会话落回自身会话，其余定时任务优先用有效的 deliveryThreadId，系统后台会话回退主会话。
func (e *Engine) proactiveDeliveryThreadIDLocked(caller mcp.Caller) string {
	if caller.ThreadID == "" {
		return caller.Bot.ID
	}
	th, _, ok := e.findThreadLocked(caller.ThreadID)
	if ok && th.Kind == protocol.ThreadKindSchedule && ptrValue(th.ProjectID) != "" && th.IsOpen() && e.projectThreadActiveLocked(th) {
		return caller.ThreadID
	}
	if e.deliveryTargetErrLocked(caller.Bot.ID, caller.ThreadID) == nil {
		return caller.ThreadID
	}
	if !ok {
		return caller.ThreadID
	}
	if th.Kind != protocol.ThreadKindSchedule {
		return caller.Bot.ID
	}
	sid := ptrValue(th.ScheduleID)
	if sid == "" {
		return caller.Bot.ID
	}
	for _, sc := range e.schedules {
		if sc.ID != sid {
			continue
		}
		if target := strings.TrimSpace(sc.DeliveryThreadID); target != "" && e.deliveryTargetErrLocked(caller.Bot.ID, target) == nil {
			return target
		}
		break
	}
	return caller.Bot.ID
}

// InvokeMac 将 Apple / macOS 系统工具调用转发给在线 Mac App。
func (b *engineMCPBackend) InvokeMac(ctx context.Context, req protocol.SystemActionRequest) (string, error) {
	resp, err := b.eng.invokeMac(ctx, req)
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	if !resp.OK {
		return "", mcp.ToolError{Message: resp.Output}
	}
	return resp.Output, nil
}

func sortTaskRepliesByTime(replies []protocol.TaskReply) {
	for i := 1; i < len(replies); i++ {
		for j := i; j > 0 && replies[j].CreatedAt.Before(replies[j-1].CreatedAt.Time); j-- {
			replies[j], replies[j-1] = replies[j-1], replies[j]
		}
	}
}
