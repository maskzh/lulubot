package engine

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

func memTestTask(id string, bot protocol.Bot, threadID string, created time.Time, status, prompt, reply string) protocol.DispatchTask {
	promptCopy := prompt
	tk := protocol.DispatchTask{
		ID:            id,
		BotID:         bot.ID,
		BotName:       bot.Name,
		Prompt:        prompt,
		DisplayPrompt: &promptCopy,
		ThreadID:      threadID,
		CreatedAt:     protocol.NewTimestamp(created),
		Status:        status,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if reply != "" {
		completedAt := created.Add(time.Second)
		ts := protocol.NewTimestamp(completedAt)
		tk.CompletedAt = &ts
		tk.Reply = &protocol.TaskReply{Text: reply, CreatedAt: ts}
	}
	return tk
}

func newClosedThreadMemoryEngine(t *testing.T) (*Engine, *store.SQLStore, protocol.Bot, string) {
	t.Helper()
	root := t.TempDir()
	withDefaultProjectRoot(t, filepath.Join(root, "LuluBot"))
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	created, err := e.createProject(createProjectParams{Name: "记忆治理项目", LeadBotID: &lead.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	return e, st, lead, created.Project.ID
}

func upsertMemTestTask(t *testing.T, e *Engine, tk protocol.DispatchTask) {
	t.Helper()
	if err := e.doSyncErr(func() error { return e.upsertTaskLocked(tk) }); err != nil {
		t.Fatalf("写入任务 %s 失败: %v", tk.ID, err)
	}
}

func parseTaskEventsSince(t *testing.T, eng *Engine, cursor protocol.EventCursor) (deltas []protocol.TaskDelta, fulls [][]protocol.DispatchTask) {
	t.Helper()
	var events [][]byte
	eng.doSync(func() {
		var ok bool
		events, ok = eng.eventLog.EventsAfter(cursor)
		if !ok {
			t.Fatal("无法读取事件日志")
		}
	})
	for _, raw := range events {
		var env struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
		}
		if json.Unmarshal(raw, &env) != nil {
			continue
		}
		switch env.Event {
		case protocol.EventTasksChanged:
			var delta protocol.TaskDelta
			if err := json.Unmarshal(env.Data, &delta); err != nil {
				t.Fatalf("解析 tasksChanged 失败: %v", err)
			}
			deltas = append(deltas, delta)
		case protocol.EventTasks:
			var data protocol.TasksEventData
			if err := json.Unmarshal(env.Data, &data); err != nil {
				t.Fatalf("解析 tasks 失败: %v", err)
			}
			fulls = append(fulls, data.Tasks)
		}
	}
	return deltas, fulls
}

func hotMemoryTaskIDs(eng *Engine) map[string]bool {
	ids := make(map[string]bool)
	eng.doSync(func() {
		for _, tk := range eng.tasks {
			ids[tk.ID] = true
		}
	})
	return ids
}

func TestClosedThreadTasksExcludedFromStartupHotMemoryAndSnapshot(t *testing.T) {
	root := t.TempDir()
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	now := time.Now().UTC()
	bot := protocol.Bot{
		ID: "bot-mem-seed", Name: "SeedBot", AgentID: "codex",
		WorkspacePath: filepath.Join(root, "bots", "bot-mem-seed"),
		CreatedAt:     protocol.NewTimestamp(now),
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	openThread := protocol.Thread{
		ID: "thread-seed-open", BotID: bot.ID, Title: "开放会话", Kind: protocol.ThreadKindUser,
		Status: protocol.ThreadStatusOpen, RunDir: filepath.Join(root, "threads", "thread-seed-open"),
		LaunchMode: protocol.ThreadLaunchModeHosted, Session: protocol.ThreadSession{State: protocol.ThreadSessionNone},
		CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now),
	}
	closedThread := openThread
	closedThread.ID = "thread-seed-closed"
	closedThread.Title = "已关闭会话"
	closedThread.Status = protocol.ThreadStatusClosed
	closedThread.RunDir = filepath.Join(root, "threads", "thread-seed-closed")
	for _, th := range []protocol.Thread{openThread, closedThread} {
		if err := st.UpsertThread(th); err != nil {
			t.Fatalf("写入会话 %s 失败: %v", th.ID, err)
		}
	}
	openTask := memTestTask("task-seed-open", bot, openThread.ID, now, protocol.TaskStatusCompleted, "开放会话问题", "开放会话回复")
	closedTerminal := memTestTask("task-seed-closed-terminal", bot, closedThread.ID, now, protocol.TaskStatusCompleted, "已关闭终态问题", "已关闭终态回复")
	closedPending := memTestTask("task-seed-closed-pending", bot, closedThread.ID, now.Add(time.Second), protocol.TaskStatusQueued, "已关闭待处理问题", "")
	for _, tk := range []protocol.DispatchTask{openTask, closedTerminal, closedPending} {
		if err := st.UpsertTask(tk); err != nil {
			t.Fatalf("写入任务 %s 失败: %v", tk.ID, err)
		}
	}
	eng := New(st, Options{
		HomeDirectory:        root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: auditRunner{}, BundledHCPath: fakeHC, SessionName: "closed-mem-seed"}),
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)

	ids := hotMemoryTaskIDs(eng)
	if !ids[openTask.ID] {
		t.Fatalf("开放会话任务应驻留热内存: %v", ids)
	}
	if ids[closedTerminal.ID] {
		t.Fatalf("已关闭会话终态任务不得驻留热内存: %v", ids)
	}
	if !ids[closedPending.ID] {
		t.Fatalf("已关闭会话待处理任务应暂留热内存等待收口: %v", ids)
	}
	eng.doSync(func() {
		if _, ok := eng.taskSeqs[closedTerminal.ID]; ok {
			t.Fatalf("已关闭会话终态任务不得保留 taskSeqs")
		}
		if _, ok := eng.taskSeqs[openTask.ID]; !ok {
			t.Fatalf("开放会话任务应保留 taskSeqs")
		}
		snap := eng.buildSnapshotLocked()
		for _, tk := range snap.Tasks {
			if tk.ID == closedTerminal.ID || tk.ID == closedPending.ID {
				t.Fatalf("快照任务窗口不得包含已关闭会话任务: %s", tk.ID)
			}
		}
		foundOpen := false
		for _, tk := range snap.Tasks {
			if tk.ID == openTask.ID {
				foundOpen = true
			}
		}
		if !foundOpen {
			t.Fatalf("快照任务窗口应包含开放会话任务: %+v", snap.Tasks)
		}
	})
	// SQLite 的 archived 语义不变：关闭会话任务仍为未归档状态，可被历史/搜索读取
	if records, _, err := st.LoadTasksWithSeq(); err != nil || len(records) != 3 {
		t.Fatalf("SQLite 未归档任务应保持不变: len=%d err=%v", len(records), err)
	}
}

func TestCloseThreadEvictsHotMemoryAndBroadcastsRemovedIDs(t *testing.T) {
	e, st, lead, projectID := newClosedThreadMemoryEngine(t)
	thread, err := e.createThread(lead.ID, "待关闭会话", nil, &projectID)
	if err != nil {
		t.Fatalf("创建会话失败: %v", err)
	}
	base := time.Now().UTC().Add(-time.Minute)
	doneTask := memTestTask("task-close-done", lead, thread.ID, base, protocol.TaskStatusCompleted, "已完成问题", "已完成回复")
	pendingTask := memTestTask("task-close-pending", lead, thread.ID, base.Add(2*time.Second), protocol.TaskStatusQueued, "排队中问题", "")
	upsertMemTestTask(t, e, doneTask)
	upsertMemTestTask(t, e, pendingTask)
	// 另一开放会话任务不受影响
	otherThread, err := e.createThread(lead.ID, "保留会话", nil, &projectID)
	if err != nil {
		t.Fatalf("创建保留会话失败: %v", err)
	}
	otherTask := memTestTask("task-close-other", lead, otherThread.ID, base.Add(3*time.Second), protocol.TaskStatusCompleted, "保留问题", "保留回复")
	upsertMemTestTask(t, e, otherTask)

	var cursor protocol.EventCursor
	e.doSync(func() { cursor = e.eventLog.Cursor() })
	if _, err := e.closeThread(thread.ID); err != nil {
		t.Fatalf("关闭会话失败: %v", err)
	}
	ids := hotMemoryTaskIDs(e)
	if ids[doneTask.ID] || ids[pendingTask.ID] {
		t.Fatalf("关闭会话后其任务应全部移出热内存: %v", ids)
	}
	if !ids[otherTask.ID] {
		t.Fatalf("其他开放会话任务不得被误删: %v", ids)
	}
	e.doSync(func() {
		if _, ok := e.taskSeqs[doneTask.ID]; ok {
			t.Fatalf("关闭会话后 taskSeqs 不得残留")
		}
		if _, ok := e.taskSeqs[pendingTask.ID]; ok {
			t.Fatalf("关闭会话取消任务后 taskSeqs 不得残留")
		}
		for _, tk := range e.buildSnapshotLocked().Tasks {
			if tk.ID == doneTask.ID || tk.ID == pendingTask.ID {
				t.Fatalf("关闭会话后快照不得包含其任务: %s", tk.ID)
			}
		}
	})
	deltas, fulls := parseTaskEventsSince(t, e, cursor)
	removed := make(map[string]bool)
	for _, delta := range deltas {
		for _, id := range delta.RemovedIDs {
			removed[id] = true
		}
		for _, tk := range delta.Upserted {
			if tk.ID == doneTask.ID || tk.ID == pendingTask.ID {
				t.Fatalf("关闭会话任务不应以 Upserted 广播: %+v", tk)
			}
		}
	}
	if !removed[doneTask.ID] || !removed[pendingTask.ID] {
		t.Fatalf("关闭会话应广播 EventTasksChanged RemovedIDs 覆盖全部任务: removed=%v deltas=%+v fulls=%d", removed, deltas, len(fulls))
	}
	// SQLite 任务仍保持未归档，仅会话状态关闭
	if records, _, err := st.LoadTasksWithSeq(); err != nil {
		t.Fatalf("读取任务失败: %v", err)
	} else {
		seen := map[string]bool{}
		for _, rec := range records {
			seen[rec.Task.ID] = true
		}
		if !seen[doneTask.ID] || !seen[pendingTask.ID] {
			t.Fatalf("关闭会话不得修改 SQLite 任务归档语义: %+v", records)
		}
	}
}

func TestReopenThreadRestoresHotMemoryFromSQLiteAndBroadcastsUpserted(t *testing.T) {
	e, _, lead, projectID := newClosedThreadMemoryEngine(t)
	thread, err := e.createThread(lead.ID, "可重开会话", nil, &projectID)
	if err != nil {
		t.Fatalf("创建会话失败: %v", err)
	}
	base := time.Now().UTC().Add(-time.Minute)
	older := memTestTask("task-reopen-older", lead, thread.ID, base, protocol.TaskStatusCompleted, "较早问题", "较早回复")
	newer := memTestTask("task-reopen-newer", lead, thread.ID, base.Add(5*time.Second), protocol.TaskStatusCompleted, "较新问题", "较新回复")
	upsertMemTestTask(t, e, older)
	upsertMemTestTask(t, e, newer)
	if _, err := e.closeThread(thread.ID); err != nil {
		t.Fatalf("关闭会话失败: %v", err)
	}
	if ids := hotMemoryTaskIDs(e); ids[older.ID] || ids[newer.ID] {
		t.Fatalf("关闭后任务应不在热内存: %v", ids)
	}

	var cursor protocol.EventCursor
	e.doSync(func() { cursor = e.eventLog.Cursor() })
	if _, err := e.reopenThread(thread.ID); err != nil {
		t.Fatalf("重新打开会话失败: %v", err)
	}
	var memTasks []protocol.DispatchTask
	e.doSync(func() {
		for _, tk := range e.tasks {
			if tk.ConversationID() == thread.ID {
				memTasks = append(memTasks, tk)
			}
		}
		if _, ok := e.taskSeqs[older.ID]; !ok {
			t.Fatalf("重开后应恢复 taskSeqs[%s]", older.ID)
		}
		if _, ok := e.taskSeqs[newer.ID]; !ok {
			t.Fatalf("重开后应恢复 taskSeqs[%s]", newer.ID)
		}
		snap := e.buildSnapshotLocked()
		found := 0
		for _, tk := range snap.Tasks {
			if tk.ConversationID() == thread.ID {
				found++
			}
		}
		if found != 2 {
			t.Fatalf("重开后快照应恢复 2 条任务，实际 %d", found)
		}
	})
	if len(memTasks) != 2 || memTasks[0].ID != newer.ID || memTasks[1].ID != older.ID {
		t.Fatalf("重开后任务应按 (created_ms, seq) 新在前排序: %+v", memTasks)
	}
	deltas, fulls := parseTaskEventsSince(t, e, cursor)
	foundUpserted := false
	for _, delta := range deltas {
		if len(delta.Upserted) == 2 && delta.Upserted[0].ID == newer.ID && delta.Upserted[1].ID == older.ID {
			foundUpserted = true
		}
	}
	if !foundUpserted {
		t.Fatalf("重开会话应广播 EventTasksChanged Upserted 最近窗口: deltas=%+v fulls=%d", deltas, len(fulls))
	}
}

func TestClosedThreadMessagesRemainSearchableAndHistoryReadable(t *testing.T) {
	e, _, lead, projectID := newClosedThreadMemoryEngine(t)
	thread, err := e.createThread(lead.ID, "可搜索会话", nil, &projectID)
	if err != nil {
		t.Fatalf("创建会话失败: %v", err)
	}
	base := time.Now().UTC().Add(-time.Minute)
	task := memTestTask("task-search-closed", lead, thread.ID, base, protocol.TaskStatusCompleted, "关闭会话里的独特问题词", "关闭会话里的独特回复词")
	upsertMemTestTask(t, e, task)
	if _, err := e.closeThread(thread.ID); err != nil {
		t.Fatalf("关闭会话失败: %v", err)
	}
	if ids := hotMemoryTaskIDs(e); ids[task.ID] {
		t.Fatalf("关闭后任务应移出热内存: %v", ids)
	}
	page := e.store.LoadTaskHistory(thread.ID, nil, 20)
	if len(page.Tasks) != 1 || page.Tasks[0].ID != task.ID {
		t.Fatalf("关闭会话历史仍应可读: %+v", page)
	}
	reply := e.handleSearchMessages(protocol.SearchMessagesParams{Query: "关闭会话里的独特回复词", ThreadID: thread.ID})
	if reply.Kind != protocol.ReplyKindSearchMessages || reply.SearchMessages == nil {
		t.Fatalf("按会话搜索应成功: %+v", reply)
	}
	if len(reply.SearchMessages.Conversations) != 1 || reply.SearchMessages.TotalHits != 1 {
		t.Fatalf("关闭会话消息仍应可被搜索命中: %+v", reply.SearchMessages)
	}
	if !strings.Contains(reply.SearchMessages.Conversations[0].Hits[0].Text, "独特回复词") {
		t.Fatalf("搜索命中内容不符: %+v", reply.SearchMessages.Conversations[0].Hits)
	}
}
