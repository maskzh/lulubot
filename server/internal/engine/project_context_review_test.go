package engine_test

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// pendingAttrFromMessage 提取 <board>/<board_snapshot> 片段上的 pending 属性值。
func pendingAttrFromMessage(msg string) (string, bool) {
	section := boardSectionFromMessage(msg)
	idx := strings.Index(section, ` pending="`)
	if idx < 0 {
		return "", false
	}
	rest := section[idx+len(` pending="`):]
	end := strings.Index(rest, `"`)
	if end < 0 {
		return "", false
	}
	return rest[:end], true
}

// replyTaskByMCP 以指定 Bot 在话题会话内 reply 指定任务。
func replyTaskByMCP(t *testing.T, h *testHarness, c *unixRPCClient, botID, threadID, taskID, text string) {
	t.Helper()
	if r := mcpCallInThread(t, h, c, botID, threadID, "reply", map[string]any{"task_id": taskID, "text": text}); r.Error != nil {
		t.Fatalf("话题 %s 任务 %s reply 失败: %+v", threadID, taskID, r)
	}
}

// TestProjectBoardDoesNotStoreUserDialogueAndHidesLegacy 验证 ADR 不变量 5：
// 项目看板不写入用户普通对话的 root / 面向用户 reply，历史遗留同类条目对成员与 Lead 一律屏蔽。
func TestProjectBoardDoesNotStoreUserDialogueAndHidesLegacy(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "MemberA")
	memberB := createNamedBot(t, h, c, lead, "MemberB")
	project := createProjectRPC(t, c, "不变量五项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)

	// 真实模拟 A 发问并回复用户：项目看板不得落 root 与面向用户 reply
	threadA := createProjectThread(t, c, memberA.ID, "甲话题", &project.ID, nil)
	taskA := startThreadTask(t, h, c, threadA.ID, "用户问A的问题")
	replyTaskByMCP(t, h, c, memberA.ID, threadA.ID, taskA.ID, "A回复用户的内容")
	entries, err := h.store.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatalf("读取项目看板失败: %v", err)
	}
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindRoot || strings.Contains(entry.Text, "用户问A的问题") || strings.Contains(entry.Text, "A回复用户的内容") {
			t.Fatalf("项目看板不应写入用户普通对话: %+v", entry)
		}
	}

	// 先为 B、Lead 准备热会话（空板冷启动快照不推进水位）
	threadB := createProjectThread(t, c, memberB.ID, "乙话题", &project.ID, nil)
	taskB1 := startThreadTask(t, h, c, threadB.ID, "B首次提问")
	replyTaskByMCP(t, h, c, memberB.ID, threadB.ID, taskB1.ID, "B首次回复")
	leadThread := createProjectThread(t, c, lead.ID, "总管话题", &project.ID, nil)
	_ = startThreadTask(t, h, c, leadThread.ID, "Lead首次提问")

	// 直接写入历史遗留条目：root、无目标 Bot 的面向用户 reply、发给 B 的派单回复、协作 note
	now := protocol.NewTimestamp(time.Now().UTC())
	legacy := []store.BoardEntry{
		{
			Timestamp: now, Kind: store.BoardEntryKindRoot, TaskID: "legacy-root-task", FromBotID: protocol.BoardUserActorID,
			FromName: "用户", FromThreadID: threadA.ID, TargetBotID: memberA.ID, TargetName: memberA.Name,
			TargetThreadID: threadA.ID, Text: "历史遗留用户原话", DedupKey: "test:legacy-root",
		},
		{
			Timestamp: now, Kind: store.BoardEntryKindReply, TaskID: "legacy-user-reply-task", FromBotID: memberA.ID,
			FromName: memberA.Name, FromThreadID: threadA.ID, TargetBotID: "", TargetThreadID: "",
			Text: "历史面向用户回复", DedupKey: "test:legacy-user-reply",
		},
		{
			Timestamp: now, Kind: store.BoardEntryKindReply, TaskID: "legacy-b-reply-task", FromBotID: memberA.ID,
			FromName: memberA.Name, FromThreadID: threadA.ID, TargetBotID: memberB.ID, TargetName: memberB.Name,
			TargetThreadID: threadB.ID, Text: "历史派单回复给B", DedupKey: "test:legacy-reply-b",
		},
		{
			Timestamp: now, Kind: store.BoardEntryKindNote, TaskID: "legacy-note-task", FromBotID: memberA.ID,
			FromName: memberA.Name, FromThreadID: threadA.ID, Text: "历史协作备注", DedupKey: "test:legacy-note",
		},
	}
	for _, entry := range legacy {
		if _, _, err := h.store.AppendBoardEntry(project.ID, entry); err != nil {
			t.Fatalf("写入历史看板条目失败: %v", err)
		}
	}

	// B 热会话增量：历史遗留 root 与无目标 reply 隐藏，发给 B 的派单回复与 note 可见
	msgsB := threadMessages(h, h.runner, threadB.ID)
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadB.ID, "prompt": "B第二次提问", "displayPrompt": "B第二次提问"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("B 第二次投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "B 收到第二次消息", func() bool {
		return len(threadMessages(h, h.runner, threadB.ID)) >= len(msgsB)+1
	})
	hotB := boardSectionFromMessage(threadMessages(h, h.runner, threadB.ID)[len(msgsB)])
	if !strings.HasPrefix(hotB, "<board ") {
		t.Fatalf("热会话应注入增量 <board>:\n%s", hotB)
	}
	for _, want := range []string{"历史派单回复给B", "历史协作备注"} {
		if !strings.Contains(hotB, want) {
			t.Fatalf("B 增量应包含可见协作事件 %q:\n%s", want, hotB)
		}
	}
	for _, forbidden := range []string{"历史遗留用户原话", "历史面向用户回复"} {
		if strings.Contains(hotB, forbidden) {
			t.Fatalf("B 增量不应包含历史用户对话 %q:\n%s", forbidden, hotB)
		}
	}

	// B 的 board_snapshot 同样屏蔽历史 root 与面向用户 reply
	for _, entry := range []store.BoardEntry{
		{
			Timestamp: now, Kind: store.BoardEntryKindRoot, TaskID: "legacy-root-task-2", FromBotID: protocol.BoardUserActorID,
			FromName: "用户", FromThreadID: threadA.ID, TargetBotID: memberB.ID, TargetName: memberB.Name,
			TargetThreadID: threadB.ID, Text: "B历史用户原话2", DedupKey: "test:legacy-root-2",
		},
		{
			Timestamp: now, Kind: store.BoardEntryKindReply, TaskID: "legacy-user-reply-task-2", FromBotID: memberA.ID,
			FromName: memberA.Name, FromThreadID: threadA.ID, TargetBotID: "", Text: "B历史面向用户回复2",
			DedupKey: "test:legacy-user-reply-2",
		},
		{
			Timestamp: now, Kind: store.BoardEntryKindReply, TaskID: "legacy-b-reply-task-2", FromBotID: memberA.ID,
			FromName: memberA.Name, FromThreadID: threadA.ID, TargetBotID: memberB.ID, TargetName: memberB.Name,
			TargetThreadID: threadB.ID, Text: "B历史派单回复2", DedupKey: "test:legacy-reply-b-2",
		},
	} {
		if _, _, err := h.store.AppendBoardEntry(project.ID, entry); err != nil {
			t.Fatalf("写入 B 历史遗留条目失败: %v", err)
		}
	}
	snapB := mcpCallInThread(t, h, c, memberB.ID, threadB.ID, "board_snapshot", map[string]any{})
	if snapB.Error != nil || snapB.Text == nil {
		t.Fatalf("B board_snapshot 失败: %+v", snapB)
	}
	if !strings.Contains(*snapB.Text, "B历史派单回复2") {
		t.Fatalf("B 未读应包含发给自己的派单回复:\n%s", *snapB.Text)
	}
	for _, forbidden := range []string{"B历史用户原话2", "B历史面向用户回复2", "历史遗留用户原话", "历史面向用户回复"} {
		if strings.Contains(*snapB.Text, forbidden) {
			t.Fatalf("B 未读不应包含历史用户对话 %q:\n%s", forbidden, *snapB.Text)
		}
	}

	// Lead 未读列表：历史 root 与面向用户 reply 同样屏蔽
	leadSnap := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_snapshot", map[string]any{})
	if leadSnap.Error != nil || leadSnap.Text == nil {
		t.Fatalf("Lead board_snapshot 失败: %+v", leadSnap)
	}
	snapText := *leadSnap.Text
	for _, want := range []string{"历史派单回复给B", "历史协作备注"} {
		if !strings.Contains(snapText, want) {
			t.Fatalf("Lead 未读应包含可见事件 %q:\n%s", want, snapText)
		}
	}
	for _, forbidden := range []string{"历史遗留用户原话", "历史面向用户回复"} {
		if strings.Contains(snapText, forbidden) {
			t.Fatalf("Lead 未读不应包含历史用户对话 %q:\n%s", forbidden, snapText)
		}
	}
}

