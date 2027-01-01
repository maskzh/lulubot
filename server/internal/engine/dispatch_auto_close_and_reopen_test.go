package engine_test

import (
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// projectDispatchReply 让成员在项目派单会话内 reply，返回回复文本与会话最新状态。
func projectDispatchReply(t *testing.T, setup adrDispatchSetup, extra map[string]any) (string, protocol.Thread) {
	t.Helper()
	th := loadThread(t, setup.h, setup.dispatchThreadID)
	term := th.Run.TerminalName
	setup.h.runner.mu.Lock()
	setup.h.runner.liveStatus[term] = protocol.BotStateWorking
	setup.h.runner.mu.Unlock()
	args := map[string]any{"task_id": setup.dispatchTaskID, "text": "已处理完成"}
	for k, v := range extra {
		args[k] = v
	}
	r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", args)
	if r.Error != nil || r.Text == nil {
		t.Fatalf("reply 应照常成功: %+v", r)
	}
	return *r.Text, loadThread(t, setup.h, setup.dispatchThreadID)
}

// TestDispatchReplyCloseTriState 覆盖 reply 的 close 三态语义。
func TestDispatchReplyCloseTriState(t *testing.T) {
	t.Run("未传 close 派单会话默认自动关闭", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		text, after := projectDispatchReply(t, setup, nil)
		if !strings.Contains(text, "已关闭本会话") {
			t.Fatalf("未传 close 的派单 reply 应提示已关闭: %q", text)
		}
		if strings.Contains(text, "已忽略 close") {
			t.Fatalf("满足条件时不应出现忽略提示: %q", text)
		}
		if after.IsOpen() {
			t.Fatalf("未传 close 的派单会话应已关闭: %+v", after)
		}
	})

	t.Run("显式 close=false 保持开放", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		text, after := projectDispatchReply(t, setup, map[string]any{"close": false})
		if strings.Contains(text, "已关闭本会话") || strings.Contains(text, "已忽略 close") {
			t.Fatalf("close=false 不应出现关闭或忽略提示: %q", text)
		}
		if !after.IsOpen() {
			t.Fatalf("close=false 应保持开放: %+v", after)
		}
	})

	t.Run("用户任务未传 close 静默不关闭", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		r := mcpCallInThread(t, setup.h, setup.c, setup.lead.ID, setup.leadThread.ID, "reply", map[string]any{
			"task_id": setup.leadTask.ID, "text": "已完成",
		})
		if r.Error != nil || r.Text == nil {
			t.Fatalf("用户任务 reply 应成功: %+v", r)
		}
		if strings.Contains(*r.Text, "已关闭本会话") || strings.Contains(*r.Text, "已忽略 close") {
			t.Fatalf("用户任务未传 close 不应有提示: %q", *r.Text)
		}
		if got := loadThread(t, setup.h, setup.leadThread.ID); !got.IsOpen() {
			t.Fatalf("用户任务会话不应被关闭: %+v", got)
		}
	})

	t.Run("会话有其他未完成任务时未传 close 静默不关闭", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		extra := protocol.DispatchTask{
			ID: "extra-pending-auto-close", BotID: setup.member.ID, BotName: setup.member.Name, Prompt: "还有一件待办",
			ThreadID: setup.dispatchThreadID, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusQueued,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if err := setup.h.store.UpsertTask(extra); err != nil {
			t.Fatal(err)
		}
		if r := setup.c.call(protocol.MethodReload, nil); r.Error != nil {
			t.Fatalf("Reload 失败: %+v", r)
		}
		text, after := projectDispatchReply(t, setup, nil)
		if strings.Contains(text, "已关闭本会话") || strings.Contains(text, "已忽略 close") {
			t.Fatalf("存在其他未完成任务时未传 close 应静默不关闭: %q", text)
		}
		if !after.IsOpen() {
			t.Fatalf("存在其他未完成任务时不应关闭: %+v", after)
		}
	})
}

