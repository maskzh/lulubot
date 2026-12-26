package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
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

// startHarnessOnRoot 在指定数据根目录启动隔离引擎与 unix server，返回 harness 与幂等停止函数。
func startHarnessOnRoot(t *testing.T, root string, runner *mockHerdrRunner, disableSchedule bool, idleReclaim time.Duration) (*testHarness, func()) {
	t.Helper()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "p1-test",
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
		Build:                 "p1-test",
		HomeDirectory:         root,
		Runtime:               herdr,
		DisableEventFollower:  true,
		DisableScheduleLoop:   disableSchedule,
		Secrets:               secrets.New(secrets.NewMemoryStore(nil), nil),
		RenderCardTimeout:     5 * time.Second,
		TurnSettleDuration:    50 * time.Millisecond,
		ScheduleCheckInterval: 25 * time.Millisecond,
		IdleReclaimDuration:   idleReclaim,
		IdleReclaimCheckEvery: 25 * time.Millisecond,
		AgentInstalledLookup:  func(string) bool { return true },
		RexInstalledDetector:  func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	_ = os.Remove(sock)
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sock,
		Build:                 "p1-test",
		GeneratedContentStore: st.GeneratedContentStore(),
		Handler:               eng,
		MacInvokeTimeout:      1 * time.Second,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	eng.SetMacInvoker(srv.InvokeMac)
	var once sync.Once
	stop := func() {
		once.Do(func() {
			srv.Close()
			eng.Stop()
		})
	}
	t.Cleanup(stop)
	return &testHarness{t: t, root: root, sock: sock, store: st, runner: runner, eng: eng, srv: srv}, stop
}