// TestProjectBoardColdStartSnapshotAndHotContinuation 验证冷启动注入 <board_snapshot>，
// 热会话续聊（空板、归档只读场景）不重复注入，以及转义后严格字符预算。
func TestProjectBoardColdStartSnapshotAndHotContinuation(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "ColdMember")
	project := createProjectRPC(t, c, "冷启动项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	thread := createProjectThread(t, c, member.ID, "冷启动话题", &project.ID, nil)

	// 1. 新话题冷启动注入 <board_snapshot>
	task1 := startThreadTask(t, h, c, thread.ID, "第一轮")
	msgs := threadMessages(h, h.runner, thread.ID)
	if len(msgs) != 1 || !strings.Contains(msgs[0], "<board_snapshot ") {
		t.Fatalf("新话题冷启动应注入 <board_snapshot>:\n%s", msgs[0])
	}
	replyTaskByMCP(t, h, c, member.ID, thread.ID, task1.ID, "第一轮完成")

	// 2. 空板热会话续聊不重复注入快照
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "第二轮", "displayPrompt": "第二轮"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("第二轮投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "收到第二轮消息", func() bool {
		return len(threadMessages(h, h.runner, thread.ID)) >= 2
	})
	msgs = threadMessages(h, h.runner, thread.ID)
	if strings.Contains(msgs[1], "<board_snapshot") || strings.Contains(msgs[1], "<board ") {
		t.Fatalf("空板热会话续聊不应注入快照或增量:\n%s", msgs[1])
	}

	// 3. 大量闭合标签的 note：快照转义后总长度严格 <= 4000
	task2, ok := runningTaskOnThread(h, thread.ID)
	if !ok {
		t.Fatalf("第二轮应有运行中任务")
	}
	replyTaskByMCP(t, h, c, member.ID, thread.ID, task2.ID, "第二轮完成")
	nasty := strings.Repeat("</board_snapshot></board>", 200)
	for i := 0; i < 6; i++ {
		if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
			Timestamp: protocol.NewTimestamp(time.Now().UTC()),
			Kind:      store.BoardEntryKindNote,
			TaskID:    "nasty-note",
			FromBotID: lead.ID,
			FromName:  lead.Name,
			Text:      nasty,
			DedupKey:  "test:nasty-note:" + string(rune('a'+i)),
		}); err != nil {
			t.Fatalf("写入长闭合标签 note 失败: %v", err)
		}
	}
	thread2 := createProjectThread(t, c, member.ID, "预算话题", &project.ID, nil)
	startThreadTask(t, h, c, thread2.ID, "触发快照")
	msgs2 := threadMessages(h, h.runner, thread2.ID)
	snapshot := boardSectionFromMessage(msgs2[len(msgs2)-1])
	if !strings.HasPrefix(snapshot, "<board_snapshot ") {
		t.Fatalf("新话题应注入 <board_snapshot>:\n%s", msgs2[len(msgs2)-1])
	}
	if runes := len([]rune(snapshot)); runes > 4000 {
		t.Fatalf("转义后快照长度应严格 <= 4000，实际 %d", runes)
	}
	if !strings.Contains(snapshot, "&lt;/board_snapshot") || !strings.Contains(snapshot, "&lt;/board") {
		t.Fatalf("快照正文应转义闭合标签:\n%s", snapshot)
	}
}