// TestBotMessageSendReopensClosedDispatchThread 覆盖 bot_message_send(thread=<id>) 复用已关闭派单会话。
func TestBotMessageSendReopensClosedDispatchThread(t *testing.T) {
	assertReopened := func(t *testing.T, setup adrDispatchSetup, send protocol.EngineReply, expectedMessages int) {
		t.Helper()
		if send.Error != nil {
			t.Fatalf("向已关闭派单会话重开后投递失败: %+v", send)
		}
		taskID, threadID := parseBotSendReply(t, send)
		if threadID != setup.dispatchThreadID {
			t.Fatalf("应复用原派单会话 %s，实际返回 %s", setup.dispatchThreadID, threadID)
		}
		if !loadThread(t, setup.h, setup.dispatchThreadID).IsOpen() {
			t.Fatalf("重开后派单会话应回到开放状态")
		}
		snap := setup.c.call(protocol.MethodSnapshot, nil)
		foundOpen := false
		for _, th := range snap.Snapshot.Snapshot.Threads {
			if th.ID == setup.dispatchThreadID && th.IsOpen() {
				foundOpen = true
			}
		}
		if !foundOpen {
			t.Fatalf("重开的派单会话应回到快照开放列表")
		}
		foundHistory, foundNew := false, false
		for _, tk := range snap.Snapshot.Snapshot.Tasks {
			if tk.ID == setup.dispatchTaskID {
				foundHistory = true
			}
			if tk.ID == taskID {
				foundNew = true
			}
		}
		if !foundHistory || !foundNew {
			t.Fatalf("重开后应恢复历史任务并包含新任务: history=%v new=%v", foundHistory, foundNew)
		}
		waitUntil(t, 2*time.Second, "重开后新任务送达终端", func() bool {
			return len(threadMessages(setup.h, setup.h.runner, setup.dispatchThreadID)) >= expectedMessages
		})
	}

	t.Run("终端未回收时自动重开并投递", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		text, after := projectDispatchReply(t, setup, nil)
		if !strings.Contains(text, "已关闭本会话") || after.IsOpen() {
			t.Fatalf("前置：派单会话应默认关闭: text=%q open=%v", text, after.IsOpen())
		}
		if after.Run == nil {
			t.Fatalf("前置：终端未回收时 Run 应保留")
		}
		before := len(threadMessages(setup.h, setup.h.runner, setup.dispatchThreadID))
		send := mcpCallInThread(t, setup.h, setup.c, setup.lead.ID, setup.leadThread.ID, "bot_message_send", map[string]any{
			"bot": setup.member.Name, "message": "同一事项补充处理", "thread": setup.dispatchThreadID, "task_id": setup.leadTask.ID,
		})
		assertReopened(t, setup, send, before+1)
	})

	t.Run("终端已回收后自动重开并投递", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		text, after := projectDispatchReply(t, setup, nil)
		if !strings.Contains(text, "已关闭本会话") || after.IsOpen() {
			t.Fatalf("前置：派单会话应默认关闭: text=%q open=%v", text, after.IsOpen())
		}
		term := after.Run.TerminalName
		setup.h.runner.mu.Lock()
		setup.h.runner.liveStatus[term] = protocol.BotStateIdle
		setup.h.runner.mu.Unlock()
		_ = setup.c.call(protocol.MethodRefreshBotStates, map[string]any{})
		waitUntil(t, 2*time.Second, "已关闭派单会话终端被回收", func() bool {
			return loadThread(t, setup.h, setup.dispatchThreadID).Run == nil
		})
		before := len(threadMessages(setup.h, setup.h.runner, setup.dispatchThreadID))
		send := mcpCallInThread(t, setup.h, setup.c, setup.lead.ID, setup.leadThread.ID, "bot_message_send", map[string]any{
			"bot": setup.member.Name, "message": "回收后继续处理", "thread": setup.dispatchThreadID, "task_id": setup.leadTask.ID,
		})
		assertReopened(t, setup, send, before+1)
	})
}

// TestBotMessageSendRejectsClosedNonDispatchThread 覆盖已关闭非派单会话必须拒绝且保持关闭。
func TestBotMessageSendRejectsClosedNonDispatchThread(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "用户会话成员")
	thread := c.call(protocol.MethodCreateThread, map[string]any{"botId": member.ID, "title": "已关闭用户会话"}).Thread
	if thread == nil {
		t.Fatalf("创建用户会话失败")
	}
	if r := c.call(protocol.MethodCloseThread, map[string]any{"threadId": thread.ID}); r.Error != nil {
		t.Fatalf("关闭用户会话失败: %+v", r)
	}
	_ = startThreadTask(t, h, c, lead.ID, "lead 发起")
	r := mcpCallInThread(t, h, c, lead.ID, lead.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "尝试写入已关闭用户会话", "thread": thread.ID,
	})
	if r.Error == nil {
		t.Fatalf("已关闭用户会话不应允许 Bot 自动重开投递: %+v", r)
	}
	if loadThread(t, h, thread.ID).IsOpen() {
		t.Fatalf("被拒绝后用户会话必须保持关闭")
	}
}

