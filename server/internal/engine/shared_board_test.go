package engine_test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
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

func newBoardTestHarness(t *testing.T, maxDepth, maxWakes int) *testHarness {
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
		SessionName:   "test-bd",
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
		Build:                 "board-test",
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
		MaxBoardRelayDepth:    maxDepth,
		MaxBoardWakes:         maxWakes,
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:       sock,
		Build:            "board-test",
		ArtifactStore:    st.ArtifactStore(),
		Handler:          eng,
		MacInvokeTimeout: 1 * time.Second,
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

func createNamedBot(t *testing.T, h *testHarness, c *unixRPCClient, _ protocol.Bot, name string) protocol.Bot {
	t.Helper()
	r := c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]})
	if r.Kind != protocol.ReplyKindBot || r.Bot == nil {
		t.Fatalf("创建 Bot %s 失败: %+v", name, r)
	}
	bot := *r.Bot
	bot.Name = name
	summary := name + " 职责"
	bot.Summary = &summary
	if ur := c.call(protocol.MethodUpdateBot, map[string]any{"bot": bot}); ur.Kind != protocol.ReplyKindOK {
		t.Fatalf("更新 Bot %s 失败: %+v", name, ur)
	}
	return enableAllToolGroups(c, bot)
}

func TestBoardSkipPlainSingleChat(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)

	// 1. 普通单聊 post + reply 不应创建任何共享板目录
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "今天天气怎么样", "displayPrompt": "今天天气怎么样",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("普通单聊发送失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "普通单聊送达", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var singleTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			singleTask = tk
			break
		}
	}
	postArgs, _ := json.Marshal(map[string]any{"task_id": singleTask.ID, "text": "查一下天气"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "post", "arguments": string(postArgs)})
	replyArgs, _ := json.Marshal(map[string]any{"task_id": singleTask.ID, "text": "今天晴"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(replyArgs)})

	sharedRoot := filepath.Join(h.root, "bots", store.BotsSharedDirName)
	dirEntries, err := os.ReadDir(sharedRoot)
	if err != nil {
		t.Fatalf("读取 bots/shared 失败: %v", err)
	}
	if len(dirEntries) != 0 {
		t.Fatalf("普通单聊不应在 bots/shared 下创建任何目录: got %d", len(dirEntries))
	}
}

// parseBotSendReply 解析 bot_message_send 返回的 {taskId, threadId} JSON。
func parseBotSendReply(t *testing.T, r protocol.EngineReply) (taskID, threadID string) {
	t.Helper()
	if r.Kind != protocol.ReplyKindText || r.Text == nil {
		t.Fatalf("bot_message_send 返回异常: %+v", r)
	}
	var out struct {
		TaskID   string `json:"taskId"`
		ThreadID string `json:"threadId"`
	}
	if err := json.Unmarshal([]byte(*r.Text), &out); err != nil || out.TaskID == "" || out.ThreadID == "" {
		t.Fatalf("bot_message_send 应返回 {taskId, threadId} JSON，实际: %q (err=%v)", *r.Text, err)
	}
	return out.TaskID, out.ThreadID
}

func TestBoardChainAndEnvelope(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	// 1. 用户给 Lead 发根任务
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "请联合调研方案 X", "displayPrompt": "请联合调研方案 X",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("发送根任务失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			rootTask = tk
			break
		}
	}
	if rootTask.ID == "" {
		t.Fatalf("未找到 Lead 运行中的根任务")
	}

	// 2. Lead 显式传 task_id 派发给 WorkerA
	sendAArgs, _ := json.Marshal(map[string]any{
		"bot":     workerA.Name,
		"message": "帮我调研后端改动",
		"task_id": rootTask.ID,
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendAArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("派发给 WorkerA 失败: %+v", r)
	}

	// 校验根任务被补写 RootTaskID，WorkerA 任务正确继承链字段且 Prompt 未被污染
	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == rootTask.ID {
			if tk.RootTaskID == nil || *tk.RootTaskID != rootTask.ID {
				t.Fatalf("根任务应被补写 RootTaskID: %+v", tk)
			}
		}
		if tk.BotID == workerA.ID {
			taskA = tk
		}
	}
	if taskA.ID == "" || taskA.RootTaskID == nil || *taskA.RootTaskID != rootTask.ID ||
		taskA.ParentTaskID == nil || *taskA.ParentTaskID != rootTask.ID || taskA.RelayDepth != 1 {
		t.Fatalf("WorkerA 任务链字段不符合预期: %+v", taskA)
	}
	if taskA.Prompt != "帮我调研后端改动" || taskA.DisplayPrompt == nil || *taskA.DisplayPrompt != "帮我调研后端改动" {
		t.Fatalf("共享板上下文不应污染 task.Prompt / DisplayPrompt: %+v", taskA)
	}

	// 校验投递给 WorkerA 的 envelope：包含 #1 root 上下文，但不重复包含 #2 自身派单正文
	waitUntil(t, 2*time.Second, "WorkerA 收到派单", func() bool { return len(botMessages(h, h.runner, workerA.ID)) == 1 })
	workerAMsgs := botMessages(h, h.runner, workerA.ID)
	if !strings.Contains(workerAMsgs[0], `<board root="`+rootTask.ID+`"`) ||
		!strings.Contains(workerAMsgs[0], "请联合调研方案 X") {
		t.Fatalf("WorkerA envelope 应注入根任务共享板上下文:\n%s", workerAMsgs[0])
	}
	if strings.Count(workerAMsgs[0], "帮我调研后端改动") != 1 {
		t.Fatalf("WorkerA envelope 不应把自身 Prompt 在 <board> 中重复注入:\n%s", workerAMsgs[0])
	}

	// 3. Lead 不传 task_id（当前唯一 running 仍是 rootTask）再派发给 WorkerB，应缺省继承同一根任务
	sendBArgs, _ := json.Marshal(map[string]any{
		"bot":     workerB.Name,
		"message": "帮我评估前端影响",
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendBArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("派发给 WorkerB 失败: %+v", r)
	}
	var taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID {
			taskB = tk
			break
		}
	}
	if taskB.RootTaskID == nil || *taskB.RootTaskID != rootTask.ID || taskB.RelayDepth != 1 {
		t.Fatalf("缺省 task_id 在唯一 running 场景应继承根任务: %+v", taskB)
	}
	// WorkerB 应该在 <board> 中看到 #1 root，过滤掉发给 WorkerA 的无关派单 #2，且不重复自身 #3
	waitUntil(t, 2*time.Second, "WorkerB 收到派单", func() bool { return len(botMessages(h, h.runner, workerB.ID)) == 1 })
	workerBMsgs := botMessages(h, h.runner, workerB.ID)
	if len(workerBMsgs) != 1 || !strings.Contains(workerBMsgs[0], "请联合调研方案 X") ||
		strings.Contains(workerBMsgs[0], "帮我调研后端改动") || strings.Count(workerBMsgs[0], "帮我评估前端影响") != 1 {
		t.Fatalf("WorkerB envelope 应包含 root、过滤无关 dispatch 且不重复自身:\n%s", workerBMsgs[0])
	}

	// 4. Lead 结束派单轮（空闲）后，WorkerA 回复，验证上板、转发任务继承链与 depth=2、以及 Lead 收到转发时不含重复自身正文
	leadAckArgs, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已分别派给 WorkerA 和 WorkerB"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "reply", "arguments": string(leadAckArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("Lead 结束派单轮失败: %+v", r)
	}

	replyAArgs, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "后端改动已确认完毕", "close": false})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": workerA.ID, "tool": "reply", "arguments": string(replyAArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerA reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "Lead 收到 WorkerA 转发回复", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) >= 2
	})
	var forwardedA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ParentTaskID != nil && *tk.ParentTaskID == taskA.ID {
			forwardedA = tk
			break
		}
	}
	if forwardedA.ID == "" || forwardedA.RootTaskID == nil || *forwardedA.RootTaskID != rootTask.ID || forwardedA.RelayDepth != 2 {
		t.Fatalf("forwardReplyIfNeededLocked 应继承协作链并递增 depth: %+v", forwardedA)
	}
	leadMsg2 := botMessages(h, h.runner, lead.ID)[1]
	if strings.Count(leadMsg2, "后端改动已确认完毕") != 1 {
		t.Fatalf("转发给 Lead 的回复不应在 <board> 与正文中重复出现:\n%s", leadMsg2)
	}

	// Lead 处理完 forwardedA 后，WorkerA 再对已完成任务二次 reply（走 forwardBotSupplement）
	leadDoneFwdArgs, _ := json.Marshal(map[string]any{"task_id": forwardedA.ID, "text": "收到后端结论"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "reply", "arguments": string(leadDoneFwdArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("Lead 结束转发任务失败: %+v", r)
	}

	suppArgs, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "补充一条兼容注意点"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": workerA.ID, "tool": "reply", "arguments": string(suppArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerA 补充 reply 失败: %+v", r)
	}
	var suppTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ID != forwardedA.ID && tk.ParentTaskID != nil && *tk.ParentTaskID == taskA.ID {
			suppTask = tk
			break
		}
	}
	if suppTask.ID == "" || suppTask.RootTaskID == nil || *suppTask.RootTaskID != rootTask.ID || suppTask.RelayDepth != 2 {
		t.Fatalf("forwardBotSupplement 应继承协作链并递增 depth: %+v", suppTask)
	}

	// 校验 board.jsonl 完整记录顺序（#1 root, #2 dispatch A, #3 dispatch B, #4 lead reply, #5 reply A, #6 lead reply, #7 supplement A）
	entries, err := h.store.LoadBoardEntries(rootTask.ID)
	if err != nil {
		t.Fatalf("读取 board.jsonl 失败: %v", err)
	}
	if len(entries) != 7 {
		t.Fatalf("期望共享板共有 7 条记录，实际 %d: %+v", len(entries), entries)
	}
	wantKinds := []string{
		store.BoardEntryKindRoot,
		store.BoardEntryKindDispatch,
		store.BoardEntryKindDispatch,
		store.BoardEntryKindReply,
		store.BoardEntryKindReply,
		store.BoardEntryKindReply,
		store.BoardEntryKindReply,
	}
	for i, want := range wantKinds {
		if entries[i].Seq != i+1 || entries[i].Kind != want {
			t.Fatalf("第 %d 条板记录不符: got seq=%d kind=%s want kind=%s", i, entries[i].Seq, entries[i].Kind, want)
		}
	}
}

