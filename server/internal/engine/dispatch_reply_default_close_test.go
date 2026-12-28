package engine_test

import (
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestDispatchReplyDefaultCloseProjectDispatch 项目派单会话不传 close 时默认自动关闭。
func TestDispatchReplyDefaultCloseProjectDispatch(t *testing.T) {
	setup := adrSetupProjectDispatch(t)
	th := loadThread(t, setup.h, setup.dispatchThreadID)
	term := th.Run.TerminalName
	setup.h.runner.mu.Lock()
	setup.h.runner.liveStatus[term] = protocol.BotStateWorking
	setup.h.runner.mu.Unlock()
	r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", map[string]any{
		"task_id": setup.dispatchTaskID, "text": "已处理完成",
	})
	if r.Error != nil || r.Text == nil || !strings.Contains(*r.Text, "已关闭本会话") {
		t.Fatalf("项目派单会话默认 reply 应自动关闭: %+v", r)
	}
	if got := loadThread(t, setup.h, setup.dispatchThreadID); got.IsOpen() {
		t.Fatalf("项目派单会话应已关闭: %+v", got)
	}
	snap := setup.c.call(protocol.MethodSnapshot, nil)
	for _, item := range snap.Snapshot.Snapshot.Threads {
		if item.ID == setup.dispatchThreadID {
			t.Fatalf("已关闭的项目派单会话应从快照 threads 中移除")
		}
	}
}

// TestDispatchReplyDefaultCloseSkipsWhenPendingTaskOrUserTask 默认关闭遇到其他未完成任务或用户任务时静默保持开放。
func TestDispatchReplyDefaultCloseSkipsWhenPendingTaskOrUserTask(t *testing.T) {
	t.Run("存在其他未完成任务时保持开放且不提示忽略", func(t *testing.T) {
		setup := adrSetupProjectDispatch(t)
		tk := runningTaskOnThreadID(setup.h, setup.dispatchThreadID)
		extra := protocol.DispatchTask{
			ID: "extra-pending-task", BotID: setup.member.ID, BotName: setup.member.Name, Prompt: "还有一件待办",
			ThreadID: setup.dispatchThreadID, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusQueued,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if err := setup.h.store.UpsertTask(extra); err != nil {
			t.Fatal(err)
		}
		r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", map[string]any{
			"task_id": tk.ID, "text": "这件完成了",
		})
		if r.Error != nil || r.Text == nil {
			t.Fatalf("reply 应照常成功: %+v", r)
		}
		if strings.Contains(*r.Text, "已忽略 close") || strings.Contains(*r.Text, "已关闭本会话") {
			t.Fatalf("默认关闭条件不满足时应静默保持开放: %q", *r.Text)
		}
		if got := loadThread(t, setup.h, setup.dispatchThreadID); !got.IsOpen() {
			t.Fatalf("存在其他未完成任务时应保持开放: %+v", got)
		}
	})

	t.Run("用户任务不传 close 不关闭且不提示忽略", func(t *testing.T) {
		h := newShortTestHarness(t)
		c := h.dialUnix(protocol.ClientKindTool)
		lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
		project := createProjectRPC(t, c, "用户默认不关闭项目", nil, lead.ID)
		thread := createProjectThread(t, c, lead.ID, "用户会话", &project.ID, nil)
		task := startThreadTask(t, h, c, thread.ID, "用户发的任务")
		r := mcpCallInThread(t, h, c, lead.ID, thread.ID, "reply", map[string]any{
			"task_id": task.ID, "text": "已经完成",
		})
		if r.Error != nil || r.Text == nil {
			t.Fatalf("reply 应照常成功: %+v", r)
		}
		if strings.Contains(*r.Text, "已忽略 close") || strings.Contains(*r.Text, "已关闭本会话") {
			t.Fatalf("用户任务默认 reply 不应出现关闭提示: %q", *r.Text)
		}
		if got := loadThread(t, h, thread.ID); !got.IsOpen() {
			t.Fatalf("用户任务绝不能被默认关闭: %+v", got)
		}
	})
}

// TestDispatchReplyDefaultCloseSkipsNonProjectDispatch 非项目后台派单会话不传 close 时保持开放，留待空闲回收关闭。
func TestDispatchReplyDefaultCloseSkipsNonProjectDispatch(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "后台派单成员")
	leadTask := startThreadTask(t, h, c, lead.ID, "私聊开工")
	send := mcpCallInThread(t, h, c, lead.ID, lead.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "非项目派单", "task_id": leadTask.ID,
	})
	if send.Error != nil {
		t.Fatalf("非项目派单失败: %+v", send)
	}
	taskID, threadID := parseBotSendReply(t, send)
	waitUntil(t, 2*time.Second, "非项目派单会话收到消息", func() bool {
		return len(threadMessages(h, h.runner, threadID)) >= 1
	})
	r := mcpCallInThread(t, h, c, member.ID, threadID, "reply", map[string]any{
		"task_id": taskID, "text": "私聊完成",
	})
	if r.Error != nil || r.Text == nil {
		t.Fatalf("reply 应照常成功: %+v", r)
	}
	if strings.Contains(*r.Text, "已忽略 close") || strings.Contains(*r.Text, "已关闭本会话") {
		t.Fatalf("非项目派单会话默认 reply 不应出现关闭提示: %q", *r.Text)
	}
	if got := loadThread(t, h, threadID); !got.IsOpen() {
		t.Fatalf("非项目派单会话不应被默认关闭: %+v", got)
	}
}
