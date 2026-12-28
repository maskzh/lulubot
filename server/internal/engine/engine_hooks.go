package engine

import (
	"encoding/json"
	"log"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 钩子活动与过程步骤常量。
const (
	// activityStaleThreshold 超过此时长未更新的活动不再累计步数（视为新回合）。
	activityStaleThreshold = 300 * time.Second
	// activityDetailMaxRunes 活动细节文本的最大字符数上限。
	activityDetailMaxRunes = 500
)

// handleHook 按终端绑定表解析 Hook 所属会话，记录会话 ID、更新模型名、推进活动并追加任务过程步骤。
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
			evName, _ := normalizeHookEvent(raw)
			if evName == "Stop" {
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

		if cid := extractHookConversationID(raw); cid != "" {
			agent, _ := e.threadAgentLocked(thread, bot)
			session := thread.Session
			integration := session.Integration
			if integration == "" {
				integration = string(agent.Integration)
			}
			if session.ExternalID != cid || session.State != protocol.ThreadSessionBound || session.Integration != integration {
				session.Integration = integration
				session.ExternalID = cid
				session.State = protocol.ThreadSessionBound
				if _, err := e.updateThreadSessionLocked(threadID, session); err != nil {
					log.Printf("[engine] 保存会话失败 thread=%s: %v", threadID, err)
				}
			}
		}

		if model := extractHookModelName(raw); model != "" && e.botModels[botID] != model {
			if agent, ok := e.threadAgentLocked(thread, bot); ok && agent.Integration == protocol.IntegrationCodex {
				catalog := e.agentModels[agent.ID]
				if !slices.ContainsFunc(catalog, func(option protocol.AgentModelOption) bool { return option.ID == model }) {
					refreshAgentID = agent.ID
				}
			}
			e.botModels[botID] = model
			e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
		}
		evName, _ := normalizeHookEvent(raw)
		var prev *protocol.BotActivity
		if cur, ok := e.threadActivities[threadID]; ok {
			cp := cur
			prev = &cp
		}
		nextAct, shouldClear := processHookActivity(raw, botID, prev, now)
		if shouldClear {
			if _, ok := e.threadActivities[threadID]; ok {
				delete(e.threadActivities, threadID)
				e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
			}
			return
		}
		if _, inGrace := e.turnState.postReplyGraces[threadID]; inGrace {
			if evName != "PreToolUse" || nextAct == nil {
				return
			}
			// 自家 LuluBot MCP 的 Hook 常因异步上报晚于 reply 到达，静默窗口内忽略，交由同步 MCP 调用决定是否提前恢复
			if isOwnLulubotMCPHook(raw) {
				return
			}
			e.breakPostReplyGraceLocked(threadID)
		}
		if nextAct != nil {
			if existing, ok := e.threadActivities[threadID]; !ok || !reflect.DeepEqual(existing, *nextAct) {
				e.threadActivities[threadID] = *nextAct
				e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
			}
			e.recordProcessStepLocked(threadID)
		}
	})
	if stopClosedThreadID != "" {
		e.requestStopThread(stopClosedThreadID, stopClosedGeneration, "closed-stop")
	}
	if refreshAgentID != "" {
		e.refreshAgentModelsForAgentAsync(refreshAgentID)
	}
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

func (e *Engine) recordProcessStepLocked(threadID string) {
	targetIdx := -1
	for i := range e.tasks {
		tk := e.tasks[i]
		if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning && (tk.Reply == nil || len(tk.FollowUps) > 0) {
			targetIdx = i
			break
		}
	}
	if targetIdx < 0 {
		return
	}
	target := &e.tasks[targetIdx]
	var texts []string
	if act, ok := e.threadActivities[threadID]; ok && !act.UpdatedAt.Before(target.CreatedAt.Time) {
		if act.Kind != "thinking" && act.Kind != "preparingReply" {
			texts = append(texts, formatActivityMessage(act))
		}
	}
	if st, ok := e.threadStatuses[threadID]; ok && st.State == protocol.BotStateWorking && st.ForegroundCommand != nil && *st.ForegroundCommand != "" {
		texts = append(texts, "运行 "+*st.ForegroundCommand)
	}
	if len(texts) == 0 {
		return
	}
	lastText := ""
	if len(target.Steps) > 0 {
		lastText = target.Steps[len(target.Steps)-1].Text
	}
	var newTexts []string
	for _, txt := range texts {
		if txt != "" && txt != lastText {
			newTexts = append(newTexts, txt)
			lastText = txt
		}
	}
	if len(newTexts) == 0 {
		return
	}

	// 进行中过程步骤仅在主循环内存维护并即时广播，任务结单/reply/停机时一并落盘，避免高频 Hook 阻塞主循环写盘。
	nowTS := protocol.NewTimestamp(e.clock().UTC())
	updatedSteps := append([]protocol.TaskStep(nil), target.Steps...)
	for _, txt := range newTexts {
		if len(updatedSteps) > 0 && updatedSteps[len(updatedSteps)-1].Text == txt {
			continue
		}
		updatedSteps = append(updatedSteps, protocol.TaskStep{Text: txt, CreatedAt: nowTS})
		if len(updatedSteps) > maxStepsPerTask {
			updatedSteps = updatedSteps[len(updatedSteps)-maxStepsPerTask:]
		}
	}
	if reflect.DeepEqual(target.Steps, updatedSteps) {
		return
	}
	target.Steps = updatedSteps
	e.broadcastLocked(protocol.EventTaskSteps, protocol.TaskStepsEventData{Task: *target})
}

