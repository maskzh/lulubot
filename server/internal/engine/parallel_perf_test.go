package engine_test

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

type countingTasksStore struct {
	*store.FileStore
	updateTaskCalls atomic.Int64
}

func (c *countingTasksStore) UpdateTask(id string, mutate func(*protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error) {
	c.updateTaskCalls.Add(1)
	return c.FileStore.UpdateTask(id, mutate)
}

func newShortSocketPath(t *testing.T, prefix string) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", prefix)
	if err != nil {
		t.Fatalf("创建短 socket 目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return filepath.Join(dir, "s.sock")
}

func TestHookStepsStayInMemoryUntilReplyOrStop(t *testing.T) {
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newMockHerdrRunner()
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-mem-steps",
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
	st := &countingTasksStore{FileStore: store.NewFileStore(root)}
	eng := engine.New(st, engine.Options{
		Build:                "perf-test",
		HomeDirectory:        root,
		Runtime:              herdr,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		TurnSettleDuration:   50 * time.Millisecond,
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := newShortSocketPath(t, "lb-step-*")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sock,
		Build:                 "perf-test",
		GeneratedContentStore: st.GeneratedContentStore(),
		Handler:               eng,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	defer func() {
		srv.Close()
		eng.Stop()
	}()

	h := &testHarness{t: t, root: root, sock: sock, store: st.FileStore, runner: runner, eng: eng, srv: srv}
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot

	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId":      bot.ID,
		"prompt":        "高频步骤不写盘测试",
		"displayPrompt": "高频步骤不写盘测试",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("dispatchUserMessage 失败: %+v", r)
	}
	var taskID string
	waitUntil(t, 2*time.Second, "任务完成投递并进入 running", func() bool {
		var threadReady bool
		for _, th := range st.LoadThreads() {
			if th.ID == bot.ID && th.Run != nil && th.Run.State == protocol.ThreadRunRunning {
				threadReady = true
				break
			}
		}
		if !threadReady {
			return false
		}
		for _, tk := range st.LoadTasks() {
			if tk.BotID == bot.ID && tk.Status == protocol.TaskStatusRunning && tk.AwaitTurnAfter != nil {
				taskID = tk.ID
				return true
			}
		}
		return false
	})

	updatesBefore := st.updateTaskCalls.Load()
	for i := 1; i <= 10; i++ {
		payload := []byte(fmt.Sprintf(`{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/f%d.go"}}`, i))
		if r := c.call(protocol.MethodHook, map[string]any{
			"botId":      bot.ID,
			"sessionKey": defaultThreadTerminal(bot.ID),
			"payload":    payload,
		}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("hook %d 失败: %+v", i, r)
		}
	}
	if got := st.updateTaskCalls.Load() - updatesBefore; got != 0 {
		t.Fatalf("10 次 Hook 应触发 0 次磁盘 UpdateTask，实际=%d", got)
	}

	// 模拟 tasks.json 瞬态不可读时的 reload：必须保留内存任务与已记录步骤，不得清表
	tasksPath := filepath.Join(root, "state", "tasks.json")
	if err := os.Chmod(tasksPath, 0o000); err != nil {
		t.Fatalf("chmod 0000 tasks.json 失败: %v", err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("tasks.json 不可读时 reload 失败: %+v", r)
	}
	if err := os.Chmod(tasksPath, 0o644); err != nil {
		t.Fatalf("chmod 0644 tasks.json 失败: %v", err)
	}

	// 恢复权限后正常 reload，进行中任务的内存步骤仍不能被磁盘旧内容覆盖
	if r := c.call(protocol.MethodReload, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("reload 失败: %+v", r)
	}
	snap := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	var memSteps []protocol.TaskStep
	for _, tk := range snap.Tasks {
		if tk.ID == taskID {
			memSteps = tk.Steps
			break
		}
	}
	if len(memSteps) != 10 {
		t.Fatalf("reload 后内存步骤应保持 10 条，实际=%d", len(memSteps))
	}

	// reply 结单时应一次性把全部 10 条步骤随回复落盘
	argsJSON, _ := json.Marshal(map[string]any{"task_id": taskID, "text": "完成"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId":      bot.ID,
		"sessionKey": defaultThreadTerminal(bot.ID),
		"tool":       "reply",
		"arguments":  string(argsJSON),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	var diskTask *protocol.DispatchTask
	for _, tk := range store.NewFileStore(root).LoadTasks() {
		if tk.ID == taskID {
			cp := tk
			diskTask = &cp
			break
		}
	}
	if diskTask == nil || len(diskTask.Steps) != 10 {
		t.Fatalf("reply 落盘后步骤数不符: %+v", diskTask)
	}

	// 第二条任务仅追加 Hook 后执行 Stop()，停机收尾应持久化内存步骤
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId":      bot.ID,
		"prompt":        "停机保存步骤测试",
		"displayPrompt": "停机保存步骤测试",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("第二次 dispatchUserMessage 失败: %+v", r)
	}
	var taskID2 string
	waitUntil(t, 2*time.Second, "第二条任务完成投递", func() bool {
		for _, tk := range st.LoadTasks() {
			if tk.ID != taskID && tk.BotID == bot.ID && tk.Status == protocol.TaskStatusRunning && tk.AwaitTurnAfter != nil {
				taskID2 = tk.ID
				return true
			}
		}
		return false
	})
	if r := c.call(protocol.MethodHook, map[string]any{
		"botId":      bot.ID,
		"sessionKey": defaultThreadTerminal(bot.ID),
		"payload":    []byte(`{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/shutdown.go"}}`),
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("停机测试 hook 失败: %+v", r)
	}

	srv.Close()
	eng.Stop()

	var diskTask2 *protocol.DispatchTask
	for _, tk := range store.NewFileStore(root).LoadTasks() {
		if tk.ID == taskID2 {
			cp := tk
			diskTask2 = &cp
			break
		}
	}
	if diskTask2 == nil || len(diskTask2.Steps) == 0 || !strings.Contains(diskTask2.Steps[0].Text, "shutdown.go") {
		t.Fatalf("Stop() 未落盘进行中任务步骤: %+v", diskTask2)
	}
}

type pipeStreamProc struct {
	pr *os.File
	pw *os.File
}

func (p *pipeStreamProc) Stdout() io.ReadCloser { return p.pr }
func (p *pipeStreamProc) Kill() error {
	_ = p.pw.Close()
	return p.pr.Close()
}
func (p *pipeStreamProc) Wait() error { return nil }

type concurrentEventRunner struct {
	mu           sync.Mutex
	getDelay     time.Duration
	inFlight     int
	maxInFlight  int
	getCounts    map[string]int
	stream       *pipeStreamProc
	streamOpened chan struct{}
	openOnce     sync.Once
}

func (r *concurrentEventRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	switch spec.Args[0] {
	case "ls":
		return `{"terminals":[]}`, nil
	case "get":
		term := spec.Args[1]
		r.mu.Lock()
		r.inFlight++
		if r.inFlight > r.maxInFlight {
			r.maxInFlight = r.inFlight
		}
		r.getCounts[term]++
		delay := r.getDelay
		r.mu.Unlock()
		time.Sleep(delay)
		r.mu.Lock()
		r.inFlight--
		r.mu.Unlock()
		return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"working"},"turn":1}`, term), nil
	default:
		return "", nil
	}
}

func (r *concurrentEventRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	r.openOnce.Do(func() { close(r.streamOpened) })
	return r.stream, nil
}

func TestEventFollowerRefreshesTerminalsConcurrentlyAndCoalescesBursts(t *testing.T) {
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	_ = os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755)
	st := store.NewFileStore(root)
	_ = st.Bootstrap()
	claude := protocol.BuiltinAgents()[0]
	_ = st.SaveAgents([]protocol.ExternalAgent{claude})
	bot := protocol.Bot{ID: "bot-ev", Name: "EvBot", AgentID: claude.ID, WorkspacePath: filepath.Join(root, "bots", "bot-ev"), CreatedAt: protocol.NowTimestamp()}
	_ = st.SaveBots([]protocol.Bot{bot})
	now := protocol.NowTimestamp()
	termA := protocol.ThreadTerminalName("th-ev-a", 1)
	termB := protocol.ThreadTerminalName("th-ev-b", 1)
	_ = st.SaveThreads([]protocol.Thread{
		{ID: "th-ev-a", BotID: bot.ID, Title: "A", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen, RunDir: filepath.Join(root, "threads", "th-ev-a"), AgentID: claude.ID, Generation: 1, Run: &protocol.ThreadRun{Generation: 1, TerminalName: termA, State: protocol.ThreadRunRunning, StartedAt: now}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now},
		{ID: "th-ev-b", BotID: bot.ID, Title: "B", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen, RunDir: filepath.Join(root, "threads", "th-ev-b"), AgentID: claude.ID, Generation: 1, Run: &protocol.ThreadRun{Generation: 1, TerminalName: termB, State: protocol.ThreadRunRunning, StartedAt: now}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now},
	})

	pr, pw, err := os.Pipe()
	if err != nil {
		t.Fatalf("创建 pipe 失败: %v", err)
	}
	runner := &concurrentEventRunner{
		getDelay:     80 * time.Millisecond,
		getCounts:    make(map[string]int),
		stream:       &pipeStreamProc{pr: pr, pw: pw},
		streamOpened: make(chan struct{}),
	}
	eng := engine.New(st, engine.Options{
		Build: "perf-test", HomeDirectory: root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "test-ev"}),
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	defer eng.Stop()

	select {
	case <-runner.streamOpened:
	case <-time.After(2 * time.Second):
		t.Fatalf("等待事件流建立超时")
	}
	time.Sleep(150 * time.Millisecond)
	runner.mu.Lock()
	runner.maxInFlight = 0
	runner.getCounts = make(map[string]int)
	runner.mu.Unlock()

	for i := 0; i < 8; i++ {
		_, _ = fmt.Fprintf(pw, "{\"type\":\"status\",\"terminal\":%q}\n", termA)
	}
	_, _ = fmt.Fprintf(pw, "{\"type\":\"status\",\"terminal\":%q}\n", termB)

	waitUntil(t, 2*time.Second, "两终端完成刷新", func() bool {
		runner.mu.Lock()
		defer runner.mu.Unlock()
		return runner.getCounts[termA] >= 1 && runner.getCounts[termB] >= 1 && runner.inFlight == 0
	})
	time.Sleep(120 * time.Millisecond)

	runner.mu.Lock()
	maxConc := runner.maxInFlight
	countA := runner.getCounts[termA]
	runner.mu.Unlock()
	if maxConc < 2 {
		t.Fatalf("不同终端事件应并发刷新，maxInFlight=%d", maxConc)
	}
	if countA > 3 {
		t.Fatalf("同终端突发事件未合并，countA=%d", countA)
	}
}

type controlledOutOfOrderRunner struct {
	mu               sync.Mutex
	armed            bool
	armedCall        int
	firstGetEntered  chan struct{}
	releaseFirstGet  chan struct{}
	secondGetEntered chan struct{}
	releaseSecondGet chan struct{}
	initPayload      string
	firstPayload     string
	secondPayload    string
}

func (r *controlledOutOfOrderRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	switch spec.Args[0] {
	case "ls":
		return `{"terminals":[]}`, nil
	case "get":
		r.mu.Lock()
		armed := r.armed
		if !armed {
			initP := r.initPayload
			r.mu.Unlock()
			return initP, nil
		}
		r.armedCall++
		callNo := r.armedCall
		first, second := r.firstPayload, r.secondPayload
		r.mu.Unlock()
		if callNo == 1 {
			close(r.firstGetEntered)
			<-r.releaseFirstGet
			return first, nil
		}
		if callNo == 2 {
			close(r.secondGetEntered)
			<-r.releaseSecondGet
			return second, nil
		}
		return second, nil
	default:
		return "", nil
	}
}

func (r *controlledOutOfOrderRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, fmt.Errorf("not implemented")
}

func TestStaleOutOfOrderRefreshDoesNotFailRunningTaskOrOverwriteTitle(t *testing.T) {
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	_ = os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755)
	st := store.NewFileStore(root)
	_ = st.Bootstrap()
	claude := protocol.BuiltinAgents()[0]
	_ = st.SaveAgents([]protocol.ExternalAgent{claude})
	bot := protocol.Bot{ID: "bot-ooo", Name: "OOOBot", AgentID: claude.ID, WorkspacePath: filepath.Join(root, "bots", "bot-ooo"), CreatedAt: protocol.NowTimestamp()}
	_ = st.SaveBots([]protocol.Bot{bot})
	now := protocol.NowTimestamp()
	term := protocol.ThreadTerminalName("th-ooo", 1)
	_ = st.SaveThreads([]protocol.Thread{
		{ID: "th-ooo", BotID: bot.ID, Title: "OOO", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen, RunDir: filepath.Join(root, "threads", "th-ooo"), AgentID: claude.ID, Generation: 1, Run: &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: now}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now},
	})
	baseline := 0
	_ = st.UpsertTask(protocol.DispatchTask{
		ID: "task-ooo", BotID: bot.ID, BotName: bot.Name, ThreadID: "th-ooo",
		Prompt: "运行中任务", Status: protocol.TaskStatusRunning, AwaitTurnAfter: &baseline,
		CreatedAt: now, FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	})

	runner := &controlledOutOfOrderRunner{
		firstGetEntered:  make(chan struct{}),
		releaseFirstGet:  make(chan struct{}),
		secondGetEntered: make(chan struct{}),
		releaseSecondGet: make(chan struct{}),
		initPayload:      fmt.Sprintf(`{"name":%q,"state":"live","address":"t99z","status":{"state":"working"},"turn":1,"title":"init-title"}`, term),
		// 携带 exit_code + reason 确保若未被序号守卫拦截会直接触发不可逆 AgentExited 失败结算
		firstPayload:  fmt.Sprintf(`{"name":%q,"state":"finished","exit_code":1,"reason":"exited","title":"stale-title"}`, term),
		secondPayload: fmt.Sprintf(`{"name":%q,"state":"live","address":"t99z","status":{"state":"working"},"turn":1,"title":"fresh-title"}`, term),
	}
	eng := engine.New(st, engine.Options{
		Build: "perf-test", HomeDirectory: root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "test-ooo"}),
		DisableScheduleLoop:  true,
		DisableEventFollower: true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		TurnSettleDuration:   50 * time.Millisecond,
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	defer eng.Stop()

	sock := newShortSocketPath(t, "lb-ooo-*")
	srv := transport.NewServer(transport.ServerConfig{SocketPath: sock, Build: "perf-test", Handler: eng})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	defer srv.Close()

	h := &testHarness{t: t, root: root, sock: sock, store: st, eng: eng, srv: srv}
	c1 := h.dialUnix(protocol.ClientKindTool)
	c2 := h.dialUnix(protocol.ClientKindTool)

	// 交错时序：A(reqSeq=1) 发起 -> B(reqSeq=2) 发起但在途阻塞 -> A 带着退出失败结果先返回 -> 必须被丢弃 -> B 返回 working
	runner.mu.Lock()
	runner.armed = true
	runner.mu.Unlock()

	firstDone := make(chan protocol.EngineReply, 1)
	go func() { firstDone <- c1.call(protocol.MethodRefreshBotStates, nil) }()
	select {
	case <-runner.firstGetEntered:
	case <-time.After(2 * time.Second):
		t.Fatalf("等待 A 刷新进入 get 超时")
	}

	secondDone := make(chan protocol.EngineReply, 1)
	go func() { secondDone <- c2.call(protocol.MethodRefreshBotStates, nil) }()
	select {
	case <-runner.secondGetEntered:
	case <-time.After(2 * time.Second):
		t.Fatalf("等待 B 刷新进入 get 超时")
	}

	// B 仍在途时放行 A（带 exit_code=1），A 必须因 reqSeq < latestRequestedSeq 被丢弃，不能触发失败结算
	close(runner.releaseFirstGet)
	if r := <-firstDone; r.Kind != protocol.ReplyKindOK {
		t.Fatalf("A refreshBotStates 失败: %+v", r)
	}
	for _, tk := range st.LoadTasks() {
		if tk.ID == "task-ooo" && tk.Status != protocol.TaskStatusRunning {
			t.Fatalf("B 尚在途时旧退出响应 A 错误结算了运行中任务: status=%q err=%v", tk.Status, tk.ErrorMessage)
		}
	}

	close(runner.releaseSecondGet)
	if r := <-secondDone; r.Kind != protocol.ReplyKindOK {
		t.Fatalf("B refreshBotStates 失败: %+v", r)
	}

	snap := c2.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if stGot := snap.ThreadStatuses["th-ooo"].State; stGot != protocol.BotStateWorking {
		t.Fatalf("期望状态保持 working: got=%q", stGot)
	}
	if titleGot := snap.SessionTitles["th-ooo"]; titleGot != "fresh-title" {
		t.Fatalf("期望标题为 fresh-title: got=%q", titleGot)
	}
}

type subagentListRunner struct {
	mu        sync.Mutex
	lsCalls   int
	failLs    bool
	terminals []string
	parentOf  map[string]string
	omitGet   map[string]bool
}

func (r *subagentListRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	switch spec.Args[0] {
	case "ls":
		isSub := false
		for _, a := range spec.Args {
			if a == rt.SubagentKindLabel {
				isSub = true
				break
			}
		}
		if isSub {
			r.lsCalls++
			if r.failLs {
				return "", fmt.Errorf("transient ls error")
			}
			var items []map[string]any
			for name, parent := range r.parentOf {
				items = append(items, map[string]any{
					"name":   name,
					"state":  "live",
					"status": "working",
					"agent":  "claude-code",
					"cwd":    "/tmp/repo",
					"turn":   1,
					"labels": map[string]any{
						"lulubot":         "1",
						"lulubot_kind":    "subagent",
						rt.ParentLabelKey: parent,
					},
				})
			}
			raw, _ := json.Marshal(map[string]any{"terminals": items})
			return string(raw), nil
		}
		var terms []map[string]any
		for _, tname := range r.terminals {
			terms = append(terms, map[string]any{"name": tname, "state": "live"})
		}
		raw, _ := json.Marshal(map[string]any{"terminals": terms})
		return string(raw), nil
	case "get":
		name := spec.Args[1]
		if parent, ok := r.parentOf[name]; ok {
			obj := map[string]any{
				"name":   name,
				"state":  "live",
				"status": map[string]any{"state": "working"},
				"cwd":    "/tmp/repo",
				"turn":   1,
			}
			if !r.omitGet[name] {
				obj["labels"] = map[string]any{
					"lulubot":         "1",
					"lulubot_kind":    "subagent",
					rt.ParentLabelKey: parent,
					rt.AgentLabelKey:  "claude-code",
				}
			}
			raw, _ := json.Marshal(obj)
			return string(raw), nil
		}
		return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"idle"},"turn":1}`, name), nil
	default:
		return "", nil
	}
}

func (r *subagentListRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, fmt.Errorf("not implemented")
}

func TestSubagentRefreshSingleLsParentFallbackAndErrorPreservation(t *testing.T) {
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	_ = os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755)
	st := store.NewFileStore(root)
	_ = st.Bootstrap()
	claude := protocol.BuiltinAgents()[0]
	_ = st.SaveAgents([]protocol.ExternalAgent{claude})
	bot := protocol.Bot{ID: "bot-sub", Name: "SubBot", AgentID: claude.ID, WorkspacePath: filepath.Join(root, "bots", "bot-sub"), CreatedAt: protocol.NowTimestamp()}
	_ = st.SaveBots([]protocol.Bot{bot})
	now := protocol.NowTimestamp()
	var threads []protocol.Thread
	var terms []string
	for i := 0; i < 4; i++ {
		tid := fmt.Sprintf("th-sub-%d", i)
		term := protocol.ThreadTerminalName(tid, 1)
		terms = append(terms, term)
		threads = append(threads, protocol.Thread{
			ID: tid, BotID: bot.ID, Title: tid, Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen,
			RunDir: filepath.Join(root, "threads", tid), AgentID: claude.ID, Generation: 1,
			Run:       &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: now},
			CreatedAt: now, UpdatedAt: now, LastActiveAt: now,
		})
	}
	_ = st.SaveThreads(threads)

	runner := &subagentListRunner{
		terminals: terms,
		parentOf: map[string]string{
			"sub-a": protocol.ThreadTerminalName("th-sub-1", 1),
			"sub-b": protocol.ThreadTerminalName("th-sub-3", 1),
		},
		omitGet: map[string]bool{"sub-b": true},
	}
	eng := engine.New(st, engine.Options{
		Build: "perf-test", HomeDirectory: root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "test-sub"}),
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	defer eng.Stop()

	sock := newShortSocketPath(t, "lb-sub-*")
	srv := transport.NewServer(transport.ServerConfig{SocketPath: sock, Build: "perf-test", Handler: eng})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	defer srv.Close()

	runner.mu.Lock()
	runner.lsCalls = 0
	runner.mu.Unlock()

	h := &testHarness{t: t, root: root, sock: sock, store: st, eng: eng, srv: srv}
	c := h.dialUnix(protocol.ClientKindTool)
	if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("refreshBotStates 失败: %+v", r)
	}

	runner.mu.Lock()
	lsCount := runner.lsCalls
	runner.mu.Unlock()
	if lsCount != 1 {
		t.Fatalf("4 个活跃话题下子代理刷新应只调用 1 次全局 hc ls，实际=%d", lsCount)
	}

	snap1 := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if len(snap1.SubagentsByThread["th-sub-1"]) != 1 || snap1.SubagentsByThread["th-sub-1"][0].Name != "sub-a" {
		t.Fatalf("th-sub-1 子代理映射不符: %+v", snap1.SubagentsByThread)
	}
	if len(snap1.SubagentsByThread["th-sub-3"]) != 1 || snap1.SubagentsByThread["th-sub-3"][0].Name != "sub-b" {
		t.Fatalf("get 缺父标签未回退 ls 父标签: %+v", snap1.SubagentsByThread)
	}

	// 全局 ls 瞬态报错必须保留已有子代理状态，不清空
	runner.mu.Lock()
	runner.failLs = true
	runner.mu.Unlock()
	if r := c.call(protocol.MethodRefreshBotStates, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("ls 失败时 refreshBotStates 应正常返回: %+v", r)
	}
	snap2 := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if len(snap2.SubagentsByThread["th-sub-1"]) != 1 || len(snap2.SubagentsByThread["th-sub-3"]) != 1 {
		t.Fatalf("ls 瞬态报错误清空了子代理列表: %+v", snap2.SubagentsByThread)
	}
}
