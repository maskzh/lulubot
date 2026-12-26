package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func newReclaimHarness(t *testing.T) *testHarness {
	t.Helper()
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newMockHerdrRunner()
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-reclaim",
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
	st := store.NewFileStore(root)
	eng := engine.New(st, engine.Options{
		Build:                 "reclaim-test",
		HomeDirectory:         root,
		Runtime:               herdr,
		DisableEventFollower:  true,
		DisableScheduleLoop:   false,
		ScheduleCheckInterval: 25 * time.Millisecond,
		IdleReclaimDuration:   20 * time.Millisecond,
		IdleReclaimCheckEvery: 20 * time.Millisecond,
		Secrets:               secrets.New(secrets.NewMemoryStore(nil), nil),
		RenderCardTimeout:     5 * time.Second,
		TurnSettleDuration:    50 * time.Millisecond,
		AgentInstalledLookup:  func(string) bool { return true },
		RexInstalledDetector:  func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sock,
		Build:                 "reclaim-test",
		GeneratedContentStore: st.GeneratedContentStore(),
		Handler:               eng,
		MacInvokeTimeout:      1 * time.Second,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	eng.SetMacInvoker(srv.InvokeMac)
	t.Cleanup(func() {
		srv.Close()
		eng.Stop()
	})
	return &testHarness{t: t, root: root, sock: sock, store: st, runner: runner, eng: eng, srv: srv}
}

func TestReclaimRetriesFailedStop(t *testing.T) {
	h := newReclaimHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "触发空闲回收重试", "displayPrompt": "触发空闲回收重试"})
	waitUntil(t, 2*time.Second, "首条消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 1 })
	var taskID string
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == bot.ID {
			taskID = tk.ID
		}
	}
	replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": "已完成"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "任务已结单", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == bot.ID && protocol.IsPendingTaskStatus(tk.Status) {
				return false
			}
		}
		return true
	})

	// 构造空闲已久的主会话，并让第 1 次 kill 失败且终端仍存活
	h.runner.mu.Lock()
	h.runner.liveTerms[defaultThreadTerminal(bot.ID)] = true
	h.runner.statusSinceMS[defaultThreadTerminal(bot.ID)] = time.Now().Add(-2 * time.Hour).UnixMilli()
	h.runner.killFailRemaining = 1
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 3*time.Second, "回收循环重试并成功停止终端", func() bool {
		h.runner.mu.Lock()
		defer h.runner.mu.Unlock()
		return h.runner.killAttempts >= 2 && !h.runner.liveTerms[defaultThreadTerminal(bot.ID)]
	})
	h.runner.mu.Lock()
	defer h.runner.mu.Unlock()
	if h.runner.killFailures != 1 {
		t.Fatalf("应观察到 1 次 kill 失败并触发重试，实际失败 %d 次、总尝试 %d 次", h.runner.killFailures, h.runner.killAttempts)
	}
}

func TestColdStartHistory(t *testing.T) {
	agents := []protocol.ExternalAgent{
		protocol.BuiltinAgents()[1],
		protocol.BuiltinAgents()[2],
	}
	for _, agent := range agents {
		t.Run(string(agent.Integration), func(t *testing.T) {
			h := newTestHarness(t, false)
			c := h.dialUnix(protocol.ClientKindTool)
			bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": agent}).Bot)

			_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "第一轮问题", "displayPrompt": "第一轮问题"})
			waitUntil(t, 2*time.Second, "第一轮消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 1 })
			if strings.Contains(botMessages(h, h.runner, bot.ID)[0], "第一轮回答") {
				t.Fatalf("首次冷启动不应补注不存在的历史答复")
			}
			var taskID string
			for _, tk := range h.store.LoadTasks() {
				if tk.BotID == bot.ID {
					taskID = tk.ID
				}
			}
			replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": "第一轮回答"})
			if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
				t.Fatalf("reply 失败: %+v", r)
			}

			// 模拟终端退出且未记录外部会话 ID，触发 Codex / AGY 冷启动
			h.runner.mu.Lock()
			delete(h.runner.liveTerms, defaultThreadTerminal(bot.ID))
			h.runner.runCalls = nil
			h.runner.mu.Unlock()

			_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "第二轮问题", "displayPrompt": "第二轮问题"})
			waitUntil(t, 2*time.Second, "第二轮消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 2 })
			second := botMessages(h, h.runner, bot.ID)[1]
			for _, want := range []string{"第一轮问题", "第一轮回答", "第二轮问题"} {
				if !strings.Contains(second, want) {
					t.Fatalf("冷启动首条消息缺少上下文 %q:\n%s", want, second)
				}
			}

			h.runner.mu.Lock()
			var launched string
			if len(h.runner.runCalls) > 0 {
				launched = strings.Join(h.runner.runCalls[len(h.runner.runCalls)-1], " ")
			}
			h.runner.mu.Unlock()
			if launched == "" {
				t.Fatalf("未记录到冷启动命令")
			}
			if strings.Contains(launched, "--last") || strings.Contains(launched, "--continue") || strings.Contains(launched, " resume ") || strings.Contains(launched, "--conversation") {
				t.Fatalf("冷启动命令不应包含最近会话恢复参数: %s", launched)
			}
		})
	}
}

