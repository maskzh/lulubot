package engine

import (
	"encoding/json"
	"log"
	"net/url"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 钩子活动与过程步骤常量。
const (
	// activityDetailMaxRunes 活动细节文本的最大字符数上限。
	activityDetailMaxRunes = 500
)

// hookEventKind 归一化后的统一 Hook 事件类别。
type hookEventKind string

const (
	// hookEventNone 只携带 model/session 的事件（如 ModelSelect、PreInvocation）。
	hookEventNone hookEventKind = "none"
	// hookEventUserPromptSubmit 新一轮用户输入开始。
	hookEventUserPromptSubmit hookEventKind = "userPromptSubmit"
	// hookEventToolStart 工具调用开始（PreToolUse）。
	hookEventToolStart hookEventKind = "toolStart"
	// hookEventToolEnd 工具调用结束（PostToolUse）。
	hookEventToolEnd hookEventKind = "toolEnd"
	// hookEventStop 回合结束（Stop）。
	hookEventStop hookEventKind = "stop"
)

// hookEvent 与具体 Agent 载荷形状解耦后的统一 Hook 事件。
type hookEvent struct {
	Kind      hookEventKind
	SessionID string
	Model     string
	CallID    string
	OwnMCP    bool
	Action    *hookAction
}

// hookAction 归一化后的工具动作；Step 表示是否计步并写入 TaskStep。
type hookAction struct {
	Kind   string
	Detail *string
	Step   bool
}

// threadProgressState 每线程的轻量进度状态（步数与回合起始时间），步骤明细以 TaskStep 为唯一事实源。
type threadProgressState struct {
	// TaskID 当前计步所属任务 ID，任务变化时步数自动从 1 重新开始
	TaskID string
	// Seq 当前任务累计步数（仅追加 TaskStep 时递增）
	Seq int
	// TurnStartedAt 本轮开始时间，用于过滤历史未结束步骤计算 activeCount
	TurnStartedAt time.Time
}

// handleHook 按终端绑定表解析 Hook 所属会话，记录会话 ID、更新模型名，并归一化推进进度状态。
func (e *Engine) handleHook(botID, sessionKey string, payload []byte) {
	var raw map[string]any
	if err := json.Unmarshal(payload, &raw); err != nil || raw == nil {
		return
	}
	var refreshAgentID string
	var stopClosedThreadID string
	var stopClosedGeneration int
	now := e.clock().UTC()

	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			return
		}
		thread, _, ok := e.resolveCallerThreadLocked(botID, sessionKey)
		if !ok {
			// 已关闭但仍有残留 Run 的会话不再开放 Hook，但本轮结束的 Stop Hook 需触发终端回收
			ev := translateHookEvent(e.botIntegrationLocked(bot), raw)
			if ev.Kind == hookEventStop {
				for _, th := range e.threads {
					if th.BotID != botID || th.IsOpen() || th.Run == nil || th.Run.TerminalName == "" || th.Run.TerminalName != strings.TrimSpace(sessionKey) {
						continue
					}
					stopClosedThreadID, stopClosedGeneration = th.ID, th.Run.Generation
					break
				}
			}
			return
		}
		threadID := thread.ID
		integration, agent := e.integrationForThreadLocked(thread, bot)
		ev := translateHookEvent(integration, raw)

		if ev.SessionID != "" {
			session := thread.Session
			if session.ExternalID != ev.SessionID || session.State != protocol.ThreadSessionBound || session.Integration != string(integration) {
				session.Integration = string(integration)
				session.ExternalID = ev.SessionID
				session.State = protocol.ThreadSessionBound
				if _, err := e.updateThreadSessionLocked(threadID, session); err != nil {
					log.Printf("[engine] 保存会话失败 thread=%s: %v", threadID, err)
				}
			}
		}

		if ev.Model != "" && e.botModels[botID] != ev.Model {
			if agent.Integration == protocol.IntegrationCodex {
				catalog := e.agentModels[agent.ID]
				if !slices.ContainsFunc(catalog, func(option protocol.AgentModelOption) bool { return option.ID == ev.Model }) {
					refreshAgentID = agent.ID
				}
			}
			e.botModels[botID] = ev.Model
			e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
		}
		e.applyHookEventLocked(threadID, botID, ev, now)
	})
	if stopClosedThreadID != "" {
		e.requestStopThread(stopClosedThreadID, stopClosedGeneration, "closed-stop")
	}
	if refreshAgentID != "" {
		e.refreshAgentModelsForAgentAsync(refreshAgentID)
	}
}