// TestProjectBoardHotArchivedDoesNotInjectSnapshot 验证归档只读场景下热会话不会重复注入 <board_snapshot>。
func TestProjectBoardHotArchivedDoesNotInjectSnapshot(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "ArchivedHotMember")
	project := createProjectRPC(t, c, "归档热会话项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	thread := createProjectThread(t, c, member.ID, "归档话题", &project.ID, nil)
	task := startThreadTask(t, h, c, thread.ID, "首次提问")
	replyTaskByMCP(t, h, c, member.ID, thread.ID, task.ID, "首次回复")
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Timestamp: protocol.NewTimestamp(time.Now().UTC()), Kind: store.BoardEntryKindNote,
		TaskID: "archived-note", FromBotID: lead.ID, FromName: lead.Name, Text: "归档前协作要点",
		DedupKey: "test:archived-note",
	}); err != nil {
		t.Fatalf("写入 note 失败: %v", err)
	}
	// 直接改为归档只读（保留运行中的热终端），验证热会话读取路径不再注入快照
	p := findProjectInStore(t, h, project.ID)
	p.Status = protocol.ProjectStatusArchived
	if err := h.store.UpsertProject(p); err != nil {
		t.Fatalf("归档项目失败: %v", err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}
	before := len(threadMessages(h, h.runner, thread.ID))
	r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "归档后追问", "displayPrompt": "归档后追问"})
	if r.Error == nil {
		t.Fatalf("归档项目话题应拒绝投递: %+v", r)
	}
	if after := len(threadMessages(h, h.runner, thread.ID)); after != before {
		t.Fatalf("归档项目不应再投递消息: before=%d after=%d", before, after)
	}
}