// newShortTestHarness 创建使用短数据目录的隔离 harness，避免 unix socket 路径超过系统 104 字节上限。
func newShortTestHarness(t *testing.T) *testHarness {
	t.Helper()
	root, err := os.MkdirTemp("", "lulu-p1-")
	if err != nil {
		t.Fatalf("创建短数据目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	h, _ := startHarnessOnRoot(t, root, newMockHerdrRunner(), true, 0)
	return h
}

func loadThread(t *testing.T, h *testHarness, threadID string) protocol.Thread {
	t.Helper()
	for _, th := range h.store.LoadThreads() {
		if th.ID == threadID {
			return th
		}
	}
	t.Fatalf("未找到话题 %s", threadID)
	return protocol.Thread{}
}

// threadMessages 返回指定话题所有代次终端收到的消息（按投递顺序）。
func threadMessages(h *testHarness, runner *mockHerdrRunner, threadID string) []string {
	th := protocol.Thread{ID: threadID}
	for _, item := range h.store.LoadThreads() {
		if item.ID == threadID {
			th = item
			break
		}
	}
	maxGen := th.Generation
	if maxGen < 1 {
		maxGen = 1
	}
	terms := make(map[string]struct{})
	for gen := 1; gen <= maxGen; gen++ {
		terms[protocol.ThreadTerminalName(threadID, gen)] = struct{}{}
	}
	if th.Run != nil && th.Run.TerminalName != "" {
		terms[th.Run.TerminalName] = struct{}{}
	}
	var out []string
	for _, rec := range runner.allMessages() {
		if _, ok := terms[rec.Terminal]; ok {
			out = append(out, rec.Message)
		}
	}
	return out
}

func runningTaskOnThread(h *testHarness, threadID string) (protocol.DispatchTask, bool) {
	for _, tk := range h.store.LoadTasks() {
		if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning {
			return tk, true
		}
	}
	return protocol.DispatchTask{}, false
}

func TestP1ThreadsParallelIsolation(t *testing.T) {
	// 验收 1：同一 Bot 话题 A 阻塞时 B 正常推进；追问/取消 A 不影响 B。
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	threadA := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "话题A"}).Thread
	threadB := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "话题B"}).Thread
	if threadA == nil || threadB == nil || threadA.ID == threadB.ID {
		t.Fatalf("新建双话题失败: A=%+v B=%+v", threadA, threadB)
	}

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadA.ID, "prompt": "A 阻塞审批", "displayPrompt": "A 阻塞审批"})
	waitUntil(t, 2*time.Second, "话题 A 收到首条消息", func() bool { return len(threadMessages(h, h.runner, threadA.ID)) == 1 })
	termA := loadThread(t, h, threadA.ID).Run.TerminalName
	h.runner.mu.Lock()
	h.runner.liveStatus[termA] = protocol.BotStateBlocked
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	snap := c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[threadA.ID].State; got != protocol.BotStateBlocked {
		t.Fatalf("话题 A 应处于 blocked，实际: %s", got)
	}

	// A 阻塞时 B 正常投递并推进
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "B 并行推进", "displayPrompt": "B 并行推进"})
	waitUntil(t, 2*time.Second, "话题 B 在 A 阻塞时收到消息", func() bool { return len(threadMessages(h, h.runner, threadB.ID)) == 1 })
	termB := loadThread(t, h, threadB.ID).Run.TerminalName
	if termB == termA {
		t.Fatalf("话题 A/B 不应共用终端: %s", termA)
	}

	// 追问 A 不影响 B
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadA.ID, "prompt": "追问 A", "displayPrompt": "追问 A"})
	// 追问 B 仍能送达且 B 任务保持运行
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "追问 B", "displayPrompt": "追问 B"})
	waitUntil(t, 2*time.Second, "话题 B 追问送达", func() bool { return len(threadMessages(h, h.runner, threadB.ID)) == 2 })
	taskA, okA := runningTaskOnThread(h, threadA.ID)
	_, okB := runningTaskOnThread(h, threadB.ID)
	if !okA || !okB {
		t.Fatalf("应同时存在 A/B 运行中任务: okA=%v okB=%v", okA, okB)
	}
	for _, fu := range taskA.FollowUps {
		if strings.TrimSpace(fu.Prompt) != "追问 A" {
			t.Fatalf("A 追问未并入 A 任务: %+v", taskA.FollowUps)
		}
	}
	if len(taskA.FollowUps) == 0 {
		t.Fatalf("A 追问应并入 A 任务")
	}

	// 取消 A 只影响 A，B 任务仍运行且可继续收取追问
	_ = c.call(protocol.MethodCancelTask, map[string]any{"task": taskA})
	waitUntil(t, 2*time.Second, "话题 A 任务已取消", func() bool {
		_, running := runningTaskOnThread(h, threadA.ID)
		return !running
	})
	if _, running := runningTaskOnThread(h, threadB.ID); !running {
		t.Fatalf("取消 A 不应影响 B 任务")
	}
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "B 继续推进", "displayPrompt": "B 继续推进"})
	waitUntil(t, 2*time.Second, "B 在 A 取消后继续收到消息", func() bool { return len(threadMessages(h, h.runner, threadB.ID)) == 3 })
	h.runner.mu.Lock()
	defer h.runner.mu.Unlock()
	for _, killed := range h.runner.killedTerms {
		if killed == termB {
			t.Fatalf("取消 A 不应停止 B 终端 %s", termB)
		}
	}
}

func TestP1ThreadsSameTargetDirHint(t *testing.T) {
	// 验收 2：同一 Bot 两话题指向同一目标目录均可运行，后到者收到 worktree 建议提示。
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	targetDir := filepath.Join(t.TempDir(), "shared-project")
	if err := os.MkdirAll(targetDir, 0o755); err != nil {
		t.Fatal(err)
	}
	threadA := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "先到话题", "targetDir": targetDir}).Thread
	threadB := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "后到话题", "targetDir": targetDir}).Thread
	if threadA == nil || threadB == nil {
		t.Fatalf("创建同目录话题失败")
	}

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadA.ID, "prompt": "先到任务", "displayPrompt": "先到任务"})
	waitUntil(t, 2*time.Second, "先到话题开始运行", func() bool { return len(threadMessages(h, h.runner, threadA.ID)) == 1 })
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "后到任务", "displayPrompt": "后到任务"})
	waitUntil(t, 2*time.Second, "后到话题开始运行", func() bool { return len(threadMessages(h, h.runner, threadB.ID)) == 1 })

	if got := threadMessages(h, h.runner, threadB.ID)[0]; !strings.Contains(got, "worktree") || !strings.Contains(got, targetDir) {
		t.Fatalf("后到话题应收到 worktree 建议提示，实际:\n%s", got)
	}
	if got := threadMessages(h, h.runner, threadA.ID)[0]; strings.Contains(got, "worktree") {
		t.Fatalf("先到话题不应收到 worktree 提示:\n%s", got)
	}
	if loadThread(t, h, threadA.ID).Run == nil || loadThread(t, h, threadB.ID).Run == nil {
		t.Fatalf("同目录双话题都应处于运行态")
	}
}