func (e *Engine) botIntegrationLocked(bot protocol.Bot) protocol.AgentIntegration {
	ag, ok := e.findAgentLocked(bot.AgentID)
	if !ok || ag.Integration == "" {
		return protocol.IntegrationCodex
	}
	return ag.Integration
}

func (e *Engine) integrationForThreadLocked(thread protocol.Thread, bot protocol.Bot) (protocol.AgentIntegration, protocol.ExternalAgent) {
	if agent, ok := e.threadAgentLocked(thread, bot); ok {
		if agent.Integration == "" {
			agent.Integration = protocol.IntegrationCodex
		}
		return agent.Integration, agent
	}
	return e.botIntegrationLocked(bot), protocol.ExternalAgent{Integration: e.botIntegrationLocked(bot)}
}

func (e *Engine) taskStepsLocked(taskID string) []protocol.TaskStep {
	for i := range e.tasks {
		if e.tasks[i].ID == taskID {
			if len(e.tasks[i].Steps) == 0 {
				return nil
			}
			return append([]protocol.TaskStep(nil), e.tasks[i].Steps...)
		}
	}
	return nil
}

// clearThreadProgressLocked 清空某线程的实时活动与轻量进度状态，返回是否有变更（由调用方合并广播）。
func (e *Engine) clearThreadProgressLocked(threadID string) bool {
	changed := false
	if _, ok := e.threadActivities[threadID]; ok {
		delete(e.threadActivities, threadID)
		changed = true
	}
	if _, ok := e.threadProgress[threadID]; ok {
		delete(e.threadProgress, threadID)
		changed = true
	}
	return changed
}

// hookTargetTaskIndexLocked 返回线程当前承接过程步骤的进行中任务下标，找不到返回 -1。
func (e *Engine) hookTargetTaskIndexLocked(threadID string) int {
	for i := len(e.tasks) - 1; i >= 0; i-- {
		tk := e.tasks[i]
		if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning && (tk.Reply == nil || len(tk.FollowUps) > 0) {
			return i
		}
	}
	return -1
}

func (e *Engine) hookProgressStateLocked(threadID, taskID string, initialSeq int, now time.Time) *threadProgressState {
	state, ok := e.threadProgress[threadID]
	if !ok || state.TaskID != taskID {
		state = &threadProgressState{TaskID: taskID, Seq: initialSeq, TurnStartedAt: now}
		e.threadProgress[threadID] = state
	}
	return state
}

// openHookStepsLocked 汇总本轮 turnStartedAt 之后开始且尚未结束的步骤数，并返回其中最新一条仍在运行的步骤。
func (e *Engine) openHookStepsLocked(targetIdx int, state *threadProgressState) (int, *protocol.TaskStep) {
	if targetIdx < 0 || state == nil {
		return 0, nil
	}
	count := 0
	var latest *protocol.TaskStep
	for _, step := range e.tasks[targetIdx].Steps {
		if step.EndedAt != nil || step.CreatedAt.Time.Before(state.TurnStartedAt) {
			continue
		}
		count++
		cp := step
		latest = &cp
	}
	return count, latest
}

func activeCountPtr(count int) *int {
	if count > 1 {
		c := count
		return &c
	}
	return nil
}

