package engine

import (
	"context"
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
		tb = e.buildToolboxLocked(bot, sessionKey)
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
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			return
		}
		// 主会话在 reply 静默窗口内触发任意非 reply 的 MCP 工具调用时，提前恢复显示 loading
		if toolName != "reply" && (strings.TrimSpace(sessionKey) == "" || sessionKey == bot.HerdrSessionName) {
			e.breakPostReplyGraceLocked(botID)
		}
		tb = e.buildToolboxLocked(bot, sessionKey)
	})
	if tb == nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("找不到 Bot：%s", botID)}
	}
	return tb.Call(ctx, toolName, argumentsJSON)
}

func (e *Engine) buildToolboxLocked(caller protocol.Bot, sessionKey string) *mcp.Toolbox {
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
	if e.memoryClient != nil && e.memoryClient.Available() {
		memBackend = &memoryBackendAdapter{client: e.memoryClient}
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
	return mcp.NewToolbox(mcp.ToolboxConfig{
		Caller:                     caller,
		SessionKey:                 sessionKey,
		Agents:                     agentOpts,
		Backend:                    &engineMCPBackend{eng: e},
		GeneratedContents:          e.store.GeneratedContentStore(),
		GeneratedContentBaseURL:    e.currentGeneratedContentBaseURL(),
		OnGeneratedContentsChanged: func() { e.broadcastGeneratedContents() },
		Memory:                     memBackend,
		Providers:                  providers,
	})
}

// engineMCPBackend 实现 mcp.Backend 全部业务方法。
type engineMCPBackend struct {
	eng *Engine
}

func (b *engineMCPBackend) notifyStoreChanged() {
	b.eng.doSync(func() {
		b.eng.reloadLocked(true)
		b.eng.completeRepliedTasksLocked()
	})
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
	for _, bot := range b.eng.store.LoadBots() {
		if bot.ID == caller.ID && bot.IsLead {
			return nil
		}
	}
	return mcp.ToolError{Message: "只有 lead Bot 可以管理其他 Bot"}
}

// Reply 完成任务并回传结论；支持群聊插话追加新发言、单聊带追发覆盖归档前回复与 Bot 协作补充转交。
func (b *engineMCPBackend) Reply(_ context.Context, caller protocol.Bot, taskID, text string) (string, error) {
	var task *protocol.DispatchTask
	for _, tk := range b.eng.store.LoadTasks() {
		if tk.ID == taskID {
			cp := tk
			task = &cp
			break
		}
	}
	if task == nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", taskID)}
	}
	if task.BotID != caller.ID {
		return "", mcp.ToolError{Message: fmt.Sprintf("任务 %s 不属于你", taskID)}
	}
	body := strings.TrimSpace(text)
	var requester *protocol.Bot
	if task.FromBotID != nil {
		for _, cand := range b.eng.store.LoadBots() {
			if cand.ID == *task.FromBotID {
				cp := cand
				requester = &cp
				break
			}
		}
	}
	now := b.eng.clock().UTC()
	nowTS := protocol.NewTimestamp(now)

	if task.Reply != nil && task.GroupID != nil && *task.GroupID != "" && body != "" {
		gid := *task.GroupID
		extra := protocol.DispatchTask{
			ID:          makeTaskID(now),
			BotID:       caller.ID,
			BotName:     caller.Name,
			Prompt:      "",
			GroupID:     &gid,
			CreatedAt:   nowTS,
			CompletedAt: &nowTS,
			Status:      protocol.TaskStatusCompleted,
			Reply:       &protocol.TaskReply{Text: body, CreatedAt: nowTS},
			FollowUps:   []protocol.TaskFollowUp{},
			PostReplies: []protocol.TaskReply{},
			Steps:       []protocol.TaskStep{},
		}
		if err := b.eng.store.UpsertTask(extra); err != nil {
			return "", err
		}
		b.notifyStoreChanged()
		return fmt.Sprintf("已作为新发言发到群聊「%s」。", b.groupName(gid)), nil
	}

	if task.Reply != nil {
		if task.GroupID == nil && task.FromBotID == nil && len(task.FollowUps) > 0 {
			if body == "" {
				return alreadyRepliedMessage, nil
			}
			var allInteractive []string
			for _, sf := range b.eng.store.LoadSurfaces() {
				if sf.Mode == protocol.SurfaceModeInteractive && sf.TaskID != nil && *sf.TaskID == taskID {
					allInteractive = append(allInteractive, sf.ID)
				}
			}
			_, replaced, err := b.eng.mutateTaskCond(taskID, func(tk *protocol.DispatchTask) bool {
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
			if err != nil {
				return "", err
			}
			if !replaced {
				return alreadyRepliedMessage, nil
			}
			b.eng.appendBoardReply(*task, caller, body, fmt.Sprintf("reply-followup:%s:%d", task.ID, now.UnixNano()))
			b.notifyStoreChanged()
			return "补充回复已送达用户。", nil
		}
		if requester == nil || body == "" {
			return alreadyRepliedMessage, nil
		}
		if err := b.forwardBotSupplement(caller, *requester, *task, body); err != nil {
			return "", err
		}
		return fmt.Sprintf("补充已转交给「%s」，原任务已完成。", requester.Name), nil
	}

	if !protocol.IsPendingTaskStatus(task.Status) {
		return "", mcp.ToolError{Message: fmt.Sprintf("任务 %s 已停止", taskID)}
	}
	if body == "" {
		return "", mcp.ToolError{Message: "回复不能为空"}
	}

	// 汇总该任务已创建的 interactive 卡片 ID 附挂到 Reply
	var linkedSurfaces []string
	for _, sf := range b.eng.store.LoadSurfaces() {
		if sf.Mode == protocol.SurfaceModeInteractive && sf.TaskID != nil && *sf.TaskID == taskID {
			linkedSurfaces = append(linkedSurfaces, sf.ID)
		}
	}
	stopped := false
	_, setOK, err := b.eng.mutateTaskCond(taskID, func(tk *protocol.DispatchTask) bool {
		if tk.Reply != nil {
			return false
		}
		if !protocol.IsPendingTaskStatus(tk.Status) {
			stopped = true
			return false
		}
		tk.Reply = &protocol.TaskReply{Text: body, CreatedAt: nowTS, SurfaceIDs: linkedSurfaces}
		return true
	})
	if err != nil {
		return "", err
	}
	if stopped {
		return "", mcp.ToolError{Message: fmt.Sprintf("任务 %s 已停止", taskID)}
	}
	if !setOK {
		return alreadyRepliedMessage, nil
	}
	b.eng.appendBoardReply(*task, caller, body, "reply:"+task.ID)
	b.notifyStoreChanged()

	if task.GroupID != nil && *task.GroupID != "" {
		return fmt.Sprintf("已发到群聊「%s」，所有成员都能看到。不需要再次调用 reply。", b.groupName(*task.GroupID)), nil
	}
	if requester != nil {
		return fmt.Sprintf("已回传给「%s」，任务已完成。之后需要更正或补充时，对同一任务再调用一次 reply。", requester.Name), nil
	}
	if len(task.FollowUps) > 0 {
		return "已送达用户。如还有尚未处理的补充消息，处理完后再调用一次 reply。", nil
	}
	return "已送达用户，任务已完成。不需要再次调用 reply。", nil
}

// Post 发送不结束任务的过程消息（带 task_id）或主动推送（不带 task_id）。
func (b *engineMCPBackend) Post(_ context.Context, caller protocol.Bot, taskID, text, label string) (string, error) {
	body := strings.TrimSpace(text)
	if body == "" {
		return "", mcp.ToolError{Message: "内容不能为空"}
	}
	now := b.eng.clock().UTC()
	if strings.TrimSpace(taskID) == "" {
		proactive := newProactiveTask(caller, body, label, now)
		if err := b.eng.store.UpsertTask(proactive); err != nil {
			return "", err
		}
		b.eng.doSync(func() {
			b.eng.reloadLocked(true)
			b.eng.completeRepliedTasksLocked()
			var labelPtr *string
			if trimmed := strings.TrimSpace(label); trimmed != "" {
				labelPtr = &trimmed
			}
			summary := body
			b.eng.notifyLocked(caller, protocol.BotNotificationKind{
				Kind:    protocol.NotifyKindProactivePost,
				Label:   labelPtr,
				Summary: &summary,
			}, nil)
		})
		return "已发给用户。", nil
	}

	var task *protocol.DispatchTask
	for _, tk := range b.eng.store.LoadTasks() {
		if tk.ID == taskID {
			cp := tk
			task = &cp
			break
		}
	}
	if task == nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", taskID)}
	}
	if task.BotID != caller.ID {
		return "", mcp.ToolError{Message: fmt.Sprintf("任务 %s 不属于你", taskID)}
	}
	if task.GroupID != nil && *task.GroupID != "" {
		return "群聊里不要调用 post，要说的话直接 reply。", nil
	}
	if task.FromBotID != nil && *task.FromBotID != "" {
		return "其他 Bot 的请求不要调用 post，结论直接 reply。", nil
	}

	nowTS := protocol.NewTimestamp(now)
	_, appended, err := b.eng.mutateTaskCond(taskID, func(tk *protocol.DispatchTask) bool {
		canLateFollowUp := tk.GroupID == nil && tk.FromBotID == nil && tk.Reply != nil && len(tk.FollowUps) > 0 &&
			tk.Status != protocol.TaskStatusCancelled && tk.Status != protocol.TaskStatusFailed
		if !canLateFollowUp && (!protocol.IsPendingTaskStatus(tk.Status) || tk.Reply != nil) {
			return false
		}
		tk.PostReplies = append(tk.PostReplies, protocol.TaskReply{Text: body, CreatedAt: nowTS})
		return true
	})
	if err != nil {
		return "", err
	}
	if !appended {
		return "", mcp.ToolError{Message: fmt.Sprintf("任务 %s 已结束（已 reply 或已停止），post 不会再显示", taskID)}
	}
	b.notifyStoreChanged()
	return "已显示给用户。最终 reply 中不要重复已说过的内容。", nil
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

func (b *engineMCPBackend) groupName(groupID string) string {
	for _, g := range b.eng.store.LoadGroups() {
		if g.ID == groupID {
			return g.Name
		}
	}
	return ""
}

func sortTaskRepliesByTime(replies []protocol.TaskReply) {
	for i := 1; i < len(replies); i++ {
		for j := i; j > 0 && replies[j].CreatedAt.Before(replies[j-1].CreatedAt.Time); j-- {
			replies[j], replies[j-1] = replies[j-1], replies[j]
		}
	}
}