func TestBoardAmbiguousParent(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	worker := createNamedBot(t, h, c, lead, "WorkerA")
	installThreadRunForTest(t, h, c, lead.ID)

	// 手动制造 Lead 名下两条并行的 running 单聊任务，模拟并发转发歧义
	now := protocol.NowTimestamp()
	for _, id := range []string{"run-1", "run-2"} {
		if err := h.store.UpsertTask(protocol.DispatchTask{
			ID:        id,
			BotID:     lead.ID,
			BotName:   lead.Name,
			Prompt:    "p-" + id,
			CreatedAt: now,
			Status:    protocol.TaskStatusRunning,
		}); err != nil {
			t.Fatalf("写入任务失败: %v", err)
		}
	}

	sendArgs, _ := json.Marshal(map[string]any{"bot": worker.Name, "message": "不传 task_id 派单"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("派单失败: %+v", r)
	}

	var child protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == worker.ID {
			child = tk
			break
		}
	}
	if child.ParentTaskID != nil || child.RootTaskID == nil || *child.RootTaskID != child.ID || child.RelayDepth != 0 {
		t.Fatalf("多条 running 歧义时不应瞎猜父任务，应自成新根任务: %+v", child)
	}
}

func TestBoardTruncateAndWatermark(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	worker := createNamedBot(t, h, c, lead, "WorkerA")
	installThreadRunForTest(t, h, c, lead.ID)

	rootID := "20261223-125500-root01"
	// 先写入 12 条超长记录到板中，验证最近 10 条 + 总预算截断 + <omitted>
	longPayload := strings.Repeat("甲", 800)
	for i := 1; i <= 12; i++ {
		_, _, err := h.store.AppendBoardEntry(rootID, store.BoardEntry{
			Kind:     store.BoardEntryKindReply,
			TaskID:   fmt.Sprintf("hist-%d", i),
			FromName: "OtherBot",
			Text:     fmt.Sprintf("条%02d-%s", i, longPayload),
			DedupKey: fmt.Sprintf("hist:%d", i),
		})
		if err != nil {
			t.Fatalf("预置板条目失败: %v", err)
		}
	}
	// 预先为 Lead 挂一条归属该 rootID 的运行中任务，让 Lead 显式传入 task_id 派发给 WorkerA
	if err := h.store.UpsertTask(protocol.DispatchTask{
		ID:         "lead-task-1",
		BotID:      lead.ID,
		ThreadID:   lead.ID,
		BotName:    lead.Name,
		Prompt:     "继续推进",
		RootTaskID: &rootID,
		CreatedAt:  protocol.NowTimestamp(),
		Status:     protocol.TaskStatusRunning,
	}); err != nil {
		t.Fatalf("写入 Lead 任务失败: %v", err)
	}

	sendArgs1, _ := json.Marshal(map[string]any{
		"bot":     worker.Name,
		"message": "第一轮派单",
		"task_id": "lead-task-1",
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs1),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("第一轮派单失败: %+v", r)
	}

	waitUntil(t, 2*time.Second, "WorkerA 收到第一轮派单", func() bool { return len(botMessages(h, h.runner, worker.ID)) == 1 })
	msgs := botMessages(h, h.runner, worker.ID)
	firstEnv := msgs[0]
	if !strings.Contains(firstEnv, `<omitted count="`) || !strings.Contains(firstEnv, `from_seq="1"`) || !strings.Contains(firstEnv, `to_seq="`) {
		t.Fatalf("超出条数/总字符预算时应包含带 seq 区间的 <omitted>:\n%s", firstEnv)
	}
	if !strings.Contains(firstEnv, `truncated="true"`) {
		t.Fatalf("单条截断或存在省略时应标注 truncated=\"true\":\n%s", firstEnv)
	}
	if !strings.Contains(firstEnv, "…") {
		t.Fatalf("单条超 600 rune 应截断并附省略号:\n%s", firstEnv)
	}
	if strings.Contains(firstEnv, "条01-") {
		t.Fatalf("早期被省略条目不应出现在 envelope 中")
	}

	// 先让第一轮派单任务完成，使 WorkerA 回到空闲再测试第二轮投递水位线
	var firstWorkerTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == worker.ID && tk.Status == protocol.TaskStatusRunning {
			firstWorkerTask = tk
			break
		}
	}
	if firstWorkerTask.ID == "" {
		t.Fatalf("未找到 WorkerA 第一轮任务")
	}
	reply1, _ := json.Marshal(map[string]any{"task_id": firstWorkerTask.ID, "text": "第一轮处理完成"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": worker.ID, "tool": "reply", "arguments": string(reply1),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerA 第一轮 reply 失败: %+v", r)
	}
	if loadThread(t, h, firstWorkerTask.ThreadID).IsOpen() {
		t.Fatalf("第一轮派单默认 reply 后应自动关闭")
	}

	// 水位线已推进；再新增 1 条历史并做第二轮派单，二次投递应只包含新增那条，不再重复前 12 条
	_, _, err := h.store.AppendBoardEntry(rootID, store.BoardEntry{
		Kind:     store.BoardEntryKindReply,
		TaskID:   "hist-14",
		FromName: "OtherBot",
		Text:     "仅有的新增增量消息",
		DedupKey: "hist:14",
	})
	if err != nil {
		t.Fatalf("追加增量条目失败: %v", err)
	}
	sendArgs2, _ := json.Marshal(map[string]any{
		"bot":     worker.Name,
		"message": "第二轮派单",
		"task_id": "lead-task-1",
		"thread":  firstWorkerTask.ThreadID,
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs2),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("第二轮派单失败: %+v", r)
	}

	waitUntil(t, 2*time.Second, "WorkerA 收到第二轮派单", func() bool { return len(botMessages(h, h.runner, worker.ID)) == 2 })
	if !loadThread(t, h, firstWorkerTask.ThreadID).IsOpen() {
		t.Fatalf("第二轮派单应自动重开已关闭的派单会话")
	}
	msgs = botMessages(h, h.runner, worker.ID)
	secondEnv := msgs[1]
	if !strings.Contains(secondEnv, "仅有的新增增量消息") {
		t.Fatalf("第二轮投递应包含新增增量条目:\n%s", secondEnv)
	}
	if strings.Contains(secondEnv, `truncated="true"`) {
		t.Fatalf("未截断且无省略的第二轮投递不应包含 truncated=\"true\":\n%s", secondEnv)
	}
	if strings.Contains(secondEnv, "条12-") || strings.Contains(secondEnv, "第一轮派单") {
		t.Fatalf("已读过的旧条目不应在第二轮重复注入:\n%s", secondEnv)
	}

	// 触发一次未 reply 结束后的 reminder，验证 ReplyReminder 不包含 <board>
	// 推进 mock herdr turn 并刷新状态触发 settle -> remindReplyLocked
	var secondTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == worker.ID && tk.Status == protocol.TaskStatusRunning {
			secondTask = tk
			break
		}
	}
	if secondTask.ID == "" {
		t.Fatalf("未找到 WorkerA 第二轮运行中任务")
	}
	secondThread := loadThread(t, h, secondTask.ThreadID)
	if secondThread.Run == nil || secondThread.Run.TerminalName == "" {
		t.Fatalf("重开后的派单会话应已启动终端: %+v", secondThread)
	}
	h.runner.mu.Lock()
	h.runner.turns[secondThread.Run.TerminalName] += 5
	h.runner.mu.Unlock()
	if r := c.call(protocol.MethodRefreshBotStates, map[string]any{}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("refreshBotStates 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "WorkerA 收到 reply reminder", func() bool {
		for _, m := range botMessages(h, h.runner, worker.ID) {
			if strings.Contains(m, `kind="reminder"`) {
				return true
			}
		}
		return false
	})
	for _, m := range botMessages(h, h.runner, worker.ID) {
		if strings.Contains(m, `kind="reminder"`) && strings.Contains(m, "<board") {
			t.Fatalf("ReplyReminder 不应注入 <board>:\n%s", m)
		}
	}
}