func TestP1ThreadTerminalNamesBinding(t *testing.T) {
	// 验收 5：默认话题与新建话题终端名 ≤32 字符且唯一，可经持久化绑定表反查完整 (threadId, generation)。
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	if len(bot.ID) != 36 {
		t.Fatalf("默认话题 ID 应为 36 位 UUID，实际 %q (%d)", bot.ID, len(bot.ID))
	}
	threadA := c.call(protocol.MethodCreateThread, map[string]any{"botId": bot.ID, "title": "话题A"}).Thread
	threadB := c.call(protocol.MethodCreateThread, map[string]any{"botId": bot.ID, "title": "话题B"}).Thread
	if threadA == nil || threadB == nil {
		t.Fatalf("创建话题失败")
	}
	ids := []string{bot.ID, threadA.ID, threadB.ID}
	seen := make(map[string]string)
	var persisted []protocol.Thread
	for i, id := range ids {
		for gen := 1; gen <= 2; gen++ {
			name := protocol.ThreadTerminalName(id, gen)
			if len(name) > 32 {
				t.Fatalf("终端名超长: %q (%d)", name, len(name))
			}
			if prev, dup := seen[name]; dup {
				t.Fatalf("终端名冲突: %q 同时用于 %s 与 %s", name, prev, id)
			}
			seen[name] = id
		}
		gen := 1 + i%2
		name := protocol.ThreadTerminalName(id, gen)
		th := protocol.Thread{
			ID:         id,
			BotID:      bot.ID,
			Title:      "话题",
			Kind:       protocol.ThreadKindUser,
			Status:     protocol.ThreadStatusOpen,
			RunDir:     filepath.Join(h.root, "threads", id),
			Generation: gen,
			Run:        &protocol.ThreadRun{Generation: gen, TerminalName: name, State: protocol.ThreadRunRunning},
		}
		if i == 0 {
			th.Kind = protocol.ThreadKindDefault
		}
		persisted = append(persisted, th)
		if err := h.store.UpsertThread(th); err != nil {
			t.Fatalf("持久化话题失败: %v", err)
		}
	}
	stored := h.store.LoadThreads()
	for _, want := range persisted {
		name := want.Run.TerminalName
		got, gen, ok := protocol.FindThreadByTerminalName(stored, name)
		if !ok || got.ID != want.ID || gen != want.Run.Generation {
			t.Fatalf("反查绑定失败 name=%s want=(%s,%d) got=(%s,%d) ok=%v", name, want.ID, want.Run.Generation, got.ID, gen, ok)
		}
	}
}