// TestProjectBoardIdleReclaimRebuildGetsSnapshot 验证空闲回收重建终端后的冷启动会重新拿到 <board_snapshot> 并推进已读水位。
func TestProjectBoardIdleReclaimRebuildGetsSnapshot(t *testing.T) {
	root, err := mkTempShortRoot(t)
	if err != nil {
		t.Fatalf("创建短数据目录失败: %v", err)
	}
	h, _ := startHarnessOnRoot(t, root, newMockHerdrRunner(), false, 120*time.Millisecond)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "ReclaimMember")
	project := createProjectRPC(t, c, "回收重建项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	thread := createProjectThread(t, c, member.ID, "回收话题", &project.ID, nil)

	task := startThreadTask(t, h, c, thread.ID, "第一轮")
	msgs := threadMessages(h, h.runner, thread.ID)
	if len(msgs) != 1 || !strings.Contains(msgs[0], "<board_snapshot ") {
		t.Fatalf("首次冷启动应注入快照:\n%s", msgs[0])
	}
	// 任务运行中写入一条协作要点，避免被回收循环提前回收终端
	if r := mcpCallInThread(t, h, c, member.ID, thread.ID, "board_post", map[string]any{"text": "回收重建前协作要点"}); r.Error != nil {
		t.Fatalf("board_post 失败: %+v", r)
	}
	th := loadThread(t, h, thread.ID)
	if th.Run == nil || th.Run.TerminalName == "" {
		t.Fatalf("话题缺少终端: %+v", th)
	}
	term := th.Run.TerminalName
	h.runner.mu.Lock()
	h.runner.liveStatus[term] = protocol.BotStateIdle
	h.runner.statusSinceMS[term] = time.Now().Add(-2 * time.Hour).UnixMilli()
	h.runner.mu.Unlock()
	replyTaskByMCP(t, h, c, member.ID, thread.ID, task.ID, "第一轮完成")
	waitUntil(t, 3*time.Second, "空闲回收结束终端", func() bool {
		return loadThread(t, h, thread.ID).Run == nil
	})

	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "重建后第二轮", "displayPrompt": "重建后第二轮"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("回收后投递失败: %+v", r)
	}
	waitUntil(t, 3*time.Second, "回收重建后收到第二轮消息", func() bool {
		return len(threadMessages(h, h.runner, thread.ID)) >= 2
	})
	msgs = threadMessages(h, h.runner, thread.ID)
	second := msgs[len(msgs)-1]
	rebuiltSnap := boardSectionFromMessage(second)
	if !strings.HasPrefix(rebuiltSnap, "<board_snapshot ") {
		t.Fatalf("空闲回收重建后的冷启动应注入 <board_snapshot>:\n%s", second)
	}
	if !strings.Contains(rebuiltSnap, "回收重建前协作要点") {
		t.Fatalf("重建快照应包含最近协作要点:\n%s", rebuiltSnap)
	}
	waitUntil(t, 2*time.Second, "冷启动快照推进已读水位", func() bool {
		return boardState(t, h, project.ID).ReadSeqByThread[thread.ID] > 0
	})
}

