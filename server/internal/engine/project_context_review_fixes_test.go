package engine_test

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// findPendingTask 返回话题上除 excludeID 外最新的待处理任务。
func findPendingTask(h *testHarness, threadID, excludeID string) (protocol.DispatchTask, bool) {
	var out protocol.DispatchTask
	found := false
	for _, tk := range h.store.LoadTasks() {
		if tk.ThreadID != threadID || tk.ID == excludeID || !protocol.IsPendingTaskStatus(tk.Status) {
			continue
		}
		if !found || tk.CreatedAt.After(out.CreatedAt.Time) {
			out = tk
			found = true
		}
	}
	return out, found
}

// TestProjectBoardLeadFinalReplyAfterWakeNotWritten 验证成员回传唤醒空闲 Lead（SenderBotID 有值、FromBotID 为空）后，
// Lead 面向用户的最终总结不会写入项目看板（DB 与派生 board.jsonl），其他成员增量与 board_snapshot 均不可见。
func TestProjectBoardLeadFinalReplyAfterWakeNotWritten(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "WakeMemberA")
	memberB := createNamedBot(t, h, c, lead, "WakeMemberB")
	project := createProjectRPC(t, c, "唤醒回传项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)

	leadThread := createProjectThread(t, c, lead.ID, "用户话题", &project.ID, nil)
	userTask := startThreadTask(t, h, c, leadThread.ID, "用户提问")
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "请 A 处理", "task_id": userTask.ID,
	}); r.Error != nil {
		t.Fatalf("Lead 派单失败: %+v", r)
	}
	var taskA protocol.DispatchTask
	waitUntil(t, 2*time.Second, "成员 A 收到派单", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == memberA.ID && tk.FromBotID != nil && *tk.FromBotID == lead.ID && protocol.IsPendingTaskStatus(tk.Status) {
				taskA = tk
				return true
			}
		}
		return false
	})
	waitUntil(t, 2*time.Second, "A 终端收到派单消息", func() bool {
		return len(threadMessages(h, h.runner, taskA.ThreadID)) >= 1
	})
	// Lead 先完成本轮用户任务并保持终端空闲
	replyTaskByMCP(t, h, c, lead.ID, leadThread.ID, userTask.ID, "阶段回复")
	beforeLead := len(threadMessages(h, h.runner, leadThread.ID))
	replyTaskByMCP(t, h, c, memberA.ID, taskA.ThreadID, taskA.ID, "A 完成回传")
	waitUntil(t, 2*time.Second, "Lead 收到 A 回传唤醒", func() bool {
		return len(threadMessages(h, h.runner, leadThread.ID)) >= beforeLead+1
	})
	wakeTask, ok := findPendingTask(h, leadThread.ID, userTask.ID)
	if !ok {
		t.Fatalf("未找到 Lead 的唤醒任务")
	}
	if wakeTask.FromBotID != nil || wakeTask.SenderBotID == nil || *wakeTask.SenderBotID != memberA.ID {
		t.Fatalf("唤醒任务应为 FromBotID 为空、SenderBotID=A: %+v", wakeTask)
	}
	finalSummary := "最终总结不应写入项目看板"
	replyTaskByMCP(t, h, c, lead.ID, leadThread.ID, wakeTask.ID, finalSummary)

	entries, err := h.store.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatalf("读取项目看板失败: %v", err)
	}
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindRoot {
			t.Fatalf("项目看板不应有 root 条目: %+v", entry)
		}
		if entry.Kind == store.BoardEntryKindReply && strings.TrimSpace(entry.TargetBotID) == "" {
			t.Fatalf("项目看板不应有无目标 reply 条目: %+v", entry)
		}
		if strings.Contains(entry.Text, finalSummary) || strings.Contains(entry.Text, "阶段回复") {
			t.Fatalf("面向用户的回复不应写入项目看板: %+v", entry)
		}
	}
	published, err := os.ReadFile(h.store.BoardFilePath(project.ID))
	if err != nil {
		t.Fatalf("读取派生 board.jsonl 失败: %v", err)
	}
	if strings.Contains(string(published), finalSummary) {
		t.Fatalf("派生 board.jsonl 不应包含 Lead 最终总结:\n%s", published)
	}
	for _, raw := range strings.Split(strings.TrimSpace(string(published)), "\n") {
		if raw == "" {
			continue
		}
		var entry store.BoardEntry
		if err := json.Unmarshal([]byte(raw), &entry); err != nil {
			t.Fatalf("解析派生 board.jsonl 失败: %v", err)
		}
		if !store.IsProjectBoardEntryVisible(entry) {
			t.Fatalf("派生 board.jsonl 含不可见条目: %+v", entry)
		}
	}
	if !strings.Contains(string(published), "A 完成回传") {
		t.Fatalf("派生 board.jsonl 应保留跨 Bot 协作回传:\n%s", published)
	}

	// 其他成员 B 的热会话增量与 board_snapshot 均不可见 Lead 最终总结
	threadB := createProjectThread(t, c, memberB.ID, "乙话题", &project.ID, nil)
	taskB := startThreadTask(t, h, c, threadB.ID, "B 首次提问")
	replyTaskByMCP(t, h, c, memberB.ID, threadB.ID, taskB.ID, "B 首次回复")
	beforeB := len(threadMessages(h, h.runner, threadB.ID))
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "B 二次提问", "displayPrompt": "B 二次提问"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("B 二次投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "B 收到二次消息", func() bool {
		return len(threadMessages(h, h.runner, threadB.ID)) >= beforeB+1
	})
	if msgB := threadMessages(h, h.runner, threadB.ID)[beforeB]; strings.Contains(msgB, finalSummary) {
		t.Fatalf("其他成员增量不应看到 Lead 最终总结:\n%s", msgB)
	}
	snapB := mcpCallInThread(t, h, c, memberB.ID, threadB.ID, "board_snapshot", map[string]any{})
	if snapB.Error != nil || snapB.Text == nil {
		t.Fatalf("B board_snapshot 失败: %+v", snapB)
	}
	if strings.Contains(*snapB.Text, finalSummary) {
		t.Fatalf("其他成员 board_snapshot 不应看到 Lead 最终总结:\n%s", *snapB.Text)
	}
}