func stringPtrOrNil(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

func (e *Engine) setThreadActivityLocked(threadID string, next *protocol.BotActivity) {
	if next == nil {
		return
	}
	if existing, ok := e.threadActivities[threadID]; ok && reflect.DeepEqual(existing, *next) {
		return
	}
	e.threadActivities[threadID] = *next
	e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
}

func (e *Engine) applyHookEventLocked(threadID, botID string, ev hookEvent, now time.Time) {
	switch ev.Kind {
	case hookEventNone:
		return
	case hookEventStop:
		if e.clearThreadProgressLocked(threadID) {
			e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
		}
		return
	case hookEventUserPromptSubmit, hookEventToolStart, hookEventToolEnd:
	default:
		return
	}

	if _, inGrace := e.turnState.postReplyGraces[threadID]; inGrace {
		switch ev.Kind {
		case hookEventToolStart:
			if ev.Action == nil {
				return
			}
			// 自家 LuluBot MCP 的 Hook 常因异步上报晚于 reply 到达，静默窗口内忽略，交由同步 MCP 调用决定是否提前恢复
			if ev.OwnMCP {
				return
			}
			e.breakPostReplyGraceLocked(threadID)
		case hookEventToolEnd:
			e.backfillGraceToolEndLocked(threadID, ev, now)
			return
		default:
			return
		}
	}

	targetIdx := e.hookTargetTaskIndexLocked(threadID)
	targetTaskID := ""
	initialSeq := 0
	if targetIdx >= 0 {
		targetTaskID = e.tasks[targetIdx].ID
		initialSeq = len(e.tasks[targetIdx].Steps)
	}
	state := e.hookProgressStateLocked(threadID, targetTaskID, initialSeq, now)
	nowTS := protocol.NewTimestamp(now)

	switch ev.Kind {
	case hookEventUserPromptSubmit:
		state.TurnStartedAt = now
		stepNum := state.Seq
		openCount, _ := e.openHookStepsLocked(targetIdx, state)
		e.setThreadActivityLocked(threadID, &protocol.BotActivity{
			BotID:       botID,
			Kind:        "thinking",
			Step:        &stepNum,
			ActiveCount: activeCountPtr(openCount),
			UpdatedAt:   nowTS,
		})
	case hookEventToolStart:
		action := ev.Action
		if action == nil {
			return
		}
		stepsChanged := false
		if action.Step && targetIdx >= 0 {
			target := &e.tasks[targetIdx]
			if ev.CallID != "" && findStepIndexByCallID(target.Steps, ev.CallID) >= 0 {
				// 后到的 Pre 见同 callID 已存在则忽略
				return
			}
			updated := append([]protocol.TaskStep(nil), target.Steps...)
			updated = append(updated, protocol.TaskStep{
				ID:        ev.CallID,
				Kind:      action.Kind,
				Detail:    hookActionDetail(action),
				CreatedAt: nowTS,
			})
			if len(updated) > maxStepsPerTask {
				updated = updated[len(updated)-maxStepsPerTask:]
			}
			target.Steps = updated
			state.Seq++
			stepsChanged = true
		}
		stepNum := state.Seq
		if stepsChanged {
			e.broadcastLocked(protocol.EventTaskSteps, protocol.TaskStepsEventData{Task: e.tasks[targetIdx]})
		}
		openCount, _ := e.openHookStepsLocked(targetIdx, state)
		e.setThreadActivityLocked(threadID, &protocol.BotActivity{
			BotID:       botID,
			Kind:        action.Kind,
			Detail:      action.Detail,
			Step:        &stepNum,
			ActiveCount: activeCountPtr(openCount),
			UpdatedAt:   nowTS,
		})
	case hookEventToolEnd:
		action := ev.Action
		if action == nil {
			return
		}
		stepsChanged := false
		if action.Step && targetIdx >= 0 {
			target := &e.tasks[targetIdx]
			if ev.CallID != "" {
				idx := findStepIndexByCallID(target.Steps, ev.CallID)
				if idx >= 0 {
					if target.Steps[idx].EndedAt != nil {
						// 重复 End 幂等忽略
						return
					}
					updated := append([]protocol.TaskStep(nil), target.Steps...)
					ended := nowTS
					updated[idx].EndedAt = &ended
					target.Steps = updated
					stepsChanged = true
				} else {
					// Post 先于 Pre 到达：直接写入已结束步骤
					ended := nowTS
					updated := append([]protocol.TaskStep(nil), target.Steps...)
					updated = append(updated, protocol.TaskStep{
						ID:        ev.CallID,
						Kind:      action.Kind,
						Detail:    hookActionDetail(action),
						CreatedAt: nowTS,
						EndedAt:   &ended,
					})
					if len(updated) > maxStepsPerTask {
						updated = updated[len(updated)-maxStepsPerTask:]
					}
					target.Steps = updated
					state.Seq++
					stepsChanged = true
				}
			} else if idx := findEarliestOpenStep(target.Steps, action.Kind, hookActionDetail(action), state.TurnStartedAt); idx >= 0 {
				updated := append([]protocol.TaskStep(nil), target.Steps...)
				ended := nowTS
				updated[idx].EndedAt = &ended
				target.Steps = updated
				stepsChanged = true
			}
			// 缺 callID 且匹配不上时只刷新实时行，不伪造步骤
		}
		stepNum := state.Seq
		if stepsChanged {
			e.broadcastLocked(protocol.EventTaskSteps, protocol.TaskStepsEventData{Task: e.tasks[targetIdx]})
		}
		openCount, openLatest := e.openHookStepsLocked(targetIdx, state)
		if openCount > 0 && openLatest != nil {
			e.setThreadActivityLocked(threadID, &protocol.BotActivity{
				BotID:       botID,
				Kind:        openLatest.Kind,
				Detail:      stringPtrOrNil(openLatest.Detail),
				Step:        &stepNum,
				ActiveCount: activeCountPtr(openCount),
				UpdatedAt:   nowTS,
			})
			return
		}
		prevKind := action.Kind
		e.setThreadActivityLocked(threadID, &protocol.BotActivity{
			BotID:          botID,
			Kind:           "thinking",
			Step:           &stepNum,
			PreviousKind:   &prevKind,
			PreviousDetail: action.Detail,
			UpdatedAt:      nowTS,
		})
	}
}

// backfillGraceToolEndLocked 在 reply 静默窗口内按 callID 回填最近未结单任务未结束步骤的 endedAt（步骤随任务结单/停机落盘），不刷新实时态。
func (e *Engine) backfillGraceToolEndLocked(threadID string, ev hookEvent, now time.Time) {
	if ev.Action == nil || !ev.Action.Step || ev.CallID == "" {
		return
	}
	for ti := len(e.tasks) - 1; ti >= 0; ti-- {
		target := &e.tasks[ti]
		if target.ThreadID != threadID || !protocol.IsPendingTaskStatus(target.Status) {
			continue
		}
		idx := findStepIndexByCallID(target.Steps, ev.CallID)
		if idx < 0 || target.Steps[idx].EndedAt != nil {
			return
		}
		updated := append([]protocol.TaskStep(nil), target.Steps...)
		ended := protocol.NewTimestamp(now)
		updated[idx].EndedAt = &ended
		target.Steps = updated
		e.broadcastLocked(protocol.EventTaskSteps, protocol.TaskStepsEventData{Task: *target})
		return
	}
}

func hookActionDetail(action *hookAction) string {
	if action == nil || action.Detail == nil {
		return ""
	}
	return *action.Detail
}

// findStepIndexByCallID 从尾部往前最多查找 maxStepsPerTask 条步骤，命中返回下标否则 -1。
func findStepIndexByCallID(steps []protocol.TaskStep, callID string) int {
	if callID == "" {
		return -1
	}
	start := len(steps) - maxStepsPerTask
	if start < 0 {
		start = 0
	}
	for i := len(steps) - 1; i >= start; i-- {
		if steps[i].ID == callID {
			return i
		}
	}
	return -1
}

// findEarliestOpenStep 按 kind + detail 后备键 FIFO 匹配本轮最早一条未结束步骤。
func findEarliestOpenStep(steps []protocol.TaskStep, kind, detail string, turnStartedAt time.Time) int {
	for i := range steps {
		step := steps[i]
		if step.EndedAt != nil || step.Kind != kind || step.Detail != detail {
			continue
		}
		if !turnStartedAt.IsZero() && step.CreatedAt.Time.Before(turnStartedAt) {
			continue
		}
		return i
	}
	return -1
}

// --- 钩子载荷按 integration 分派翻译 ---

func translateHookEvent(integration protocol.AgentIntegration, raw map[string]any) hookEvent {
	var ev hookEvent
	switch integration {
	case protocol.IntegrationAgy:
		ev = translateAgyHook(raw)
	case protocol.IntegrationPi:
		ev = translateClaudeStyleHook(protocol.IntegrationPi, raw)
	default:
		// claude-code 与 codex 使用同构载荷（hook_event_name / tool_name / tool_input / tool_use_id）
		ev = translateClaudeStyleHook(integration, raw)
	}
	ev.OwnMCP = isOwnLulubotMCPHook(raw)
	return ev
}

func translateClaudeStyleHook(integration protocol.AgentIntegration, raw map[string]any) hookEvent {
	ev := hookEvent{
		SessionID: firstHookStr(raw, "session_id"),
		Model:     firstHookModel(raw["model"]),
		CallID:    firstHookStr(raw, "tool_use_id"),
	}
	name := firstHookStr(raw, "hook_event_name")
	toolName := firstHookStr(raw, "tool_name")
	input, _ := raw["tool_input"].(map[string]any)
	if input == nil {
		input = map[string]any{}
	}
	switch name {
	case "UserPromptSubmit":
		ev.Kind = hookEventUserPromptSubmit
	case "Stop":
		ev.Kind = hookEventStop
	case "PreToolUse":
		ev.Kind = hookEventToolStart
		ev.Action = normalizeHookAction(integration, toolName, input)
	case "PostToolUse":
		ev.Kind = hookEventToolEnd
		ev.Action = normalizeHookAction(integration, toolName, input)
	default:
		ev.Kind = hookEventNone
	}
	return ev
}

func translateAgyHook(raw map[string]any) hookEvent {
	ev := hookEvent{
		SessionID: firstHookStr(raw, "conversationId"),
		Model:     firstHookModel(raw["modelName"]),
	}
	toolCall, _ := raw["toolCall"].(map[string]any)
	if toolCall != nil {
		ev.CallID = firstHookStr(toolCall, "id")
	}
	switch firstHookStr(raw, "hookEventName") {
	case "PreToolUse":
		ev.Kind = hookEventToolStart
		if toolCall != nil {
			args, _ := toolCall["args"].(map[string]any)
			if args == nil {
				args = map[string]any{}
			}
			name := firstHookStr(toolCall, "name")
			ev.Action = normalizeHookAction(protocol.IntegrationAgy, name, args)
		}
	case "PostToolUse":
		ev.Kind = hookEventToolEnd
		if toolCall != nil {
			args, _ := toolCall["args"].(map[string]any)
			if args == nil {
				args = map[string]any{}
			}
			name := firstHookStr(toolCall, "name")
			ev.Action = normalizeHookAction(protocol.IntegrationAgy, name, args)
		}
	case "Stop":
		ev.Kind = hookEventStop
	default:
		// SessionStart / PreInvocation 只携带 model/session
		ev.Kind = hookEventNone
	}
	return ev
}

func firstHookModel(v any) string {
	if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
		return strings.TrimSpace(s)
	}
	if obj, ok := v.(map[string]any); ok {
		for _, k := range []string{"id", "name"} {
			if s, ok := obj[k].(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

var (
	// hookActionNonStepTools 不计步也不写步骤的工具名（更新待办与任务管理）。
	hookActionNonStepTools = map[string]struct{}{
		"update_steps": {},
		"manage_task":  {},
	}
	// piToolAliases Pi 原始工具名到统一规范名的映射。
	piToolAliases = map[string]string{
		"read":  "read_file",
		"edit":  "edit_file",
		"write": "write_file",
		"bash":  "run_command",
		"grep":  "grep_search",
		"find":  "find_by_name",
		"ls":    "list_dir",
	}
	// claudeToolAliases Claude Code / Codex 工具名到统一规范名的映射。
	claudeToolAliases = map[string]string{
		"Read":          "read_file",
		"Edit":          "edit_file",
		"MultiEdit":     "edit_file",
		"Write":         "write_file",
		"NotebookEdit":  "edit_file",
		"Bash":          "run_command",
		"shell":         "run_command",
		"shell_command": "run_command",
		"exec_command":  "run_command",
		"Grep":          "grep_search",
		"Glob":          "find_by_name",
		"LS":            "list_dir",
		"WebSearch":     "search_web",
		"WebFetch":      "search_web",
		"Task":          "invoke_subagent",
		"Agent":         "invoke_subagent",
		"TodoWrite":     "update_steps",
	}
)

// isOwnLulubotMCPHook 判断 Hook 载荷是否来自自家 LuluBot MCP 工具（兼容各 Agent 的原始载荷形态）。
func isOwnLulubotMCPHook(raw map[string]any) bool {
	toolName, input := hookToolNameAndInput(raw)
	lowerName := strings.ToLower(strings.TrimSpace(toolName))
	if lowerName == "" {
		return false
	}
	// Claude Code / Codex 与 AGY 插件注入的 MCP 工具名带自家服务端前缀
	if strings.HasPrefix(lowerName, "mcp__lulubot__") ||
		strings.HasPrefix(lowerName, "mcp__lulubot_lulubot__") ||
		strings.HasPrefix(lowerName, "mcp_lulubot_") {
		return true
	}
	if lowerName == "call_mcp_tool" {
		server := strings.ToLower(firstHookStr(input, "ServerName", "server_name"))
		return server == "lulubot" || server == "lulubot_lulubot"
	}
	// Pi 等直接暴露裸工具名的 Agent
	return lowerName == "reply"
}

// hookToolNameAndInput 提取 Claude Code / Codex / Pi 的 tool_name + tool_input 或 AGY 的 toolCall.name + toolCall.args。
func hookToolNameAndInput(raw map[string]any) (string, map[string]any) {
	if toolName, ok := raw["tool_name"].(string); ok && strings.TrimSpace(toolName) != "" {
		input, _ := raw["tool_input"].(map[string]any)
		return toolName, input
	}
	if toolCall, ok := raw["toolCall"].(map[string]any); ok {
		toolName, _ := toolCall["name"].(string)
		input, _ := toolCall["args"].(map[string]any)
		return toolName, input
	}
	return "", nil
}

func normalizeHookAction(integration protocol.AgentIntegration, rawToolName string, args map[string]any) *hookAction {
	name := strings.TrimSpace(rawToolName)
	if name == "" {
		return nil
	}
	if args == nil {
		args = map[string]any{}
	}
	if integration == protocol.IntegrationPi {
		lower := strings.ToLower(name)
		if alias, ok := piToolAliases[lower]; ok {
			name = alias
		}
	} else if integration != protocol.IntegrationAgy {
		if strings.HasPrefix(name, "mcp__") {
			parts := strings.Split(name, "__")
			toolName := name
			if len(parts) >= 3 {
				toolName = strings.Join(parts[2:], "__")
			}
			return mcpToolAction(toolName)
		}
		if name == "apply_patch" {
			patch, _ := args["command"].(string)
			canonical := normalizeCodexPatch(patch)
			name, _ = canonical["name"].(string)
			if canonicalArgs, ok := canonical["args"].(map[string]any); ok {
				args = canonicalArgs
			}
		} else if alias, ok := claudeToolAliases[name]; ok {
			name = alias
		}
	}
	return parseCanonicalHookAction(name, args)
}

func parseCanonicalHookAction(name string, args map[string]any) *hookAction {
	lower := strings.ToLower(name)
	if _, skip := hookActionNonStepTools[lower]; skip {
		return nil
	}
	makeAct := func(kind string, detail *string) *hookAction {
		return &hookAction{Kind: kind, Detail: detail, Step: true}
	}
	switch lower {
	case "read_file", "view_file":
		return makeAct("readingFile", fileDisplayDetail(firstHookStr(args, "Path", "path", "AbsolutePath", "file_path")))
	case "edit_file", "replace_file_content", "multi_replace_file_content":
		return makeAct("editingFile", fileDisplayDetail(firstHookStr(args, "Path", "path", "TargetFile", "file_path", "notebook_path")))
	case "write_file", "write_to_file":
		return makeAct("writingFile", fileDisplayDetail(firstHookStr(args, "Path", "path", "TargetFile", "file_path")))
	case "run_command", "shell", "shell_command", "exec_command":
		return makeAct("runningCommand", commandDetail(args))
	case "search_web", "web_search":
		return makeAct("searchingWeb", webSearchDetail(args))
	case "grep_search", "find_by_name", "list_dir":
		return makeAct("searchingFiles", searchingFilesDetail(args))
	case "invoke_subagent", "run_workflow":
		return makeAct("delegatingSubtask", delegatingSubtaskDetail(args))
	case "call_mcp_tool":
		mcpTool := firstHookStr(args, "ToolName", "tool_name", "name")
		return mcpToolAction(mcpTool)
	default:
		if kind := mapKnownMCPActivityKind(lower); kind != "" {
			return &hookAction{Kind: kind, Step: kind != "preparingReply"}
		}
		return makeAct("callingTool", sanitizeActivityDetail(name))
	}
}

func mcpToolAction(mcpTool string) *hookAction {
	if kind := mapKnownMCPActivityKind(strings.ToLower(mcpTool)); kind != "" {
		return &hookAction{Kind: kind, Step: kind != "preparingReply"}
	}
	return &hookAction{Kind: "callingTool", Detail: sanitizeActivityDetail(mcpTool), Step: true}
}

// commandDetail 优先取可读摘要（description / toolSummary），缺失再回退命令本身。
func commandDetail(args map[string]any) *string {
	summary := firstHookCommandStr(args, "description", "toolSummary")
	if summary == "" {
		summary = firstHookCommandStr(args, "CommandLine", "command", "cmd")
	}
	return sanitizeActivityDetail(summary)
}

func searchingFilesDetail(args map[string]any) *string {
	if term := firstHookStr(args, "pattern", "query", "Pattern", "Query", "pattern_string"); term != "" {
		return sanitizeActivityDetail(term)
	}
	if path := firstHookCommandStr(args, "path", "Path", "paths", "directory", "dir", "Directory"); path != "" {
		return sanitizeActivityDetail(path)
	}
	return nil
}

func webSearchDetail(args map[string]any) *string {
	if query := firstHookStr(args, "query", "Query", "q", "search_query"); query != "" {
		return sanitizeActivityDetail(query)
	}
	if rawURL := firstHookStr(args, "url", "Url", "URL", "uri"); rawURL != "" {
		if parsed, err := url.Parse(rawURL); err == nil && parsed.Hostname() != "" {
			return sanitizeActivityDetail(parsed.Hostname())
		}
		return sanitizeActivityDetail(rawURL)
	}
	return nil
}

func delegatingSubtaskDetail(args map[string]any) *string {
	if role := firstHookStr(args, "Role", "role", "description", "Description", "subagent_type", "SubagentType"); role != "" {
		return sanitizeActivityDetail(role)
	}
	return nil
}

func mapKnownMCPActivityKind(lower string) string {
	switch {
	case lower == "reply" || strings.HasSuffix(lower, "_reply"):
		return "preparingReply"
	case strings.HasPrefix(lower, "memory_") || strings.Contains(lower, "_memory_"):
		return "accessingMemory"
	case strings.HasPrefix(lower, "subagent_") || strings.Contains(lower, "_subagent_"):
		return "managingSubagent"
	case strings.HasPrefix(lower, "reminders_") || strings.Contains(lower, "_reminders_"):
		return "accessingReminders"
	case strings.HasPrefix(lower, "calendar_") || strings.Contains(lower, "_calendar_"):
		return "accessingCalendar"
	case strings.HasPrefix(lower, "notes_") || strings.Contains(lower, "_notes_"):
		return "accessingNotes"
	case strings.HasPrefix(lower, "shortcuts_") || strings.Contains(lower, "_shortcuts_"):
		return "runningShortcut"
	case strings.HasPrefix(lower, "clipboard_") || strings.Contains(lower, "_clipboard_"):
		return "accessingClipboard"
	case lower == "system_open" || strings.HasSuffix(lower, "_system_open"):
		return "openingTarget"
	case lower == "render" || strings.HasSuffix(lower, "__render"):
		return "askingUser"
	case lower == "bot_list" || lower == "bot_message_send" || lower == "bot_create" ||
		lower == "bot_update" || lower == "bot_delete" || lower == "bot_profile_update":
		return "coordinatingBots"
	default:
		return ""
	}
}

func normalizeCodexPatch(patch string) map[string]any {
	type rule struct {
		prefix  string
		unified string
	}
	rules := []rule{
		{prefix: "*** Add File: ", unified: "write_file"},
		{prefix: "*** Update File: ", unified: "edit_file"},
		{prefix: "*** Delete File: ", unified: "edit_file"},
	}
	for _, line := range strings.Split(patch, "\n") {
		for _, r := range rules {
			if strings.HasPrefix(line, r.prefix) {
				target := strings.TrimSpace(strings.TrimPrefix(line, r.prefix))
				return map[string]any{"name": r.unified, "args": map[string]any{"file_path": target}}
			}
		}
	}
	return map[string]any{"name": "edit_file", "args": map[string]any{}}
}

func firstHookStr(dict map[string]any, keys ...string) string {
	for _, k := range keys {
		if s, ok := dict[k].(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

func firstHookCommandStr(dict map[string]any, keys ...string) string {
	for _, k := range keys {
		v, exists := dict[k]
		if !exists {
			continue
		}
		switch typed := v.(type) {
		case string:
			if trimmed := strings.TrimSpace(typed); trimmed != "" {
				return trimmed
			}
		case []string:
			if joined := strings.TrimSpace(strings.Join(typed, " ")); joined != "" {
				return joined
			}
		case []any:
			parts := make([]string, 0, len(typed))
			for _, elem := range typed {
				if s, ok := elem.(string); ok {
					parts = append(parts, s)
				}
			}
			if joined := strings.TrimSpace(strings.Join(parts, " ")); joined != "" {
				return joined
			}
		}
	}
	return ""
}

func fileDisplayDetail(path string) *string {
	if path == "" {
		return nil
	}
	return sanitizeActivityDetail(filepath.Base(path))
}

func sanitizeActivityDetail(raw string) *string {
	fields := strings.Fields(raw)
	if len(fields) == 0 {
		return nil
	}
	single := strings.Join(fields, " ")
	runes := []rune(single)
	if len(runes) > activityDetailMaxRunes {
		single = string(runes[:activityDetailMaxRunes]) + "…"
	}
	return &single
}