// TestProjectBoardPendingOnlyRelatedTasks 验证项目看板 pending 只统计与当前任务同派单树或归属当前话题的下游。
func TestProjectBoardPendingOnlyRelatedTasks(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "WorkerA")
	memberB := createNamedBot(t, h, c, lead, "WorkerB")
	memberC := createNamedBot(t, h, c, lead, "WorkerC")
	project := createProjectRPC(t, c, "下游项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)
	inviteProjectRPC(t, c, project.ID, memberC.ID)

	// 同项目无关并行任务（C）
	threadC := createProjectThread(t, c, memberC.ID, "丙并行话题", &project.ID, nil)
	_ = startThreadTask(t, h, c, threadC.ID, "丙的并行任务")

	// Lead 用户任务 U：冷启动快照的 pending 不应误报无关的 C
	leadThread := createProjectThread(t, c, lead.ID, "总管话题", &project.ID, nil)
	leadTask := startThreadTask(t, h, c, leadThread.ID, "总管派单")
	leadMsgs := threadMessages(h, h.runner, leadThread.ID)
	if pending, has := pendingAttrFromMessage(leadMsgs[len(leadMsgs)-1]); has && strings.Contains(pending, memberC.Name) {
		t.Fatalf("冷启动快照 pending 不应包含无关平行任务 %q: %s", memberC.Name, pending)
	}

	// 真实派单给 A 与 B（均为 U 的子任务），并登记一个归属 U 的未完成子代理
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "派给A的任务", "task_id": leadTask.ID,
	}); r.Error != nil {
		t.Fatalf("派单给 A 失败: %+v", r)
	}
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "派给B的任务", "task_id": leadTask.ID,
	}); r.Error != nil {
		t.Fatalf("派单给 B 失败: %+v", r)
	}
	var taskA protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.FromBotID != nil && *tk.FromBotID == lead.ID && tk.BotID == memberA.ID && protocol.IsPendingTaskStatus(tk.Status) {
			taskA = tk
		}
	}
	if taskA.ID == "" {
		t.Fatalf("未找到派给 A 的任务")
	}
	subID := "sub-pending-1"
	if _, _, err := h.store.UpsertBoardState(project.ID, func(state *store.BoardState) bool {
		if state.Subagents == nil {
			state.Subagents = map[string]store.SubagentWatch{}
		}
		state.Subagents[subID] = store.SubagentWatch{
			SubagentID: subID, OwnerBotID: lead.ID, ParentTaskID: leadTask.ID, ParentThreadID: leadThread.ID,
		}
		return true
	}); err != nil {
		t.Fatalf("登记未完成子代理失败: %v", err)
	}
	replyTaskByMCP(t, h, c, lead.ID, leadThread.ID, leadTask.ID, "已派单")

	// A 回复后回传唤醒 Lead：新任务与 U 同树，pending 应包含 B 与归属 U/话题的子代理，不含无关的 C
	beforeLead := len(threadMessages(h, h.runner, leadThread.ID))
	replyTaskByMCP(t, h, c, memberA.ID, taskA.ThreadID, taskA.ID, "A 完成")
	waitUntil(t, 2*time.Second, "Lead 收到 A 回传", func() bool {
		return len(threadMessages(h, h.runner, leadThread.ID)) >= beforeLead+1
	})
	leadMsgs = threadMessages(h, h.runner, leadThread.ID)
	pending, has := pendingAttrFromMessage(leadMsgs[len(leadMsgs)-1])
	if !has {
		t.Fatalf("回传消息应带 pending 属性:\n%s", leadMsgs[len(leadMsgs)-1])
	}
	if !strings.Contains(pending, memberB.Name) {
		t.Fatalf("pending 应包含同派单树未完成任务 %q: %s", memberB.Name, pending)
	}
	if !strings.Contains(pending, "Subagent/"+subID) {
		t.Fatalf("pending 应包含归属当前任务的子代理 %q: %s", subID, pending)
	}
	if strings.Contains(pending, memberC.Name) {
		t.Fatalf("pending 不应包含同项目无关并行任务 %q: %s", memberC.Name, pending)
	}
}