func snapshotTree(t *testing.T, root string) map[string]string {
	t.Helper()
	out := make(map[string]string)
	err := filepath.Walk(root, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		switch {
		case info.Mode()&os.ModeSymlink != 0:
			target, _ := os.Readlink(path)
			out[rel] = "link:" + target
		case info.IsDir():
			out[rel] = "dir:" + info.Mode().Perm().String()
		default:
			data, _ := os.ReadFile(path)
			out[rel] = "file:" + info.Mode().Perm().String() + ":" + string(data)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("遍历目录 %s 失败: %v", root, err)
	}
	return out
}

func TestP1ThreadsTargetDirUntouched(t *testing.T) {
	// 验收 8：4 种引擎的话题运行前后，外部目标目录文件树完全一致。
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	for _, agent := range protocol.BuiltinAgents() {
		t.Run(string(agent.Integration), func(t *testing.T) {
			bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": agent}).Bot)
			targetDir := t.TempDir()
			if err := os.MkdirAll(filepath.Join(targetDir, "sub"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(targetDir, "sub", "keep.txt"), []byte("existing"), 0o644); err != nil {
				t.Fatal(err)
			}
			before := snapshotTree(t, targetDir)
			thread := c.call(protocol.MethodCreateThread, map[string]any{"botId": bot.ID, "title": "目标目录话题", "targetDir": targetDir}).Thread
			if thread == nil {
				t.Fatalf("创建话题失败")
			}
			_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "读取目标目录", "displayPrompt": "读取目标目录"})
			waitUntil(t, 2*time.Second, "话题消息送达", func() bool { return len(threadMessages(h, h.runner, thread.ID)) == 1 })
			after := snapshotTree(t, targetDir)
			if !reflect.DeepEqual(before, after) {
				t.Fatalf("LuluBot 不应写入目标目录 %s\nbefore=%v\nafter=%v", targetDir, before, after)
			}
			th := loadThread(t, h, thread.ID)
			wantMode := protocol.ThreadLaunchModeHosted
			if agent.Integration == protocol.IntegrationClaudeCode {
				wantMode = protocol.ThreadLaunchModeDirect
			}
			if th.LaunchMode != wantMode {
				t.Fatalf("LaunchMode 应=%s，实际=%s", wantMode, th.LaunchMode)
			}
			if th.LaunchMode == protocol.ThreadLaunchModeHosted {
				linkTarget, err := filepath.EvalSymlinks(filepath.Join(th.RunDir, "target"))
				resolvedTarget, _ := filepath.EvalSymlinks(targetDir)
				if err != nil || linkTarget != resolvedTarget {
					t.Fatalf("托管运行目录应含指向目标目录的 target 软链: link=%q target=%q err=%v", linkTarget, resolvedTarget, err)
				}
			}
		})
	}
}

func TestP1SelfDispatchNewThreadResultReturns(t *testing.T) {
	// 验收 10：Bot 给自己 bot_message_send(thread="new") 开出并行话题，结果回传到发起话题。
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "主话题待命", "displayPrompt": "主话题待命"})
	waitUntil(t, 2*time.Second, "主话题消息送达", func() bool { return len(threadMessages(h, h.runner, lead.ID)) == 1 })
	rootTask, ok := runningTaskOnThread(h, lead.ID)
	if !ok {
		t.Fatalf("主话题应存在运行中任务")
	}

	sendArgs, _ := json.Marshal(map[string]any{
		"bot": lead.Name, "message": "自查任务", "thread": "new", "task_id": rootTask.ID,
	})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs)})
	childTaskID, childThreadID := parseBotSendReply(t, r)
	if childThreadID == "" || childThreadID == lead.ID {
		t.Fatalf("自派新话题应返回独立 threadId，实际=%q (task=%s)", childThreadID, childTaskID)
	}
	childThread := loadThread(t, h, childThreadID)
	if childThread.BotID != lead.ID || childThread.Kind != protocol.ThreadKindDispatch {
		t.Fatalf("自派话题归属异常: %+v", childThread)
	}
	waitUntil(t, 2*time.Second, "新话题收到自查任务", func() bool { return len(threadMessages(h, h.runner, childThreadID)) == 1 })

	// 原话题先结单，确保后续协作回传可直接投递
	replyRoot, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已派发自查"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(replyRoot)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("主话题 reply 失败: %+v", r)
	}

	replyChild, _ := json.Marshal(map[string]any{"task_id": childTaskID, "text": "自查结果 ABC"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(replyChild)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("自查话题 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "结果回传发起话题", func() bool {
		msgs := threadMessages(h, h.runner, lead.ID)
		return len(msgs) >= 2 && strings.Contains(msgs[len(msgs)-1], "自查结果 ABC")
	})
}

func findRunCallForTerminal(runner *mockHerdrRunner, term string) string {
	runner.mu.Lock()
	defer runner.mu.Unlock()
	for _, call := range runner.runCalls {
		for i := 0; i+1 < len(call); i++ {
			if call[i] == "--name" && call[i+1] == term {
				return strings.Join(call, " ")
			}
		}
	}
	return ""
}

