package engine

import (
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func newSilentWakeSettleHarness(t *testing.T, anchorReplied bool) (*Engine, protocol.DispatchTask, protocol.Bot) {
	t.Helper()
	eng, _ := newB1Engine(t, &b1Runner{}, nil)
	lead, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	worker, err := eng.createBotRecord("WorkerA", nil, lead.AgentID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	eng.doSync(func() { eng.reloadLocked(true) })
	b1InstallRunningThread(t, eng, lead)
	now := time.Now().UTC()
	anchorID := "silent-anchor"
	anchor := protocol.DispatchTask{
		ID: anchorID, BotID: lead.ID, BotName: lead.Name, Prompt: "用户任务", DisplayPrompt: c1StrPtr("用户任务"),
		ThreadID: lead.ID, TurnID: "turn-anchor", CreatedAt: protocol.NewTimestamp(now),
		Status: protocol.TaskStatusCompleted, FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if anchorReplied {
		anchor.Reply = &protocol.TaskReply{Text: "已完成", CreatedAt: protocol.NewTimestamp(now)}
	}
	senderID := worker.ID
	wake := protocol.DispatchTask{
		ID: "silent-wake", BotID: lead.ID, BotName: lead.Name, Prompt: "唤醒", DisplayPrompt: c1StrPtr("唤醒"),
		ThreadID: lead.ID, TurnID: "turn-wake", SenderBotID: &senderID,
		ParentTaskID: &anchorID, RootTaskID: &anchorID, AwaitTurnAfter: intPtr(0),
		CreatedAt: protocol.NewTimestamp(now.Add(time.Second)), Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	stageAUpsertTask(t, eng, anchor)
	stageAUpsertTask(t, eng, wake)
	status := protocol.BotRuntimeStatus{State: protocol.BotStateIdle, Turn: intPtr(2)}
	eng.doSync(func() { eng.settlePendingTasksLocked(lead.ID, status) })
	return eng, wake, worker
}

func silentWakeReminderCount(t *testing.T, eng *Engine, threadID, taskID string) int {
	t.Helper()
	rows, err := b1DeliveriesForThread(eng.store, threadID)
	if err != nil {
		t.Fatalf("读取投递行失败: %v", err)
	}
	count := 0
	for _, row := range rows {
		if row.Kind == deliveryKindReminder && row.TaskID == taskID {
			count++
		}
	}
	return count
}

func TestWakeTaskSilentlyCompletesWhenAnchorReplied(t *testing.T) {
	t.Run("锚点已回复时唤醒未 reply 静默结单且无 reminder", func(t *testing.T) {
		eng, wake, _ := newSilentWakeSettleHarness(t, true)
		got, ok := stageATaskByID(t, eng.store, wake.ID)
		if !ok || got.Status != protocol.TaskStatusCompleted {
			t.Fatalf("锚点已回复的唤醒任务未 reply 应静默 completed: %+v", got)
		}
		if got.ReplyReminded {
			t.Fatalf("静默结单不应置 ReplyReminded: %+v", got)
		}
		if n := silentWakeReminderCount(t, eng, wake.ThreadID, wake.ID); n != 0 {
			t.Fatalf("静默结单不应触发 reminder，实际 %d 条", n)
		}
	})

	t.Run("锚点静默结束时唤醒未 reply 仍触发 reminder", func(t *testing.T) {
		eng, wake, _ := newSilentWakeSettleHarness(t, false)
		b1Wait(t, "唤醒任务触发 reminder", func() bool {
			return silentWakeReminderCount(t, eng, wake.ThreadID, wake.ID) > 0
		})
		got, ok := stageATaskByID(t, eng.store, wake.ID)
		if !ok || got.Status != protocol.TaskStatusRunning || !got.ReplyReminded {
			t.Fatalf("锚点未回复的唤醒任务未 reply 应保持运行并置 ReplyReminded: %+v", got)
		}
	})
}