// TestProjectBoardLeadChangeRealTime 验证项目换负责人后增量权限实时使用新负责人。
func TestProjectBoardLeadChangeRealTime(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	globalLead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	oldLead := createNamedBot(t, h, c, globalLead, "OldLead")
	newLead := createNamedBot(t, h, c, globalLead, "NewLead")
	memberX := createNamedBot(t, h, c, globalLead, "MemberX")
	project := createProjectRPC(t, c, "换负责人项目", nil, oldLead.ID)
	inviteProjectRPC(t, c, project.ID, newLead.ID)
	inviteProjectRPC(t, c, project.ID, memberX.ID)
	if r := c.call(protocol.MethodUpdateProject, map[string]any{"projectId": project.ID, "leadBotId": newLead.ID}); r.Error != nil {
		t.Fatalf("更换项目负责人失败: %+v", r)
	}
	if p := findProjectInStore(t, h, project.ID); p.LeadBotID != newLead.ID {
		t.Fatalf("项目负责人未更新: %+v", p)
	}
	// 原负责人降为普通成员，确保其仍是项目成员
	if p := findProjectInStore(t, h, project.ID); !containsString(p.MemberBotIDs, oldLead.ID) {
		inviteProjectRPC(t, c, project.ID, oldLead.ID)
	}

	oldThread := createProjectThread(t, c, oldLead.ID, "老负责人话题", &project.ID, nil)
	newThread := createProjectThread(t, c, newLead.ID, "新负责人话题", &project.ID, nil)
	oldTask := startThreadTask(t, h, c, oldThread.ID, "老负责人首次")
	replyTaskByMCP(t, h, c, oldLead.ID, oldThread.ID, oldTask.ID, "老负责人完成")
	newTask := startThreadTask(t, h, c, newThread.ID, "新负责人首次")
	replyTaskByMCP(t, h, c, newLead.ID, newThread.ID, newTask.ID, "新负责人完成")

	// 历史 CoordinatorBotID 仍是原负责人，增量权限必须按实时 project.LeadBotID 判定
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Timestamp: protocol.NewTimestamp(time.Now().UTC()), Kind: store.BoardEntryKindDispatch,
		TaskID: "dispatch-to-x", FromBotID: memberX.ID, FromName: memberX.Name,
		TargetBotID: memberX.ID, TargetName: memberX.Name, Text: "发给成员X的派单",
		DedupKey: "test:dispatch-to-x",
	}); err != nil {
		t.Fatalf("写入派单条目失败: %v", err)
	}

	oldBefore := len(threadMessages(h, h.runner, oldThread.ID))
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": oldThread.ID, "prompt": "老负责人二次", "displayPrompt": "老负责人二次"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("老负责人二次投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "老负责人收到二次消息", func() bool {
		return len(threadMessages(h, h.runner, oldThread.ID)) >= oldBefore+1
	})
	oldMsg := threadMessages(h, h.runner, oldThread.ID)[oldBefore]
	if strings.Contains(oldMsg, "发给成员X的派单") {
		t.Fatalf("原负责人降为成员后不应看到发给其他成员的派单:\n%s", oldMsg)
	}

	newBefore := len(threadMessages(h, h.runner, newThread.ID))
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": newThread.ID, "prompt": "新负责人二次", "displayPrompt": "新负责人二次"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("新负责人二次投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "新负责人收到二次消息", func() bool {
		return len(threadMessages(h, h.runner, newThread.ID)) >= newBefore+1
	})
	newMsg := threadMessages(h, h.runner, newThread.ID)[newBefore]
	if !strings.Contains(newMsg, "发给成员X的派单") {
		t.Fatalf("新负责人应看到发给其他成员的派单:\n%s", newMsg)
	}
}