func newShortRoot(t *testing.T, prefix string) string {
	t.Helper()
	root, err := os.MkdirTemp("", prefix)
	if err != nil {
		t.Fatalf("创建短数据目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	return root
}

func TestP1ThreadsRestartRestoresSessions(t *testing.T) {
	// 验收 3（上）：重启 server 后 A、B 分别恢复到各自外部会话。
	root := newShortRoot(t, "lulu-p1-rs-")
	h1, stop1 := startHarnessOnRoot(t, root, newMockHerdrRunner(), true, 0)
	c1 := h1.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c1, *c1.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	threadA := c1.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "恢复A"}).Thread
	threadB := c1.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "恢复B"}).Thread

	_ = c1.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadA.ID, "prompt": "A 第一轮", "displayPrompt": "A 第一轮"})
	_ = c1.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "B 第一轮", "displayPrompt": "B 第一轮"})
	waitUntil(t, 2*time.Second, "A/B 首轮送达", func() bool {
		return len(threadMessages(h1, h1.runner, threadA.ID)) == 1 && len(threadMessages(h1, h1.runner, threadB.ID)) == 1
	})
	sessionA := loadThread(t, h1, threadA.ID).Session.ExternalID
	sessionB := loadThread(t, h1, threadB.ID).Session.ExternalID
	if sessionA == "" || sessionB == "" || sessionA == sessionB {
		t.Fatalf("A/B 应各自绑定独立会话: A=%q B=%q", sessionA, sessionB)
	}
	stop1()

	runner2 := newMockHerdrRunner()
	h2, _ := startHarnessOnRoot(t, root, runner2, true, 0)
	c2 := h2.dialUnix(protocol.ClientKindTool)
	_ = c2.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadA.ID, "prompt": "A 重启后", "displayPrompt": "A 重启后"})
	_ = c2.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "B 重启后", "displayPrompt": "B 重启后"})
	waitUntil(t, 2*time.Second, "重启后 A/B 恢复投递", func() bool {
		msgsA := threadMessages(h2, runner2, threadA.ID)
		msgsB := threadMessages(h2, runner2, threadB.ID)
		return len(msgsA) > 0 && strings.Contains(msgsA[len(msgsA)-1], "A 重启后") &&
			len(msgsB) > 0 && strings.Contains(msgsB[len(msgsB)-1], "B 重启后")
	})
	thA := loadThread(t, h2, threadA.ID)
	thB := loadThread(t, h2, threadB.ID)
	if thA.Session.ExternalID != sessionA || thB.Session.ExternalID != sessionB {
		t.Fatalf("重启后会话绑定发生变化: A=%q->%q B=%q->%q", sessionA, thA.Session.ExternalID, sessionB, thB.Session.ExternalID)
	}
	cmdA := findRunCallForTerminal(runner2, thA.Run.TerminalName)
	cmdB := findRunCallForTerminal(runner2, thB.Run.TerminalName)
	if !strings.Contains(cmdA, "--resume "+sessionA) || strings.Contains(cmdA, sessionB) {
		t.Fatalf("话题 A 应以自身会话恢复，实际命令:\n%s", cmdA)
	}
	if !strings.Contains(cmdB, "--resume "+sessionB) || strings.Contains(cmdB, sessionA) {
		t.Fatalf("话题 B 应以自身会话恢复，实际命令:\n%s", cmdB)
	}
}