func TestBoardMentionHandoff(t *testing.T) {
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	// 1. 用户给 Lead 发任务，Lead 派给 WorkerA 并结束派单轮
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "修改并验证接口", "displayPrompt": "修改并验证接口",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendArgs, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "改完请直接交给 WorkerB 验证", "task_id": rootTask.ID})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("Lead 派单失败: %+v", r)
	}
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已安排 WorkerA 处理"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	// 2. WorkerA 回复中 @WorkerB 交棒：应只唤醒 WorkerB，不应重复打扰 Lead
	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID {
			taskA = tk
			break
		}
	}
	replyA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "@WorkerB 接口已改好，请你验证"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(replyA)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerA reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "WorkerB 被 @ 交棒唤醒", func() bool {
		return len(botMessages(h, h.runner, workerB.ID)) == 1
	})
	if got := len(botMessages(h, h.runner, lead.ID)); got != 1 {
		t.Fatalf("WorkerA 显式 @WorkerB 交棒时不应同时打扰 Lead: leadMsgs=%d", got)
	}

	// 校验 WorkerB 收到的任务为协作任务（FromBotID == 实际交棒方 WorkerA，depth == 2），且 envelope 带 <board> 根任务上下文
	var taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB = tk
			break
		}
	}
	if taskB.ID == "" || taskB.FromBotID == nil || *taskB.FromBotID != workerA.ID || taskB.RelayDepth != 2 {
		t.Fatalf("WorkerB 交棒任务字段异常: %+v", taskB)
	}
	if !strings.Contains(botMessages(h, h.runner, workerB.ID)[0], "修改并验证接口") {
		t.Fatalf("WorkerB 应收到根任务共享板上下文")
	}

	// 3. WorkerB 验证完成 @Lulu 汇报：应唤醒 Lead（kind="reply"，FromBotID == nil），不再打扰 WorkerA
	replyB, _ := json.Marshal(map[string]any{"task_id": taskB.ID, "text": "@Lulu 验证全部通过"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(replyB)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerB reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "Lead 被 @Lulu 唤醒汇报", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 2
	})
	if got := len(botMessages(h, h.runner, workerA.ID)); got != 1 {
		t.Fatalf("WorkerB @Lulu 汇报时不应再唤醒 WorkerA: workerAMsgs=%d", got)
	}

	var leadFinal protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			leadFinal = tk
			break
		}
	}
	if leadFinal.ID == "" || leadFinal.FromBotID != nil {
		t.Fatalf("协调者收到的汇报任务应为 FromBotID=nil: %+v", leadFinal)
	}

	// 4. Lead 最终回复用户正文提到 @WorkerA，不应误唤醒 WorkerA
	finalReply, _ := json.Marshal(map[string]any{"task_id": leadFinal.ID, "text": "@WorkerA 和 @WorkerB 已完成验证，全部通过"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(finalReply)})
	time.Sleep(80 * time.Millisecond)
	if len(botMessages(h, h.runner, workerA.ID)) != 1 || len(botMessages(h, h.runner, workerB.ID)) != 1 {
		t.Fatalf("协调者给用户的最终回复不应再唤醒 Worker")
	}
}

