package engine

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func loadHookFixture(t *testing.T, rel string) map[string]any {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", "hooks", rel))
	if err != nil {
		t.Fatalf("读取 fixture %s 失败: %v", rel, err)
	}
	var raw map[string]any
	if err := json.Unmarshal(data, &raw); err != nil {
		t.Fatalf("解析 fixture %s 失败: %v", rel, err)
	}
	return raw
}

// 四家实测载荷的 callID 字段能力矩阵（fixtures 均来自真实运行采集的最小化脱敏载荷）：
//   - Claude Code: tool_use_id（call_*）恒有
//   - Codex:       tool_use_id（exec-*）恒有
//   - AGY:         toolCall.id（call_*）恒有
//   - Pi:          Extension 已补传 tool_use_id: event.toolCallId（call_*）恒有
//
// 四家原生载荷均能拿到 callID；缺 callID 时的 kind+detail FIFO 回退路径由下方 TestHookProgressMissingCallIDFIFO 覆盖。
func TestHookFixturesNormalizeAcrossIntegrations(t *testing.T) {
	type want struct {
		rel         string
		integration protocol.AgentIntegration
		kind        hookEventKind
		session     string
		model       string
		callID      string
		actionKind  string
		detail      string
		step        bool
	}
	cases := []struct {
		name string
		want want
	}{
		{
			name: "claude SessionStart 只带会话信息",
			want: want{rel: "claude/session_start.json", integration: protocol.IntegrationClaudeCode, kind: hookEventNone, session: "claude-session-1"},
		},
		{
			name: "claude UserPromptSubmit",
			want: want{rel: "claude/user_prompt_submit.json", integration: protocol.IntegrationClaudeCode, kind: hookEventUserPromptSubmit, session: "claude-session-1"},
		},
		{
			name: "claude PreToolUse Bash 优先取 description 摘要",
			want: want{rel: "claude/pre_tool_use_bash.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolStart, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_bash_1", actionKind: "runningCommand", detail: "Print hi", step: true},
		},
		{
			name: "claude PostToolUse Bash",
			want: want{rel: "claude/post_tool_use_bash.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolEnd, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_bash_1", actionKind: "runningCommand", detail: "Print hi", step: true},
		},
		{
			name: "claude PreToolUse Read",
			want: want{rel: "claude/pre_tool_use_read.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolStart, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_read_1", actionKind: "readingFile", detail: "note.txt", step: true},
		},
		{
			name: "claude PreToolUse Grep",
			want: want{rel: "claude/pre_tool_use_grep.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolStart, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_grep_1", actionKind: "searchingFiles", detail: "hello", step: true},
		},
		{
			name: "claude PreToolUse Glob",
			want: want{rel: "claude/pre_tool_use_glob.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolStart, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_glob_1", actionKind: "searchingFiles", detail: "*.txt", step: true},
		},
		{
			name: "claude PreToolUse WebSearch",
			want: want{rel: "claude/pre_tool_use_websearch.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolStart, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_web_1", actionKind: "searchingWeb", detail: "golang release", step: true},
		},
		{
			name: "claude PreToolUse Agent",
			want: want{rel: "claude/pre_tool_use_agent.json", integration: protocol.IntegrationClaudeCode, kind: hookEventToolStart, session: "claude-session-1", model: "claude-sonnet-4-6", callID: "call_agent_1", actionKind: "delegatingSubtask", detail: "read note", step: true},
		},
		{
			name: "claude Stop",
			want: want{rel: "claude/stop.json", integration: protocol.IntegrationClaudeCode, kind: hookEventStop, session: "claude-session-1", model: "claude-sonnet-4-6"},
		},
		{
			name: "codex SessionStart",
			want: want{rel: "codex/session_start.json", integration: protocol.IntegrationCodex, kind: hookEventNone, session: "codex-session-1", model: "gpt-6.3-astra"},
		},
		{
			name: "codex UserPromptSubmit",
			want: want{rel: "codex/user_prompt_submit.json", integration: protocol.IntegrationCodex, kind: hookEventUserPromptSubmit, session: "codex-session-1", model: "gpt-6.3-astra"},
		},
		{
			name: "codex PreToolUse Bash 带 tool_use_id",
			want: want{rel: "codex/pre_tool_use_bash.json", integration: protocol.IntegrationCodex, kind: hookEventToolStart, session: "codex-session-1", model: "gpt-6.3-astra", callID: "exec-call-bash-1", actionKind: "runningCommand", detail: "cat note.txt", step: true},
		},
		{
			name: "codex PostToolUse Bash",
			want: want{rel: "codex/post_tool_use_bash.json", integration: protocol.IntegrationCodex, kind: hookEventToolEnd, session: "codex-session-1", model: "gpt-6.3-astra", callID: "exec-call-bash-1", actionKind: "runningCommand", detail: "cat note.txt", step: true},
		},
		{
			name: "codex Stop",
			want: want{rel: "codex/stop.json", integration: protocol.IntegrationCodex, kind: hookEventStop, session: "codex-session-1", model: "gpt-6.3-astra"},
		},
		{
			name: "agy SessionStart 只带 conversationId/modelName",
			want: want{rel: "agy/session_start.json", integration: protocol.IntegrationAgy, kind: hookEventNone, session: "agy-conv-1", model: "gemini-4-neon-high"},
		},
		{
			name: "agy PreInvocation 归一化为 None 事件",
			want: want{rel: "agy/pre_invocation.json", integration: protocol.IntegrationAgy, kind: hookEventNone, session: "agy-conv-1", model: "gemini-4-neon-high"},
		},
		{
			name: "agy PreToolUse run_command 取 toolCall.id 与 toolSummary",
			want: want{rel: "agy/pre_tool_use_run_command.json", integration: protocol.IntegrationAgy, kind: hookEventToolStart, session: "agy-conv-1", model: "gemini-4-neon-high", callID: "call_agy_1", actionKind: "runningCommand", detail: "Print hi", step: true},
		},
		{
			name: "agy PostToolUse run_command",
			want: want{rel: "agy/post_tool_use_run_command.json", integration: protocol.IntegrationAgy, kind: hookEventToolEnd, session: "agy-conv-1", model: "gemini-4-neon-high", callID: "call_agy_1", actionKind: "runningCommand", detail: "Print hi", step: true},
		},
		{
			name: "agy Stop",
			want: want{rel: "agy/stop.json", integration: protocol.IntegrationAgy, kind: hookEventStop, session: "agy-conv-1", model: "gemini-4-neon-high"},
		},
		{
			name: "pi SessionStart",
			want: want{rel: "pi/session_start.json", integration: protocol.IntegrationPi, kind: hookEventNone, session: "pi-session-1", model: "auto/deepseek-flash"},
		},
		{
			name: "pi UserPromptSubmit",
			want: want{rel: "pi/user_prompt_submit.json", integration: protocol.IntegrationPi, kind: hookEventUserPromptSubmit, session: "pi-session-1", model: "auto/deepseek-flash"},
		},
		{
			name: "pi PreToolUse bash 直接翻译原始工具名",
			want: want{rel: "pi/pre_tool_use_bash.json", integration: protocol.IntegrationPi, kind: hookEventToolStart, session: "pi-session-1", model: "auto/deepseek-flash", callID: "call_pi_bash_1", actionKind: "runningCommand", detail: "cat note.txt", step: true},
		},
		{
			name: "pi PostToolUse bash 带 tool_use_id",
			want: want{rel: "pi/post_tool_use_bash.json", integration: protocol.IntegrationPi, kind: hookEventToolEnd, session: "pi-session-1", model: "auto/deepseek-flash", callID: "call_pi_bash_1", actionKind: "runningCommand", detail: "cat note.txt", step: true},
		},
		{
			name: "pi PreToolUse read 映射为 readingFile",
			want: want{rel: "pi/pre_tool_use_read.json", integration: protocol.IntegrationPi, kind: hookEventToolStart, session: "pi-session-1", model: "auto/deepseek-flash", callID: "call_pi_read_1", actionKind: "readingFile", detail: "note.txt", step: true},
		},
		{
			name: "pi Stop",
			want: want{rel: "pi/stop.json", integration: protocol.IntegrationPi, kind: hookEventStop, session: "pi-session-1", model: "auto/deepseek-flash"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ev := translateHookEvent(tc.want.integration, loadHookFixture(t, tc.want.rel))
			if ev.Kind != tc.want.kind || ev.SessionID != tc.want.session || ev.Model != tc.want.model || ev.CallID != tc.want.callID {
				t.Fatalf("事件字段不符: got=%+v want=%+v", ev, tc.want)
			}
			if tc.want.actionKind == "" {
				if ev.Action != nil {
					t.Fatalf("不应有动作: %+v", ev.Action)
				}
				return
			}
			if ev.Action == nil {
				t.Fatalf("缺少归一化动作")
			}
			detail := ""
			if ev.Action.Detail != nil {
				detail = *ev.Action.Detail
			}
			if ev.Action.Kind != tc.want.actionKind || detail != tc.want.detail || ev.Action.Step != tc.want.step {
				t.Fatalf("动作不符: kind=%s detail=%q step=%v want=%+v", ev.Action.Kind, detail, ev.Action.Step, tc.want)
			}
		})
	}
}

