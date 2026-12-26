package engine_test

import (
	"context"
	"testing"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestReviewFixes(t *testing.T) {
	h := newTestHarness(t, false)
	cli := h.dialUnix(protocol.ClientKindApp)

	agents := h.store.LoadAgents()
	if len(agents) == 0 {
		t.Fatal("启动后应已加载内置 Agent")
	}
	_ = cli.call(protocol.MethodCreateLead, map[string]any{"agent": agents[0], "name": "Lulu"})
	bots := h.store.LoadBots()
	if len(bots) == 0 {
		t.Fatal("createLead 后应存在 Lead Bot")
	}
	bot := bots[0]
	now := protocol.NowTimestamp()

	// 1. P0-05：跨飞书会话复用同一 surface_id 应被拒绝，不得覆写原会话卡片的 IMMessageID
	chatA := &protocol.IMMessageSource{ChannelKind: "feishu", ChannelID: "ch-1", ChatID: "oc_A", ChatType: "p2p"}
	chatB := &protocol.IMMessageSource{ChannelKind: "feishu", ChannelID: "ch-1", ChatID: "oc_B", ChatType: "p2p"}
	taskA := protocol.DispatchTask{
		ID: "task-a", BotID: bot.ID, BotName: bot.Name, Prompt: "a",
		IMSource: chatA, CreatedAt: now, Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	taskB := protocol.DispatchTask{
		ID: "task-b", BotID: bot.ID, BotName: bot.Name, Prompt: "b",
		IMSource: chatB, CreatedAt: now, Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if err := h.store.UpsertTask(taskA); err != nil {
		t.Fatal(err)
	}
	if err := h.store.UpsertTask(taskB); err != nil {
		t.Fatal(err)
	}
	origMsgID := "om_chat_a_card"
	tidA := taskA.ID
	if err := h.store.UpsertSurface(protocol.BotSurface{
		ID: "surf-shared", BotID: bot.ID, TaskID: &tidA,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		IMSource: chatA, IMMessageID: &origMsgID,
		CreatedAt: now, UpdatedAt: now,
	}); err != nil {
		t.Fatal(err)
	}

	th := installThreadRunForTest(t, h, cli, bot.ID)
	_ = th
	spec := h.eng.ResolveMCPSession(context.Background(), bot.ID, protocol.ThreadTerminalName(bot.ID, 1))
	if spec == nil {
		t.Fatal("ResolveMCPSession 不应返回 nil")
	}
	_, err := spec.Call(context.Background(), "render", `{
		"surface_id": "surf-shared",
		"task_id": "task-b",
		"mode": "interactive",
		"components": [
			{"id": "root", "component": "Column", "children": ["t"]},
			{"id": "t", "component": "Text", "text": "来自会话 B 的内容"}
		]
	}`)
	if err == nil {
		t.Fatalf("跨飞书会话复用同一 surface_id 应被拒绝")
	}
	if _, ok := err.(mcp.ToolError); !ok {
		t.Fatalf("跨会话复用应返回 mcp.ToolError，实际: %T %v", err, err)
	}
	for _, sf := range h.store.LoadSurfaces() {
		if sf.ID == "surf-shared" {
			if sf.IMSource == nil || sf.IMSource.ChatID != "oc_A" || sf.IMMessageID == nil || *sf.IMMessageID != origMsgID {
				t.Fatalf("原卡片会话绑定被篡改: %+v", sf)
			}
		}
	}

	// 2. P1-06：已取消任务调用 reply 应返回错误而非假成功
	cancelledTask := protocol.DispatchTask{
		ID: "task-cancelled", BotID: bot.ID, BotName: bot.Name, Prompt: "c",
		CreatedAt: now, Status: protocol.TaskStatusCancelled,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if err := h.store.UpsertTask(cancelledTask); err != nil {
		t.Fatal(err)
	}
	if _, err := spec.Call(context.Background(), "reply", `{"task_id":"task-cancelled","text":"迟到的回复"}`); err == nil {
		t.Fatalf("对已取消任务调用 reply 应报错")
	}

	// 3. P1-02：已完成任务不得通过 retryTask 被重跑
	completedTask := protocol.DispatchTask{
		ID: "task-completed", BotID: bot.ID, BotName: bot.Name, Prompt: "done",
		CreatedAt: now, Status: protocol.TaskStatusCompleted,
		Reply:       &protocol.TaskReply{Text: "ok", CreatedAt: now},
		FollowUps:   []protocol.TaskFollowUp{},
		PostReplies: []protocol.TaskReply{},
		Steps:       []protocol.TaskStep{},
	}
	if err := h.store.UpsertTask(completedTask); err != nil {
		t.Fatal(err)
	}
	_ = cli.call(protocol.MethodRetryTask, map[string]any{"task": completedTask})
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == completedTask.ID && tk.Status != protocol.TaskStatusCompleted {
			t.Fatalf("已完成任务不应被 retryTask 重置为 %s", tk.Status)
		}
	}

	// 4. P1-15：积压事件超过出站队列安全余量时，resume 应主动返回 cursorExpired 而非撑爆队列踢断连接
	snapReply := cli.call(protocol.MethodSnapshot, nil)
	if snapReply.Kind != protocol.ReplyKindSnapshot || snapReply.Snapshot == nil {
		t.Fatalf("获取初始快照失败: %+v", snapReply)
	}
	oldCursor := snapReply.Snapshot.Cursor
	// 产生 200 条小事件（远超 256/2=128，但仍在 4 MiB eventLog 字节预算内）
	for i := 0; i < 200; i++ {
		_ = cli.call(protocol.MethodUpdateServerSettings, map[string]any{
			"settings": protocol.ServerSettings{BarkPushEnabled: i%2 == 0},
		})
	}
	resumer := h.dialUnix(protocol.ClientKindMobile)
	resReply := resumer.call(protocol.MethodResume, protocol.ResumeParams{
		Epoch: oldCursor.Epoch,
		Seq:   oldCursor.Seq,
	})
	if resReply.Error == nil || resReply.Error.Code != protocol.ErrCodeCursorExpired {
		t.Fatalf("大批量 resume 应返回 cursorExpired 让客户端回退快照，实际: %+v", resReply)
	}
	// 同一连接不应被踢断，应可紧接着拉取 snapshot 恢复
	fallbackSnap := resumer.call(protocol.MethodSnapshot, nil)
	if fallbackSnap.Kind != protocol.ReplyKindSnapshot || fallbackSnap.Snapshot == nil {
		t.Fatalf("cursorExpired 后同连接拉取 snapshot 失败: %+v", fallbackSnap)
	}
}