// --- 钩子载荷解析 ---

func extractHookConversationID(raw map[string]any) string {
	for _, k := range []string{"conversationId", "session_id"} {
		if s, ok := raw[k].(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

func extractHookModelName(raw map[string]any) string {
	if v, ok := raw["model"]; ok {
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
	}
	if s, ok := raw["modelName"].(string); ok && strings.TrimSpace(s) != "" {
		return strings.TrimSpace(s)
	}
	return ""
}

func processHookActivity(raw map[string]any, botID string, previous *protocol.BotActivity, now time.Time) (*protocol.BotActivity, bool) {
	var current *protocol.BotActivity
	if previous != nil && now.Sub(previous.UpdatedAt.Time) <= activityStaleThreshold {
		current = previous
	}
	step := 0
	if current != nil && current.Step != nil {
		step = *current.Step
	}
	evName, toolCall := normalizeHookEvent(raw)
	nowTS := protocol.NewTimestamp(now)

	switch evName {
	case "PreToolUse":
		act := parseToolActivity(toolCall, botID, nowTS)
		if act == nil {
			return nil, false
		}
		nextStep := step + 1
		act.Step = &nextStep
		return act, false
	case "PostToolUse":
		finished := parseToolActivity(toolCall, botID, nowTS)
		if finished == nil {
			return nil, false
		}
		s := max(step, 1)
		pk := finished.Kind
		return &protocol.BotActivity{
			BotID:          botID,
			Kind:           "thinking",
			Step:           &s,
			PreviousKind:   &pk,
			PreviousDetail: finished.Detail,
			UpdatedAt:      nowTS,
		}, false
	case "PreInvocation":
		if current != nil {
			return nil, false
		}
		zero := 0
		return &protocol.BotActivity{BotID: botID, Kind: "thinking", Step: &zero, UpdatedAt: nowTS}, false
	case "UserPromptSubmit":
		zero := 0
		return &protocol.BotActivity{BotID: botID, Kind: "thinking", Step: &zero, UpdatedAt: nowTS}, false
	case "Stop":
		return nil, true
	default:
		return nil, false
	}
}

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

func normalizeHookEvent(raw map[string]any) (string, map[string]any) {
	if claudeEv, ok := raw["hook_event_name"].(string); ok {
		toolName, _ := raw["tool_name"].(string)
		if toolName == "" {
			return claudeEv, nil
		}
		input, _ := raw["tool_input"].(map[string]any)
		if input == nil {
			input = map[string]any{}
		}
		return claudeEv, normalizeClaudeToolCall(toolName, input)
	}
	toolCall, _ := raw["toolCall"].(map[string]any)
	name, _ := raw["hookEventName"].(string)
	if name == "" && toolCall != nil {
		name = "PreToolUse"
	}
	return name, toolCall
}

func normalizeClaudeToolCall(name string, input map[string]any) map[string]any {
	if strings.HasPrefix(name, "mcp__") {
		parts := strings.Split(name, "__")
		toolName := name
		if len(parts) >= 3 {
			toolName = strings.Join(parts[2:], "__")
		}
		return map[string]any{"name": "call_mcp_tool", "args": map[string]any{"ToolName": toolName}}
	}
	switch name {
	case "Read":
		return map[string]any{"name": "read_file", "args": input}
	case "Edit", "MultiEdit":
		return map[string]any{"name": "edit_file", "args": input}
	case "Write":
		return map[string]any{"name": "write_file", "args": input}
	case "NotebookEdit":
		return map[string]any{"name": "edit_file", "args": map[string]any{"file_path": input["notebook_path"]}}
	case "apply_patch":
		patch, _ := input["command"].(string)
		return normalizeCodexPatch(patch)
	case "Bash", "shell", "shell_command", "exec_command":
		args := map[string]any{}
		if v, ok := input["command"]; ok {
			args["CommandLine"] = v
		} else if v, ok := input["cmd"]; ok {
			args["CommandLine"] = v
		}
		if v, ok := input["description"]; ok {
			args["toolSummary"] = v
		}
		return map[string]any{"name": "run_command", "args": args}
	case "Grep", "Glob", "LS":
		return map[string]any{"name": "grep_search", "args": input}
	case "WebSearch", "WebFetch":
		return map[string]any{"name": "search_web", "args": input}
	case "Task", "Agent":
		return map[string]any{"name": "invoke_subagent", "args": input}
	case "TodoWrite":
		return map[string]any{"name": "update_steps", "args": input}
	default:
		return map[string]any{"name": name, "args": input}
	}
}

func parseToolActivity(toolCall map[string]any, botID string, nowTS protocol.Timestamp) *protocol.BotActivity {
	if toolCall == nil {
		return nil
	}
	rawName, _ := toolCall["name"].(string)
	rawName = strings.TrimSpace(rawName)
	if rawName == "" {
		return nil
	}
	lower := strings.ToLower(rawName)
	if lower == "update_steps" || lower == "manage_task" {
		return nil
	}
	args, _ := toolCall["args"].(map[string]any)
	if args == nil {
		args = map[string]any{}
	}

	makeAct := func(kind string, detail *string) *protocol.BotActivity {
		return &protocol.BotActivity{BotID: botID, Kind: kind, Detail: detail, UpdatedAt: nowTS}
	}

	switch lower {
	case "read_file", "view_file":
		return makeAct("readingFile", fileDisplayDetail(firstHookStr(args, "Path", "path", "AbsolutePath", "file_path")))
	case "edit_file", "replace_file_content", "multi_replace_file_content":
		return makeAct("editingFile", fileDisplayDetail(firstHookStr(args, "Path", "path", "TargetFile", "file_path")))
	case "write_file", "write_to_file":
		return makeAct("writingFile", fileDisplayDetail(firstHookStr(args, "Path", "path", "TargetFile", "file_path")))
	case "run_command", "shell", "shell_command", "exec_command":
		cmd := firstHookCommandStr(args, "CommandLine", "command", "cmd", "toolSummary")
		return makeAct("runningCommand", sanitizeActivityDetail(cmd))
	case "search_web", "web_search":
		return makeAct("searchingWeb", nil)
	case "grep_search", "find_by_name", "list_dir":
		return makeAct("searchingFiles", nil)
	case "invoke_subagent", "run_workflow":
		return makeAct("delegatingSubtask", nil)
	case "call_mcp_tool":
		mcpTool := firstHookStr(args, "ToolName", "tool_name", "name")
		if kind := mapKnownMCPActivityKind(strings.ToLower(mcpTool)); kind != "" {
			return makeAct(kind, nil)
		}
		return makeAct("callingTool", sanitizeActivityDetail(mcpTool))
	default:
		if kind := mapKnownMCPActivityKind(lower); kind != "" {
			return makeAct(kind, nil)
		}
		return makeAct("callingTool", sanitizeActivityDetail(rawName))
	}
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

func formatActivityMessage(act protocol.BotActivity) string {
	detail := ""
	if act.Detail != nil {
		detail = strings.TrimSpace(*act.Detail)
	}
	switch act.Kind {
	case "thinking":
		return "思考中"
	case "readingFile":
		if detail != "" {
			return "读取 " + detail
		}
		return "读取文件"
	case "editingFile":
		if detail != "" {
			return "编辑 " + detail
		}
		return "编辑文件"
	case "writingFile":
		if detail != "" {
			return "写入 " + detail
		}
		return "写入文件"
	case "runningCommand":
		if detail != "" {
			return "运行 " + detail
		}
		return "运行命令"
	case "searchingWeb":
		return "搜索网页"
	case "searchingFiles":
		return "检索文件"
	case "delegatingSubtask":
		return "委派子任务"
	case "preparingReply":
		return "整理回复"
	case "accessingMemory":
		return "查阅记忆"
	case "managingSubagent":
		return "协调子代理"
	case "accessingReminders":
		return "查看提醒事项"
	case "accessingCalendar":
		return "查看日历"
	case "accessingNotes":
		return "查看备忘录"
	case "runningShortcut":
		return "运行快捷指令"
	case "accessingClipboard":
		return "读写剪贴板"
	case "openingTarget":
		return "打开应用"
	case "askingUser":
		return "准备提问"
	case "coordinatingBots":
		return "协调 Bot"
	default:
		if detail != "" {
			return "调用 " + detail
		}
		return "调用工具"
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