func TestBoardBusyMergeWake(t *testing.T) {
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	// Lead 处于 running 状态（尚未 reply）
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "并行调研两块", "displayPrompt": "并行调研两块",
	})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}

	// Lead 派给 WorkerA 和 WorkerB，同时对正忙的 WorkerA 再派一单验证入队不并发
	sendA1, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "调研模块 A", "task_id": rootTask.ID})
	_, workerAThread := parseBotSendReply(t, c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA1)}))
	sendB, _ := json.Marshal(map[string]any{"bot": workerB.Name, "message": "调研模块 B", "task_id": rootTask.ID})
	_, _ = parseBotSendReply(t, c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendB)}))

	waitUntil(t, 2*time.Second, "WorkerA 与 WorkerB 收到首条派单", func() bool {
		return len(botMessages(h, h.runner, workerA.ID)) == 1 && len(botMessages(h, h.runner, workerB.ID)) == 1
	})

	// WorkerA 同一话题正忙且同一回合纠偏：作为追问立即投递，不新建并发任务
	sendA2, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "顺便补充检查 A2", "task_id": rootTask.ID, "thread": workerAThread})
	_, _ = parseBotSendReply(t, c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA2)}))
	waitUntil(t, 2*time.Second, "WorkerA 运行中收到同回合追问", func() bool { return len(botMessages(h, h.runner, workerA.ID)) == 2 })
	if !strings.Contains(botMessages(h, h.runner, workerA.ID)[1], "顺便补充检查 A2") {
		t.Fatalf("WorkerA 追问内容不符:\n%s", botMessages(h, h.runner, workerA.ID)[1])
	}

	// WorkerA 和 WorkerB 先后回复：此时 Lead 仍在 running，不应并发打断 Lead
	var taskA, taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
		}
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB = tk
		}
	}
	replyA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "模块 A 结论完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(replyA)})
	replyB, _ := json.Marshal(map[string]any{"task_id": taskB.ID, "text": "模块 B 结论完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(replyB)})

	if len(botMessages(h, h.runner, workerA.ID)) != 2 {
		t.Fatalf("WorkerA 应只收到首条派单与同回合追问两条消息: %d", len(botMessages(h, h.runner, workerA.ID)))
	}
	if len(botMessages(h, h.runner, lead.ID)) != 1 {
		t.Fatalf("Lead 仍在 running 时不应被并发打断: leadMsgs=%d", len(botMessages(h, h.runner, lead.ID)))
	}

	// Lead 结单回到空闲后，应一次性合并拉取 A 与 B 的两条汇报（只新增 1 条消息）
	leadReply, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已派发完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadReply)})

	waitUntil(t, 2*time.Second, "Lead 空闲后合并收到 A 与 B 的汇报", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 2
	})
	mergedEnv := botMessages(h, h.runner, lead.ID)[1]
	if !strings.Contains(mergedEnv, "模块 A 结论完成") || !strings.Contains(mergedEnv, "模块 B 结论完成") {
		t.Fatalf("Lead 空闲合并投递应同时包含 A 和 B 的结论:\n%s", mergedEnv)
	}
}

func TestBoardBreakDepth(t *testing.T) {
	// 测试深度熔断（MaxBoardRelayDepth = 2）
	h := newBoardTestHarness(t, 2, 10)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "测试接力深度", "displayPrompt": "测试接力深度"})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool { return len(botMessages(h, h.runner, lead.ID)) == 1 })
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "开始", "task_id": rootTask.ID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)})
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已派发"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	// depth 1 -> 2：A @B 允许
	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
		}
	}
	rA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "@WorkerB 接力第一跳"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(rA)})
	waitUntil(t, 2*time.Second, "WorkerB 收到 depth=2 任务", func() bool { return len(botMessages(h, h.runner, workerB.ID)) == 1 })

	// depth 2 -> 3（超上限 2）：B @A 应触发熔断，不唤醒 A，改为写入 system 条目并通知 Lead
	var taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB = tk
		}
	}
	rB, _ := json.Marshal(map[string]any{"task_id": taskB.ID, "text": "@WorkerA 再回去改一下"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(rB)})

	waitUntil(t, 2*time.Second, "熔断通知送达 Lead", func() bool { return len(botMessages(h, h.runner, lead.ID)) == 2 })
	if len(botMessages(h, h.runner, workerA.ID)) != 1 {
		t.Fatalf("深度熔断后不应继续唤醒 WorkerA")
	}
	if !strings.Contains(botMessages(h, h.runner, lead.ID)[1], "协作接力深度已达上限") {
		t.Fatalf("Lead 应收到深度熔断提示:\n%s", botMessages(h, h.runner, lead.ID)[1])
	}
	st, _ := h.store.LoadBoardState(rootTask.ID)
	if !st.CircuitBroken {
		t.Fatalf("BoardState 应标记 CircuitBroken=true")
	}
}

func TestBoardBreakWakes(t *testing.T) {
	// 测试总唤醒次数熔断（MaxBoardWakes = 1）
	h := newBoardTestHarness(t, 10, 1)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "测试唤醒预算", "displayPrompt": "测试唤醒预算"})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool { return len(botMessages(h, h.runner, lead.ID)) == 1 })
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "开始", "task_id": rootTask.ID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)})
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已派发"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	// 第 1 次唤醒：A @B（消耗唯一 1 次预算）
	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
		}
	}
	rA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "@WorkerB 第 1 次唤醒"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(rA)})
	waitUntil(t, 2*time.Second, "WorkerB 收到第 1 次唤醒", func() bool { return len(botMessages(h, h.runner, workerB.ID)) == 1 })

	// 第 2 次唤醒：B @A（超过 MaxBoardWakes=1）触发熔断并通知 Lead
	var taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB = tk
		}
	}
	rB, _ := json.Marshal(map[string]any{"task_id": taskB.ID, "text": "@WorkerA 第 2 次唤醒"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(rB)})

	waitUntil(t, 2*time.Second, "次数熔断通知送达 Lead", func() bool { return len(botMessages(h, h.runner, lead.ID)) == 2 })
	if !strings.Contains(botMessages(h, h.runner, lead.ID)[1], "协作自动唤醒次数已达上限") {
		t.Fatalf("Lead 应收到唤醒次数熔断提示:\n%s", botMessages(h, h.runner, lead.ID)[1])
	}
}

func newPostReplyGraceTestEnv(t *testing.T, grace time.Duration) (*testHarness, *unixRPCClient, *subagentMockRunner, *alwaysWorkingRunner) {
	t.Helper()
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newSubagentMockRunner()
	aw := &alwaysWorkingRunner{base: runner}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        aw,
		BundledHCPath: fakeHC,
		SessionName:   "test-wk",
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
		Build:                  "wk-test",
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
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:       sock,
		Build:            "wk-test",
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
	h := &testHarness{t: t, root: root, sock: sock, store: st, eng: eng, srv: srv}
	c := h.dialUnix(protocol.ClientKindTool)
	return h, c, runner, aw
}

