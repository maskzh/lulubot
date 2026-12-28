package engine

import (
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func projectSystemEntriesForTask(t *testing.T, eng *Engine, boardKey, taskID string) []store.BoardEntry {
	t.Helper()
	entries, err := eng.store.LoadBoardEntries(boardKey)
	if err != nil {
		t.Fatalf("读取项目看板事件失败: %v", err)
	}
	out := make([]store.BoardEntry, 0)
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && entry.TaskID == taskID {
			out = append(out, entry)
		}
	}
	return out
}

func projectBoardDeliveries(t *testing.T, eng *Engine, boardKey, targetThreadID string) []store.BoardDelivery {
	t.Helper()
	var rows []store.BoardDelivery
	if _, err := eng.store.CommitTasks(func(tx store.TaskTx) error {
		var err error
		rows, err = tx.ListBoardDeliveries(boardKey, targetThreadID, nil)
		return err
	}); err != nil {
		t.Fatalf("读取看板投递台账失败: %v", err)
	}
	return rows
}

func wakeTasksForParent(eng *Engine, parentTaskID string) []protocol.DispatchTask {
	var out []protocol.DispatchTask
	for _, tk := range eng.store.LoadTasks() {
		if tk.ParentTaskID != nil && *tk.ParentTaskID == parentTaskID && tk.SenderBotID != nil && strings.TrimSpace(*tk.SenderBotID) != "" {
			out = append(out, tk)
		}
	}
	return out
}

func TestProjectFailureRetryWritesNewEntryAndWakePerTurn(t *testing.T) {
	eng, _, lead, member, project, leadThread, _, memberThread := b2SetupProject(t)
	// 占住上下游会话，避免重试排队后立即投递干扰断言
	stageAUpsertTask(t, eng, stageANewRunningTask("lead-busy-retry", lead, leadThread.ID, time.Now().UTC()))
	stageAUpsertTask(t, eng, stageANewRunningTask("member-busy-retry", member, memberThread.ID, time.Now().UTC()))
	task := b2ProjectTask("task-fail-retry", lead, member, leadThread, memberThread, time.Now().UTC())
	task.TurnID = "turn-first"
	stageAUpsertTask(t, eng, task)

	eng.doSync(func() { eng.failTaskLocked(task.ID, "首轮失败") })
	firstEntries := projectSystemEntriesForTask(t, eng, project.ID, task.ID)
	if len(firstEntries) != 1 {
		t.Fatalf("首轮失败应写入 1 条系统条目，实际 %d: %+v", len(firstEntries), firstEntries)
	}
	if rows := projectBoardDeliveries(t, eng, project.ID, leadThread.ID); len(rows) != 1 {
		t.Fatalf("首轮失败应写入 1 条看板投递台账，实际 %d: %+v", len(rows), rows)
	}
	if wakes := wakeTasksForParent(eng, task.ID); len(wakes) != 1 {
		t.Fatalf("首轮失败应唤醒上游 1 次，实际 %d", len(wakes))
	}

	eng.retryTask(task)
	retried, ok := stageATaskByID(t, eng.store, task.ID)
	if !ok || retried.Status != protocol.TaskStatusQueued || retried.TurnID == "turn-first" || retried.TurnID == "" {
		t.Fatalf("重试应复用同 taskID 并生成新 TurnID: %+v", retried)
	}
	retried.Status = protocol.TaskStatusRunning
	stageAUpsertTask(t, eng, retried)
	eng.doSync(func() { eng.failTaskLocked(task.ID, "二轮失败") })

	entries := projectSystemEntriesForTask(t, eng, project.ID, task.ID)
	if len(entries) != 2 {
		t.Fatalf("二轮失败不得被去重，应写入第 2 条系统条目，实际 %d: %+v", len(entries), entries)
	}
	if !strings.Contains(entries[0].DedupKey, "turn-first") || !strings.Contains(entries[1].DedupKey, retried.TurnID) {
		t.Fatalf("失败条目 DedupKey 应包含 TurnID: %q / %q", entries[0].DedupKey, entries[1].DedupKey)
	}
	if rows := projectBoardDeliveries(t, eng, project.ID, leadThread.ID); len(rows) != 2 {
		t.Fatalf("二轮失败应新增看板投递台账，实际 %d: %+v", len(rows), rows)
	}
	if wakes := wakeTasksForParent(eng, task.ID); len(wakes) != 2 {
		t.Fatalf("二轮失败应再次唤醒上游，实际 %d", len(wakes))
	}
	if got := failureDedupTurn(protocol.DispatchTask{}); got != boardFailureTurnFallback {
		t.Fatalf("空 TurnID 应回退到兜底标记，实际 %q", got)
	}
}

func TestProjectUserTaskFailureWithoutUpstreamWritesNoSystemEntry(t *testing.T) {
	eng, _, _, member, project, _, _, memberThread := b2SetupProject(t)
	dp := "用户任务"
	now := time.Now().UTC()
	task := protocol.DispatchTask{
		ID: "task-user-fail", BotID: member.ID, BotName: member.Name, Prompt: dp, DisplayPrompt: &dp,
		ThreadID: memberThread.ID, TurnID: "turn-user", CreatedAt: protocol.NewTimestamp(now),
		Status: protocol.TaskStatusRunning, FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	stageAUpsertTask(t, eng, task)
	eng.doSync(func() { eng.failTaskLocked(task.ID, "用户任务失败") })
	if entries := projectSystemEntriesForTask(t, eng, project.ID, task.ID); len(entries) != 0 {
		t.Fatalf("无上游的项目用户任务失败不应写孤立 system 条目: %+v", entries)
	}
	if rows := projectBoardDeliveries(t, eng, project.ID, memberThread.ID); len(rows) != 0 {
		t.Fatalf("无上游失败不应产生看板投递: %+v", rows)
	}
	if wakes := wakeTasksForParent(eng, task.ID); len(wakes) != 0 {
		t.Fatalf("无上游失败不应唤醒任务: %+v", wakes)
	}
}