// TestBotMessageSendReopenBlockedByGuards 覆盖权限与门禁失败时绝不重开已关闭派单会话。
func TestBotMessageSendReopenBlockedByGuards(t *testing.T) {
	t.Run("归档项目拒绝且不重开", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		_, after := projectDispatchReply(t, setup, nil)
		if after.IsOpen() {
			t.Fatalf("前置：派单会话应已关闭")
		}
		projects := loadProjectsFatal(t, setup.h)
		found := false
		for i := range projects {
			if projects[i].ID == setup.project.ID {
				projects[i].Status = protocol.ProjectStatusArchived
				if err := setup.h.store.UpsertProject(projects[i]); err != nil {
					t.Fatal(err)
				}
				found = true
				break
			}
		}
		if !found {
			t.Fatalf("未找到项目 %s", setup.project.ID)
		}
		if r := setup.c.call(protocol.MethodReload, nil); r.Error != nil {
			t.Fatalf("Reload 失败: %+v", r)
		}
		send := mcpCallInThread(t, setup.h, setup.c, setup.lead.ID, setup.leadThread.ID, "bot_message_send", map[string]any{
			"bot": setup.member.Name, "message": "归档后尝试重开", "thread": setup.dispatchThreadID, "task_id": setup.leadTask.ID,
		})
		if send.Error == nil {
			t.Fatalf("归档项目不应允许重开派单会话: %+v", send)
		}
		if loadThread(t, setup.h, setup.dispatchThreadID).IsOpen() {
			t.Fatalf("归档项目被拒后派单会话必须保持关闭")
		}
	})

	t.Run("非项目成员拒绝且不重开", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		_, after := projectDispatchReply(t, setup, nil)
		if after.IsOpen() {
			t.Fatalf("前置：派单会话应已关闭")
		}
		outsider := createNamedBot(t, setup.h, setup.c, setup.lead, "外部旁观者")
		_ = startThreadTask(t, setup.h, setup.c, outsider.ID, "外部私聊任务")
		send := mcpCallInThread(t, setup.h, setup.c, outsider.ID, outsider.ID, "bot_message_send", map[string]any{
			"bot": setup.member.Name, "message": "非成员越权重开", "thread": setup.dispatchThreadID,
		})
		if send.Error == nil {
			t.Fatalf("非成员不应允许重开项目派单会话: %+v", send)
		}
		if loadThread(t, setup.h, setup.dispatchThreadID).IsOpen() {
			t.Fatalf("非成员被拒后派单会话必须保持关闭")
		}
	})

	t.Run("熔断回合拒绝且不重开", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		_, after := projectDispatchReply(t, setup, nil)
		if after.IsOpen() {
			t.Fatalf("前置：派单会话应已关闭")
		}
		if _, _, err := setup.h.store.AppendBoardEntry(setup.project.ID, store.BoardEntry{
			Kind: store.BoardEntryKindSystem, TurnID: setup.leadTask.TurnID,
			DedupKey: protocol.BoardCircuitBreakDedupPrefix + setup.leadTask.TurnID,
		}); err != nil {
			t.Fatal(err)
		}
		send := mcpCallInThread(t, setup.h, setup.c, setup.lead.ID, setup.leadThread.ID, "bot_message_send", map[string]any{
			"bot": setup.member.Name, "message": "熔断回合重开派单", "thread": setup.dispatchThreadID, "task_id": setup.leadTask.ID,
		})
		if send.Error == nil || !strings.Contains(send.Error.Message, "熔断") {
			t.Fatalf("已熔断回合应拒绝重开: %+v", send)
		}
		if loadThread(t, setup.h, setup.dispatchThreadID).IsOpen() {
			t.Fatalf("熔断被拒后派单会话必须保持关闭")
		}
	})

	t.Run("单跳权限拒绝且不重开", func(t *testing.T) {
		h := newShortTestHarness(t)
		c := h.dialUnix(protocol.ClientKindTool)
		lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
		memberA := createNamedBot(t, h, c, lead, "单跳A")
		memberB := createNamedBot(t, h, c, lead, "单跳B")
		project := createProjectRPC(t, c, "单跳重开项目", nil, lead.ID)
		for _, id := range []string{memberA.ID, memberB.ID} {
			inviteProjectRPC(t, c, project.ID, id)
		}
		threadA := createProjectThread(t, c, memberA.ID, "A-用户会话", &project.ID, nil)
		taskA := startThreadTask(t, h, c, threadA.ID, "A 用户任务")
		// A 在用户任务里派单给 B 并让 B 默认关闭派单会话
		sendAB := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
			"bot": memberB.Name, "message": "A 派单给 B", "task_id": taskA.ID,
		})
		taskAB, threadAB := parseBotSendReply(t, sendAB)
		waitUntil(t, 2*time.Second, "B 收到 A 的派单", func() bool {
			tk, ok := runningTaskOnThread(h, threadAB)
			return ok && tk.ID == taskAB && len(threadMessages(h, h.runner, threadAB)) >= 1
		})
		replyB := mcpCallInThread(t, h, c, memberB.ID, threadAB, "reply", map[string]any{
			"task_id": taskAB, "text": "B 完成",
		})
		if replyB.Error != nil {
			t.Fatalf("B reply 失败: %+v", replyB)
		}
		if loadThread(t, h, threadAB).IsOpen() {
			t.Fatalf("前置：B 的派单会话应默认关闭")
		}
		// Lead 派单给 A，A 在派单任务中向已关闭的 B 派单会话发送：单跳限制应拒绝且不重开
		threadLead := createProjectThread(t, c, lead.ID, "lead-单跳会话", &project.ID, nil)
		taskLead := startThreadTask(t, h, c, threadLead.ID, "lead 派单给 A")
		sendLeadA := mcpCallInThread(t, h, c, lead.ID, threadLead.ID, "bot_message_send", map[string]any{
			"bot": memberA.Name, "message": "lead 派单给 A", "task_id": taskLead.ID,
		})
		taskLeadA, threadLeadA := parseBotSendReply(t, sendLeadA)
		waitUntil(t, 2*time.Second, "A 收到 lead 派单", func() bool {
			tk, ok := runningTaskOnThread(h, threadLeadA)
			return ok && tk.ID == taskLeadA
		})
		send := mcpCallInThread(t, h, c, memberA.ID, threadLeadA, "bot_message_send", map[string]any{
			"bot": memberB.Name, "message": "二次转派到已关闭派单会话", "thread": threadAB, "task_id": taskLeadA,
		})
		if send.Error == nil {
			t.Fatalf("单跳权限拒绝时不应重开已关闭会话: %+v", send)
		}
		if loadThread(t, h, threadAB).IsOpen() {
			t.Fatalf("单跳被拒后派单会话必须保持关闭")
		}
	})
}

