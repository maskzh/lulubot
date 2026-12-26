package engine_test

import (
	"context"
	"encoding/json"
	"errors"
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
	mu             sync.Mutex
	liveTerms      map[string]bool
	turns          map[string]int
	sentMessages   []sentMessageRecord
	subagents      map[string]*mockSubagentState
	killAttempts   int
	failKillPrefix string
	failSendPrefix string
	failRunPrefix  string
	// failLs 模拟 hc ls 查询失败
	failLs bool
	// lsHook 在 ls 查询执行前回调（不持有 runner 锁，可用于构造并发栅栏）
	lsHook func(args []string)
	// occupiedAllSubagents 模拟任意新子代理终端名均已被其他活跃终端占用
	occupiedAllSubagents bool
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
	if spec.Args[0] == "ls" {
		m.mu.Lock()
		hook := m.lsHook
		m.mu.Unlock()
		if hook != nil {
			hook(spec.Args)
		}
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
		if m.failRunPrefix != "" && strings.HasPrefix(name, m.failRunPrefix) {
			return "", errors.New("run failed")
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
		if m.failLs {
			return "", errors.New("ls failed")
		}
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
		if m.occupiedAllSubagents && strings.HasPrefix(term, "sub-") {
			return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"idle"}}`, term), nil
		}
		if !m.liveTerms[term] {
			return `{"name":"` + term + `","state":"finished"}`, nil
		}
		turn := m.turns[term]
		return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"idle"},"turn":%d}`, term, turn), nil
	case "send":
		term := spec.Args[len(spec.Args)-2]
		msg := spec.Args[len(spec.Args)-1]
		if m.failSendPrefix != "" && strings.HasPrefix(term, m.failSendPrefix) {
			return "", errors.New("send failed")
		}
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
	case "kill":
		if len(spec.Args) > 1 {
			term := spec.Args[1]
			m.killAttempts++
			if m.failKillPrefix != "" && strings.HasPrefix(term, m.failKillPrefix) {
				return "", errors.New("kill failed")
			}
			delete(m.liveTerms, term)
			if sub, ok := m.subagents[term]; ok {
				sub.Live = false
				sub.State = protocol.BotStateOffline
			}
		}
		return "", nil
	case "rm":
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
	return newSubagentHarnessWithMaxWakes(t, 0)
}

func newSubagentHarnessWithMaxWakes(t *testing.T, maxWakes int) (*testHarness, *subagentMockRunner) {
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
		MaxBoardWakes:         maxWakes,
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

// startAsyncSub 创建 Lead、派发根任务并启动一个挂板异步子代理，返回 Lead、根任务 ID 与子代理 ID。
func startAsyncSub(t *testing.T, h *testHarness, c *unixRPCClient, runner *subagentMockRunner, prompt, task, name string) (protocol.Bot, string, string) {
	t.Helper()
	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	repoDir := t.TempDir()
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"bot": lead, "prompt": prompt, "displayPrompt": prompt})
	waitUntil(t, 2*time.Second, "Lead 收到根任务", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 1 })
	rootID := ""
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootID = tk.ID
			break
		}
	}
	args, _ := json.Marshal(map[string]any{"cwd": repoDir, "task": task, "name": name, "task_id": rootID, "async": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Kind != protocol.ReplyKindText || r.Text == nil {
		t.Fatalf("异步 subagent_start 失败: %+v", r)
	}
	return lead, rootID, extractSubagentID(t, *r.Text)
}

// finishLeadTasks 结束 Lead 当前运行中的任务，模拟父 Bot 完成本轮回复。
func finishLeadTasks(t *testing.T, h *testHarness, c *unixRPCClient, leadID, text string) {
	t.Helper()
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == leadID && tk.Status == protocol.TaskStatusRunning {
			r, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": text})
			_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": leadID, "tool": "reply", "arguments": string(r)})
		}
	}
}

// deliverablePath 返回测试中异步子代理可选交付文件的预期路径。
func deliverablePath(h *testHarness, rootID, subID string) string {
	return filepath.Join(h.root, "bots", store.BotsSharedDirName, rootID, "subagent-"+subID+".md")
}

func TestAsyncTailTrim(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, _, subID := startAsyncSub(t, h, c, runner, "跑全量测试", "运行测试", "tail")
	finishLeadTasks(t, h, c, lead.ID, "已启动")

	top := "TOP_WELCOME_BANNER" + strings.Repeat("旧日志内容。", 600)
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 2
	runner.subagents[subID].Output = top + "\n最终结论：42 项测试全部通过\n──────────\n❯\n  ? for shortcuts\n"
	runner.mu.Unlock()

	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到汇总", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 2 })
	env := runner.messagesFor(lead.HerdrSessionName)[1]
	if !strings.Contains(env, "最终结论：42 项测试全部通过") {
		t.Fatalf("截尾摘要应保留底部最终结论:\n%s", env)
	}
	if strings.Contains(env, "TOP_WELCOME_BANNER") {
		t.Fatalf("截尾摘要不应保留顶部旧内容:\n%s", env)
	}
	if strings.Contains(env, "? for shortcuts") || strings.Contains(env, "──────────") {
		t.Fatalf("截尾摘要应剥离尾部 TUI 状态栏与横线:\n%s", env)
	}
	if !strings.Contains(env, "最近输出摘要") {
		t.Fatalf("未写交付文件时应标注为最近输出摘要:\n%s", env)
	}
}

