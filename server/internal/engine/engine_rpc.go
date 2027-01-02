package engine

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// 增量补发队列保护常量。
const (
	// resumeControlFrameCount 一次 resume 补发除事件本身外额外追加的控制帧数（rexInstalled 事件 + ok 应答）。
	resumeControlFrameCount = 2
	// resumeQueueSafetyDivisor 批量补发最多占用出站队列剩余容量的 1/N，避免撑爆 sendCh 触发慢客户端断连死循环。
	resumeQueueSafetyDivisor = 2
)

func replyPtr(r protocol.EngineReply) *protocol.EngineReply { return &r }

func invalidParamsReply(method string, err error) *protocol.EngineReply {
	return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, fmt.Sprintf("%s 参数不合法：%v", method, err)))
}

// HandleRequest 分发 Protocol v10 全部 RPC 方法与未知方法。
func (e *Engine) HandleRequest(conn *transport.Conn, frame protocol.ClientFrame) (*protocol.EngineReply, transport.StopReason) {
	switch frame.Method {
	case protocol.MethodSnapshot:
		e.doSync(func() {
			e.refreshRexInstalledLocked(true)
			snap := e.buildSnapshotLocked()
			cursor := e.eventLog.Cursor()
			// 先同步入队 snapshot 应答，再加入订阅者，保证不错过也不倒序
			conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.SnapshotReply(snap, cursor)))
			e.subscribers[conn.ID()] = conn
		})
		return nil, transport.StopReasonNone

	case protocol.MethodResume:
		var params protocol.ResumeParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		e.doSync(func() {
			e.refreshRexInstalledLocked(true)
			missed, ok := e.eventLog.EventsAfter(protocol.EventCursor{Epoch: params.Epoch, Seq: params.Seq})
			maxBatch := conn.AvailableSendCapacity() / resumeQueueSafetyDivisor
			if !ok || len(missed)+resumeControlFrameCount > maxBatch {
				conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.ErrorReply(protocol.ErrCodeCursorExpired, "事件位置已过期")))
				return
			}
			for _, raw := range missed {
				conn.SendRaw(raw)
			}
			seq := e.eventLog.Cursor().Seq
			if ev, err := protocol.NewEngineEvent(protocol.EventRexInstalled, protocol.RexInstalledEventData{IsRexInstalled: e.isRexInstalled}); err == nil {
				conn.SendFrame(protocol.NewEventFrame(ev, &seq))
			}
			conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.OKReply()))
			e.subscribers[conn.ID()] = conn
		})
		return nil, transport.StopReasonNone

	case protocol.MethodTaskHistory:
		var params protocol.TaskHistoryParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "taskHistory 缺少有效 threadId")), transport.StopReasonNone
		}
		limit := params.Limit
		if limit < 1 {
			limit = 1
		}
		maxLimit := protocol.HistoryPageSize * protocol.MaxHistoryPageMultiplier
		if limit > maxLimit {
			limit = maxLimit
		}
		page := e.store.LoadTaskHistory(params.ThreadID, params.BeforeTaskID, limit)
		return replyPtr(protocol.TaskHistoryReply(page)), transport.StopReasonNone

	case protocol.MethodSearchMessages:
		var params protocol.SearchMessagesParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		return replyPtr(e.handleSearchMessages(params)), transport.StopReasonNone

	case protocol.MethodReadFile:
		var params protocol.ReadFileParams
		if err := frame.DecodeParams(&params); err != nil || params.Path == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "readFile 缺少有效 path")), transport.StopReasonNone
		}
		return replyPtr(e.handleReadFile(params)), transport.StopReasonNone

	case protocol.MethodUploadFile:
		var params protocol.UploadFileParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		return replyPtr(e.handleUploadFile(params)), transport.StopReasonNone

	case protocol.MethodReload:
		e.doSync(func() {
			e.reloadLocked(true)
			e.completeRepliedTasksLocked()
			liveThreads := make(map[string]struct{}, len(e.threads))
			for _, th := range e.threads {
				liveThreads[th.ID] = struct{}{}
			}
			pruned := false
			for threadID := range e.threadActivities {
				if _, ok := liveThreads[threadID]; !ok && e.clearThreadProgressLocked(threadID) {
					pruned = true
				}
			}
			for threadID := range e.threadProgress {
				if _, ok := liveThreads[threadID]; !ok && e.clearThreadProgressLocked(threadID) {
					pruned = true
				}
			}
			if pruned {
				e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
			}
			if storedCursors, exists := e.store.LoadReadCursors(); exists && !equalTimeMaps(e.readCursors, storedCursors) {
				e.readCursors = storedCursors
				e.broadcastReadCursorsLocked()
			}
		})
		e.syncCurrentIMChannels()
		e.applyTailnetSetting()
		e.spawn(func(ctx context.Context) {
			e.refreshBotStates(ctx, "")
		})
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodMarkRead:
		var params protocol.MarkReadParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" || params.At.IsZero() {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "markRead 缺少 threadId 或有效 at 时间")), transport.StopReasonNone
		}
		e.doSync(func() {
			e.markReadLocked(params.ThreadID, params.At.Time.UTC())
		})
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodMarkUnread:
		var params protocol.MarkUnreadParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "markUnread 缺少有效 threadId")), transport.StopReasonNone
		}
		e.doSync(func() {
			e.markUnreadLocked(params.ThreadID)
		})
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodSetConversationPinned:
		var params protocol.SetConversationPinnedParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "setConversationPinned 缺少有效 threadId")), transport.StopReasonNone
		}
		found := false
		e.doSync(func() {
			found = e.setConversationPinnedLocked(params.ThreadID, params.Pinned)
		})
		if !found {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeNotFound, "会话不存在")), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodStopServer:
		return replyPtr(protocol.OKReply()), transport.StopReasonStopServer

	case protocol.MethodShutdown:
		return replyPtr(protocol.OKReply()), transport.StopReasonShutdown

	// --- M2：Bot / Agent / Settings 管理 ---

	case protocol.MethodUpdateServerSettings:
		var params updateServerSettingsParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		e.doSync(func() {
			e.updateServerSettingsLocked(params.Settings)
		})
		e.applyTailnetSetting()
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodCreateLead:
		var params agentOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Agent.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "createLead 缺少有效 agent")), transport.StopReasonNone
		}
		bot, err := e.createLead(params.Agent)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindBot, Bot: &bot}), transport.StopReasonNone

	case protocol.MethodCreateBot:
		var params agentOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Agent.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "createBot 缺少有效 agent")), transport.StopReasonNone
		}
		bot, err := e.createBotForUI(params.Agent)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindBot, Bot: &bot}), transport.StopReasonNone

	case protocol.MethodMakeLead:
		var params botOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "makeLead 缺少有效 bot")), transport.StopReasonNone
		}
		e.makeLead(params.Bot)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodUpdateBot:
		var params botOnlyParams
		if err := frame.DecodeParams(&params); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, fmt.Sprintf("updateBot 参数不合法：%v", err))), transport.StopReasonNone
		}
		if params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "updateBot 缺少有效 bot")), transport.StopReasonNone
		}
		e.updateBot(params.Bot)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodDeleteBot:
		var params deleteBotParams
		if err := frame.DecodeParams(&params); err != nil || params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "deleteBot 缺少有效 bot")), transport.StopReasonNone
		}
		if err := e.deleteBot(params.Bot, params.PurgeData); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodResetBotContext:
		var params botOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "resetBotContext 缺少有效 bot")), transport.StopReasonNone
		}
		if err := e.resetBotContext(params.Bot); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodSwitchBotAgent:
		var params switchBotAgentParams
		if err := frame.DecodeParams(&params); err != nil || params.Bot.ID == "" || params.Agent.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "switchBotAgent 缺少有效 bot 或 agent")), transport.StopReasonNone
		}
		if err := e.switchBotAgent(params.Bot, params.Agent); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodUpdateAgent:
		var params agentOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Agent.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "updateAgent 缺少有效 agent")), transport.StopReasonNone
		}
		e.doSync(func() {
			e.updateAgentLocked(params.Agent)
		})
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodRemoveAgent:
		var params agentOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Agent.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "removeAgent 缺少有效 agent")), transport.StopReasonNone
		}
		e.doSync(func() {
			e.removeAgentLocked(params.Agent)
		})
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodRefreshBotStates:
		e.refreshBotStates(e.ctx, "")
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodRefreshBotUsage:
		var params refreshBotUsageParams
		if err := frame.DecodeParams(&params); err != nil || params.BotID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "refreshBotUsage 缺少有效 botId")), transport.StopReasonNone
		}
		e.refreshBotUsage(e.ctx, params.BotID)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodStopSubagent:
		var params nameOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Name == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "stopSubagent 缺少有效 name")), transport.StopReasonNone
		}
		if err := e.stopSubagent(e.ctx, params.Name); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, fmt.Sprintf("停止子代理失败：%v", err))), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodOpenInRex:
		var params openInRexParams
		if err := frame.DecodeParams(&params); err != nil || params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "openInRex 缺少有效 bot")), transport.StopReasonNone
		}
		threadID := ""
		if params.ThreadID != nil {
			threadID = *params.ThreadID
		}
		subagent := ""
		if params.SubagentName != nil {
			subagent = *params.SubagentName
		}
		if err := e.openInRex(e.ctx, params.Bot, threadID, subagent); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	// --- M2：单聊全生命周期、卡片与钩子 ---

	case protocol.MethodDispatchUserMessage:
		var params dispatchUserMessageParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "dispatchUserMessage 缺少有效 threadId")), transport.StopReasonNone
		}
		sendNow := params.SendNow != nil && *params.SendNow
		var targetBot protocol.Bot
		var found bool
		e.doSync(func() {
			if th, _, ok := e.findThreadLocked(params.ThreadID); ok {
				targetBot, found = e.findBotLocked(th.BotID)
			}
		})
		if !found {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeNotFound, "会话不存在")), transport.StopReasonNone
		}
		if err := e.dispatchUserMessage(params.ThreadID, targetBot, params.Prompt, params.DisplayPrompt, params.Segments, params.Attachments, sendNow); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodRetryTask:
		var params taskOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Task.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "retryTask 缺少有效 task")), transport.StopReasonNone
		}
		e.retryTask(params.Task)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodCancelTask:
		var params taskOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Task.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "cancelTask 缺少有效 task")), transport.StopReasonNone
		}
		if err := e.cancelTask(params.Task); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodStopConversation:
		var params threadIDOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "stopConversation 缺少有效 threadId")), transport.StopReasonNone
		}
		e.stopConversation(params.ThreadID)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodAnswerBlocked:
		var params answerBlockedParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "answerBlocked 缺少有效 threadId")), transport.StopReasonNone
		}
		e.answerBlocked(params.ThreadID, params.Text)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodRespondToPermission:
		var params respondToPermissionParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "respondToPermission 缺少有效 threadId")), transport.StopReasonNone
		}
		e.respondToPermission(params.ThreadID, params.Allow)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodSubmitSurfaceAction:
		var params submitSurfaceActionParams
		if err := frame.DecodeParams(&params); err != nil || params.Surface.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "submitSurfaceAction 缺少有效 surface")), transport.StopReasonNone
		}
		e.submitSurfaceAction(params.Surface, params.ActionName, params.Context, params.Data)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodDismissSurface:
		var params surfaceOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Surface.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "dismissSurface 缺少有效 surface")), transport.StopReasonNone
		}
		e.dismissSurface(params.Surface)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodHook:
		var params hookPayloadParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		sk := ""
		if params.SessionKey != nil {
			sk = *params.SessionKey
		}
		e.handleHook(params.BotID, sk, params.Payload)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodStatusLine:
		var params hookPayloadParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		sk := ""
		if params.SessionKey != nil {
			sk = *params.SessionKey
		}
		e.handleStatusLine(params.BotID, sk, params.Payload)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodMacResult:
		// 正常路径已在 transport.Server 同步交付，此处兜底返回 ok
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	// --- M2：MCP 接入 ---

	case protocol.MethodMCPSession:
		var params mcpSessionParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		botID := ""
		if params.BotID != nil {
			botID = *params.BotID
		}
		sk := ""
		if params.SessionKey != nil {
			sk = *params.SessionKey
		}
		session := e.handleMCPSession(botID, params.CWDs, sk)
		return replyPtr(protocol.MCPSessionReply(session)), transport.StopReasonNone

	case protocol.MethodMCPCall:
		var params mcpCallParams
		if err := frame.DecodeParams(&params); err != nil || params.BotID == "" || params.Tool == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "mcpCall 缺少有效 botId 或 tool")), transport.StopReasonNone
		}
		sk := ""
		if params.SessionKey != nil {
			sk = *params.SessionKey
		}
		callCtx, cancelCall := context.WithCancel(e.ctx)
		if conn != nil {
			connCtx := conn.Context()
			stopWatch := context.AfterFunc(connCtx, cancelCall)
			defer stopWatch()
		}
		defer cancelCall()
		text, err := e.handleMCPCall(callCtx, params.BotID, sk, params.Tool, params.Arguments)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.TextReply(text)), transport.StopReasonNone

	// --- M2：会话管理 ---

	case protocol.MethodCreateThread:
		var params createThreadParams
		if err := frame.DecodeParams(&params); err != nil || params.BotID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "createThread 缺少有效 botId")), transport.StopReasonNone
		}
		thread, err := e.createThread(params.BotID, params.Title, params.TargetDir, params.ProjectID)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindThread, Thread: &thread}), transport.StopReasonNone

	case protocol.MethodCloseThread:
		var params threadIDOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "closeThread 缺少有效 threadId")), transport.StopReasonNone
		}
		thread, err := e.closeThread(params.ThreadID)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindThread, Thread: &thread}), transport.StopReasonNone

	case protocol.MethodRenameThread:
		var params renameThreadParams
		if err := frame.DecodeParams(&params); err != nil || params.ThreadID == "" || strings.TrimSpace(params.Title) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "renameThread 缺少有效 threadId 或 title")), transport.StopReasonNone
		}
		thread, err := e.renameThread(params.ThreadID, params.Title)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindThread, Thread: &thread}), transport.StopReasonNone

	case protocol.MethodReopenThread:
		var params threadIDOnlyParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ThreadID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "reopenThread 缺少有效 threadId")), transport.StopReasonNone
		}
		thread, err := e.reopenThread(params.ThreadID)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindThread, Thread: &thread}), transport.StopReasonNone

	case protocol.MethodListClosedThreads:
		var params listClosedThreadsParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ProjectID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "listClosedThreads 缺少有效 projectId")), transport.StopReasonNone
		}
		result, err := e.listClosedThreads(params.ProjectID, params.Cursor, params.Limit)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.ClosedThreadsReply(result)), transport.StopReasonNone

	// --- M2：定时任务管理 ---

	case protocol.MethodRunScheduleNow:
		var params scheduleOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Schedule.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "runScheduleNow 缺少有效 schedule")), transport.StopReasonNone
		}
		if err := e.runScheduleNow(params.Schedule); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodToggleScheduleEnabled:
		var params scheduleOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Schedule.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "toggleScheduleEnabled 缺少有效 schedule")), transport.StopReasonNone
		}
		if err := e.toggleScheduleEnabled(params.Schedule); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodDeleteSchedule:
		var params scheduleOnlyParams
		if err := frame.DecodeParams(&params); err != nil || params.Schedule.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "deleteSchedule 缺少有效 schedule")), transport.StopReasonNone
		}
		e.deleteSchedule(params.Schedule)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	// --- M3：IM 渠道、语音识别、密钥管理与内嵌 Tailscale ---

	case protocol.MethodUpdateIMChannel:
		var params updateIMChannelParams
		if err := frame.DecodeParams(&params); err != nil || params.Config.ID == "" || params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "updateIMChannel 缺少有效 config 或 bot")), transport.StopReasonNone
		}
		e.updateIMChannel(params.Config, params.Bot)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodRemoveIMChannel:
		var params removeIMChannelParams
		if err := frame.DecodeParams(&params); err != nil || params.ID == "" || params.Bot.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "removeIMChannel 缺少有效 id 或 bot")), transport.StopReasonNone
		}
		e.removeIMChannel(params.ID, params.Bot)
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodTestIMConnection:
		var params testIMConnectionParams
		if err := frame.DecodeParams(&params); err != nil || params.Config.Kind == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "testIMConnection 缺少有效 config")), transport.StopReasonNone
		}
		res, err := e.testIMConnection(e.ctx, params.Config)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindIMTest, IMTest: &res}), transport.StopReasonNone

	case protocol.MethodTailnetStatus:
		st := e.tailnetStatus()
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindTailnetStatus, TailnetStatus: &st}), transport.StopReasonNone

	case protocol.MethodTailnetPeers:
		return replyPtr(protocol.TailnetPeersReply(e.tailnetPeers(e.ctx))), transport.StopReasonNone

	case protocol.MethodTailnetLogout:
		if err := e.tailnetLogout(); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodTranscribeAudio:
		var params transcribeAudioParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		text, err := e.transcribeAudio(e.ctx, params.Audio)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.TextReply(text)), transport.StopReasonNone

	case protocol.MethodSecretStatus:
		var params secretStatusParams
		if err := frame.DecodeParams(&params); err != nil || params.Name == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "secretStatus 缺少有效 name")), transport.StopReasonNone
		}
		st := e.secretStatus(params.Name)
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindSecretStatus, SecretStatus: &st}), transport.StopReasonNone

	case protocol.MethodSetSecret:
		var params setSecretParams
		if err := frame.DecodeParams(&params); err != nil || params.Name == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "setSecret 缺少有效 name")), transport.StopReasonNone
		}
		st, err := e.setSecret(params.Name, params.Value)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindSecretStatus, SecretStatus: &st}), transport.StopReasonNone

	case protocol.MethodUpdateClientPresence:
		var params updateClientPresenceParams
		if err := frame.DecodeParams(&params); err != nil {
			return invalidParamsReply(frame.Method, err), transport.StopReasonNone
		}
		if params.Platform != protocol.ClientPlatformMacOS && params.Platform != protocol.ClientPlatformIOS {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "updateClientPresence platform 必须为 macos 或 ios")), transport.StopReasonNone
		}
		focused := ""
		if params.FocusedConversationID != nil {
			focused = *params.FocusedConversationID
		}
		if conn != nil {
			connID := conn.ID()
			e.doSync(func() {
				e.clientPresences[connID] = clientPresence{
					Platform:              params.Platform,
					IsActive:              params.IsActive,
					FocusedConversationID: focused,
				}
			})
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodTestBarkPush:
		var params testBarkPushParams
		if len(frame.Params) > 0 {
			if err := frame.DecodeParams(&params); err != nil {
				return invalidParamsReply(frame.Method, err), transport.StopReasonNone
			}
		}
		targetURL := ""
		if params.URL != nil {
			targetURL = *params.URL
		}
		if err := e.testBarkPush(e.ctx, targetURL, params.EncryptionKey); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodCreateProject:
		var params createProjectParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.Name) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "createProject 缺少有效 name")), transport.StopReasonNone
		}
		if params.NewLead != nil && strings.TrimSpace(ptrValue(params.LeadBotID)) != "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "createProject 的 newLead 与 leadBotId 不能同时传")), transport.StopReasonNone
		}
		result, err := e.createProject(params)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindProject, Project: &result}), transport.StopReasonNone

	case protocol.MethodUpdateProject:
		var params updateProjectParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ProjectID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "updateProject 缺少有效 projectId")), transport.StopReasonNone
		}
		result, err := e.updateProject(params)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindProject, Project: &result}), transport.StopReasonNone

	case protocol.MethodInviteProjectMember:
		var params projectMemberParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ProjectID) == "" || strings.TrimSpace(params.BotID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "inviteProjectMember 缺少有效 projectId 或 botId")), transport.StopReasonNone
		}
		result, err := e.inviteProjectMember(params)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindProject, Project: &result}), transport.StopReasonNone

	case protocol.MethodRemoveProjectMember:
		var params projectMemberParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ProjectID) == "" || strings.TrimSpace(params.BotID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "removeProjectMember 缺少有效 projectId 或 botId")), transport.StopReasonNone
		}
		result, err := e.removeProjectMember(params)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindProject, Project: &result}), transport.StopReasonNone

	case protocol.MethodArchiveProject:
		var params archiveProjectParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ProjectID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "archiveProject 缺少有效 projectId")), transport.StopReasonNone
		}
		result, err := e.archiveProject(params)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.EngineReply{Kind: protocol.ReplyKindProject, Project: &result}), transport.StopReasonNone

	case protocol.MethodDeleteProject:
		var params deleteProjectParams
		if err := frame.DecodeParams(&params); err != nil || strings.TrimSpace(params.ProjectID) == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "deleteProject 缺少有效 projectId")), transport.StopReasonNone
		}
		if err := e.deleteProject(params); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodDeleteArtifact:
		var params struct {
			ID string `json:"id"`
		}
		if err := frame.DecodeParams(&params); err != nil || params.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "deleteArtifact 缺少有效 id")), transport.StopReasonNone
		}
		artifactStore := e.store.ArtifactStore()
		if artifactStore == nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, "制品存储未初始化")), transport.StopReasonNone
		}
		if err := artifactStore.Delete(params.ID); err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		e.broadcastArtifacts()
		return replyPtr(protocol.OKReply()), transport.StopReasonNone

	case protocol.MethodSaveArtifactCover:
		var params saveArtifactCoverParams
		if err := frame.DecodeParams(&params); err != nil || params.ID == "" {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeInvalidParams, "saveArtifactCover 缺少有效 id")), transport.StopReasonNone
		}
		artifactStore := e.store.ArtifactStore()
		if artifactStore == nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, "制品存储未初始化")), transport.StopReasonNone
		}
		saved, err := artifactStore.SaveCover(params.ID, params.Version, params.Data)
		if err != nil {
			return replyPtr(protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())), transport.StopReasonNone
		}
		if saved {
			e.broadcastArtifacts()
		}
		return replyPtr(protocol.OKReply()), transport.StopReasonNone
	}

	return replyPtr(protocol.ErrorReply(protocol.ErrCodeUnknownMethod, fmt.Sprintf("unknown method: %s", frame.Method))), transport.StopReasonNone
}