// TestNonProjectDispatchReopenAfterDefaultClose 覆盖非项目派单会话默认回传关闭后经 bot_message_send(thread) 自动重开。
func TestNonProjectDispatchReopenAfterDefaultClose(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "非项目成员")
	leadTask := startThreadTask(t, h, c, lead.ID, "主会话开工")
	send := mcpCallInThread(t, h, c, lead.ID, lead.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "非项目派单事项", "task_id": leadTask.ID,
	})
	dispatchTaskID, dispatchThreadID := parseBotSendReply(t, send)
	waitUntil(t, 2*time.Second, "非项目派单任务送达", func() bool {
		tk, ok := runningTaskOnThread(h, dispatchThreadID)
		return ok && tk.ID == dispatchTaskID && len(threadMessages(h, h.runner, dispatchThreadID)) >= 1
	})
	if th := loadThread(t, h, dispatchThreadID); th.ProjectID != nil || th.Kind != protocol.ThreadKindDispatch {
		t.Fatalf("前置：应为非项目派单会话: %+v", th)
	}
	th := loadThread(t, h, dispatchThreadID)
	h.runner.mu.Lock()
	h.runner.liveStatus[th.Run.TerminalName] = protocol.BotStateWorking
	h.runner.mu.Unlock()
	reply := mcpCallInThread(t, h, c, member.ID, dispatchThreadID, "reply", map[string]any{
		"task_id": dispatchTaskID, "text": "非项目派单完成",
	})
	if reply.Error != nil || reply.Text == nil || !strings.Contains(*reply.Text, "已关闭本会话") {
		t.Fatalf("非项目派单默认 reply 应自动关闭: %+v", reply)
	}
	if loadThread(t, h, dispatchThreadID).IsOpen() {
		t.Fatalf("非项目派单默认 reply 后应已关闭")
	}
	before := len(threadMessages(h, h.runner, dispatchThreadID))
	send2 := mcpCallInThread(t, h, c, lead.ID, lead.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "非项目同一事项补充", "thread": dispatchThreadID, "task_id": leadTask.ID,
	})
	if send2.Error != nil {
		t.Fatalf("非项目已关闭派单会话应允许自动重开投递: %+v", send2)
	}
	task2ID, thread2ID := parseBotSendReply(t, send2)
	if thread2ID != dispatchThreadID || task2ID == "" {
		t.Fatalf("应复用原派单会话: task=%s thread=%s want=%s", task2ID, thread2ID, dispatchThreadID)
	}
	if !loadThread(t, h, dispatchThreadID).IsOpen() {
		t.Fatalf("非项目派单会话重开后应回到开放状态")
	}
	waitUntil(t, 2*time.Second, "重开后新任务送达终端", func() bool {
		return len(threadMessages(h, h.runner, dispatchThreadID)) >= before+1
	})
}
