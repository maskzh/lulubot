package engine_test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// graceStateRunner 允许测试控制终端上报的状态与前台命令，其余命令委托给 mockHerdrRunner。
type graceStateRunner struct {
	base   *mockHerdrRunner
	mu     sync.Mutex
	state  string
	fgName string
	fgArgv []string
}

func (r *graceStateRunner) setState(state string) {
	r.mu.Lock()
	r.state = state
	r.mu.Unlock()
}

func (r *graceStateRunner) Run(ctx context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) >= 2 && spec.Args[0] == "get" {
		term := spec.Args[1]
		r.base.mu.Lock()
		live := r.base.liveTerms[term]
		turn := r.base.turns[term]
		r.base.mu.Unlock()
		if live && turn > 0 {
			r.mu.Lock()
			state, fgName, fgArgv := r.state, r.fgName, r.fgArgv
			r.mu.Unlock()
			status := `{}`
			switch state {
			case "", protocol.BotStateWorking:
				status = `{"state":"working"}`
			case protocol.BotStateIdle:
				status = `{"state":"idle"}`
			case protocol.BotStateBlocked:
				status = `{"state":"blocked","kind":"question","msg":"需要确认"}`
			case protocol.BotStateRunning:
				status = `{}`
			}
			fg := ""
			if fgName != "" {
				argvJSON, _ := json.Marshal(fgArgv)
				fg = fmt.Sprintf(`,"foreground":{"name":%q,"argv":%s}`, fgName, argvJSON)
			}
			return fmt.Sprintf(`{"name":%q,"state":"live","status":%s,"turn":%d%s}`, term, status, turn, fg), nil
		}
	}
	return r.base.Run(ctx, spec)
}

func (r *graceStateRunner) StartStream(ctx context.Context, spec rt.CommandSpec) (rt.StreamProcess, error) {
	return r.base.StartStream(ctx, spec)
}