func TestNormalizeHookActionEdgeCases(t *testing.T) {
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "WebFetch", map[string]any{"url": "https://go.dev/doc/"}); act == nil || act.Kind != "searchingWeb" || act.Detail == nil || *act.Detail != "go.dev" {
		t.Fatalf("WebFetch 应提取域名: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "Grep", map[string]any{"query": "needle"}); act == nil || act.Kind != "searchingFiles" || act.Detail == nil || *act.Detail != "needle" {
		t.Fatalf("Grep 无 pattern 时应取 query: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "LS", map[string]any{"path": "/repo/pkg"}); act == nil || act.Kind != "searchingFiles" || act.Detail == nil || *act.Detail != "/repo/pkg" {
		t.Fatalf("LS 应取路径: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "Task", map[string]any{"Role": "Reviewer"}); act == nil || act.Kind != "delegatingSubtask" || act.Detail == nil || *act.Detail != "Reviewer" {
		t.Fatalf("Task 应优先取 Role: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationAgy, "run_command", map[string]any{"CommandLine": "go test ./...", "toolSummary": "Run tests"}); act == nil || act.Kind != "runningCommand" || act.Detail == nil || *act.Detail != "Run tests" {
		t.Fatalf("run_command 应优先取 toolSummary: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "TodoWrite", map[string]any{}); act != nil {
		t.Fatalf("update_steps 不计步不写步骤: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationAgy, "manage_task", map[string]any{}); act != nil {
		t.Fatalf("manage_task 不计步不写步骤: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "mcp__lulubot__reply", map[string]any{}); act == nil || act.Kind != "preparingReply" || act.Step {
		t.Fatalf("preparingReply 不计步: %+v", act)
	}
	if act := normalizeHookAction(protocol.IntegrationClaudeCode, "mcp__lulubot__memory_search", map[string]any{}); act == nil || act.Kind != "accessingMemory" || !act.Step {
		t.Fatalf("memory_search 应映射 accessingMemory: %+v", act)
	}
}

func newHookProgressEnv(t *testing.T, agent protocol.ExternalAgent) (*Engine, protocol.Bot, mcp.Caller) {
	t.Helper()
	e, _ := newAuditEngine(t)
	bot, err := e.createLead(agent)
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	caller := installTestThreadCaller(t, e, bot.ID)
	return e, bot, caller
}

func seedHookRunningTask(t *testing.T, e *Engine, bot protocol.Bot, taskID string) {
	t.Helper()
	now := protocol.NewTimestamp(time.Now())
	tk := protocol.DispatchTask{
		ID: taskID, BotID: bot.ID, BotName: bot.Name, Prompt: "测试任务", ThreadID: bot.ID,
		CreatedAt: now, Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	upsertMemTestTask(t, e, tk)
}

func snapshotHookTask(e *Engine, taskID string) protocol.DispatchTask {
	var out protocol.DispatchTask
	e.doSync(func() {
		for _, tk := range e.tasks {
			if tk.ID == taskID {
				out = tk
				break
			}
		}
	})
	return out
}

func snapshotHookActivity(e *Engine, threadID string) (protocol.BotActivity, bool) {
	var out protocol.BotActivity
	var ok bool
	e.doSync(func() {
		out, ok = e.threadActivities[threadID]
	})
	return out, ok
}

func sendClaudeHook(t *testing.T, e *Engine, botID, terminal, event, toolName, callID string, input map[string]any) {
	t.Helper()
	payload := map[string]any{
		"hook_event_name": event,
		"session_id":      "claude-session-1",
		"model":           "claude-sonnet-4-6",
		"tool_name":       toolName,
		"tool_input":      input,
	}
	if callID != "" {
		payload["tool_use_id"] = callID
	}
	raw, _ := json.Marshal(payload)
	e.handleHook(botID, terminal, raw)
}

func TestHookProgressOutOfOrderEndBeforeStart(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-ooo")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "call_x", map[string]any{"file_path": "/repo/a.go"})
	tk := snapshotHookTask(e, "task-ooo")
	if len(tk.Steps) != 1 {
		t.Fatalf("Post 先于 Pre 应直接写入已结束步骤: %+v", tk.Steps)
	}
	step := tk.Steps[0]
	if step.ID != "call_x" || step.Kind != "readingFile" || step.Detail != "a.go" || step.EndedAt == nil || !step.EndedAt.Equal(step.CreatedAt) {
		t.Fatalf("已结束步骤字段不符: %+v", step)
	}
	act, ok := snapshotHookActivity(e, bot.ID)
	if !ok || act.Kind != "thinking" || act.PreviousKind == nil || *act.PreviousKind != "readingFile" || act.Step == nil || *act.Step != 1 {
		t.Fatalf("Post 后实时行应为思考态并保留上一步: %+v", act)
	}
	// 后到的 Pre 见同 callID 已存在则忽略
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_x", map[string]any{"file_path": "/repo/a.go"})
	tk = snapshotHookTask(e, "task-ooo")
	if len(tk.Steps) != 1 || tk.Steps[0].EndedAt == nil {
		t.Fatalf("重复 Pre 不应改写已存在步骤: %+v", tk.Steps)
	}
	if act2, _ := snapshotHookActivity(e, bot.ID); act2.Kind != "thinking" {
		t.Fatalf("重复 Pre 不应把实时行改回工具态: %+v", act2)
	}
	// 重复 End 幂等
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "call_x", map[string]any{"file_path": "/repo/a.go"})
	if tk = snapshotHookTask(e, "task-ooo"); len(tk.Steps) != 1 {
		t.Fatalf("重复 End 不应追加步骤: %+v", tk.Steps)
	}
}

// 回退路径：部分旧载荷或异常场景缺少原生 callID 时，以 kind+detail FIFO 匹配本轮最早未结束步骤。
func TestHookProgressMissingCallIDFIFO(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-fifo")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "", map[string]any{"file_path": "/repo/a.go"})
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "", map[string]any{"file_path": "/repo/a.go"})
	tk := snapshotHookTask(e, "task-fifo")
	if len(tk.Steps) != 2 || tk.Steps[0].EndedAt != nil || tk.Steps[1].EndedAt != nil {
		t.Fatalf("缺 callID 两次 Start 应写入两条未结束步骤: %+v", tk.Steps)
	}
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "", map[string]any{"file_path": "/repo/a.go"})
	tk = snapshotHookTask(e, "task-fifo")
	if tk.Steps[0].EndedAt == nil || tk.Steps[1].EndedAt != nil {
		t.Fatalf("缺 callID 的 End 应按 kind+detail FIFO 匹配最早一条未结束步骤: %+v", tk.Steps)
	}
	act, ok := snapshotHookActivity(e, bot.ID)
	if !ok || act.Kind != "readingFile" || act.Detail == nil || *act.Detail != "a.go" || act.Step == nil || *act.Step != 2 || act.ActiveCount != nil {
		t.Fatalf("仍有未结束步骤时应继续展示该工具动作并保留步数 2: %+v", act)
	}
	// 匹配不上时不得伪造步骤（仍有未结束步骤时实时行继续展示未结束工具）
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Bash", "", map[string]any{"command": "echo unmatched"})
	tk = snapshotHookTask(e, "task-fifo")
	if len(tk.Steps) != 2 || tk.Steps[1].EndedAt != nil {
		t.Fatalf("匹配不上时不得伪造步骤: %+v", tk.Steps)
	}
	act, _ = snapshotHookActivity(e, bot.ID)
	if act.Kind != "readingFile" || act.Detail == nil || *act.Detail != "a.go" || act.ActiveCount != nil {
		t.Fatalf("匹配不上的 End 不应覆盖仍在运行步骤的实时行: %+v", act)
	}
}

func TestHookProgressTruncationAndBackfillWithinWindow(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-cap")
	for i := 0; i < maxStepsPerTask+5; i++ {
		sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", fmt.Sprintf("call_%d", i), map[string]any{"file_path": fmt.Sprintf("/repo/f%d.go", i)})
	}
	tk := snapshotHookTask(e, "task-cap")
	if len(tk.Steps) != maxStepsPerTask {
		t.Fatalf("步骤应截断为 %d 条，实际 %d", maxStepsPerTask, len(tk.Steps))
	}
	if tk.Steps[0].ID != "call_5" || tk.Steps[len(tk.Steps)-1].ID != fmt.Sprintf("call_%d", maxStepsPerTask+4) {
		t.Fatalf("应保留最新 200 条步骤: first=%s last=%s", tk.Steps[0].ID, tk.Steps[len(tk.Steps)-1].ID)
	}
	// 截断后仍在窗口内的 callID 可回填 endedAt
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "call_100", map[string]any{"file_path": "/repo/f100.go"})
	tk = snapshotHookTask(e, "task-cap")
	idx := findStepIndexByCallID(tk.Steps, "call_100")
	if idx < 0 || tk.Steps[idx].EndedAt == nil {
		t.Fatalf("截断后窗口内 callID 未回填 endedAt: idx=%d step=%+v", idx, tk.Steps)
	}
	if len(tk.Steps) != maxStepsPerTask {
		t.Fatalf("回填不应改变步骤条数: %d", len(tk.Steps))
	}
}

func TestHookProgressFollowUpContinuesAndNewTaskResets(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-follow")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_1", map[string]any{"file_path": "/repo/tool_a.go"})
	rawPrompt, _ := json.Marshal(map[string]any{"hook_event_name": "UserPromptSubmit", "session_id": "claude-session-1"})
	e.handleHook(bot.ID, caller.TerminalName, rawPrompt)
	act, ok := snapshotHookActivity(e, bot.ID)
	if !ok || act.Step == nil || *act.Step != 1 {
		t.Fatalf("UserPromptSubmit 不应把 followup 步数归零: %+v", act)
	}
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_2", map[string]any{"file_path": "/repo/tool_b.go"})
	act, _ = snapshotHookActivity(e, bot.ID)
	if act.Step == nil || *act.Step != 2 {
		t.Fatalf("followup 后续步骤应续计为 2: %+v", act)
	}
	// 新任务自动从 1 开始
	e.doSync(func() {
		for i := range e.tasks {
			if e.tasks[i].ID == "task-follow" {
				e.tasks[i].Status = protocol.TaskStatusCompleted
			}
		}
	})
	seedHookRunningTask(t, e, bot, "task-next")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_3", map[string]any{"file_path": "/repo/tool_c.go"})
	act, _ = snapshotHookActivity(e, bot.ID)
	if act.Step == nil || *act.Step != 1 {
		t.Fatalf("新任务步数应从 1 开始: %+v", act)
	}
}

func TestHookProgressActiveCountResetsOnNewTurn(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-active")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_a", map[string]any{"file_path": "/repo/a.go"})
	if act, _ := snapshotHookActivity(e, bot.ID); act.ActiveCount != nil {
		t.Fatalf("单工具不应填写 activeCount: %+v", act)
	}
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_b", map[string]any{"file_path": "/repo/b.go"})
	if act, _ := snapshotHookActivity(e, bot.ID); act.ActiveCount == nil || *act.ActiveCount != 2 {
		t.Fatalf("并行 2 个工具应填写 activeCount=2: %+v", act)
	}
	// 模拟 Esc 中断丢包：未收到 End 的前提下开启新一轮
	time.Sleep(5 * time.Millisecond)
	rawPrompt, _ := json.Marshal(map[string]any{"hook_event_name": "UserPromptSubmit", "session_id": "claude-session-1"})
	e.handleHook(bot.ID, caller.TerminalName, rawPrompt)
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_c", map[string]any{"file_path": "/repo/c.go"})
	if act, _ := snapshotHookActivity(e, bot.ID); act.ActiveCount != nil {
		t.Fatalf("中断遗留的未结束步骤不应计入 activeCount: %+v", act)
	}
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_d", map[string]any{"file_path": "/repo/d.go"})
	if act, _ := snapshotHookActivity(e, bot.ID); act.ActiveCount == nil || *act.ActiveCount != 2 {
		t.Fatalf("本轮并行 2 个工具 activeCount 应为 2: %+v", act)
	}
}

func TestClearThreadProgressLockedBatchSingleBroadcast(t *testing.T) {
	e, _ := newAuditEngine(t)
	// 直接验证单线程清理语义：重复清理第二次返回 false
	e.doSync(func() {
		e.threadActivities["ghost-1"] = protocol.BotActivity{BotID: "ghost-1", Kind: "thinking", UpdatedAt: protocol.NowTimestamp()}
		e.threadProgress["ghost-1"] = &threadProgressState{TaskID: "t1", Seq: 2, TurnStartedAt: time.Now()}
		if !e.clearThreadProgressLocked("ghost-1") {
			t.Fatal("首次清理应返回有变更")
		}
		if e.clearThreadProgressLocked("ghost-1") {
			t.Fatal("重复清理应返回无变更")
		}
	})

	// 批量清理（reload 清理已不存在的线程）只广播一次 threadActivities
	var cursor protocol.EventCursor
	e.doSync(func() {
		e.threadActivities["ghost-a"] = protocol.BotActivity{BotID: "ghost-a", Kind: "thinking", UpdatedAt: protocol.NowTimestamp()}
		e.threadActivities["ghost-b"] = protocol.BotActivity{BotID: "ghost-b", Kind: "thinking", UpdatedAt: protocol.NowTimestamp()}
		e.threadProgress["ghost-a"] = &threadProgressState{TaskID: "ta", Seq: 1, TurnStartedAt: time.Now()}
		e.threadProgress["ghost-b"] = &threadProgressState{TaskID: "tb", Seq: 1, TurnStartedAt: time.Now()}
		cursor = e.eventLog.Cursor()
	})
	// 复用 MethodReload 的清理循环：通过 reloadLocked + prune 逻辑（与 engine_rpc 一致）验证合并广播
	e.doSync(func() {
		e.reloadLocked(true)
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
	})
	events, ok := e.eventLog.EventsAfter(cursor)
	if !ok {
		t.Fatal("读取事件日志失败")
	}
	count := 0
	for _, raw := range events {
		var env struct {
			Event string `json:"event"`
		}
		if json.Unmarshal(raw, &env) == nil && env.Event == protocol.EventThreadActivities {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("批量清理应只广播一次 threadActivities，实际 %d 次", count)
	}
}

func TestHookProgressParallelToolEndKeepsRunningTool(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-parallel")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_a", map[string]any{"file_path": "/repo/a.go"})
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_b", map[string]any{"file_path": "/repo/b.go"})
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_c", map[string]any{"file_path": "/repo/c.go"})
	if act, _ := snapshotHookActivity(e, bot.ID); act.ActiveCount == nil || *act.ActiveCount != 3 {
		t.Fatalf("三工具并行 activeCount 应为 3: %+v", act)
	}

	// A 结束：仍有 B/C 未结束，实时行保持最新仍在运行的 C 动作而不是 thinking
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "call_a", map[string]any{"file_path": "/repo/a.go"})
	act, ok := snapshotHookActivity(e, bot.ID)
	if !ok || act.Kind != "readingFile" || act.Detail == nil || *act.Detail != "c.go" || act.ActiveCount == nil || *act.ActiveCount != 2 || act.Step == nil || *act.Step != 3 {
		t.Fatalf("A 结束应继续展示 C 且 activeCount=2: %+v", act)
	}

	// B 结束：仅剩 C，activeCount 清空
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "call_b", map[string]any{"file_path": "/repo/b.go"})
	act, _ = snapshotHookActivity(e, bot.ID)
	if act.Kind != "readingFile" || act.Detail == nil || *act.Detail != "c.go" || act.ActiveCount != nil || act.Step == nil || *act.Step != 3 {
		t.Fatalf("B 结束应继续展示 C 且 activeCount=nil: %+v", act)
	}

	// C 结束：全部结束，切回 thinking 并保留 previous
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PostToolUse", "Read", "call_c", map[string]any{"file_path": "/repo/c.go"})
	act, _ = snapshotHookActivity(e, bot.ID)
	if act.Kind != "thinking" || act.PreviousKind == nil || *act.PreviousKind != "readingFile" || act.PreviousDetail == nil || *act.PreviousDetail != "c.go" || act.ActiveCount != nil {
		t.Fatalf("C 结束应切回 thinking 且 activeCount=nil: %+v", act)
	}
}