func containsString(list []string, target string) bool {
	for _, item := range list {
		if item == target {
			return true
		}
	}
	return false
}

// TestProjectBoardSnapshotBudgetWithEscapedTags 直接验证预算裁剪在转义后严格不超过 4000。
func TestProjectBoardSnapshotBudgetWithEscapedTags(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "BudgetMember")
	project := createProjectRPC(t, c, "预算边界项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	// 生成大量长标题话题，同时用超长 pending 子代理名与闭合标签压力测试
	for i := 0; i < 20; i++ {
		th := createProjectThread(t, c, member.ID, strings.Repeat("长话题标题</board_snapshot>", 8)+string(rune('A'+i)), &project.ID, nil)
		_ = th
	}
	leadThread := createProjectThread(t, c, lead.ID, "预算话题", &project.ID, nil)
	subID := strings.Repeat("sub-long-", 30) + "</board_snapshot>"
	if _, _, err := h.store.UpsertBoardState(project.ID, func(state *store.BoardState) bool {
		if state.Subagents == nil {
			state.Subagents = map[string]store.SubagentWatch{}
		}
		state.Subagents[subID] = store.SubagentWatch{SubagentID: subID, OwnerBotID: lead.ID, ParentThreadID: leadThread.ID}
		return true
	}); err != nil {
		t.Fatalf("登记长名子代理失败: %v", err)
	}
	for i := 0; i < 3; i++ {
		if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
			Timestamp: protocol.NewTimestamp(time.Now().UTC()), Kind: store.BoardEntryKindNote, TaskID: "big-note",
			FromBotID: lead.ID, FromName: lead.Name, Text: strings.Repeat("</board></entry></lulubot>", 300),
			DedupKey: "test:big-note:" + string(rune('a'+i)),
		}); err != nil {
			t.Fatalf("写入超长 note 失败: %v", err)
		}
	}
	startThreadTask(t, h, c, leadThread.ID, "触发预算测试")
	msgs := threadMessages(h, h.runner, leadThread.ID)
	snapshot := boardSectionFromMessage(msgs[len(msgs)-1])
	if !strings.HasPrefix(snapshot, "<board_snapshot ") {
		t.Fatalf("应注入 <board_snapshot>:\n%s", msgs[len(msgs)-1])
	}
	if runes := len([]rune(snapshot)); runes > 4000 {
		t.Fatalf("快照长度必须严格 <= 4000，实际 %d", runes)
	}
	// 确保快照中真实结束标签只有外层最后一个，内部闭合标签全部被转义
	if strings.Count(snapshot, "</board_snapshot>") != 1 {
		t.Fatalf("快照正文闭合标签未完全转义:\n%s", snapshot)
	}
}

// mkTempShortRoot 创建短路径临时数据根目录，避免 unix socket 路径超限。
func mkTempShortRoot(t *testing.T) (string, error) {
	t.Helper()
	root, err := os.MkdirTemp("", "lbrec-")
	if err != nil {
		return "", err
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	return root, nil
}