func newGraceStateTestEnv(t *testing.T, grace time.Duration, state string) (*testHarness, *unixRPCClient, *graceStateRunner) {
	t.Helper()
	root := newShortRoot(t, "lg-")
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	base := newMockHerdrRunner()
	runner := &graceStateRunner{base: base, state: state}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-grace",
		Timings: &rt.Timings{
			SessionReadyWait:       20 * time.Millisecond,
			SessionReadyPoll:       5 * time.Millisecond,
			UnreportedStartupWait:  5 * time.Millisecond,
			DeliverySampleInterval: 5 * time.Millisecond,
			StableSamplesRequired:  2,
			DeliverySamples:        5,
			InitialDeliveryAttempt: 1,
		},
	})
	st := mustOpenTestStore(t, root)
	eng := engine.New(st, engine.Options{
		Build:                  "grace-test",
		HomeDirectory:          root,
		Runtime:                herdr,
		DisableEventFollower:   true,
		DisableScheduleLoop:    true,
		Secrets:                secrets.New(secrets.NewMemoryStore(nil), nil),
		RenderCardTimeout:      5 * time.Second,
		TurnSettleDuration:     50 * time.Millisecond,
		PostReplyGraceDuration: grace,
		ScheduleCheckInterval:  50 * time.Millisecond,
		AgentInstalledLookup:   func(string) bool { return true },
		RexInstalledDetector:   func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := newShortSocketPath(t, "lg-*")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:       sock,
		Build:            "grace-test",
		ArtifactStore:    st.ArtifactStore(),
		Handler:          eng,
		MacInvokeTimeout: 1 * time.Second,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	t.Cleanup(func() {
		srv.Close()
		eng.Stop()
	})
	h := &testHarness{t: t, root: root, sock: sock, store: st, runner: base, eng: eng, srv: srv}
	c := h.dialUnix(protocol.ClientKindTool)
	return h, c, runner
}

func graceTestState(c *unixRPCClient, threadID string) string {
	snap := c.call(protocol.MethodSnapshot, nil)
	if snap.Snapshot == nil {
		c.t.Fatalf("snapshot 失败: %+v", snap)
	}
	return snap.Snapshot.Snapshot.ThreadStatuses[threadID].State
}

// TestProjectThreadLateOwnMCPHooksKeepPostReplyGrace 验证项目会话静默窗口内迟到的自家 LuluBot MCP Hook 不打断隐藏，
// 第三方工具与普通工具仍必须立刻恢复 working 并写入活动。
func TestProjectThreadLateOwnMCPHooksKeepPostReplyGrace(t *testing.T) {
	h, c, _ := newGraceStateTestEnv(t, 10*time.Second, protocol.BotStateWorking)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "静默竞态项目", nil, lead.ID)
	thread := createProjectThread(t, c, lead.ID, "项目用户会话", &project.ID, nil)

	enterGrace := func(prompt string) string {
		t.Helper()
		before := len(threadMessages(h, h.runner, thread.ID))
		if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
			"threadId": thread.ID, "prompt": prompt, "displayPrompt": prompt,
		}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("投递项目会话消息失败: %+v", r)
		}
		waitUntil(t, 2*time.Second, "项目会话任务送达", func() bool {
			return len(threadMessages(h, h.runner, thread.ID)) > before
		})
		th := loadThread(t, h, thread.ID)
		if th.Run == nil || th.Run.TerminalName == "" {
			t.Fatalf("项目会话缺少运行终端: %+v", th)
		}
		task, ok := runningTaskOnThread(h, thread.ID)
		if !ok {
			t.Fatalf("项目会话应有运行中任务")
		}
		args, _ := json.Marshal(map[string]any{"task_id": task.ID, "text": "已回复"})
		if r := c.call(protocol.MethodMCPCall, map[string]any{
			"botId": lead.ID, "sessionKey": th.Run.TerminalName, "tool": "reply", "arguments": string(args),
		}); r.Kind != protocol.ReplyKindText {
			t.Fatalf("项目会话 reply 失败: %+v", r)
		}
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, thread.ID); got != protocol.BotStateIdle {
			t.Fatalf("reply 后静默窗口内应隐藏为 idle，实际: %s", got)
		}
		return th.Run.TerminalName
	}
	sendHook := func(term string, payload string) {
		t.Helper()
		if r := c.call(protocol.MethodHook, map[string]any{
			"botId": lead.ID, "sessionKey": term, "payload": []byte(payload),
		}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("hook 失败: %+v", r)
		}
	}

	term := enterGrace("任务 1：迟到自家 MCP Hook")
	negatives := []struct {
		name    string
		payload string
	}{
		{"Claude Code reply", `{"hook_event_name":"PreToolUse","tool_name":"mcp__lulubot__reply","tool_input":{}}`},
		{"Claude Code post", `{"hook_event_name":"PreToolUse","tool_name":"mcp__lulubot__post","tool_input":{}}`},
		{"Codex 双前缀大小写", `{"hook_event_name":"PreToolUse","tool_name":"MCP__LULUBOT_LULUBOT__reply","tool_input":{}}`},
		{"AGY toolCall reply", `{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"lulubot_lulubot","ToolName":"reply"}}}`},
		{"AGY toolCall post", `{"toolCall":{"name":"call_mcp_tool","args":{"ServerName":"lulubot_lulubot","ToolName":"post"}}}`},
		{"AGY tool_name post", `{"hook_event_name":"PreToolUse","tool_name":"call_mcp_tool","tool_input":{"server_name":"lulubot","ToolName":"post"}}`},
		{"Pi 裸名 reply", `{"hook_event_name":"PreToolUse","tool_name":"reply","tool_input":{}}`},
	}
	for _, tc := range negatives {
		sendHook(term, tc.payload)
		if got := graceTestState(c, thread.ID); got != protocol.BotStateIdle {
			t.Fatalf("%s 不应打断静默窗口，实际状态: %s", tc.name, got)
		}
		snap := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
		if act, ok := snap.ThreadActivities[thread.ID]; ok {
			t.Fatalf("%s 不应写入活动，实际: %+v", tc.name, act)
		}
	}

	// 正对照 1：普通工具 Bash 必须立刻打破静默窗口
	term = enterGrace("任务 2：Bash 正对照")
	sendHook(term, `{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git status"}}`)
	if got := graceTestState(c, thread.ID); got != protocol.BotStateWorking {
		t.Fatalf("Bash 应立刻打破静默窗口恢复 working，实际: %s", got)
	}
	snap := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if act, ok := snap.ThreadActivities[thread.ID]; !ok || act.Kind != "runningCommand" {
		t.Fatalf("Bash 应写入活动，实际: %+v (ok=%v)", act, ok)
	}

	// 正对照 2：第三方 MCP 工具（即使名字以 _reply 结尾）必须立刻打破静默窗口
	term = enterGrace("任务 3：第三方 MCP 正对照")
	sendHook(term, `{"hook_event_name":"PreToolUse","tool_name":"mcp__slack__slack_reply","tool_input":{}}`)
	if got := graceTestState(c, thread.ID); got != protocol.BotStateWorking {
		t.Fatalf("第三方 MCP 工具应立刻打破静默窗口恢复 working，实际: %s", got)
	}
	snap = c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if _, ok := snap.ThreadActivities[thread.ID]; !ok {
		t.Fatalf("第三方 MCP 工具应写入活动")
	}
}