func TestReplyGraceTimeout(t *testing.T) {
	// 验证 reply 结单后立即隐藏 loading，静默窗口内忽略 reply 的 PostToolUse，满窗口仍在工作时重新显示
	h, c, runner, _ := newPostReplyGraceTestEnv(t, 300*time.Millisecond)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "测试 reply 静默超时", "displayPrompt": "测试 reply 静默超时",
	})
	waitUntil(t, 2*time.Second, "Lead 任务送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 1 })
	var tk protocol.DispatchTask
	for _, item := range h.store.LoadTasks() {
		if item.BotID == lead.ID {
			tk = item
			break
		}
	}
	rArgs, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "已回复但仍在继续收尾"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(rArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}

	// 1. 收到 reply 后立刻隐藏为 idle（即使手动 refreshBotStates 也不提前露出）
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	snap := c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
		t.Fatalf("reply 后静默窗口内应隐藏为 idle，实际: %s", got)
	}

	// 2. reply 自身的 PostToolUse 回调晚到时，不得打断静默窗口
	postReplyHook := []byte(`{"hook_event_name":"PostToolUse","tool_name":"mcp__lulubot__reply","tool_input":{}}`)
	if r := c.call(protocol.MethodHook, map[string]any{"botId": lead.ID, "payload": postReplyHook}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("PostToolUse hook 失败: %+v", r)
	}
	snap = c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
		t.Fatalf("reply 自身的 PostToolUse 不应打断静默窗口，实际: %s", got)
	}

	// 3. 超过静默窗口且 Agent 仍在工作时，自动恢复显示 working
	waitUntil(t, 2*time.Second, "静默窗口到期后恢复 working", func() bool {
		s := c.call(protocol.MethodSnapshot, nil)
		return s.Snapshot != nil && s.Snapshot.Snapshot.ThreadStatuses[lead.ID].State == protocol.BotStateWorking
	})
}

func TestReplyGraceNewTool(t *testing.T) {
	// 验证静默窗口内触发新工具调用（PreToolUse 钩子 / 非 reply MCP 调用 / 新前台命令）时立刻重新显示 loading
	h, c, runner, aw := newPostReplyGraceTestEnv(t, 10*time.Second)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	dispatchAndReply := func(prompt string, expectedCount int) {
		_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
			"threadId": lead.ID, "prompt": prompt, "displayPrompt": prompt,
		})
		waitUntil(t, 2*time.Second, "任务送达", func() bool { return len(botMessages(h, runner, lead.ID)) == expectedCount })
		var latest protocol.DispatchTask
		for _, item := range h.store.LoadTasks() {
			if item.BotID == lead.ID && item.Status == protocol.TaskStatusRunning {
				latest = item
				break
			}
		}
		rArgs, _ := json.Marshal(map[string]any{"task_id": latest.ID, "text": "已回复"})
		if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(rArgs)}); r.Kind != protocol.ReplyKindText {
			t.Fatalf("reply 失败: %+v", r)
		}
		snap := c.call(protocol.MethodSnapshot, nil)
		if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
			t.Fatalf("reply 后应先隐藏为 idle，实际: %s", got)
		}
	}

	// 场景 A：PreToolUse 新工具调用钩子立刻恢复 working 并写入活动
	dispatchAndReply("任务 1", 1)
	newToolHook := []byte(`{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git status"}}`)
	if r := c.call(protocol.MethodHook, map[string]any{"botId": lead.ID, "payload": newToolHook}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("PreToolUse hook 失败: %+v", r)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateWorking {
		t.Fatalf("PreToolUse 新工具调用应立刻恢复 working，实际: %s", got)
	}
	if act, ok := snap.Snapshot.Snapshot.ThreadActivities[lead.ID]; !ok || act.Kind != "runningCommand" {
		t.Fatalf("PreToolUse 应记录新工具活动，实际: %+v (ok=%v)", act, ok)
	}

	// 场景 B：无 hook 的 Agent 调用非 reply MCP 工具立刻恢复 working
	dispatchAndReply("任务 2", 2)
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_list", "arguments": "{}"}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("bot_list 失败: %+v", r)
	}
	snap = c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateWorking {
		t.Fatalf("非 reply 的 MCP 工具调用应立刻恢复 working，实际: %s", got)
	}

	// 场景 C：herdr 上报新前台子命令（如 codex 执行 shell）立刻恢复 working
	dispatchAndReply("任务 3", 3)
	aw.setForeground("git", []string{"git", "diff"})
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	snap = c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateWorking {
		t.Fatalf("新前台命令应立刻恢复 working，实际: %s", got)
	}
}

func TestReplyFollowUpNewTask(t *testing.T) {
	// 验证含追发的任务在 reply 后立即结单并进入静默窗口，用户紧接着发消息会生成新 task_id 且立刻显示 working
	h, c, runner, _ := newPostReplyGraceTestEnv(t, 10*time.Second)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "第一轮问题", "displayPrompt": "第一轮问题",
	})
	waitUntil(t, 2*time.Second, "第一轮送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 1 })

	// 回复前追发一条消息，使任务带有 FollowUps
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "补充要求", "displayPrompt": "补充要求",
	})
	waitUntil(t, 2*time.Second, "追发送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 2 })

	var firstTask protocol.DispatchTask
	for _, item := range h.store.LoadTasks() {
		if item.BotID == lead.ID {
			firstTask = item
			break
		}
	}
	if len(firstTask.FollowUps) != 1 {
		t.Fatalf("预期第一轮带 1 条追发，实际: %d", len(firstTask.FollowUps))
	}

	// Bot 调用 reply：即使含 FollowUps 也应立即结单并进入 10s 静默隐藏
	rArgs, _ := json.Marshal(map[string]any{"task_id": firstTask.ID, "text": "已一起处理完毕"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(rArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
		t.Fatalf("含追发的任务 reply 后也应进入静默窗口隐藏为 idle，实际: %s", got)
	}
	for _, item := range h.store.LoadTasks() {
		if item.ID == firstTask.ID && item.Status != protocol.TaskStatusCompleted {
			t.Fatalf("含追发的任务 reply 后应立刻结单，实际: %s", item.Status)
		}
	}

	// 收到 reply 后用户紧接着发新消息：必须新建 task_id（不并入旧任务 FollowUps）且立刻恢复 working
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "下一轮新问题", "displayPrompt": "下一轮新问题",
	})
	waitUntil(t, 2*time.Second, "新一轮送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 3 })

	var secondTask *protocol.DispatchTask
	for _, item := range h.store.LoadTasks() {
		if item.BotID == lead.ID && item.ID != firstTask.ID {
			cp := item
			secondTask = &cp
			break
		}
	}
	if secondTask == nil {
		t.Fatalf("reply 后发消息应生成新的 task_id，但未找到新任务（旧任务 FollowUps=%d）", len(h.store.LoadTasks()[0].FollowUps))
	}
	if secondTask.Status != protocol.TaskStatusRunning {
		t.Fatalf("新任务应处于 running，实际: %s", secondTask.Status)
	}
	snap = c.call(protocol.MethodSnapshot, nil)
	if got := snap.Snapshot.Snapshot.ThreadStatuses[lead.ID].State; got != protocol.BotStateWorking {
		t.Fatalf("reply 后发新消息应立刻恢复 working 显示 loading，实际: %s", got)
	}
}

type alwaysWorkingRunner struct {
	base   *subagentMockRunner
	mu     sync.Mutex
	fgName string
	fgArgv []string
}

func (a *alwaysWorkingRunner) setForeground(name string, argv []string) {
	a.mu.Lock()
	a.fgName = name
	a.fgArgv = argv
	a.mu.Unlock()
}

func (a *alwaysWorkingRunner) Run(ctx context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) >= 2 && spec.Args[0] == "get" {
		term := spec.Args[1]
		a.base.mu.Lock()
		live := a.base.liveTerms[term]
		turn := a.base.turns[term]
		a.base.mu.Unlock()
		if live && turn > 0 {
			a.mu.Lock()
			fgName := a.fgName
			fgArgv := a.fgArgv
			a.mu.Unlock()
			if fgName != "" {
				argvJSON, _ := json.Marshal(fgArgv)
				return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"working"},"foreground":{"name":%q,"argv":%s},"turn":%d}`, term, fgName, string(argvJSON), turn), nil
			}
			return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":"working"},"turn":%d}`, term, turn), nil
		}
	}
	return a.base.Run(ctx, spec)
}