func TestP1ThreadsUnboundColdStartHistoryPerThread(t *testing.T) {
	// 验收 3（下）：Codex / AGY 未绑定会话冷启动注入本话题最近问答，命令不含 --last / --continue。
	for _, agent := range []protocol.ExternalAgent{protocol.BuiltinAgents()[1], protocol.BuiltinAgents()[2]} {
		t.Run(string(agent.Integration), func(t *testing.T) {
			h := newShortTestHarness(t)
			c := h.dialUnix(protocol.ClientKindTool)
			bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": agent}).Bot)
			thread1 := c.call(protocol.MethodCreateThread, map[string]any{"botId": bot.ID, "title": "话题一"}).Thread
			thread2 := c.call(protocol.MethodCreateThread, map[string]any{"botId": bot.ID, "title": "话题二"}).Thread

			sendAndReply := func(threadID, prompt, answer string) {
				_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadID, "prompt": prompt, "displayPrompt": prompt})
				waitUntil(t, 2*time.Second, "消息送达", func() bool {
					msgs := threadMessages(h, h.runner, threadID)
					return len(msgs) > 0 && strings.Contains(msgs[len(msgs)-1], prompt)
				})
				var taskID string
				for _, tk := range h.store.LoadTasks() {
					if tk.ThreadID == threadID && tk.Status == protocol.TaskStatusRunning {
						taskID = tk.ID
					}
				}
				replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": answer})
				if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
					t.Fatalf("reply 失败: %+v", r)
				}
			}
			sendAndReply(thread1.ID, "话题一问题", "话题一答案")
			sendAndReply(thread2.ID, "话题二问题", "话题二答案")

			term1 := loadThread(t, h, thread1.ID).Run.TerminalName
			h.runner.mu.Lock()
			delete(h.runner.liveTerms, term1)
			h.runner.runCalls = nil
			h.runner.mu.Unlock()
			_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread1.ID, "prompt": "话题一再次提问", "displayPrompt": "话题一再次提问"})
			waitUntil(t, 2*time.Second, "话题一冷启动消息送达", func() bool { return len(threadMessages(h, h.runner, thread1.ID)) == 2 })
			second := threadMessages(h, h.runner, thread1.ID)[1]
			for _, want := range []string{"话题一问题", "话题一答案", "话题一再次提问"} {
				if !strings.Contains(second, want) {
					t.Fatalf("冷启动首条消息缺少本话题上下文 %q:\n%s", want, second)
				}
			}
			for _, unwanted := range []string{"话题二问题", "话题二答案"} {
				if strings.Contains(second, unwanted) {
					t.Fatalf("冷启动首条消息不应混入其他话题历史 %q:\n%s", unwanted, second)
				}
			}
			th1 := loadThread(t, h, thread1.ID)
			cmd := findRunCallForTerminal(h.runner, th1.Run.TerminalName)
			if cmd == "" {
				t.Fatalf("未记录到冷启动命令")
			}
			for _, forbidden := range []string{"--last", "--continue", " resume ", "--conversation"} {
				if strings.Contains(cmd, forbidden) {
					t.Fatalf("冷启动命令不应包含 %q: %s", forbidden, cmd)
				}
			}
		})
	}
}