// TestProjectBoardDispatchSummaryExcludesUserFollowupReply 验证派单话题摘要只取跨 Bot 回传任务的回复，
// 不泄露用户在派单话题内独立发问后的回复摘要。
func TestProjectBoardDispatchSummaryExcludesUserFollowupReply(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "SummaryA")
	memberB := createNamedBot(t, h, c, lead, "SummaryB")
	project := createProjectRPC(t, c, "摘要项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)

	leadThread := createProjectThread(t, c, lead.ID, "总管话题", &project.ID, nil)
	leadTask := startThreadTask(t, h, c, leadThread.ID, "总管任务")
	dispatchTo := func(target protocol.Bot) protocol.DispatchTask {
		t.Helper()
		if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
			"bot": target.Name, "message": "派给 " + target.Name, "task_id": leadTask.ID,
		}); r.Error != nil {
			t.Fatalf("派单给 %s 失败: %+v", target.Name, r)
		}
		var out protocol.DispatchTask
		waitUntil(t, 2*time.Second, "派单任务创建 "+target.Name, func() bool {
			for _, tk := range h.store.LoadTasks() {
				if tk.BotID == target.ID && tk.FromBotID != nil && *tk.FromBotID == lead.ID && protocol.IsPendingTaskStatus(tk.Status) {
					out = tk
					return true
				}
			}
			return false
		})
		waitUntil(t, 2*time.Second, "派单消息送达 "+target.Name, func() bool {
			return len(threadMessages(h, h.runner, out.ThreadID)) >= 1
		})
		return out
	}
	taskA := dispatchTo(memberA)
	replyTaskByMCP(t, h, c, memberA.ID, taskA.ThreadID, taskA.ID, "派单任务答复")
	taskB := dispatchTo(memberB)

	// 在派单话题内插入用户独立任务及其回复（时间晚于跨 Bot 派单任务）
	later := protocol.NewTimestamp(time.Now().UTC().Add(time.Minute))
	insertUserTask := func(id string, th protocol.Thread, prompt, replyText string) {
		t.Helper()
		tk := protocol.DispatchTask{
			ID: id, BotID: th.BotID, ThreadID: th.ID, Prompt: prompt, DisplayPrompt: &prompt,
			CreatedAt: later, Status: protocol.TaskStatusCompleted,
			Reply: &protocol.TaskReply{Text: replyText, CreatedAt: later},
		}
		if err := h.store.UpsertTask(tk); err != nil {
			t.Fatalf("写入用户独立任务失败: %v", err)
		}
	}
	insertUserTask("task-user-follow-a", protocol.Thread{ID: taskA.ThreadID, BotID: memberA.ID}, "A 用户追问", "A用户私密追问回复")
	insertUserTask("task-user-follow-b", protocol.Thread{ID: taskB.ThreadID, BotID: memberB.ID}, "B 用户追问", "B用户私密追问回复")
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}

	lineContaining := func(text, needle string) string {
		for _, line := range strings.Split(text, "\n") {
			if strings.Contains(line, needle) {
				return line
			}
		}
		return ""
	}

	// board_snapshot 工具：A 话题仍显示跨 Bot 派单答复，B 话题无摘要；均不泄露用户追问回复
	snap := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_snapshot", map[string]any{})
	if snap.Error != nil || snap.Text == nil {
		t.Fatalf("board_snapshot 失败: %+v", snap)
	}
	lineA := lineContaining(*snap.Text, taskA.ThreadID)
	if !strings.Contains(lineA, "最近回复：派单任务答复") || strings.Contains(lineA, "A用户私密追问回复") {
		t.Fatalf("派单话题摘要不符预期: %q\n%s", lineA, *snap.Text)
	}
	lineB := lineContaining(*snap.Text, taskB.ThreadID)
	if lineB == "" || strings.Contains(lineB, "最近回复：") || strings.Contains(lineB, "B用户私密追问回复") {
		t.Fatalf("仅有用户追问回复的派单话题不应展示摘要: %q\n%s", lineB, *snap.Text)
	}

	// 冷启动 <board_snapshot> 同样过滤用户追问回复
	coldThread := createProjectThread(t, c, lead.ID, "冷启动摘要话题", &project.ID, nil)
	startThreadTask(t, h, c, coldThread.ID, "触发冷启动快照")
	msgs := threadMessages(h, h.runner, coldThread.ID)
	coldSnap := boardSectionFromMessage(msgs[len(msgs)-1])
	if !strings.HasPrefix(coldSnap, "<board_snapshot ") {
		t.Fatalf("冷启动应注入 <board_snapshot>:\n%s", msgs[len(msgs)-1])
	}
	coldLineA := lineContaining(coldSnap, taskA.ThreadID)
	if !strings.Contains(coldLineA, "最近回复：派单任务答复") || strings.Contains(coldLineA, "A用户私密追问回复") {
		t.Fatalf("冷启动态势快照派单摘要不符预期: %q\n%s", coldLineA, coldSnap)
	}
	coldLineB := lineContaining(coldSnap, taskB.ThreadID)
	if coldLineB == "" || strings.Contains(coldLineB, "最近回复：") || strings.Contains(coldLineB, "B用户私密追问回复") {
		t.Fatalf("冷启动态势快照不应展示用户追问回复摘要: %q\n%s", coldLineB, coldSnap)
	}
}