func (a *alwaysWorkingRunner) StartStream(ctx context.Context, spec rt.CommandSpec) (rt.StreamProcess, error) {
	return a.base.StartStream(ctx, spec)
}

func TestBoardFailReflow(t *testing.T) {
	// 验证协作任务失败时写入共享板 system 条目并回流通知上游（覆盖协调者与非协调者二级链）
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	// 1. Lead -> WorkerA -> WorkerB；WorkerB 连续两次未 reply 触发 failTaskLocked
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "多级协作失败回流测试", "displayPrompt": "多级协作失败回流测试",
	})
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "交给 WorkerB 执行", "task_id": rootTask.ID})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("Lead 派单给 WorkerA 失败: %+v", r)
	}
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已派发"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
			break
		}
	}
	waitUntil(t, 2*time.Second, "WorkerA 收到 Lead 派单", func() bool { return len(botMessages(h, h.runner, workerA.ID)) == 1 })
	sendB, _ := json.Marshal(map[string]any{"bot": workerB.Name, "message": "执行子步骤", "task_id": taskA.ID})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "bot_message_send", "arguments": string(sendB)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerA 派单给 WorkerB 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "WorkerB 收到 WorkerA 派单", func() bool { return len(botMessages(h, h.runner, workerB.ID)) == 1 })

	var taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID {
			taskB = tk
			break
		}
	}
	if taskB.ThreadID == "" || taskA.ThreadID == "" {
		t.Fatalf("缺少协作派单任务: taskA=%+v taskB=%+v", taskA, taskB)
	}
	termA := protocol.ThreadTerminalName(taskA.ThreadID, 1)
	termB := protocol.ThreadTerminalName(taskB.ThreadID, 1)
	// 推进 WorkerB 两次 turn 结束以触发 reminder -> failTaskLocked
	h.runner.mu.Lock()
	h.runner.turns[termB] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "WorkerB 收到 reminder", func() bool {
		for _, m := range botMessages(h, h.runner, workerB.ID) {
			if strings.Contains(m, `kind="reminder"`) {
				return true
			}
		}
		return false
	})
	h.runner.mu.Lock()
	h.runner.turns[termB] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	// 校验 WorkerB 失败且 board.jsonl 写入了 system 失败条目，同时给忙态的 WorkerA 挂上 pendingWake（requester 保留 Lead）
	waitUntil(t, 2*time.Second, "WorkerB 失败并写入共享板 system 条目", func() bool {
		failed := false
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusFailed {
				failed = true
				break
			}
		}
		if !failed {
			return false
		}
		entries, err := h.store.LoadBoardEntries(rootTask.ID)
		if err != nil {
			return false
		}
		for _, entry := range entries {
			if entry.Kind == store.BoardEntryKindSystem && strings.Contains(entry.Text, "WorkerB") && strings.Contains(entry.Text, "失败") {
				return true
			}
		}
		return false
	})
	waitUntil(t, 2*time.Second, "WorkerA 收到 WorkerB 失败回流的 queued 唤醒任务", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.ThreadID == taskA.ThreadID && tk.Status == protocol.TaskStatusQueued &&
				tk.FromBotID != nil && *tk.FromBotID == lead.ID && tk.ID != taskA.ID {
				return true
			}
		}
		return false
	})

	// WorkerA 此时仍处于 taskA running，WorkerB 的失败回流应挂起在 WorkerA 的 pendingWake 上；
	// 当 WorkerA 取消或结束后（这里触发 WorkerA 也失败），验证 Lead 也收到 WorkerA 失败回流
	h.runner.mu.Lock()
	h.runner.turns[termA] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "WorkerA 收到 reminder", func() bool {
		for _, m := range botMessages(h, h.runner, workerA.ID) {
			if strings.Contains(m, `kind="reminder"`) {
				return true
			}
		}
		return false
	})
	h.runner.mu.Lock()
	h.runner.turns[termA] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	// Lead 空闲，应立刻收到 WorkerA 失败的回流通知
	waitUntil(t, 2*time.Second, "Lead 收到 WorkerA 失败回流通知", func() bool {
		msgs := botMessages(h, h.runner, lead.ID)
		return len(msgs) >= 2 && strings.Contains(msgs[len(msgs)-1], "WorkerA") && strings.Contains(msgs[len(msgs)-1], "失败")
	})
}

