package engine_test

import (
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func ageWatchStarting(t *testing.T, h *testHarness, rootID, subID, launchID string) {
	t.Helper()
	old := protocol.NewTimestamp(time.Now().UTC().Add(-10 * time.Minute))
	_, ok, err := h.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subID]
		if !exists {
			return false
		}
		w.Starting = true
		w.Stopping = false
		w.Completed = false
		w.StartedAt = &old
		w.LaunchID = launchID
		state.Subagents[subID] = w
		return true
	})
	if err != nil || !ok {
		t.Fatalf("构造 Starting 登记失败: ok=%v err=%v", ok, err)
	}
}

func boardHasExitEntry(t *testing.T, h *testHarness, rootID string) bool {
	t.Helper()
	entries, err := h.store.LoadBoardEntries(rootID)
	if err != nil {
		t.Fatalf("读取板条目失败: %v", err)
	}
	for _, e := range entries {
		if strings.HasPrefix(e.DedupKey, "subagent-exit:") {
			return true
		}
	}
	return false
}

func TestSubagentStandaloneBoard(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	installThreadRunForTest(t, h, c, lead.ID)
	repoDir := t.TempDir()
	args, _ := json.Marshal(map[string]any{"cwd": repoDir, "task": "无父任务独立启动", "name": "solo", "async": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Kind != protocol.ReplyKindText || r.Text == nil || !strings.Contains(*r.Text, "已开启异步托管") {
		t.Fatalf("无父任务异步启动应成功托管: %+v", r)
	}
	subID := extractSubagentID(t, *r.Text)
	st, err := h.store.LoadBoardState(subID)
	if err != nil {
		t.Fatalf("读取独立协作板状态失败: %v", err)
	}
	if st.CoordinatorBotID != lead.ID {
		t.Fatalf("独立协作板应设置协调者为调用方，实际 %q", st.CoordinatorBotID)
	}
	watch, exists := st.Subagents[subID]
	if !exists || watch.Starting || watch.Completed || watch.Stopping {
		t.Fatalf("独立协作板应持久化并转正执行意图: %+v", st.Subagents)
	}
	runner.mu.Lock()
	_, hasSub := runner.subagents[subID]
	runner.mu.Unlock()
	if !hasSub {
		t.Fatalf("独立子代理终端应已启动")
	}
}

func TestSubagentInvalidTaskID(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	installThreadRunForTest(t, h, c, lead.ID)
	args, _ := json.Marshal(map[string]any{"cwd": t.TempDir(), "task": "无效 task_id", "name": "bad-id", "task_id": "not-exist-task", "async": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "无效的 task_id") {
		t.Fatalf("显式无效 task_id 应报错: %+v", r)
	}
	runner.mu.Lock()
	defer runner.mu.Unlock()
	if len(runner.subagents) != 0 {
		t.Fatalf("无效 task_id 不应启动子代理终端: %+v", runner.subagents)
	}
}

func TestSubagentBoardWriteFail(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "根任务", "displayPrompt": "根任务"})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 1 })
	rootID := ""
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootID = tk.ID
			break
		}
	}
	execStoreSQLForTest(t, h.root, `CREATE TRIGGER fail_board_insert BEFORE INSERT ON board_state BEGIN SELECT RAISE(ABORT, 'injected'); END`)
	args, _ := json.Marshal(map[string]any{"cwd": t.TempDir(), "task": "落盘失败不启动", "name": "no-write", "task_id": rootID, "async": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Error == nil || (!strings.Contains(r.Error.Message, "登记异步子代理失败") && !strings.Contains(r.Error.Message, "初始化协作板失败")) {
		t.Fatalf("协作板写盘失败应报错: %+v", r)
	}
	runner.mu.Lock()
	defer runner.mu.Unlock()
	if len(runner.subagents) != 0 {
		t.Fatalf("登记写盘失败不得启动终端: %+v", runner.subagents)
	}
}

func TestSubagentStartCleanupFail(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "测试清理失败保留登记", "displayPrompt": "测试清理失败保留登记"})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 1 })
	rootID := ""
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootID = tk.ID
			break
		}
	}
	runner.mu.Lock()
	runner.failSendPrefix = "sub-"
	runner.failKillPrefix = "sub-"
	runner.mu.Unlock()
	args, _ := json.Marshal(map[string]any{"cwd": t.TempDir(), "task": "首投失败且清理失败", "name": "stuck", "task_id": rootID, "async": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "清理未确认") && !strings.Contains(r.Error.Message, "清理已启动") {
		t.Fatalf("清理失败应返回错误: %+v", r)
	}
	st, err := h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	if len(st.Subagents) != 1 {
		t.Fatalf("清理失败应保留唯一登记待重试: %+v", st.Subagents)
	}
	for subID, w := range st.Subagents {
		if w.Starting || !w.Stopping || w.Completed {
			t.Fatalf("清理失败应转为待停重试状态: %s %+v", subID, w)
		}
		runner.mu.Lock()
		runner.failSendPrefix = ""
		runner.failKillPrefix = ""
		runner.mu.Unlock()
		_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
		waitUntil(t, 2*time.Second, "待停登记重试并回滚", func() bool {
			cur, _ := h.store.LoadBoardState(rootID)
			_, still := cur.Subagents[subID]
			return !still
		})
	}
	if boardHasExitEntry(t, h, rootID) {
		t.Fatalf("待停重试回滚不应写入自然退出报告")
	}
}