// TestPendingWakeRestoreKeepsOriginalSenderAndTarget 验证挂起唤醒恢复时沿用 wake 条目的原始发送方与回传语义，
// 不被换负责人期间其他成员的 note 覆盖而错归 B 或回传给 B。
func TestPendingWakeRestoreKeepsOriginalSenderAndTarget(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	globalLead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	oldLead := createNamedBot(t, h, c, globalLead, "OldPendingLead")
	newLead := createNamedBot(t, h, c, globalLead, "NewPendingLead")
	memberA := createNamedBot(t, h, c, globalLead, "PendingA")
	memberB := createNamedBot(t, h, c, globalLead, "PendingB")

	project := createProjectRPC(t, c, "挂起唤醒项目", nil, oldLead.ID)
	inviteProjectRPC(t, c, project.ID, newLead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)

	oldThread := createProjectThread(t, c, oldLead.ID, "旧负责人话题", &project.ID, nil)
	userTask := startThreadTask(t, h, c, oldThread.ID, "旧负责人用户任务")
	if r := mcpCallInThread(t, h, c, oldLead.ID, oldThread.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "请 A 处理", "task_id": userTask.ID,
	}); r.Error != nil {
		t.Fatalf("旧负责人派单失败: %+v", r)
	}
	var taskA protocol.DispatchTask
	waitUntil(t, 2*time.Second, "A 收到派单", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == memberA.ID && tk.FromBotID != nil && *tk.FromBotID == oldLead.ID && protocol.IsPendingTaskStatus(tk.Status) {
				taskA = tk
				return true
			}
		}
		return false
	})
	waitUntil(t, 2*time.Second, "A 终端收到派单消息", func() bool {
		return len(threadMessages(h, h.runner, taskA.ThreadID)) >= 1
	})
	// 旧负责人忙（仍有运行中任务）时 A 回传，登记挂起唤醒
	replyTaskByMCP(t, h, c, memberA.ID, taskA.ThreadID, taskA.ID, "A 原始回传正文")
	waitUntil(t, 2*time.Second, "登记挂起唤醒", func() bool {
		st, err := h.store.LoadBoardState(project.ID)
		if err != nil || !st.PendingWakeByThread[oldThread.ID] || st.PendingWakeTaskIDByThread[oldThread.ID] == "" {
			return false
		}
		_, recorded := st.PendingWakeRequesterByThread[oldThread.ID]
		return recorded
	})

	// 更换项目负责人，并确保原负责人仍是项目成员
	if r := c.call(protocol.MethodUpdateProject, map[string]any{"projectId": project.ID, "leadBotId": newLead.ID}); r.Error != nil {
		t.Fatalf("更换负责人失败: %+v", r)
	}
	if p := findProjectInStore(t, h, project.ID); !containsString(p.MemberBotIDs, oldLead.ID) {
		inviteProjectRPC(t, c, project.ID, oldLead.ID)
	}

	// 换负责人期间 B 发 note（seq 晚于 A 回传与 wake）
	threadB := createProjectThread(t, c, memberB.ID, "B 话题", &project.ID, nil)
	startThreadTask(t, h, c, threadB.ID, "B 话题任务")
	if r := mcpCallInThread(t, h, c, memberB.ID, threadB.ID, "board_post", map[string]any{"text": "换负责人期间B的备注"}); r.Error != nil {
		t.Fatalf("B 写 note 失败: %+v", r)
	}

	// 旧负责人结束本轮任务变为空闲，恢复挂起唤醒
	beforeOld := len(threadMessages(h, h.runner, oldThread.ID))
	replyTaskByMCP(t, h, c, oldLead.ID, oldThread.ID, userTask.ID, "旧负责人收口")
	waitUntil(t, 2*time.Second, "旧负责人收到恢复后的唤醒", func() bool {
		return len(threadMessages(h, h.runner, oldThread.ID)) >= beforeOld+1
	})
	wakeTask, ok := findPendingTask(h, oldThread.ID, userTask.ID)
	if !ok {
		t.Fatalf("恢复唤醒后应创建新的唤醒任务")
	}
	if wakeTask.FromBotID != nil {
		t.Fatalf("恢复唤醒任务应保持明确无上游（FromBotID 为空），实际回传给 %q", *wakeTask.FromBotID)
	}
	if wakeTask.SenderBotID == nil || *wakeTask.SenderBotID != memberA.ID {
		t.Fatalf("恢复唤醒任务发送方应为 A(%s)，实际 %+v", memberA.ID, wakeTask.SenderBotID)
	}
	if !strings.Contains(wakeTask.Prompt, "A 原始回传正文") {
		t.Fatalf("恢复唤醒任务正文应为 A 的回传: %q", wakeTask.Prompt)
	}
	lastMsg := threadMessages(h, h.runner, oldThread.ID)[beforeOld]
	if !strings.Contains(lastMsg, `bot="`+memberA.Name+`"`) || !strings.Contains(lastMsg, "A 原始回传正文") {
		t.Fatalf("恢复后的投递消息应按 A 的原始发送方投递:\n%s", lastMsg)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.FromBotID != nil && *tk.FromBotID == memberB.ID {
			t.Fatalf("不应把任何唤醒回传给 B: %+v", tk)
		}
	}
}