func TestBoardCancelFlush(t *testing.T) {
	// 验证 cancelTaskLocked 既向共享板写 system 并回流通知上游，又刷新被取消 Bot 上的 pendingWake
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")

	// 1. Lead 发起根任务 1 并派发给 WorkerA，随后 Lead 结单进入空闲
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "协作任务一", "displayPrompt": "协作任务一",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务一", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var root1 protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			root1 = tk
			break
		}
	}
	send1, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "执行任务一", "task_id": root1.ID})
	_, workerAThread := parseBotSendReply(t, c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(send1)}))
	ack1, _ := json.Marshal(map[string]any{"task_id": root1.ID, "text": "任务一已派发"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(ack1)})

	// 2. 在 WorkerA 仍忙于任务一时，Lead 发起根任务 2 再派发给 WorkerA，使 WorkerA 挂上第二块板的 pendingWake
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "协作任务二", "displayPrompt": "协作任务二",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务二", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 2
	})
	var root2 protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ID != root1.ID {
			root2 = tk
			break
		}
	}
	send2, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "挂起的任务二", "task_id": root2.ID, "thread": workerAThread})
	_, _ = parseBotSendReply(t, c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(send2)}))
	ack2, _ := json.Marshal(map[string]any{"task_id": root2.ID, "text": "任务二已排队"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(ack2)})

	// 3. 取消 WorkerA 当前运行中的任务一
	var taskA1 protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA1 = tk
			break
		}
	}
	if taskA1.ID == "" {
		t.Fatalf("未找到 WorkerA 运行中的任务一")
	}
	if r := c.call(protocol.MethodCancelTask, map[string]any{"task": taskA1}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("取消 WorkerA 任务一失败: %+v", r)
	}

	// 验证 A：任务一所属共享板写入了 system 取消条目
	entries1, err := h.store.LoadBoardEntries(root1.ID)
	if err != nil {
		t.Fatalf("读取 board1 失败: %v", err)
	}
	foundCancelSys := false
	for _, entry := range entries1 {
		if entry.Kind == store.BoardEntryKindSystem && strings.Contains(entry.Text, "WorkerA") && strings.Contains(entry.Text, "取消") {
			foundCancelSys = true
			break
		}
	}
	if !foundCancelSys {
		t.Fatalf("取消协作任务后应在 board.jsonl 写入 system 条目: %+v", entries1)
	}

	// 验证 B：上游 Lead 收到任务一取消的回流通知
	waitUntil(t, 2*time.Second, "Lead 收到 WorkerA 取消回流通知", func() bool {
		msgs := botMessages(h, h.runner, lead.ID)
		return len(msgs) >= 3 && strings.Contains(msgs[len(msgs)-1], "WorkerA") && strings.Contains(msgs[len(msgs)-1], "取消")
	})

	// 验证 C：WorkerA 上挂起的任务二 pendingWake 被自动刷新唤醒
	waitUntil(t, 2*time.Second, "WorkerA 取消后自动拉起挂起的任务二", func() bool {
		msgs := botMessages(h, h.runner, workerA.ID)
		return len(msgs) >= 2 && strings.Contains(msgs[len(msgs)-1], "挂起的任务二")
	})
}

func TestBoardRequester(t *testing.T) {
	// 验证 @ 交棒与忙时合并唤醒均保留真实 requester（FromBotID），不再硬编码为 coordinator
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	// === 场景 1：@ 交棒后未显式 @Lulu，应回传给真实发起方 WorkerA（且 WorkerA 醒来后 FromBotID 仍指向 Lead）===
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "测试非协调者上下游回传", "displayPrompt": "测试非协调者上下游回传",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "请协同 WorkerB 完成", "task_id": rootTask.ID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)})
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已转给 WorkerA"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
			break
		}
	}
	// WorkerA 通过 @WorkerB 交棒
	replyA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "@WorkerB 帮我核对数据"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(replyA)})
	waitUntil(t, 2*time.Second, "WorkerB 收到 @ 交棒", func() bool {
		return len(botMessages(h, h.runner, workerB.ID)) == 1
	})

	var taskB1 protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB1 = tk
			break
		}
	}
	if taskB1.FromBotID == nil || *taskB1.FromBotID != workerA.ID {
		t.Fatalf("@ 交棒任务 FromBotID 应为真实发起方 WorkerA(%s)，实际: %+v", workerA.ID, taskB1.FromBotID)
	}

	// WorkerB 直接回复（不 @ 任何人），应回传给 WorkerA 而非 Lead
	replyB1, _ := json.Marshal(map[string]any{"task_id": taskB1.ID, "text": "数据核对无误"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(replyB1)})
	waitUntil(t, 2*time.Second, "WorkerA 收到 WorkerB 默认回传", func() bool {
		return len(botMessages(h, h.runner, workerA.ID)) == 2
	})
	if len(botMessages(h, h.runner, lead.ID)) != 1 {
		t.Fatalf("WorkerB 默认回传给 WorkerA 时不应越级打扰 Lead: leadMsgs=%d", len(botMessages(h, h.runner, lead.ID)))
	}

	// 校验 WorkerA 醒来的任务其上游 FromBotID 仍是 Lead（防止回复后回弹 WorkerB）
	var taskA2 protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA2 = tk
			break
		}
	}
	if taskA2.ID == "" || taskA2.FromBotID == nil || *taskA2.FromBotID != lead.ID {
		t.Fatalf("WorkerA 收到下游回传后，其上游 FromBotID 应保持为 Lead(%s)，实际: %+v", lead.ID, taskA2.FromBotID)
	}

	// === 场景 2：WorkerB 正忙时，WorkerA 用 bot_message_send 派单，WorkerB 空闲合并拉取后 FromBotID 仍应为 WorkerA ===
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": workerB.ID, "prompt": "先占住 WorkerB", "displayPrompt": "先占住 WorkerB",
	})
	waitUntil(t, 2*time.Second, "WorkerB 进入忙态", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning && tk.AwaitTurnAfter != nil {
				msgs := botMessages(h, h.runner, workerB.ID)
				return len(msgs) >= 2 && strings.Contains(msgs[len(msgs)-1], "先占住 WorkerB")
			}
		}
		return false
	})
	var busyTaskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			busyTaskB = tk
			break
		}
	}

	sendB2, _ := json.Marshal(map[string]any{"bot": workerB.Name, "message": "忙时补充核对 B2", "task_id": taskA2.ID, "thread": busyTaskB.ThreadID})
	_, _ = parseBotSendReply(t, c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "bot_message_send", "arguments": string(sendB2)}))
	// 让 WorkerA 先结束当前轮以方便接收回传（这里模拟 WorkerA 忙时稍后再接也可以，先把 WorkerB 的占位任务结单触发 flush）
	replyBusyB, _ := json.Marshal(map[string]any{"task_id": busyTaskB.ID, "text": "占位任务结束"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(replyBusyB)})

	waitUntil(t, 2*time.Second, "WorkerB 空闲后拉起 WorkerA 的挂起派单", func() bool {
		msgs := botMessages(h, h.runner, workerB.ID)
		return len(msgs) >= 3 && strings.Contains(msgs[len(msgs)-1], "忙时补充核对 B2")
	})
	var taskB2 protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB2 = tk
			break
		}
	}
	if taskB2.ID == "" || taskB2.FromBotID == nil || *taskB2.FromBotID != workerA.ID {
		t.Fatalf("忙时合并唤醒任务 FromBotID 应为真实 requester WorkerA(%s)，实际: %+v", workerA.ID, taskB2.FromBotID)
	}
}

