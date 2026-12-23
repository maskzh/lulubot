package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestQuoteRouteToBoardAndRecall(t *testing.T) {
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	workerA := createNamedBot(t, h, c, lead, "WorkerA")

	// 1. 完成一轮完整协作 A：用户 -> Lead -> WorkerA -> 回传 Lead -> Lead 回复用户
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "设计设置页按钮", "displayPrompt": "设计设置页按钮",
	})
	waitUntil(t, 2*time.Second, "Lead 收到需求 A", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 1 })
	var rootTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			rootTask = tk
			break
		}
	}
	sendA, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "先做一版深蓝色按钮", "task_id": rootTask.ID})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA)})
	leadAck, _ := json.Marshal(map[string]any{"task_id": rootTask.ID, "text": "已交给 WorkerA 设计"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(leadAck)})

	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == workerA.ID && tk.Status == protocol.TaskStatusRunning {
			taskA = tk
			break
		}
	}
	replyA, _ := json.Marshal(map[string]any{"task_id": taskA.ID, "text": "深蓝色按钮初版已完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": workerA.ID, "tool": "reply", "arguments": string(replyA)})
	waitUntil(t, 2*time.Second, "Lead 收到 WorkerA 汇报", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 2 })

	var leadFwd protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			leadFwd = tk
			break
		}
	}
	finalA, _ := json.Marshal(map[string]any{"task_id": leadFwd.ID, "text": "按钮初版做好了，请确认"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(finalA)})

	// 2. 用户引用 leadFwd 提修改反馈，即使 Lead 水位已追平，也应挂回原板 A 并召回最近板上下文
	dispFeedback := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot":           lead,
		"prompt":        "把按钮颜色改浅一点",
		"displayPrompt": "把按钮颜色改浅一点",
		"attachments": protocol.MessageAttachments{
			QuotedMessages: []protocol.QuotedMessage{
				{ID: "q-1", TaskID: leadFwd.ID, Source: "reply", Text: "按钮初版做好了，请确认"},
			},
		},
	})
	if dispFeedback.Kind != protocol.ReplyKindOK {
		t.Fatalf("发送引用反馈失败: %+v", dispFeedback)
	}
	waitUntil(t, 2*time.Second, "Lead 收到引用反馈", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 3 })

	var fbTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			fbTask = tk
			break
		}
	}
	if fbTask.ID == "" || fbTask.RootTaskID == nil || *fbTask.RootTaskID != rootTask.ID ||
		fbTask.ParentTaskID == nil || *fbTask.ParentTaskID != leadFwd.ID || fbTask.RelayDepth != 0 {
		t.Fatalf("引用反馈任务应自动绑定原协作板 rootTaskId: %+v", fbTask)
	}
	fbEnv := h.runner.messagesFor(lead.HerdrSessionName)[2]
	if !strings.Contains(fbEnv, `<board root="`+rootTask.ID+`"`) || !strings.Contains(fbEnv, "深蓝色按钮初版已完成") {
		t.Fatalf("引用回板应召回历史协作板上下文:\n%s", fbEnv)
	}
	if strings.Count(fbEnv, "把按钮颜色改浅一点") != 1 {
		t.Fatalf("引用回板 envelope 不应重复注入本次用户反馈本身:\n%s", fbEnv)
	}

	// 3. Lead 接着派单给 WorkerA，应自动继承同一 rootTaskId，且 WorkerA 能看到用户的新反馈
	sendA2, _ := json.Marshal(map[string]any{"bot": workerA.Name, "message": "按用户要求调浅颜色", "task_id": fbTask.ID})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendA2)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("继续派单给 WorkerA 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "WorkerA 收到二轮派单", func() bool { return len(h.runner.messagesFor(workerA.HerdrSessionName)) == 2 })
	workerEnv2 := h.runner.messagesFor(workerA.HerdrSessionName)[1]
	if !strings.Contains(workerEnv2, "把按钮颜色改浅一点") {
		t.Fatalf("WorkerA 应通过共享板增量看到用户刚提的反馈:\n%s", workerEnv2)
	}
}