func TestP1ThreadsStaleCallbacksDropped(t *testing.T) {
	// 验收 4（上）：旧代次 Hook、reply、卡片回调全部丢弃。
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	thread := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "代次话题"}).Thread

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "第一轮", "displayPrompt": "第一轮"})
	waitUntil(t, 2*time.Second, "第一轮送达", func() bool { return len(threadMessages(h, h.runner, thread.ID)) == 1 })
	firstTask, _ := runningTaskOnThread(h, thread.ID)
	replyArgs, _ := json.Marshal(map[string]any{"task_id": firstTask.ID, "text": "第一轮完成"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("第一轮 reply 失败: %+v", r)
	}
	oldTerm := loadThread(t, h, thread.ID).Run.TerminalName
	h.runner.mu.Lock()
	delete(h.runner.liveTerms, oldTerm)
	h.runner.mu.Unlock()

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "第二轮", "displayPrompt": "第二轮"})
	waitUntil(t, 2*time.Second, "第二轮送达", func() bool { return len(threadMessages(h, h.runner, thread.ID)) == 2 })
	curThread := loadThread(t, h, thread.ID)
	if curThread.Generation < 2 || curThread.Run == nil || curThread.Run.TerminalName == oldTerm {
		t.Fatalf("应已进入新代次: %+v", curThread)
	}
	sessionBefore := curThread.Session.ExternalID
	curTask, ok := runningTaskOnThread(h, thread.ID)
	if !ok {
		t.Fatalf("当前代次应有运行中任务")
	}

	// 旧代次 Hook
	staleHook := []byte(`{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"echo stale"},"session_id":"stale-session-old"}`)
	if r := c.call(protocol.MethodHook, map[string]any{"botId": lead.ID, "sessionKey": oldTerm, "payload": staleHook}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("旧代次 Hook 请求应被接收后静默丢弃: %+v", r)
	}
	if got := loadThread(t, h, thread.ID).Session.ExternalID; got != sessionBefore {
		t.Fatalf("旧代次 Hook 不应改写会话绑定: %q -> %q", sessionBefore, got)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	if act, exists := snap.Snapshot.Snapshot.ThreadActivities[thread.ID]; exists && act.Kind == "runningCommand" {
		t.Fatalf("旧代次 Hook 不应写入当前活动: %+v", act)
	}

	// 旧代次 reply
	staleReply, _ := json.Marshal(map[string]any{"task_id": curTask.ID, "text": "旧代次回复"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "sessionKey": oldTerm, "tool": "reply", "arguments": string(staleReply)}); r.Error == nil {
		t.Fatalf("旧代次 reply 应被拒绝，实际: %+v", r)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == curTask.ID && tk.Reply != nil {
			t.Fatalf("旧代次 reply 不应写入当前任务: %+v", tk.Reply)
		}
	}

	// 旧代次卡片回调
	surface := protocol.BotSurface{
		ID: "sf-stale-gen", BotID: lead.ID, ThreadID: thread.ID, Generation: 1,
		TaskID: &curTask.ID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		Components: []map[string]protocol.A2UIValue{}, CreatedAt: protocol.NowTimestamp(), UpdatedAt: protocol.NowTimestamp(),
	}
	if err := h.store.UpsertSurface(surface); err != nil {
		t.Fatalf("写入卡片失败: %v", err)
	}
	taskCountBefore := len(h.store.LoadTasks())
	if r := c.call(protocol.MethodSubmitSurfaceAction, map[string]any{"surface": protocol.BotSurface{ID: surface.ID}, "actionName": "confirm"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("提交卡片请求失败: %+v", r)
	}
	waitUntil(t, 1*time.Second, "旧代次卡片回调不生成任务", func() bool { return len(h.store.LoadTasks()) == taskCountBefore })
}

func TestP1ThreadsStoppingReconcileOnRestart(t *testing.T) {
	// 验收 4（下）：stopping 状态重启对账后继续停完终端并清空 Run。
	root := newShortRoot(t, "lulu-p1-stop-")
	h1, stop1 := startHarnessOnRoot(t, root, newMockHerdrRunner(), true, 0)
	c1 := h1.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c1, *c1.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	thread := c1.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "待停止话题"}).Thread
	_ = c1.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "启动终端", "displayPrompt": "启动终端"})
	waitUntil(t, 2*time.Second, "终端启动并送达", func() bool { return len(threadMessages(h1, h1.runner, thread.ID)) == 1 })
	th := loadThread(t, h1, thread.ID)
	if th.Run == nil {
		t.Fatalf("话题应存在 Run")
	}
	termName := th.Run.TerminalName
	th.Run.State = protocol.ThreadRunStopping
	if err := h1.store.UpsertThread(th); err != nil {
		t.Fatalf("写入 stopping 状态失败: %v", err)
	}
	stop1()

	runner2 := newMockHerdrRunner()
	runner2.mu.Lock()
	runner2.liveTerms[termName] = true
	runner2.mu.Unlock()
	h2, _ := startHarnessOnRoot(t, root, runner2, true, 0)
	waitUntil(t, 2*time.Second, "启动对账清空 stopping 话题 Run", func() bool { return loadThread(t, h2, thread.ID).Run == nil })
	runner2.mu.Lock()
	defer runner2.mu.Unlock()
	stopped := false
	for _, killed := range runner2.killedTerms {
		if killed == termName {
			stopped = true
		}
	}
	if !stopped {
		t.Fatalf("启动对账应继续停完终端 %s，实际 killed=%v", termName, runner2.killedTerms)
	}
	if got := loadThread(t, h2, thread.ID).Generation; got != th.Generation {
		t.Fatalf("清空 Run 应保留代次 %d，实际 %d", th.Generation, got)
	}
}

