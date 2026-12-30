package engine

import (
	"context"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Bot 向运行中的派单补发追问时，追问只能写入一次（重复会导致客户端按 ID 建字典时崩溃）。
func TestBotDispatchFollowUpToRunningTaskAppendsOnce(t *testing.T) {
	e, fault, _, _ := newStageAEnv(t)
	lead := stageACreateLead(t, e)
	target, err := e.createBotRecord("Worker", nil, protocol.BuiltinAgents()[0].ID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	lead.DisabledToolGroups = []string{}
	target.DisabledToolGroups = []string{}
	e.updateBot(lead)
	e.updateBot(target)
	caller := installCallerOnThread(t, e, lead.ID, lead.ID)
	fromThread := caller.ThreadID
	existing := protocol.DispatchTask{
		ID: "task-running-bot", BotID: target.ID, BotName: target.Name, Prompt: "原派单",
		ThreadID: target.ID, FromBotID: &caller.Bot.ID, FromThreadID: &fromThread,
		CreatedAt: protocol.NewTimestamp(time.Now().UTC()), Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	stageAUpsertTask(t, e, existing)
	backend := &engineMCPBackend{eng: e}
	if _, err := backend.SendBotMessage(context.Background(), caller, target.Name, "补充约束", "", target.ID); err != nil {
		t.Fatalf("向运行中任务补发追问应成功: %v", err)
	}
	got, _ := stageATaskByID(t, fault.SQLStore, existing.ID)
	if len(got.FollowUps) != 1 {
		t.Fatalf("追问应只写入一次，实际 %d 条: %+v", len(got.FollowUps), got.FollowUps)
	}
}
