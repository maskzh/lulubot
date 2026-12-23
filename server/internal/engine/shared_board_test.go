package engine_test

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func createNamedBot(t *testing.T, h *testHarness, c *unixRPCClient, lead protocol.Bot, name string) protocol.Bot {
	t.Helper()
	args, _ := json.Marshal(map[string]any{
		"name":    name,
		"summary": name + " 职责",
		"agent":   protocol.BuiltinAgents()[0].ID,
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_create", "arguments": string(args),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("创建 Bot %s 失败: %+v", name, r)
	}
	for _, b := range h.store.LoadBots() {
		if b.Name == name {
			return enableAllToolGroups(c, b)
		}
	}
	t.Fatalf("未找到新创建的 Bot %s", name)
	return protocol.Bot{}
}

func TestBoardSkipPlainAndGroup(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	worker := createNamedBot(t, h, c, lead, "WorkerA")

	// 1. 普通单聊 post + reply 不应创建任何共享板目录
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "今天天气怎么样", "displayPrompt": "今天天气怎么样",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("普通单聊发送失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "普通单聊送达", func() bool {
		return len(h.runner.messagesFor(lead.HerdrSessionName)) == 1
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

	// 2. 群聊发言与回复同样不应创建共享板目录
	grpReply := c.call(protocol.MethodCreateGroup, map[string]any{
		"name": "测试群", "memberIds": []string{lead.ID, worker.ID},
	})
	if grpReply.Kind != protocol.ReplyKindGroup || grpReply.Group == nil {
		t.Fatalf("创建群聊失败: %+v", grpReply)
	}
	if r := c.call(protocol.MethodPostGroupMessage, map[string]any{
		"groupId": grpReply.Group.ID, "prompt": "@WorkerA 你好",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("群聊发言失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "群聊任务送达 WorkerA", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.GroupID != nil && *tk.GroupID == grpReply.Group.ID && tk.BotID == worker.ID && tk.Status == protocol.TaskStatusRunning {
				return true
			}
		}
		return false
	})
	for _, tk := range h.store.LoadTasks() {
		if tk.GroupID != nil && *tk.GroupID == grpReply.Group.ID && tk.BotID == worker.ID {
			gReplyArgs, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "群里收到"})
			_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": worker.ID, "tool": "reply", "arguments": string(gReplyArgs)})
		}
	}

	sharedRoot := filepath.Join(h.root, "bots", store.BotsSharedDirName)
	dirEntries, err := os.ReadDir(sharedRoot)
	if err != nil {
		t.Fatalf("读取 bots/shared 失败: %v", err)
	}
	if len(dirEntries) != 0 {
		t.Fatalf("普通单聊与群聊不应在 bots/shared 下创建任何目录: got %d", len(dirEntries))
	}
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
		"bot": lead, "prompt": "请联合调研方案 X", "displayPrompt": "请联合调研方案 X",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("发送根任务失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "Lead 根任务送达", func() bool {
		return len(h.runner.messagesFor(lead.HerdrSessionName)) == 1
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
	workerAMsgs := h.runner.messagesFor(workerA.HerdrSessionName)
	if len(workerAMsgs) != 1 {
		t.Fatalf("WorkerA 应收到 1 条消息，实际 %d", len(workerAMsgs))
	}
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
	// WorkerB 应该在 <board> 中看到 #1 root 与 #2 给 WorkerA 的派单，且不重复自身 #3
	workerBMsgs := h.runner.messagesFor(workerB.HerdrSessionName)
	if len(workerBMsgs) != 1 || !strings.Contains(workerBMsgs[0], "帮我调研后端改动") || strings.Count(workerBMsgs[0], "帮我评估前端影响") != 1 {
		t.Fatalf("WorkerB envelope 应包含协作板增量且不重复自身:\n%s", workerBMsgs[0])
	}

	// 4. WorkerA 回复，验证上板、转发任务继承链与 depth=2、以及 Lead 收到转发时不含重复自身正文
	replyAArgs, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "后端改动已确认完毕"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": workerA.ID, "tool": "reply", "arguments": string(replyAArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("WorkerA reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "Lead 收到 WorkerA 转发回复", func() bool {
		return len(h.runner.messagesFor(lead.HerdrSessionName)) >= 2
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
	leadMsg2 := h.runner.messagesFor(lead.HerdrSessionName)[1]
	if strings.Count(leadMsg2, "后端改动已确认完毕") != 1 {
		t.Fatalf("转发给 Lead 的回复不应在 <board> 与正文中重复出现:\n%s", leadMsg2)
	}

	// 5. WorkerA 对已完成任务二次 reply（走 forwardBotSupplement），验证补写上板与链继承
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

	// 校验 board.jsonl 完整记录顺序（#1 root, #2 dispatch A, #3 dispatch B, #4 reply A, #5 supplement A）
	entries, err := h.store.LoadBoardEntries(rootTask.ID)
	if err != nil {
		t.Fatalf("读取 board.jsonl 失败: %v", err)
	}
	if len(entries) != 5 {
		t.Fatalf("期望共享板共有 5 条记录，实际 %d: %+v", len(entries), entries)
	}
	wantKinds := []string{
		store.BoardEntryKindRoot,
		store.BoardEntryKindDispatch,
		store.BoardEntryKindDispatch,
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

	msgs := h.runner.messagesFor(worker.HerdrSessionName)
	if len(msgs) != 1 {
		t.Fatalf("期望 WorkerA 收到 1 条消息，实际 %d", len(msgs))
	}
	firstEnv := msgs[0]
	if !strings.Contains(firstEnv, `<omitted count="`) {
		t.Fatalf("超出条数/总字符预算时应包含 <omitted>:\n%s", firstEnv)
	}
	if !strings.Contains(firstEnv, "…") {
		t.Fatalf("单条超 600 rune 应截断并附省略号:\n%s", firstEnv)
	}
	if strings.Contains(firstEnv, "条01-") {
		t.Fatalf("早期被省略条目不应出现在 envelope 中")
	}

	// 水位线已推进到 13；再新增 1 条历史并做第二轮派单，二次投递应只包含新增那条，不再重复前 12 条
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
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs2),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("第二轮派单失败: %+v", r)
	}

	msgs = h.runner.messagesFor(worker.HerdrSessionName)
	if len(msgs) != 2 {
		t.Fatalf("期望 WorkerA 收到 2 条消息，实际 %d", len(msgs))
	}
	secondEnv := msgs[1]
	if !strings.Contains(secondEnv, "仅有的新增增量消息") {
		t.Fatalf("第二轮投递应包含新增增量条目:\n%s", secondEnv)
	}
	if strings.Contains(secondEnv, "条12-") || strings.Contains(secondEnv, "第一轮派单") {
		t.Fatalf("已读过的旧条目不应在第二轮重复注入:\n%s", secondEnv)
	}

	// 触发一次未 reply 结束后的 reminder，验证 ReplyReminder 不包含 <board>
	// 推进 mock herdr turn 并刷新状态触发 settle -> remindReplyLocked
	h.runner.mu.Lock()
	h.runner.turns[worker.HerdrSessionName] += 5
	h.runner.mu.Unlock()
	if r := c.call(protocol.MethodRefreshBotStates, map[string]any{}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("refreshBotStates 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "WorkerA 收到 reply reminder", func() bool {
		for _, m := range h.runner.messagesFor(worker.HerdrSessionName) {
			if strings.Contains(m, `kind="reminder"`) {
				return true
			}
		}
		return false
	})
	for _, m := range h.runner.messagesFor(worker.HerdrSessionName) {
		if strings.Contains(m, `kind="reminder"`) && strings.Contains(m, "<board") {
			t.Fatalf("ReplyReminder 不应注入 <board>:\n%s", m)
		}
	}
}