func TestAsyncDeliverable(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "修个 bug", "修复问题", "deliver")
	finishLeadTasks(t, h, c, lead.ID, "已启动")

	wantPath := deliverablePath(h, rootID, subID)
	msgs := runner.messagesFor(subID)
	if len(msgs) == 0 || !strings.Contains(msgs[0], wantPath) {
		t.Fatalf("初始任务提示应包含交付文件路径 %s: %v", wantPath, msgs)
	}
	if err := os.WriteFile(wantPath, []byte("交付文件结论：修复完成，测试通过\n"), 0o644); err != nil {
		t.Fatalf("写入交付文件失败: %v", err)
	}

	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 2
	runner.subagents[subID].Output = "TERMINAL_ONLY_OUTPUT"
	runner.mu.Unlock()

	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到交付文件汇总", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 2 })
	env := runner.messagesFor(lead.HerdrSessionName)[1]
	if !strings.Contains(env, "交付文件结论：修复完成，测试通过") || !strings.Contains(env, "交付文件") {
		t.Fatalf("应优先使用交付文件内容并标明来源:\n%s", env)
	}
	if strings.Contains(env, "TERMINAL_ONLY_OUTPUT") {
		t.Fatalf("交付文件存在时不应使用终端输出:\n%s", env)
	}
	state, err := h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	watch := state.Subagents[subID]
	if watch.DeliverablePath != wantPath || watch.LastReportedFileModNano == 0 {
		t.Fatalf("应持久化交付文件路径与已汇报修改时间: %+v", watch)
	}
}

func TestAsyncDeliverableMulti(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "多轮迭代", "第一轮", "multi")
	finishLeadTasks(t, h, c, lead.ID, "已启动")

	path := deliverablePath(h, rootID, subID)
	if err := os.WriteFile(path, []byte("第一轮交付结论"), 0o644); err != nil {
		t.Fatalf("写入交付文件失败: %v", err)
	}
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 2
	runner.subagents[subID].Output = "第一轮终端输出"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到第一轮汇总", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 2 })
	if !strings.Contains(runner.messagesFor(lead.HerdrSessionName)[1], "第一轮交付结论") {
		t.Fatalf("第一轮应读取交付文件")
	}
	finishLeadTasks(t, h, c, lead.ID, "第一轮收到")

	// 第二轮未改写交付文件：不应复读第一轮旧内容，应回退终端截尾
	sendArgs, _ := json.Marshal(map[string]any{"id": subID, "message": "继续第二轮"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_send", "arguments": string(sendArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("subagent_send 失败: %+v", r)
	}
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 3
	runner.subagents[subID].Output = "第二轮终端结论"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到第二轮汇总", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 3 })
	second := runner.messagesFor(lead.HerdrSessionName)[2]
	if strings.Contains(second, "第一轮交付结论") {
		t.Fatalf("第二轮未更新交付文件时不应复读旧内容:\n%s", second)
	}
	if !strings.Contains(second, "第二轮终端结论") || !strings.Contains(second, "最近输出摘要") {
		t.Fatalf("第二轮应回退终端截尾输出:\n%s", second)
	}
	finishLeadTasks(t, h, c, lead.ID, "第二轮收到")

	// 第三轮改写交付文件：应优先读取新内容
	time.Sleep(10 * time.Millisecond)
	if err := os.WriteFile(path, []byte("第三轮新交付结论"), 0o644); err != nil {
		t.Fatalf("改写交付文件失败: %v", err)
	}
	sendArgs2, _ := json.Marshal(map[string]any{"id": subID, "message": "继续第三轮"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_send", "arguments": string(sendArgs2)})
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 4
	runner.subagents[subID].Output = "第三轮终端结论"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到第三轮汇总", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 4 })
	third := runner.messagesFor(lead.HerdrSessionName)[3]
	if !strings.Contains(third, "第三轮新交付结论") || strings.Contains(third, "第三轮终端结论") {
		t.Fatalf("第三轮更新交付文件后应优先读取新内容:\n%s", third)
	}
}

func TestSubagentWakeBudget(t *testing.T) {
	h, runner := newSubagentHarnessWithMaxWakes(t, 1)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "测试子代理唤醒预算", "持续汇报", "budget")
	finishLeadTasks(t, h, c, lead.ID, "已启动")

	// 第 1 次完成汇报：消耗唯一 1 次自动唤醒预算并唤醒 Lead
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 2
	runner.subagents[subID].Output = "第一轮汇报"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到第 1 次子代理汇报", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 2 })
	finishLeadTasks(t, h, c, lead.ID, "收到第一轮")

	// 第 2 次汇报：超过唤醒上限触发熔断，只发一次系统熔断通知且不再继续唤醒
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 3
	runner.subagents[subID].Output = "第二轮汇报"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "Lead 收到熔断通知", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 3 })
	if !strings.Contains(runner.messagesFor(lead.HerdrSessionName)[2], "协作自动唤醒次数已达上限") {
		t.Fatalf("超过唤醒上限应熔断并通知协调者:\n%s", runner.messagesFor(lead.HerdrSessionName)[2])
	}
	finishLeadTasks(t, h, c, lead.ID, "已处理熔断")

	// 第 3 次汇报：已熔断，不得再唤醒 Lead
	runner.mu.Lock()
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.subagents[subID].Turn = 4
	runner.subagents[subID].Output = "第三轮汇报"
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(80 * time.Millisecond)
	if got := len(runner.messagesFor(lead.HerdrSessionName)); got != 3 {
		t.Fatalf("熔断后不应继续唤醒 Lead，实际消息数 %d", got)
	}
	st, err := h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	if !st.CircuitBroken {
		t.Fatalf("BoardState 应标记 CircuitBroken=true")
	}
	if st.WakeCount != 1 {
		t.Fatalf("唤醒计数应停在预算上限 1，实际 %d", st.WakeCount)
	}
}