func TestSubagentStartingAliveAdopt(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "启动超时接管", "长任务", "adopt")
	finishLeadTasks(t, h, c, lead.ID, "已启动")
	ageWatchStarting(t, h, rootID, subID, "launch-adopt")
	runner.mu.Lock()
	runner.subagents[subID].Turn = 3
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	st, err := h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	w, exists := st.Subagents[subID]
	if !exists || w.Starting || w.Stopping || w.LastReportedTurn != 3 {
		t.Fatalf("有投递凭据的超时 Starting 应接管并补报已完成轮次: %+v", w)
	}
	if w.AwaitTurnAfter >= 3 {
		t.Fatalf("接管时不应把已完成轮次设为投递基线: %+v", w)
	}
	entries, err := h.store.LoadBoardEntries(rootID)
	if err != nil {
		t.Fatalf("读取板条目失败: %v", err)
	}
	reportCount := 0
	for _, e := range entries {
		if e.DedupKey == fmt.Sprintf("subagent-turn:%s:3", subID) {
			reportCount++
		}
	}
	if reportCount != 1 {
		t.Fatalf("接管后应补报一次当前完成轮次，实际 %d", reportCount)
	}
}

func TestSubagentStartingAliveRollback(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "启动超时清理", "无凭据任务", "dead")
	finishLeadTasks(t, h, c, lead.ID, "已启动")
	ageWatchStarting(t, h, rootID, subID, "launch-dead")
	runner.mu.Lock()
	runner.subagents[subID].Turn = 0
	runner.subagents[subID].State = protocol.BotStateWorking
	runner.failKillPrefix = subID
	runner.mu.Unlock()

	// 第一次清理失败：登记转为待停重试而非长期 Starting
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	st, err := h.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatalf("读取板状态失败: %v", err)
	}
	w, exists := st.Subagents[subID]
	if !exists || w.Starting || !w.Stopping || w.Completed {
		t.Fatalf("Starting 超时清理失败应转待停重试: %+v", st.Subagents)
	}
	runner.mu.Lock()
	aliveAfterFail := runner.liveTerms[subID]
	runner.failKillPrefix = ""
	runner.mu.Unlock()
	if !aliveAfterFail {
		t.Fatalf("清理失败时终端应仍存活")
	}

	// 下一轮重试停止成功后回滚登记，且不发自然退出通知
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "待停 Starting 重试回滚", func() bool {
		cur, _ := h.store.LoadBoardState(rootID)
		_, still := cur.Subagents[subID]
		return !still
	})
	if boardHasExitEntry(t, h, rootID) {
		t.Fatalf("Starting 超时清理回滚不应写退出报告")
	}
}

func TestSubagentReconcileLsFail(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	rootID := "root-lsfail-001"
	old := protocol.NewTimestamp(time.Now().UTC().Add(-10 * time.Minute))
	_, _, err := h.store.UpsertBoardState(rootID, func(state *store.BoardState) bool {
		state.CoordinatorBotID = lead.ID
		state.Subagents = map[string]store.SubagentWatch{
			"sub-lsfail": {
				SubagentID:      "sub-lsfail",
				OwnerBotID:      lead.ID,
				AgentID:         claude.ID,
				Starting:        true,
				StartedAt:       &old,
				LaunchID:        "launch-ls",
				DeliverablePath: h.store.SubagentDeliverablePath(rootID, "sub-lsfail"),
			},
		}
		return true
	})
	if err != nil {
		t.Fatalf("构造登记失败: %v", err)
	}
	runner.mu.Lock()
	runner.failLs = true
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	st, _ := h.store.LoadBoardState(rootID)
	if _, exists := st.Subagents["sub-lsfail"]; !exists {
		t.Fatalf("hc ls 失败时不得把超时 Starting 当不存在而误删登记")
	}
	runner.mu.Lock()
	runner.failLs = false
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "ls 恢复后清理超时 Starting", func() bool {
		cur, _ := h.store.LoadBoardState(rootID)
		_, exists := cur.Subagents["sub-lsfail"]
		return !exists
	})
}