func prepareColdStartHistory(t *testing.T, h *testHarness, c *unixRPCClient, agent protocol.ExternalAgent, prompt, reply string) protocol.Bot {
	t.Helper()
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": agent}).Bot)
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": prompt, "displayPrompt": prompt})
	waitUntil(t, 2*time.Second, "首条消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 1 })
	var taskID string
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == bot.ID {
			taskID = tk.ID
		}
	}
	replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": reply})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	return bot
}

func TestColdStartHookRace(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := prepareColdStartHistory(t, h, c, protocol.BuiltinAgents()[1], "首轮提问", "首轮答复")

	h.runner.mu.Lock()
	delete(h.runner.liveTerms, defaultThreadTerminal(bot.ID))
	h.runner.runCalls = nil
	h.runner.mu.Unlock()
	// 模拟启动期 SessionStart Hook 在终端就绪前抢先回报新会话 ID
	hookClient := h.dialUnix(protocol.ClientKindTool)
	h.runner.onRun = func(term string) {
		if term == defaultThreadTerminal(bot.ID) {
			hookClient.call(protocol.MethodHook, map[string]any{
				"botId":      bot.ID,
				"sessionKey": term,
				"payload":    []byte(`{"session_id":"hook-new-session-id"}`),
			})
		}
	}
	defer func() { h.runner.onRun = nil }()

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "第二轮问题", "displayPrompt": "第二轮问题"})
	waitUntil(t, 2*time.Second, "第二轮消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 2 })
	second := botMessages(h, h.runner, bot.ID)[1]
	for _, want := range []string{"首轮提问", "首轮答复", "第二轮问题"} {
		if !strings.Contains(second, want) {
			t.Fatalf("启动期 Hook 抢先写会话 ID 后仍应补注历史 %q:\n%s", want, second)
		}
	}
}

func TestColdStartRecoveryFresh(t *testing.T) {
	for _, agent := range []protocol.ExternalAgent{protocol.BuiltinAgents()[1], protocol.BuiltinAgents()[2]} {
		t.Run(string(agent.Integration), func(t *testing.T) {
			h := newTestHarness(t, false)
			c := h.dialUnix(protocol.ClientKindTool)
			bot := prepareColdStartHistory(t, h, c, agent, "恢复前提问", "恢复前答复")
			for _, th := range h.store.LoadThreads() {
				if th.ID == bot.ID {
					th.Session = protocol.ThreadSession{Integration: string(agent.Integration), ExternalID: "stale-conversation-id", State: protocol.ThreadSessionBound}
					if err := h.store.UpsertThread(th); err != nil {
						t.Fatalf("写入旧会话映射失败: %v", err)
					}
					if r := c.call(protocol.MethodReload, nil); r.Kind != protocol.ReplyKindOK {
						t.Fatalf("reload 失败: %+v", r)
					}
				}
			}
			h.runner.mu.Lock()
			delete(h.runner.liveTerms, defaultThreadTerminal(bot.ID))
			h.runner.runCalls = nil
			h.runner.runLeaveOfflineRemaining = 1 // 旧会话恢复启动后立即退出，触发 fresh 兜底
			h.runner.mu.Unlock()

			_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "恢复失败后追问", "displayPrompt": "恢复失败后追问"})
			waitUntil(t, 2*time.Second, "恢复失败转 fresh 后消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 2 })
			second := botMessages(h, h.runner, bot.ID)[1]
			for _, want := range []string{"恢复前提问", "恢复前答复", "恢复失败后追问"} {
				if !strings.Contains(second, want) {
					t.Fatalf("恢复失败转 fresh 应补注历史 %q:\n%s", want, second)
				}
			}
			h.runner.mu.Lock()
			runs := append([][]string(nil), h.runner.runCalls...)
			h.runner.mu.Unlock()
			if len(runs) != 2 {
				t.Fatalf("恢复失败应包含恢复启动与 fresh 启动两次 run，实际 %d 次: %v", len(runs), runs)
			}
			lastLaunch := strings.Join(runs[len(runs)-1], " ")
			if strings.Contains(lastLaunch, "stale-conversation-id") {
				t.Fatalf("fresh 启动命令不应继续携带旧会话 ID: %s", lastLaunch)
			}
		})
	}
}