func TestBoardSilentHandoff(t *testing.T) {
	// 验证协调者派单或收到部分下游回传（仍有 pending 下游）时可静默收口（免 reminder、不写板、不给用户发中间确认）；
	// 所有下游完成后不再附带 pending，漏调 reply 时照常触发 reminder 兜底。
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")

	// 1. Lead 派单给 WorkerA 和 WorkerB 后不调 reply，直接结束回合 -> 应静默完成且不发 reminder
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "让两位成员分别整理记忆", "displayPrompt": "让两位成员分别整理记忆",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "整理记忆 A", "task_id": rootTask.ID})
	sendB, _ := json.Marshal(map[string]any{"bot": workerB.Name, "message": "整理记忆 B", "task_id": rootTask.ID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendB)})

	h.runner.mu.Lock()
	h.runner.turns[defaultThreadTerminal(lead.ID)] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 2*time.Second, "Lead 根任务在存在活跃下游时静默完成", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.ID == rootTask.ID && tk.Status == protocol.TaskStatusCompleted {
				return true
			}
		}
		return false
	})
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == rootTask.ID && (tk.Reply != nil || tk.ReplyReminded) {
			t.Fatalf("静默收口不应伪造 reply 或触发 reminder: %+v", tk)
		}
	}

	// 2. WorkerA 先回复（此时 WorkerB 仍在 running）-> Lead 收到 <board pending="WorkerB">，不调 reply 结束回合亦应静默完成
	var taskA, taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
		}
		if tk.BotID == workerB.ID && tk.Status == protocol.TaskStatusRunning {
			taskB = tk
		}
	}
	replyA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "WorkerA 整理完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(replyA)})

	waitUntil(t, 2*time.Second, "Lead 收到 WorkerA 回传", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 2
	})
	leadMsg2 := botMessages(h, h.runner, lead.ID)[1]
	if !strings.Contains(leadMsg2, `pending="WorkerB"`) {
		t.Fatalf("仍有未完成下游时，<board> 应携带 pending=\"WorkerB\":\n%s", leadMsg2)
	}

	var fwdA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			fwdA = tk
			break
		}
	}
	h.runner.mu.Lock()
	h.runner.turns[defaultThreadTerminal(lead.ID)] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 2*time.Second, "Lead 收到部分回传后静默完成", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.ID == fwdA.ID && tk.Status == protocol.TaskStatusCompleted {
				return true
			}
		}
		return false
	})
	for _, m := range botMessages(h, h.runner, lead.ID) {
		if strings.Contains(m, `kind="reminder"`) {
			t.Fatalf("仍有活跃下游时不应触发 reminder:\n%s", m)
		}
	}
	// 确认 board.jsonl 中没有 Lead 的中间 ack reply
	entries, _ := h.store.LoadBoardEntries(rootTask.ID)
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindReply && entry.FromBotID == lead.ID {
			t.Fatalf("静默收口不应向 board.jsonl 写入 Lead 中间确认: %+v", entry)
		}
	}

	// 3. 最后一个下游 WorkerB 回复 -> Lead 收到的消息不再带 pending；若不调 reply 应正常触发 reminder 兜底
	replyB, _ := json.Marshal(map[string]any{"task_id": taskB.ID, "text": "WorkerB 整理完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerB.ID, "tool": "reply", "arguments": string(replyB)})

	waitUntil(t, 2*time.Second, "Lead 收到最后一个下游 WorkerB 回传", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 3
	})
	leadMsg3 := botMessages(h, h.runner, lead.ID)[2]
	if strings.Contains(leadMsg3, `pending="`) {
		t.Fatalf("所有下游均已完成时不应再出现 pending 属性:\n%s", leadMsg3)
	}

	h.runner.mu.Lock()
	h.runner.turns[defaultThreadTerminal(lead.ID)] += 5
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 2*time.Second, "所有下游完成后未调 reply 仍应触发 reminder 兜底", func() bool {
		for _, m := range botMessages(h, h.runner, lead.ID) {
			if strings.Contains(m, `kind="reminder"`) {
				return true
			}
		}
		return false
	})
}

func TestBoardFilterDispatch(t *testing.T) {
	// 验证 1 对 N 派单时，每个 Worker 的 <board> 仅过滤掉发给其他 Bot 的无关 dispatch（含直投和忙时合并路径），
	// 同时保留 root 与其他成员的 reply 结论。
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")
	workerB := createNamedBot(t, h, c, lead, "WorkerB")
	workerC := createNamedBot(t, h, c, lead, "WorkerC")

	// 先占住 WorkerC 使其处于忙态，测试忙时合并路径
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": workerC.ID, "prompt": "WorkerC 占位任务", "displayPrompt": "WorkerC 占位任务",
	})
	waitUntil(t, 2*time.Second, "WorkerC 进入忙态", func() bool {
		return len(botMessages(h, h.runner, workerC.ID)) == 1
	})
	var busyC protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerC.ID && tk.Status == protocol.TaskStatusRunning {
			busyC = tk
			break
		}
	}

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "全员整理记忆总指令", "displayPrompt": "全员整理记忆总指令",
	})
	waitUntil(t, 2*time.Second, "Lead 收到根任务", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) == 1
	})
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}

	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "专属给 A 的派单", "task_id": rootTask.ID})
	sendB, _ := json.Marshal(map[string]any{"bot": workerB.Name, "message": "专属给 B 的派单", "task_id": rootTask.ID})
	sendC, _ := json.Marshal(map[string]any{"bot": workerC.Name, "message": "专属给 C 的派单", "task_id": rootTask.ID, "thread": busyC.ThreadID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendB)})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendC)})

	// 直投路径：WorkerB 不应看到发给 A/C 的 dispatch，应保留 root 和自身派单
	waitUntil(t, 2*time.Second, "WorkerB 收到自身派单", func() bool { return len(botMessages(h, h.runner, workerB.ID)) == 1 })
	bMsgs := botMessages(h, h.runner, workerB.ID)
	if len(bMsgs) != 1 || !strings.Contains(bMsgs[0], "全员整理记忆总指令") || !strings.Contains(bMsgs[0], "专属给 B 的派单") {
		t.Fatalf("WorkerB 应收到 root 与自身派单:\n%v", bMsgs)
	}
	if strings.Contains(bMsgs[0], "专属给 A 的派单") || strings.Contains(bMsgs[0], "专属给 C 的派单") {
		t.Fatalf("WorkerB 不应收到发给其他 Bot 的无关 dispatch:\n%s", bMsgs[0])
	}

	// WorkerA 先产出一条 reply，随后释放 WorkerC 触发忙时合并唤醒
	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
			break
		}
	}
	replyA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "WorkerA 产出结论"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(replyA)})

	doneBusyC, _ := json.Marshal(map[string]any{"task_id": busyC.ID, "text": "占位完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerC.ID, "tool": "reply", "arguments": string(doneBusyC)})

	waitUntil(t, 2*time.Second, "WorkerC 空闲后拉起协作板任务", func() bool {
		return len(botMessages(h, h.runner, workerC.ID)) == 2
	})
	cEnv := botMessages(h, h.runner, workerC.ID)[1]
	if !strings.Contains(cEnv, "专属给 C 的派单") || !strings.Contains(cEnv, "WorkerA 产出结论") {
		t.Fatalf("WorkerC 忙时拉起应包含自身派单与已有 reply:\n%s", cEnv)
	}
	if strings.Contains(cEnv, "专属给 A 的派单") || strings.Contains(cEnv, "专属给 B 的派单") {
		t.Fatalf("WorkerC 忙时拉起不应包含发给其他 Bot 的无关 dispatch:\n%s", cEnv)
	}
}