func TestBackfillGraceToolEndOnlyPendingTask(t *testing.T) {
	e, bot, caller := newHookProgressEnv(t, protocol.BuiltinAgents()[0])
	seedHookRunningTask(t, e, bot, "task-pending")
	sendClaudeHook(t, e, bot.ID, caller.TerminalName, "PreToolUse", "Read", "call_p", map[string]any{"file_path": "/repo/p.go"})
	ev := translateHookEvent(protocol.IntegrationClaudeCode, map[string]any{
		"hook_event_name": "PostToolUse",
		"tool_name":       "Read",
		"tool_input":      map[string]any{"file_path": "/repo/p.go"},
		"tool_use_id":     "call_p",
	})
	e.doSync(func() { e.backfillGraceToolEndLocked(bot.ID, ev, time.Now().UTC()) })
	tk := snapshotHookTask(e, "task-pending")
	if len(tk.Steps) != 1 || tk.Steps[0].EndedAt == nil {
		t.Fatalf("未结单任务应按 callID 回填 endedAt（随结单/停机落盘）: %+v", tk.Steps)
	}

	// 已结单落盘任务不回填（仅在内存改动会在重启后丢失 endedAt）
	now := protocol.NewTimestamp(time.Now())
	done := protocol.DispatchTask{
		ID: "task-completed", BotID: bot.ID, BotName: bot.Name, Prompt: "已完成任务", ThreadID: bot.ID,
		CreatedAt: now, Status: protocol.TaskStatusCompleted,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{},
		Steps: []protocol.TaskStep{{ID: "call_done", Kind: "readingFile", Detail: "done.go", CreatedAt: now}},
	}
	upsertMemTestTask(t, e, done)
	doneEv := translateHookEvent(protocol.IntegrationClaudeCode, map[string]any{
		"hook_event_name": "PostToolUse",
		"tool_name":       "Read",
		"tool_input":      map[string]any{"file_path": "/repo/done.go"},
		"tool_use_id":     "call_done",
	})
	e.doSync(func() { e.backfillGraceToolEndLocked(bot.ID, doneEv, time.Now().UTC()) })
	gotDone := snapshotHookTask(e, "task-completed")
	if len(gotDone.Steps) != 1 || gotDone.Steps[0].EndedAt != nil {
		t.Fatalf("已结单任务不得仅改内存回填 endedAt: %+v", gotDone.Steps)
	}
}