func TestSubagentStopRaceScan(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	rootID := "root-stoprace-001"
	_, _, err := h.store.UpsertBoardState(rootID, func(state *store.BoardState) bool {
		state.CoordinatorBotID = lead.ID
		state.Subagents = map[string]store.SubagentWatch{
			"sub-stoprace": {
				SubagentID:      "sub-stoprace",
				OwnerBotID:      lead.ID,
				AgentID:         claude.ID,
				DeliverablePath: h.store.SubagentDeliverablePath(rootID, "sub-stoprace"),
			},
		}
		return true
	})
	if err != nil {
		t.Fatalf("构造登记失败: %v", err)
	}

	scanAtLs := make(chan struct{})
	releaseScan := make(chan struct{})
	var once sync.Once
	runner.mu.Lock()
	runner.lsHook = func(args []string) {
		for _, a := range args {
			if a == "--all" {
				once.Do(func() {
					close(scanAtLs)
					<-releaseScan
				})
				return
			}
		}
	}
	runner.mu.Unlock()

	scanClient := h.dialUnix(protocol.ClientKindTool)
	scanDone := make(chan struct{})
	go func() {
		defer close(scanDone)
		_ = scanClient.call(protocol.MethodRefreshBotStates, map[string]any{})
	}()
	select {
	case <-scanAtLs:
	case <-time.After(3 * time.Second):
		t.Fatalf("扫描未进入 ls 复核栅栏")
	}

	stopClient := h.dialUnix(protocol.ClientKindTool)
	if r := stopClient.call(protocol.MethodStopSubagent, map[string]any{"name": "sub-stoprace"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("客户端主动停止应成功: %+v", r)
	}
	close(releaseScan)
	<-scanDone
	time.Sleep(80 * time.Millisecond)

	if entry, ok := findSubagentExitEntry(t, h, rootID, "sub-stoprace"); !ok || !strings.Contains(entry.Text, "已停止（主动）") {
		t.Fatalf("主动停止应写入标明已停止（主动）的终态看板记录: %+v", entry)
	}
	if msgs := botMessages(h, runner, lead.ID); len(msgs) != 0 {
		t.Fatalf("主动停止后不应向父 Bot 发送退出唤醒，实际 %d 条", len(msgs))
	}
	st, _ := h.store.LoadBoardState(rootID)
	if w, ok := st.Subagents["sub-stoprace"]; !ok || !w.Completed {
		t.Fatalf("主动停止成功后应注销 watch: %+v", st.Subagents)
	}
}

// findSubagentExitEntry 查找指定子代理的终态看板记录。
func findSubagentExitEntry(t *testing.T, h *testHarness, rootID, subID string) (store.BoardEntry, bool) {
	t.Helper()
	entries, err := h.store.LoadBoardEntries(rootID)
	if err != nil {
		t.Fatalf("读取板条目失败: %v", err)
	}
	for _, e := range entries {
		if e.DedupKey == "subagent-exit:"+subID {
			return e, true
		}
	}
	return store.BoardEntry{}, false
}

// TestManualStopTerminalEntry 手动停止异步子代理应补写一条终态看板记录，重复停止不重复写且不得触发唤醒。
func TestManualStopTerminalEntry(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "手动停止补写终态", "运行中任务", "manual-stop")
	finishLeadTasks(t, h, c, lead.ID, "已启动")

	tasksBefore := len(h.store.LoadTasks())
	stopArgs, _ := json.Marshal(map[string]any{"id": subID})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)}); r.Kind != protocol.ReplyKindText || r.Text == nil || !strings.Contains(*r.Text, "已停止并清理") {
		t.Fatalf("手动停止应成功: %+v", r)
	}
	// 重复停止不应重复写终态记录
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)})
	time.Sleep(60 * time.Millisecond)

	entries, err := h.store.LoadBoardEntries(rootID)
	if err != nil {
		t.Fatalf("读取板条目失败: %v", err)
	}
	exitCount := 0
	for _, e := range entries {
		if e.Kind == store.BoardEntryKindWake {
			t.Fatalf("手动停止不应写入 wake 条目: %+v", e)
		}
		if e.DedupKey == "subagent-exit:"+subID {
			exitCount++
			if e.Kind != store.BoardEntryKindSubagent || e.TaskID != subID || e.FromName != "Subagent/"+subID ||
				e.TargetBotID != lead.ID || !strings.Contains(e.Text, "已停止（主动）") {
				t.Fatalf("终态看板记录字段或内容不符: %+v", e)
			}
		}
	}
	if exitCount != 1 {
		t.Fatalf("手动停止应写入且仅写入一条 subagent-exit 终态记录，实际 %d", exitCount)
	}
	if got := len(h.store.LoadTasks()); got != tasksBefore {
		t.Fatalf("手动停止不应创建唤醒任务，任务数 %d -> %d", tasksBefore, got)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.IsSubagentWake() {
			t.Fatalf("手动停止不应创建子代理唤醒任务: %+v", tk)
		}
	}
	if msgs := botMessages(h, runner, lead.ID); len(msgs) != 1 {
		t.Fatalf("手动停止不应向父 Bot 发送唤醒消息: got %d", len(msgs))
	}
}