func TestSubagentStartRollback(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	repoDir := t.TempDir()
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"bot": lead, "prompt": "测试启动失败", "displayPrompt": "测试启动失败"})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool { return len(runner.messagesFor(lead.HerdrSessionName)) == 1 })
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	args, _ := json.Marshal(map[string]any{"cwd": repoDir, "task": "启动失败回滚", "name": "fail-start", "task_id": rootTask.ID, "async": true})

	// 1. 终端启动本身失败：登记应被回滚且不留存活终端
	runner.mu.Lock()
	runner.failRunPrefix = "sub-"
	runner.mu.Unlock()
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "run failed") {
		t.Fatalf("启动失败应返回错误: %+v", r)
	}
	st, err := h.store.LoadBoardState(rootTask.ID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	if len(st.Subagents) != 0 {
		t.Fatalf("终端启动失败应回滚登记，实际残留: %+v", st.Subagents)
	}
	runner.mu.Lock()
	for term := range runner.liveTerms {
		if strings.HasPrefix(term, "sub-") {
			runner.mu.Unlock()
			t.Fatalf("启动失败不应留下子代理终端: %s", term)
		}
	}
	runner.failRunPrefix = ""
	runner.mu.Unlock()

	// 2. 终端已启动但首条任务投递失败：应停止终端并回滚登记
	runner.mu.Lock()
	runner.failSendPrefix = "sub-"
	runner.mu.Unlock()
	r = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "send failed") {
		t.Fatalf("首条任务投递失败应返回错误: %+v", r)
	}
	st, err = h.store.LoadBoardState(rootTask.ID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	if len(st.Subagents) != 0 {
		t.Fatalf("首条任务投递失败应回滚登记，实际残留: %+v", st.Subagents)
	}
	runner.mu.Lock()
	for term := range runner.liveTerms {
		if strings.HasPrefix(term, "sub-") {
			runner.mu.Unlock()
			t.Fatalf("首条任务投递失败后不应留下未登记终端: %s", term)
		}
	}
	runner.failSendPrefix = ""
	runner.mu.Unlock()

	// 回滚后刷新不应产生误报唤醒
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	time.Sleep(60 * time.Millisecond)
	if got := len(runner.messagesFor(lead.HerdrSessionName)); got != 1 {
		t.Fatalf("启动失败回滚后不应唤醒父 Bot，实际消息数 %d", got)
	}
}

func TestSubagentStopRetry(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "测试停止失败", "运行中任务", "stop-fail")
	finishLeadTasks(t, h, c, lead.ID, "已启动")

	runner.mu.Lock()
	runner.failKillPrefix = subID
	runner.mu.Unlock()

	stopArgs, _ := json.Marshal(map[string]any{"id": subID})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "kill failed") {
		t.Fatalf("停止失败应返回错误: %+v", r)
	}
	st, err := h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	watch, exists := st.Subagents[subID]
	if !exists || watch.Completed {
		t.Fatalf("停止失败时不应提前注销登记: %+v", st.Subagents)
	}
	runner.mu.Lock()
	if !runner.liveTerms[subID] {
		runner.mu.Unlock()
		t.Fatalf("停止失败时终端应仍存活")
	}
	runner.failKillPrefix = ""
	runner.mu.Unlock()

	r = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)})
	if r.Kind != protocol.ReplyKindText || r.Text == nil || !strings.Contains(*r.Text, "已停止并清理") {
		t.Fatalf("重试停止应成功: %+v", r)
	}
	st, err = h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	if watch, ok := st.Subagents[subID]; !ok || !watch.Completed {
		t.Fatalf("终端确认停止后应注销登记: %+v", st.Subagents)
	}
	runner.mu.Lock()
	if runner.liveTerms[subID] {
		runner.mu.Unlock()
		t.Fatalf("确认停止后终端不应仍存活")
	}
	runner.mu.Unlock()
}