func TestP1MigrationPreservesDataAndFiresSchedules(t *testing.T) {
	// 验收 6：迁移后历史/未读/置顶完整进入默认话题，定时任务照常触发。
	root := newShortRoot(t, "lulu-p1-mig-")
	botID := "33333333-3333-4333-8333-333333333333"
	writeFile := func(rel, content string) {
		path := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	agentsRaw, _ := json.Marshal(protocol.BuiltinAgents())
	writeFile("config/agents.json", string(agentsRaw))
	workspace := filepath.Join(root, "legacy-ws")
	writeFile("state/bots.json", `[{"id":"`+botID+`","name":"旧机器人","agentId":"codex","workspacePath":"`+workspace+`","memoryNamespace":"m","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-01-01T00:00:00Z","isPinned":true,"imChannels":[],"disabledToolGroups":[]}]`)
	writeFile("state/tasks.json", `[{"id":"legacy-task-1","botId":"`+botID+`","botName":"旧机器人","prompt":"历史问题","createdAt":"2026-01-01T00:00:01Z","status":"completed","reply":{"text":"历史回答","createdAt":"2026-01-01T00:00:02Z"},"followUps":[],"postReplies":[],"steps":[]}]`)
	writeFile("state/schedules.json", `[
		{"id":"sched-main","botId":"`+botID+`","name":"主任务","kind":{"type":"once","fireAt":"2026-12-26T00:00:00Z"},"prompt":"主任务定时提醒","sessionMode":"main","enabled":true,"createdAt":"2026-01-01T00:00:00Z","nextFireAt":"2026-12-26T00:00:00Z"},
		{"id":"sched-iso","botId":"`+botID+`","name":"独立任务","kind":{"type":"cron","expression":"0 * * * *"},"prompt":"独立定时提醒","sessionMode":"isolated","enabled":true,"createdAt":"2026-01-01T00:00:00Z","nextFireAt":"2026-12-26T00:00:00Z"}
	]`)
	writeFile("state/read-cursors.json", `{"`+botID+`":1766707200.5}`)

	h, _ := startHarnessOnRoot(t, root, newMockHerdrRunner(), false, 0)
	c := h.dialUnix(protocol.ClientKindTool)

	// 默认话题与 schedule 话题均已迁移
	defaultThread := loadThread(t, h, botID)
	if defaultThread.Kind != protocol.ThreadKindDefault || defaultThread.RunDir != workspace {
		t.Fatalf("默认话题迁移异常: %+v", defaultThread)
	}
	schedThread := loadThread(t, h, "thread-sched-iso")
	if schedThread.Kind != protocol.ThreadKindSchedule || schedThread.ScheduleID == nil || *schedThread.ScheduleID != "sched-iso" {
		t.Fatalf("独立定时话题迁移异常: %+v", schedThread)
	}

	// 历史对话、已读位置、置顶保留
	tasks := h.store.LoadTasks()
	if len(tasks) != 1 || tasks[0].ThreadID != botID || tasks[0].ID != "legacy-task-1" {
		t.Fatalf("历史任务未进入默认话题: %+v", tasks)
	}
	history := h.store.LoadTaskHistory(botID, nil, 10)
	if len(history.Tasks) != 1 || history.Tasks[0].Reply == nil || history.Tasks[0].Reply.Text != "历史回答" {
		t.Fatalf("默认话题历史对话异常: %+v", history)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	if snap.Snapshot == nil {
		t.Fatalf("snapshot 失败")
	}
	if got := snap.Snapshot.Snapshot.ReadCursors[botID]; got.Time.Unix() != 1766707200 {
		t.Fatalf("默认话题已读位置异常: %v", got)
	}
	pinned := false
	for _, b := range snap.Snapshot.Snapshot.Bots {
		if b.ID == botID {
			pinned = b.IsPinned
		}
	}
	if !pinned {
		t.Fatalf("置顶状态应保留")
	}

	// 主会话与独立定时任务均照常触发并投递到各自话题
	waitUntil(t, 3*time.Second, "主会话定时任务触发", func() bool {
		msgs := threadMessages(h, h.runner, botID)
		return len(msgs) > 0 && strings.Contains(msgs[len(msgs)-1], "主任务定时提醒")
	})
	waitUntil(t, 3*time.Second, "独立定时任务触发", func() bool {
		msgs := threadMessages(h, h.runner, schedThread.ID)
		return len(msgs) > 0 && strings.Contains(msgs[len(msgs)-1], "独立定时提醒")
	})
	if loadThread(t, h, botID).Run == nil || loadThread(t, h, schedThread.ID).Run == nil {
		t.Fatalf("默认话题与独立定时话题应各自启动终端")
	}
}