func TestQuoteArchivedReset(t *testing.T) {
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)

	// 构造一块已触发熔断的协作板，并把被引用的旧任务直接写入 history.jsonl（模拟已从 tasks.json 淘汰）
	rootID := "20261220-100000-arch01"
	quotedID := "20261220-100500-arch02"
	_, _, err := h.store.AppendBoardEntry(rootID, store.BoardEntry{
		Kind:     store.BoardEntryKindRoot,
		TaskID:   rootID,
		FromName: "用户",
		Text:     "历史归档需求",
		DedupKey: "root:" + rootID,
	})
	if err != nil {
		t.Fatalf("写入历史板失败: %v", err)
	}
	_, _, _ = h.store.UpdateBoardState(rootID, func(st *store.BoardState) bool {
		st.CoordinatorBotID = lead.ID
		st.CircuitBroken = true
		st.WakeCount = 12
		return true
	})

	archivedRec := protocol.TaskHistoryRecord{
		Task: protocol.DispatchTask{
			ID:         quotedID,
			BotID:      lead.ID,
			BotName:    lead.Name,
			Prompt:     "旧回复",
			RootTaskID: &rootID,
			CreatedAt:  protocol.NowTimestamp(),
			Status:     protocol.TaskStatusCompleted,
		},
	}
	line, _ := protocol.MarshalDisk(archivedRec, false)
	histPath := filepath.Join(lead.WorkspacePath, store.HistoryFileName)
	if err := os.WriteFile(histPath, append(line, '\n'), 0o644); err != nil {
		t.Fatalf("写入 history.jsonl 失败: %v", err)
	}

	// 通过内联胶囊 SourceTaskID 引用归档任务
	srcID := quotedID
	disp := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot":           lead,
		"prompt":        "按上次归档需求再加个导出按钮",
		"displayPrompt": "按上次归档需求再加个导出按钮",
		"segments": []protocol.MessageSegment{
			{
				Type: protocol.SegmentTypeToken,
				Token: &protocol.InlineToken{
					ID:           "tok-q",
					Kind:         "message",
					Title:        "旧回复",
					Symbol:       "quote.bubble",
					SourceTaskID: &srcID,
				},
			},
		},
	})
	if disp.Kind != protocol.ReplyKindOK {
		t.Fatalf("发送内联引用失败: %+v", disp)
	}
	waitUntil(t, 2*time.Second, "Lead 收到归档引用任务", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 1 })

	var got protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID {
			got = tk
			break
		}
	}
	if got.RootTaskID == nil || *got.RootTaskID != rootID {
		t.Fatalf("应从 history.jsonl 找回原协作板 rootTaskId: %+v", got)
	}
	st, _ := h.store.LoadBoardState(rootID)
	if st.CircuitBroken || st.WakeCount != 0 {
		t.Fatalf("用户亲自引用反馈应重置熔断状态与唤醒计数: %+v", st)
	}
}

func TestQuoteBusyNoCrossMerge(t *testing.T) {
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)

	// 预置已完成的协作板 A
	rootA := "20261223-131000-boardA"
	_, _, _ = h.store.AppendBoardEntry(rootA, store.BoardEntry{
		Kind:     store.BoardEntryKindRoot,
		TaskID:   rootA,
		FromName: "用户",
		Text:     "需求 A",
		DedupKey: "root:" + rootA,
	})
	_ = h.store.UpsertTask(protocol.DispatchTask{
		ID:         rootA,
		BotID:      lead.ID,
		BotName:    lead.Name,
		Prompt:     "需求 A",
		RootTaskID: &rootA,
		CreatedAt:  protocol.NowTimestamp(),
		Status:     protocol.TaskStatusCompleted,
	})

	// Lead 当前正在处理无关任务 B
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "无关的新需求 B", "displayPrompt": "无关的新需求 B",
	})
	waitUntil(t, 2*time.Second, "Lead 正在处理需求 B", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 1 })
	var taskB protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			taskB = tk
			break
		}
	}

	// 在 B 进行期间，用户引用需求 A 发反馈：绝不能塞进 B 的 FollowUps，应独立排队等 B 完成后出队
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot":           lead,
		"prompt":        "顺便改一下需求 A",
		"displayPrompt": "顺便改一下需求 A",
		"attachments": protocol.MessageAttachments{
			QuotedMessages: []protocol.QuotedMessage{
				{ID: "q-a", TaskID: rootA, Source: "user", Text: "需求 A"},
			},
		},
	})

	var refreshedB, queuedA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == taskB.ID {
			refreshedB = tk
		}
		if tk.BotID == lead.ID && tk.Prompt == "顺便改一下需求 A" {
			queuedA = tk
		}
	}
	if len(refreshedB.FollowUps) != 0 {
		t.Fatalf("跨协作板引用反馈不应并入无关任务 B 的 FollowUps: %+v", refreshedB.FollowUps)
	}
	if queuedA.ID == "" || queuedA.Status != protocol.TaskStatusQueued || queuedA.RootTaskID == nil || *queuedA.RootTaskID != rootA {
		t.Fatalf("跨板反馈应独立排队并绑定 rootA: %+v", queuedA)
	}
	if len(h.runner.messagesFor(lead.HerdrSessionName)) != 1 {
		t.Fatalf("需求 B 未结束前不应并发投递需求 A 反馈")
	}

	// 结束 B 后，排队的 A 反馈任务应自动出队投递
	replyB, _ := json.Marshal(map[string]any{"task_id": taskB.ID, "text": "B 已处理完"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(replyB)})

	waitUntil(t, 2*time.Second, "B 结束后自动出队投递 A 反馈", func() bool {
		return len(h.runner.messagesFor(lead.HerdrSessionName)) == 2
	})
	if !strings.Contains(h.runner.messagesFor(lead.HerdrSessionName)[1], `<board root="`+rootA+`"`) {
		t.Fatalf("出队后的 A 反馈应携带 board A 上下文:\n%s", h.runner.messagesFor(lead.HerdrSessionName)[1])
	}
}