// TestPostReplyGraceJitterAndRunningHidden 验证静默期内同回合 idle -> working 抖动保持隐藏，running 状态同样暂隐为 idle。
func TestPostReplyGraceJitterAndRunningHidden(t *testing.T) {
	t.Run("同回合 idle 后 working 抖动仍保持 idle", func(t *testing.T) {
		h, c, runner := newGraceStateTestEnv(t, 10*time.Second, protocol.BotStateWorking)
		lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
		term := enterMainThreadGrace(t, h, c, lead, "抖动测试")
		_ = term

		runner.setState(protocol.BotStateIdle)
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateIdle {
			t.Fatalf("同回合 idle 刷新后应保持 idle，实际: %s", got)
		}
		runner.setState(protocol.BotStateWorking)
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateIdle {
			t.Fatalf("同回合 working 抖动应继续隐藏为 idle，实际: %s", got)
		}
	})

	t.Run("running 在结单入口和刷新均暂隐为 idle", func(t *testing.T) {
		h, c, runner := newGraceStateTestEnv(t, 10*time.Second, protocol.BotStateWorking)
		lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
		before := len(threadMessages(h, h.runner, lead.ID))
		if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
			"threadId": lead.ID, "prompt": "running 状态测试", "displayPrompt": "running 状态测试",
		}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("投递失败: %+v", r)
		}
		waitUntil(t, 2*time.Second, "任务送达", func() bool {
			return len(threadMessages(h, h.runner, lead.ID)) > before
		})
		th := loadThread(t, h, lead.ID)
		term := th.Run.TerminalName

		runner.setState(protocol.BotStateRunning)
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateRunning {
			t.Fatalf("前置状态应为 running，实际: %s", got)
		}
		task, ok := runningTaskOnThread(h, lead.ID)
		if !ok {
			t.Fatalf("应有运行中任务")
		}
		args, _ := json.Marshal(map[string]any{"task_id": task.ID, "text": "已回复"})
		if r := c.call(protocol.MethodMCPCall, map[string]any{
			"botId": lead.ID, "sessionKey": term, "tool": "reply", "arguments": string(args),
		}); r.Kind != protocol.ReplyKindText {
			t.Fatalf("reply 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateIdle {
			t.Fatalf("结单入口应把 running 暂隐为 idle，实际: %s", got)
		}
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateIdle {
			t.Fatalf("静默期内刷新 running 应继续暂隐为 idle，实际: %s", got)
		}
	})
}

// TestPostReplyGraceBlockedAndExpiry 验证 blocked 穿透立即撤窗显示 blocked，窗口到期后仍在 working 自动恢复显示。
func TestPostReplyGraceBlockedAndExpiry(t *testing.T) {
	t.Run("blocked 立即撤窗并显示 blocked", func(t *testing.T) {
		h, c, runner := newGraceStateTestEnv(t, 10*time.Second, protocol.BotStateWorking)
		lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
		enterMainThreadGrace(t, h, c, lead, "blocked 测试")

		runner.setState(protocol.BotStateBlocked)
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateBlocked {
			t.Fatalf("blocked 应立即穿透显示 blocked，实际: %s", got)
		}
		// 撤窗后同回合 working 不再隐藏
		runner.setState(protocol.BotStateWorking)
		if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("refreshBotStates 失败: %+v", r)
		}
		if got := graceTestState(c, lead.ID); got != protocol.BotStateWorking {
			t.Fatalf("blocked 撤窗后 working 应正常显示，实际: %s", got)
		}
	})

	t.Run("到期后仍在 working 自动恢复显示", func(t *testing.T) {
		h, c, runner := newGraceStateTestEnv(t, 250*time.Millisecond, protocol.BotStateWorking)
		lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
		enterMainThreadGrace(t, h, c, lead, "到期恢复测试")
		_ = runner
		waitUntil(t, 2*time.Second, "静默窗口到期后恢复 working", func() bool {
			return graceTestState(c, lead.ID) == protocol.BotStateWorking
		})
	})
}

// enterMainThreadGrace 在主会话投递任务并 reply 进入静默窗口，返回当前终端名。
func enterMainThreadGrace(t *testing.T, h *testHarness, c *unixRPCClient, lead protocol.Bot, prompt string) string {
	t.Helper()
	before := len(threadMessages(h, h.runner, lead.ID))
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": prompt, "displayPrompt": prompt,
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "任务送达", func() bool {
		return len(threadMessages(h, h.runner, lead.ID)) > before
	})
	th := loadThread(t, h, lead.ID)
	if th.Run == nil || th.Run.TerminalName == "" {
		t.Fatalf("主会话缺少运行终端: %+v", th)
	}
	task, ok := runningTaskOnThread(h, lead.ID)
	if !ok {
		t.Fatalf("主会话应有运行中任务")
	}
	args, _ := json.Marshal(map[string]any{"task_id": task.ID, "text": "已回复"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "sessionKey": th.Run.TerminalName, "tool": "reply", "arguments": string(args),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("refreshBotStates 失败: %+v", r)
	}
	if got := graceTestState(c, lead.ID); got != protocol.BotStateIdle {
		t.Fatalf("reply 后应先隐藏为 idle，实际: %s", got)
	}
	return th.Run.TerminalName
}