// TestColdStartSnapshotDoesNotSwallowPendingClosedDispatchReply 验证冷启动 <board_snapshot> 推进水位后，
// 已关闭派单回传的挂起 wake 仍能恢复投递，不被水位吞掉。
func TestColdStartSnapshotDoesNotSwallowPendingClosedDispatchReply(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "ClosedDispatchA")
	project := createProjectRPC(t, c, "水位项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)

	leadThread := createProjectThread(t, c, lead.ID, "冷启动队列话题", &project.ID, nil)
	userTask1 := startThreadTask(t, h, c, leadThread.ID, "首轮用户任务")
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "请 A 处理并关闭派单", "task_id": userTask1.ID,
	}); r.Error != nil {
		t.Fatalf("Lead 派单失败: %+v", r)
	}
	var taskA protocol.DispatchTask
	waitUntil(t, 2*time.Second, "A 收到派单", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == memberA.ID && tk.FromBotID != nil && *tk.FromBotID == lead.ID && protocol.IsPendingTaskStatus(tk.Status) {
				taskA = tk
				return true
			}
		}
		return false
	})
	waitUntil(t, 2*time.Second, "A 终端收到派单消息", func() bool {
		return len(threadMessages(h, h.runner, taskA.ThreadID)) >= 1
	})
	// 已关闭派单：A reply(close=true) 后派单话题关闭，回传唤醒因 Lead 忙登记挂起
	if r := mcpCallInThread(t, h, c, memberA.ID, taskA.ThreadID, "reply", map[string]any{
		"task_id": taskA.ID, "text": "已关闭派单回传正文", "close": true,
	}); r.Error != nil {
		t.Fatalf("A 关闭派单回复失败: %+v", r)
	}
	var wakeSeq int
	waitUntil(t, 2*time.Second, "登记已关闭派单回传挂起", func() bool {
		st, err := h.store.LoadBoardState(project.ID)
		if err != nil || !st.PendingWakeByThread[leadThread.ID] || st.PendingWakeTaskIDByThread[leadThread.ID] == "" {
			return false
		}
		entries, err := h.store.LoadBoardEntries(project.ID)
		if err != nil {
			return false
		}
		for _, entry := range entries {
			if entry.Kind == store.BoardEntryKindWake && entry.TaskID == st.PendingWakeTaskIDByThread[leadThread.ID] {
				wakeSeq = entry.Seq
				return true
			}
		}
		return false
	})

	// 在 Lead 忙时往同话题排入一条排队任务（队列任务会先于挂起唤醒投递）
	queuedPrompt := "队列重建任务"
	queuedTask := protocol.DispatchTask{
		ID: "task-queued-rebuild", BotID: lead.ID, BotName: lead.Name, ThreadID: leadThread.ID,
		Prompt: queuedPrompt, DisplayPrompt: &queuedPrompt, Status: protocol.TaskStatusQueued,
		CreatedAt: protocol.NewTimestamp(time.Now().UTC()),
	}
	if err := h.store.UpsertTask(queuedTask); err != nil {
		t.Fatalf("写入排队任务失败: %v", err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}

	// 让 Lead 旧终端离线，首轮任务完成后队列任务投递将触发终端重建与冷启动快照
	th := loadThread(t, h, leadThread.ID)
	if th.Run == nil || th.Run.TerminalName == "" {
		t.Fatalf("Lead 话题缺少终端: %+v", th)
	}
	h.runner.mu.Lock()
	delete(h.runner.liveTerms, th.Run.TerminalName)
	h.runner.mu.Unlock()
	beforeMsgs := len(threadMessages(h, h.runner, leadThread.ID))
	replyTaskByMCP(t, h, c, lead.ID, leadThread.ID, userTask1.ID, "首轮完成")
	waitUntil(t, 3*time.Second, "队列任务在重建终端上投递", func() bool {
		return len(threadMessages(h, h.runner, leadThread.ID)) >= beforeMsgs+1
	})
	msgs := threadMessages(h, h.runner, leadThread.ID)
	rebuiltMsg := msgs[len(msgs)-1]
	if !strings.Contains(rebuiltMsg, "<board_snapshot ") {
		t.Fatalf("终端重建后的队列任务应注入 <board_snapshot>:\n%s", rebuiltMsg)
	}
	if strings.Contains(rebuiltMsg, "已关闭派单回传正文") {
		t.Fatalf("冷启动态势快照不应夹带未 flush 的派单回传正文:\n%s", rebuiltMsg)
	}
	// 冷启动快照推进水位越过挂起 wake 事件
	waitUntil(t, 2*time.Second, "冷启动快照推进已读水位覆盖挂起事件", func() bool {
		st, err := h.store.LoadBoardState(project.ID)
		return err == nil && st.ReadSeqByThread[leadThread.ID] >= wakeSeq
	})

	// 队列任务完成后，挂起 wake 仍应独立恢复投递
	beforeWake := len(threadMessages(h, h.runner, leadThread.ID))
	replyTaskByMCP(t, h, c, lead.ID, leadThread.ID, queuedTask.ID, "队列任务完成")
	waitUntil(t, 3*time.Second, "水位推进后仍恢复投递挂起派单回传", func() bool {
		return len(threadMessages(h, h.runner, leadThread.ID)) >= beforeWake+1
	})
	msgs = threadMessages(h, h.runner, leadThread.ID)
	wakeMsg := msgs[len(msgs)-1]
	if !strings.Contains(wakeMsg, "已关闭派单回传正文") {
		t.Fatalf("冷启动水位推进不应吞掉挂起派单回传:\n%s", wakeMsg)
	}
	st, err := h.store.LoadBoardState(project.ID)
	if err != nil {
		t.Fatalf("读取看板状态失败: %v", err)
	}
	if st.PendingWakeByThread[leadThread.ID] {
		t.Fatalf("恢复投递后应清理挂起唤醒标记: %+v", st)
	}
}