func TestQuotePlainAmbiguous(t *testing.T) {
	h := newBoardTestHarness(t, 4, 12)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)

	// 1. 普通非协作任务 + 两块不同协作板
	plainID := "20261223-131100-plain1"
	rootA := "20261223-131101-rootAA"
	rootB := "20261223-131102-rootBB"
	_ = h.store.UpsertTask(protocol.DispatchTask{
		ID: plainID, BotID: lead.ID, BotName: lead.Name, Prompt: "普通聊天", CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusCompleted,
	})
	for _, r := range []string{rootA, rootB} {
		rc := r
		_, _, _ = h.store.AppendBoardEntry(rc, store.BoardEntry{Kind: store.BoardEntryKindRoot, TaskID: rc, FromName: "用户", Text: rc, DedupKey: "root:" + rc})
		_ = h.store.UpsertTask(protocol.DispatchTask{
			ID: rc, BotID: lead.ID, BotName: lead.Name, Prompt: rc, RootTaskID: &rc, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusCompleted,
		})
	}

	// 引用普通单聊任务：不建板、RootTaskID 为 nil
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "追问普通聊天", "displayPrompt": "追问普通聊天",
		"attachments": protocol.MessageAttachments{QuotedMessages: []protocol.QuotedMessage{{ID: "q1", TaskID: plainID, Source: "user", Text: "普通聊天"}}},
	})
	waitUntil(t, 2*time.Second, "普通引用投递", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 1 })
	for _, tk := range h.store.LoadTasks() {
		if tk.Prompt == "追问普通聊天" {
			if tk.RootTaskID != nil {
				t.Fatalf("引用普通非协作任务不应绑定 RootTaskID: %+v", tk)
			}
			r, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "好的"})
			_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(r)})
		}
	}
	if h.store.BoardExists(plainID) {
		t.Fatalf("引用普通单聊不应创建共享板目录")
	}

	// 同时引用两个不同协作板：歧义跳过，不强行归入任一板
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"bot": lead, "prompt": "对比 A 和 B", "displayPrompt": "对比 A 和 B",
		"attachments": protocol.MessageAttachments{
			QuotedMessages: []protocol.QuotedMessage{
				{ID: "qa", TaskID: rootA, Source: "user", Text: rootA},
				{ID: "qb", TaskID: rootB, Source: "user", Text: rootB},
			},
		},
	})
	waitUntil(t, 2*time.Second, "跨板歧义引用投递", func() bool { return len(h.runner.messagesFor(lead.HerdrSessionName)) == 2 })
	for _, tk := range h.store.LoadTasks() {
		if tk.Prompt == "对比 A 和 B" && tk.RootTaskID != nil {
			t.Fatalf("跨两块协作板引用存在歧义，不应强行绑定 RootTaskID: %+v", tk)
		}
	}
}
