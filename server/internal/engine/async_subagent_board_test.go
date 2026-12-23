package engine_test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

type mockSubagentState struct {
	Name      string
	Parent    string
	AgentID   string
	CWD       string
	Live      bool
	State     string
	Turn      int
	Output    string
	Blocked   *protocol.BotBlockedPrompt
	ExitCode  *int
	ExitError string
}

// subagentMockRunner 支持完整 subagent 生命周期（run/ls/get/read/send/kill）的隔离 mock。
type subagentMockRunner struct {
	mu           sync.Mutex
	liveTerms    map[string]bool
	turns        map[string]int
	sentMessages []sentMessageRecord
	subagents    map[string]*mockSubagentState
}

func newSubagentMockRunner() *subagentMockRunner {
	return &subagentMockRunner{
		liveTerms: make(map[string]bool),
		turns:     make(map[string]int),
		subagents: make(map[string]*mockSubagentState),
	}
}

func (m *subagentMockRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	switch spec.Args[0] {
	case "run":
		var name, cwd, parent, agentID string
		for i := 0; i < len(spec.Args)-1; i++ {
			switch spec.Args[i] {
			case "--name":
				name = spec.Args[i+1]
			case "--cwd":
				cwd = spec.Args[i+1]
			case "--label":
				kv := spec.Args[i+1]
				if strings.HasPrefix(kv, "parent=") {
					parent = strings.TrimPrefix(kv, "parent=")
				} else if strings.HasPrefix(kv, "agent=") {
					agentID = strings.TrimPrefix(kv, "agent=")
				}
			}
		}
		if name != "" {
			m.liveTerms[name] = true
			if strings.HasPrefix(name, "sub-") {
				m.subagents[name] = &mockSubagentState{
					Name:    name,
					Parent:  parent,
					AgentID: agentID,
					CWD:     cwd,
					Live:    true,
					State:   protocol.BotStateIdle,
					Turn:    1,
					Output:  "ready",
				}
			}
		}
		return "", nil
	case "ls":
		parentFilter := ""
		includeDead := false
		for i := 0; i < len(spec.Args); i++ {
			if spec.Args[i] == "--all" {
				includeDead = true
			}
			if spec.Args[i] == "--label" && i+1 < len(spec.Args) && strings.HasPrefix(spec.Args[i+1], "parent=") {
				parentFilter = strings.TrimPrefix(spec.Args[i+1], "parent=")
			}
		}
		list := make([]map[string]any, 0)
		for _, sub := range m.subagents {
			if parentFilter != "" && sub.Parent != parentFilter {
				continue
			}
			if !includeDead && !sub.Live {
				continue
			}
			list = append(list, m.subagentJSONLocked(sub))
		}
		raw, _ := json.Marshal(map[string]any{"terminals": list})
		return string(raw), nil
	case "get":
		term := spec.Args[1]
		if sub, ok := m.subagents[term]; ok {
			raw, _ := json.Marshal(m.subagentJSONLocked(sub))
			return string(raw), nil
		}
		if !m.liveTerms[term] {
			return `{"name":"` + term + `","state":"finished"}`, nil
		}
		turn := m.turns[term]
		return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"idle"},"turn":%d}`, term, turn), nil
	case "send":
		term := spec.Args[len(spec.Args)-2]
		msg := spec.Args[len(spec.Args)-1]
		m.liveTerms[term] = true
		if sub, ok := m.subagents[term]; ok {
			sub.State = protocol.BotStateWorking
			sub.Output = msg
			m.sentMessages = append(m.sentMessages, sentMessageRecord{Terminal: term, Message: msg})
			return fmt.Sprintf(`{"turn":%d,"status":"working"}`, sub.Turn), nil
		}
		m.turns[term]++
		m.sentMessages = append(m.sentMessages, sentMessageRecord{Terminal: term, Message: msg})
		return fmt.Sprintf(`{"turn":%d,"status":"idle"}`, m.turns[term]), nil
	case "read":
		term := ""
		if len(spec.Args) > 1 {
			term = spec.Args[1]
		}
		if sub, ok := m.subagents[term]; ok {
			return sub.Output, nil
		}
		if len(m.sentMessages) > 0 {
			return m.sentMessages[len(m.sentMessages)-1].Message, nil
		}
		return "ready", nil
	case "kill", "rm":
		if len(spec.Args) > 1 {
			term := spec.Args[1]
			delete(m.liveTerms, term)
			if sub, ok := m.subagents[term]; ok {
				sub.Live = false
				sub.State = protocol.BotStateOffline
			}
		}
		return "", nil
	default:
		return "", nil
	}
}

func (m *subagentMockRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func (m *subagentMockRunner) subagentJSONLocked(sub *mockSubagentState) map[string]any {
	termState := "live"
	if !sub.Live {
		termState = "finished"
	}
	statusObj := map[string]any{
		"state": sub.State,
		"turn":  sub.Turn,
	}
	if sub.Blocked != nil {
		statusObj["kind"] = sub.Blocked.Kind
		if sub.Blocked.Message != nil {
			statusObj["msg"] = *sub.Blocked.Message
		}
	}
	if sub.ExitError != "" {
		statusObj["error_message"] = sub.ExitError
	}
	rec := map[string]any{
		"name":   sub.Name,
		"state":  termState,
		"cwd":    sub.CWD,
		"turn":   sub.Turn,
		"status": statusObj,
		"labels": map[string]string{
			"parent": sub.Parent,
			"agent":  sub.AgentID,
		},
	}
	if sub.ExitCode != nil {
		rec["exit_code"] = *sub.ExitCode
	}
	return rec
}

func (m *subagentMockRunner) messagesFor(terminal string) []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []string
	for _, rec := range m.sentMessages {
		if rec.Terminal == terminal {
			out = append(out, rec.Message)
		}
	}
	return out
}

func newSubagentHarness(t *testing.T) (*testHarness, *subagentMockRunner) {
	t.Helper()
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newSubagentMockRunner()
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-sub",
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
		Build:                 "sub-test",
		HomeDirectory:         root,
		Runtime:               herdr,
		DisableEventFollower:  true,
		DisableScheduleLoop:   true,
		Secrets:               secrets.New(secrets.NewMemoryStore(nil), nil),
		RenderCardTimeout:     5 * time.Second,
		TurnSettleDuration:    50 * time.Millisecond,
		ScheduleCheckInterval: 50 * time.Millisecond,
		AgentInstalledLookup:  func(string) bool { return true },
		RexInstalledDetector:  func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sock,
		Build:                 "sub-test",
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
	return &testHarness{t: t, root: root, sock: sock, store: st, eng: eng, srv: srv}, runner
}

var subagentIDPattern = regexp.MustCompile(`- id: (sub-[^\s]+)`)

func extractSubagentID(t *testing.T, replyText string) string {
	t.Helper()
	m := subagentIDPattern.FindStringSubmatch(replyText)
	if len(m) < 2 {
		t.Fatalf("未从返回文本中解析出 subagent ID:\n%s", replyText)
	}
	return m[1]
}

func TestAsyncSubagentLifecycle(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	repoDir := t.TempDir()

	// 1. 同步模式（async 默认 false）不建共享板、不自动唤醒
	syncArgs, _ := json.Marshal(map[string]any{"cwd": repoDir, "task": "同步快速检查", "name": "sync-check"})
	rSync := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(syncArgs)})
	if rSync.Kind != protocol.ReplyKindText || rSync.Text == nil {
		t.Fatalf("同步 subagent_start 失败: %+v", rSync)
	}
	syncID := extractSubagentID(t, *rSync.Text)
	runner.mu.Lock()
	runner.subagents[syncID].State = protocol.BotStateIdle
	runner.subagents[syncID].Turn = 3
	runner.subagents[syncID].Output = "同步检查完毕"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(60 * time.Millisecond)
	if len(runner.messagesFor(lead.HerdrSessionName)) != 0 {
		t.Fatalf("同步子代理不应自动唤醒父 Bot")
	}

	// 2. 用户给 Lead 发根任务，Lead 以 async=true + task_id 启动异步子代理并先 reply 释放自己
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "重构模块 X 并跑通测试", "displayPrompt": "重构模块 X 并跑通测试",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 1 })
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}

	asyncArgs, _ := json.Marshal(map[string]any{
		"cwd":     repoDir,
		"task":    "实现模块 X 重构并运行测试",
		"name":    "refactor-x",
		"task_id": rootTask.ID,
		"async":   true,
	})
	rAsync := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(asyncArgs)})
	if rAsync.Kind != protocol.ReplyKindText || rAsync.Text == nil || !strings.Contains(*rAsync.Text, "已开启异步托管") {
		t.Fatalf("异步 subagent_start 返回异常: %+v", rAsync)
	}
	subID := extractSubagentID(t, *rAsync.Text)

	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已启动异步子代理处理，有进展通知你"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	// 3. 子代理仍处于 working 时刷新状态，不应触发唤醒
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(50 * time.Millisecond)
	if len(runner.messagesFor(lead.HerdrSessionName)) != 1 {
		t.Fatalf("子代理仍在 working 时不应唤醒父 Bot")
	}

	// 4. 子代理进入 blocked 等待授权：应写板并唤醒 Lead（重复刷新不重复唤醒）
	msgText := "是否允许执行 rm -rf build"
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateBlocked
	runner.subagents[subID].Blocked = &protocol.BotBlockedPrompt{Kind: "permission", Message: &msgText}
	runner.subagents[subID].Output = "等待确认删除 build 目录"
	runner.mu.Unlock()

	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到子代理阻塞唤醒", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 2 })
	blockedEnv := runner.messagesFor(lead.HerdrSessionName)[1]
	if !strings.Contains(blockedEnv, "进入阻塞等待处理") || !strings.Contains(blockedEnv, msgText) {
		t.Fatalf("阻塞唤醒正文不符:\n%s", blockedEnv)
	}
	// 结束 Lead 当前阻塞处理任务后，再次刷新同一阻塞态不应重复唤醒
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			if tk.SenderBotID == nil || *tk.SenderBotID != lead.ID {
				t.Fatalf("异步子代理唤醒任务应设 SenderBotID=owner.ID 以避免被 UI 当成用户气泡: %+v", tk)
			}
			r, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "已确认阻塞"})
			_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(r)})
		}
	}
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(50 * time.Millisecond)
	if len(runner.messagesFor(lead.HerdrSessionName)) != 2 {
		t.Fatalf("同一阻塞态不应重复唤醒 Lead")
	}

	// 5. 子代理完成本轮（idle + turn 递增）：自动上板并唤醒 Lead
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Blocked = nil
	runner.subagents[subID].Turn = 2
	runner.subagents[subID].Output = "PASS: 模块 X 全部 12 项单测通过"
	runner.mu.Unlock()

	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到子代理完成唤醒", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 3 })
	doneEnv := runner.messagesFor(lead.HerdrSessionName)[2]
	if !strings.Contains(doneEnv, "已完成本轮工作") || !strings.Contains(doneEnv, "PASS: 模块 X 全部 12 项单测通过") {
		t.Fatalf("完成唤醒正文不符:\n%s", doneEnv)
	}
	if strings.Count(doneEnv, "PASS: 模块 X 全部 12 项单测通过") != 1 {
		t.Fatalf("完成唤醒 envelope 不应在 <board> 与正文里重复同一段输出:\n%s", doneEnv)
	}

	// Lead 结单后调 subagent_send 追问第二轮
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			r, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "收到第一轮，再补个基准测试"})
			_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(r)})
		}
	}
	sendFollow, _ := json.Marshal(map[string]any{"id": subID, "message": "顺便补一下基准测试"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_send", "arguments": string(sendFollow)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("subagent_send 失败: %+v", r)
	}
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 3
	runner.subagents[subID].Output = "基准测试 120ns/op 已补全"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到第二轮完成唤醒", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 4 })
	if !strings.Contains(runner.messagesFor(lead.HerdrSessionName)[3], "基准测试 120ns/op 已补全") {
		t.Fatalf("第二轮完成唤醒内容不符")
	}

	// 6. 父 Bot 主动 subagent_stop 清理，不应触发冗余退出唤醒
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			r, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "全部完成"})
			_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(r)})
		}
	}
	stopArgs, _ := json.Marshal(map[string]any{"id": subID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)})
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(60 * time.Millisecond)
	if len(runner.messagesFor(lead.HerdrSessionName)) != 4 {
		t.Fatalf("主动 subagent_stop 清理后不应发多余退出通知: got %d", len(runner.messagesFor(lead.HerdrSessionName)))
	}
}

func TestAsyncSubagentBusyMergeAndExit(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	repoDir := t.TempDir()

	// Lead 处于 running（忙）状态，同时拉起 2 个异步子代理挂到同一根任务
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "并行改造前后端", "displayPrompt": "并行改造前后端",
	})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 1 })
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}

	args1, _ := json.Marshal(map[string]any{"cwd": repoDir, "task": "后端改造", "name": "be", "task_id": rootTask.ID, "async": true})
	args2, _ := json.Marshal(map[string]any{"cwd": repoDir, "task": "前端改造", "name": "fe", "task_id": rootTask.ID, "async": true})
	r1 := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args1)})
	r2 := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args2)})
	sub1 := extractSubagentID(t, *r1.Text)
	sub2 := extractSubagentID(t, *r2.Text)

	// sub1 正常完成、sub2 异常退出（exit=1），此时 Lead 仍在 running，不应被打断
	exitCode := 1
	runner.mu.Lock()
	runner.subagents[sub1].State = protocol.BotStateIdle
	runner.subagents[sub1].Turn = 2
	runner.subagents[sub1].Output = "后端接口改造完成"
	runner.subagents[sub2].Live = false
	runner.subagents[sub2].State = protocol.BotStateOffline
	runner.subagents[sub2].ExitCode = &exitCode
	runner.subagents[sub2].Output = "npm run build failed"
	runner.mu.Unlock()

	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(60 * time.Millisecond)
	if len(runner.messagesFor(lead.HerdrSessionName)) != 1 {
		t.Fatalf("Lead 仍在 running 时不应并发打断")
	}

	// Lead 结束当前轮回到空闲，应一次性合并收到 sub1 完成 + sub2 异常退出两条汇报
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已并行派发"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	waitUntil(t, 2*time.Second, "Lead 空闲后合并收到两个子代理汇报", func() bool {
		return len(runner.messagesFor(lead.HerdrSessionName)) == 2
	})
	merged := runner.messagesFor(lead.HerdrSessionName)[1]
	if !strings.Contains(merged, "后端接口改造完成") || !strings.Contains(merged, "异常退出（exit=1）") || !strings.Contains(merged, "npm run build failed") {
		t.Fatalf("Lead 合并拉取内容不完整:\n%s", merged)
	}
}
