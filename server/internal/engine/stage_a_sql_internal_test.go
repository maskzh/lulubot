package engine

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

// stageAFaultRule 故障注入规则：先跳过 skip 次调用，再将后续 remaining 次调用（<0 表示无限）置为失败。
type stageAFaultRule struct {
	skip      int
	remaining int
}

// stageAFaultStore 包装 SQLStore 以在引擎入口测试中注入指定存储操作失败。
type stageAFaultStore struct {
	*store.SQLStore
	mu    sync.Mutex
	fails map[string]*stageAFaultRule
}

func newStageAFaultStore(st *store.SQLStore) *stageAFaultStore {
	f := &stageAFaultStore{SQLStore: st, fails: make(map[string]*stageAFaultRule)}
	st.SetTxOpHook(func(op string) error { return f.check(op) })
	return f
}

func (f *stageAFaultStore) setFail(op string, remaining int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.fails[op] = &stageAFaultRule{remaining: remaining}
}

func (f *stageAFaultStore) setFailAfterSkip(op string, skip, remaining int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.fails[op] = &stageAFaultRule{skip: skip, remaining: remaining}
}

func (f *stageAFaultStore) clearFail(op string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	delete(f.fails, op)
}

func (f *stageAFaultStore) check(op string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	rule, ok := f.fails[op]
	if !ok {
		return nil
	}
	if rule.skip > 0 {
		rule.skip--
		return nil
	}
	if rule.remaining == 0 {
		return nil
	}
	if rule.remaining > 0 {
		rule.remaining--
	}
	return fmt.Errorf("injected store failure: %s", op)
}

func (f *stageAFaultStore) CommitTasks(fn func(store.TaskTx) error) (store.TaskCommitResult, error) {
	if err := f.check("commit_tasks"); err != nil {
		return store.TaskCommitResult{}, err
	}
	return f.SQLStore.CommitTasks(fn)
}

func (f *stageAFaultStore) UpsertThread(thread protocol.Thread) error {
	if err := f.check("upsert_thread"); err != nil {
		return err
	}
	return f.SQLStore.UpsertThread(thread)
}

func (f *stageAFaultStore) UpsertProject(project protocol.Project) error {
	if err := f.check("upsert_project"); err != nil {
		return err
	}
	return f.SQLStore.UpsertProject(project)
}

func (f *stageAFaultStore) UpsertSurface(surface protocol.BotSurface) error {
	if err := f.check("upsert_surface"); err != nil {
		return err
	}
	return f.SQLStore.UpsertSurface(surface)
}

func (f *stageAFaultStore) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error) {
	if err := f.check("dismiss_surfaces"); err != nil {
		return false, err
	}
	return f.SQLStore.DismissActiveBlockingSurfaces(predicate)
}

func (f *stageAFaultStore) AppendBoardEntry(rootTaskID string, entry store.BoardEntry) (store.BoardEntry, bool, error) {
	if err := f.check("append_board"); err != nil {
		return store.BoardEntry{}, false, err
	}
	return f.SQLStore.AppendBoardEntry(rootTaskID, entry)
}

func (f *stageAFaultStore) AppendSubagentBoardReport(rootTaskID string, entry store.BoardEntry, mutate func(*store.BoardState) bool) (bool, bool, error) {
	if err := f.check("append_subagent"); err != nil {
		return false, false, err
	}
	return f.SQLStore.AppendSubagentBoardReport(rootTaskID, entry, mutate)
}

func (f *stageAFaultStore) UpdateBoardState(rootTaskID string, mutate func(*store.BoardState) bool) (store.BoardState, bool, error) {
	if err := f.check("update_board_state"); err != nil {
		return store.BoardState{}, false, err
	}
	return f.SQLStore.UpdateBoardState(rootTaskID, mutate)
}

func (f *stageAFaultStore) UpsertBoardState(rootTaskID string, mutate func(*store.BoardState) bool) (store.BoardState, bool, error) {
	if err := f.check("upsert_board_state"); err != nil {
		return store.BoardState{}, false, err
	}
	return f.SQLStore.UpsertBoardState(rootTaskID, mutate)
}

func (f *stageAFaultStore) MarkBoardRead(rootTaskID, threadID string, seq int) error {
	if err := f.check("mark_board_read"); err != nil {
		return err
	}
	return f.SQLStore.MarkBoardRead(rootTaskID, threadID, seq)
}

func (f *stageAFaultStore) UpsertBot(bot protocol.Bot) error {
	if err := f.check("upsert_bot"); err != nil {
		return err
	}
	return f.SQLStore.UpsertBot(bot)
}

func (f *stageAFaultStore) SetLead(botID string) error {
	if err := f.check("set_lead"); err != nil {
		return err
	}
	return f.SQLStore.SetLead(botID)
}

func (f *stageAFaultStore) UpsertSchedule(item protocol.BotSchedule) error {
	if err := f.check("upsert_schedule"); err != nil {
		return err
	}
	return f.SQLStore.UpsertSchedule(item)
}

func (f *stageAFaultStore) DeleteSchedule(id string) (bool, error) {
	if err := f.check("delete_schedule"); err != nil {
		return false, err
	}
	return f.SQLStore.DeleteSchedule(id)
}

func (f *stageAFaultStore) SaveReadCursors(cursors map[string]time.Time) error {
	if err := f.check("save_read_cursors"); err != nil {
		return err
	}
	return f.SQLStore.SaveReadCursors(cursors)
}

func (f *stageAFaultStore) DeleteBotWithResult(id string) (store.DeletedBot, error) {
	if err := f.check("delete_bot"); err != nil {
		return store.DeletedBot{}, err
	}
	return f.SQLStore.DeleteBotWithResult(id)
}

func (f *stageAFaultStore) PublishBoard(boardKey string) error {
	if err := f.check("publish_board"); err != nil {
		return err
	}
	return f.SQLStore.PublishBoard(boardKey)
}

// stageAEngineRunner 记录发送给模拟终端的消息，供提醒与投递断言。
type stageAEngineRunner struct {
	mu   sync.Mutex
	sent []string
}

func (r *stageAEngineRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	switch spec.Args[0] {
	case "ls":
		return `{"terminals":[]}`, nil
	case "get":
		return `{"name":"term","state":"live","status":{"state":"idle"},"turn":1}`, nil
	case "send":
		msg := spec.Args[len(spec.Args)-1]
		r.mu.Lock()
		r.sent = append(r.sent, msg)
		r.mu.Unlock()
		return `{"turn":2,"status":"idle"}`, nil
	case "read":
		return "ready", nil
	}
	return "", nil
}

func (r *stageAEngineRunner) StartStream(context.Context, rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func (r *stageAEngineRunner) sentCount() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.sent)
}

func (r *stageAEngineRunner) lastSent() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.sent) == 0 {
		return ""
	}
	return r.sent[len(r.sent)-1]
}

func openStageAStore(t *testing.T, root string) *store.SQLStore {
	t.Helper()
	st, err := store.Open(root)
	if err != nil {
		t.Fatalf("打开 SQLStore 失败: %v", err)
	}
	return st
}

func newStageAEnv(t *testing.T) (*Engine, *stageAFaultStore, *stageAEngineRunner, string) {
	t.Helper()
	root := t.TempDir()
	st := openStageAStore(t, root)
	return startStageAEngine(t, root, st, newStageAEngineRunner())
}

func newStageAEngineRunner() *stageAEngineRunner { return &stageAEngineRunner{} }

func startStageAEngine(t *testing.T, root string, raw *store.SQLStore, runner *stageAEngineRunner) (*Engine, *stageAFaultStore, *stageAEngineRunner, string) {
	t.Helper()
	fault := newStageAFaultStore(raw)
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "stage-a-sql-test"})
	eng := New(fault, Options{
		HomeDirectory:        root,
		Runtime:              herdr,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	return eng, fault, runner, root
}

func stageACreateLead(t *testing.T, e *Engine) protocol.Bot {
	t.Helper()
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("createLead 失败: %v", err)
	}
	return lead
}

func stageAUpsertTask(t *testing.T, e *Engine, task protocol.DispatchTask) {
	t.Helper()
	var writeErr error
	if !e.doSync(func() { writeErr = e.upsertTaskLocked(task) }) {
		t.Fatal("引擎已停止")
	}
	if writeErr != nil {
		t.Fatalf("写入任务 %s 失败: %v", task.ID, writeErr)
	}
}

func stageATaskByID(t *testing.T, st interface {
	LoadTasks() []protocol.DispatchTask
}, id string) (protocol.DispatchTask, bool) {
	t.Helper()
	for _, tk := range st.LoadTasks() {
		if tk.ID == id {
			return tk, true
		}
	}
	return protocol.DispatchTask{}, false
}

func stageAMemoryTask(e *Engine, id string) (protocol.DispatchTask, bool) {
	var found protocol.DispatchTask
	ok := false
	e.doSync(func() {
		for _, tk := range e.tasks {
			if tk.ID == id {
				found = tk
				ok = true
				return
			}
		}
	})
	return found, ok
}

func stageANewRunningTask(id string, bot protocol.Bot, threadID string, now time.Time) protocol.DispatchTask {
	dp := "原始需求"
	return protocol.DispatchTask{
		ID: id, BotID: bot.ID, BotName: bot.Name, Prompt: dp, DisplayPrompt: &dp,
		ThreadID: threadID, CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
}

func TestStageAEngineStoreErrorsPropagateAtomically(t *testing.T) {
	t.Run("reply", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		caller := installCallerOnThread(t, e, lead.ID, lead.ID)
		task := stageANewRunningTask("task-reply", lead, lead.ID, time.Now().UTC())
		stageAUpsertTask(t, e, task)
		fault.setFail("commit_tasks", 1)
		backend := &engineMCPBackend{eng: e}
		if _, err := backend.Reply(context.Background(), caller, task.ID, "结论", "", closePtr(false)); err == nil {
			t.Fatal("reply 写盘失败必须返回错误")
		}
		if got, ok := stageATaskByID(t, fault.SQLStore, task.ID); !ok || got.Reply != nil {
			t.Fatalf("reply 写盘失败不得留下部分回复: %+v", got)
		}
		if mem, ok := stageAMemoryTask(e, task.ID); !ok || mem.Reply != nil {
			t.Fatalf("reply 写盘失败不得更新内存镜像: %+v", mem)
		}
		if _, err := backend.Reply(context.Background(), caller, task.ID, "结论", "", closePtr(false)); err != nil {
			t.Fatalf("恢复后 reply 应成功: %v", err)
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, task.ID); got.Reply == nil || got.Reply.Text != "结论" {
			t.Fatalf("恢复后回复未持久化: %+v", got)
		}
	})

	t.Run("proactive post", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		caller := installCallerOnThread(t, e, lead.ID, lead.ID)
		fault.setFail("commit_tasks", 1)
		backend := &engineMCPBackend{eng: e}
		if _, err := backend.Post(context.Background(), caller, "", "主动推送", "早报"); err == nil {
			t.Fatal("主动 post 写盘失败必须返回错误")
		}
		if tasks := fault.SQLStore.LoadTasks(); len(tasks) != 0 {
			t.Fatalf("主动 post 失败不得留下任务: %+v", tasks)
		}
		if _, err := backend.Post(context.Background(), caller, "", "主动推送", "早报"); err != nil {
			t.Fatalf("恢复后主动 post 应成功: %v", err)
		}
		tasks := fault.SQLStore.LoadTasks()
		if len(tasks) != 1 || tasks[0].Reply == nil || tasks[0].Reply.Text != "主动推送" {
			t.Fatalf("恢复后主动 post 未持久化: %+v", tasks)
		}
	})

	t.Run("post task error", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		caller := installCallerOnThread(t, e, lead.ID, lead.ID)
		task := stageANewRunningTask("task-post", lead, lead.ID, time.Now().UTC())
		stageAUpsertTask(t, e, task)
		fault.setFail("commit_tasks", 1)
		backend := &engineMCPBackend{eng: e}
		if _, err := backend.Post(context.Background(), caller, task.ID, "过程消息", ""); err == nil {
			t.Fatal("带 task_id 的 post 写盘失败必须返回错误")
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, task.ID); len(got.PostReplies) != 0 {
			t.Fatalf("post 写盘失败不得追加过程消息: %+v", got)
		}
	})

	t.Run("cancel mcp and rpc helper", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		caller := installCallerOnThread(t, e, lead.ID, lead.ID)
		fromThread := caller.ThreadID
		task := stageANewRunningTask("task-cancel", lead, lead.ID, time.Now().UTC())
		task.Status = protocol.TaskStatusQueued
		task.FromBotID = &caller.Bot.ID
		task.FromThreadID = &fromThread
		stageAUpsertTask(t, e, task)
		fault.setFail("commit_tasks", 1)
		backend := &engineMCPBackend{eng: e}
		if _, err := backend.CancelBotMessage(context.Background(), caller, task.ID, "取消"); err == nil {
			t.Fatal("取消失败时 MCP 必须返回错误，绝不回成功")
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, task.ID); got.Status != protocol.TaskStatusQueued {
			t.Fatalf("取消写盘失败不得改变任务状态: %+v", got)
		}
		fault.setFail("commit_tasks", 1)
		if err := e.cancelTask(task); err == nil {
			t.Fatal("RPC 取消路径写盘失败必须返回错误")
		}
		if _, err := backend.CancelBotMessage(context.Background(), caller, task.ID, "取消"); err != nil {
			t.Fatalf("恢复后取消应成功: %v", err)
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, task.ID); got.Status != protocol.TaskStatusCancelled {
			t.Fatalf("恢复后任务应取消: %+v", got)
		}
	})

	t.Run("close thread", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		th, err := e.createThread(lead.ID, "待关闭话题", nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		fault.setFail("upsert_thread", 1)
		if _, err := e.closeThread(th.ID); err == nil {
			t.Fatal("closeThread 写盘失败必须返回错误")
		}
		if got := loadThreadByID(t, fault.SQLStore, th.ID); !got.IsOpen() {
			t.Fatalf("closeThread 写盘失败不得关闭话题: %+v", got)
		}
		if _, err := e.closeThread(th.ID); err != nil {
			t.Fatalf("恢复后 closeThread 应成功: %v", err)
		}
		if got := loadThreadByID(t, fault.SQLStore, th.ID); got.IsOpen() {
			t.Fatalf("恢复后话题应关闭: %+v", got)
		}
	})

	t.Run("user queue merge", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		running := stageANewRunningTask("task-merge-user", lead, lead.ID, time.Now().UTC())
		stageAUpsertTask(t, e, running)
		fault.setFail("commit_tasks", 1)
		err := e.dispatchUserMessage(lead.ID, lead, "追问内容", "追问内容", nil, nil, false)
		if err == nil {
			t.Fatal("队列合并写盘失败必须返回错误")
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, running.ID); len(got.FollowUps) != 0 {
			t.Fatalf("队列合并失败不得写入追问: %+v", got)
		}
		if tasks := fault.SQLStore.LoadTasks(); len(tasks) != 1 {
			t.Fatalf("队列合并失败不得新建任务: %+v", tasks)
		}
		if err := e.dispatchUserMessage(lead.ID, lead, "追问内容", "追问内容", nil, nil, false); err != nil {
			t.Fatalf("恢复后队列合并应成功: %v", err)
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, running.ID); len(got.FollowUps) != 1 {
			t.Fatalf("恢复后追问未合并: %+v", got)
		}
	})

	t.Run("bot dispatch merge", func(t *testing.T) {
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
			ID: "task-merge-bot", BotID: target.ID, BotName: target.Name, Prompt: "原派单",
			ThreadID: target.ID, FromBotID: &caller.Bot.ID, FromThreadID: &fromThread,
			CreatedAt: protocol.NewTimestamp(time.Now().UTC()), Status: protocol.TaskStatusQueued,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		stageAUpsertTask(t, e, existing)
		fault.setFail("commit_tasks", 1)
		backend := &engineMCPBackend{eng: e}
		if _, err := backend.SendBotMessage(context.Background(), caller, target.Name, "追加派单", "", target.ID); err == nil {
			t.Fatal("Bot 派单合并写盘失败必须返回错误")
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, existing.ID); got.Prompt != "原派单" {
			t.Fatalf("Bot 派单合并失败不得修改原任务: %+v", got)
		}
		if _, err := backend.SendBotMessage(context.Background(), caller, target.Name, "追加派单", "", target.ID); err != nil {
			t.Fatalf("恢复后 Bot 派单合并应成功: %v", err)
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, existing.ID); !strings.Contains(got.Prompt, "追加派单") || got.Prompt == "原派单" {
			t.Fatalf("恢复后 Bot 派单合并未生效: %+v", got)
		}
	})

	t.Run("reminder", func(t *testing.T) {
		e, fault, runner, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		task := stageANewRunningTask("task-remind", lead, lead.ID, time.Now().UTC())
		stageAUpsertTask(t, e, task)
		fault.setFail("commit_tasks", 1)
		done := make(chan bool, 1)
		if e.doSync(func() {
			e.remindReplyLocked(task, lead)
			done <- true
		}) {
			<-done
		}
		if got, _ := stageATaskByID(t, fault.SQLStore, task.ID); got.ReplyReminded {
			t.Fatalf("提醒写盘失败不得置 ReplyReminded: %+v", got)
		}
		if runner.sentCount() != 0 {
			t.Fatalf("提醒写盘失败不得投递提醒消息: %d", runner.sentCount())
		}
	})

	t.Run("circuit break and subscriber work", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		lead := stageACreateLead(t, e)
		created, err := e.createProject(createProjectParams{Name: "熔断项目", LeadBotID: &lead.ID})
		if err != nil {
			t.Fatal(err)
		}
		projectID := created.Project.ID
		fault.setFail("append_board", 1)
		if err := e.triggerBoardCircuitBreakLocked(projectID, lead.ID, "parent", "turn-break", e.maxBoardRelayDepth+1, "深度超限"); err == nil {
			t.Fatal("熔断写盘失败必须返回错误")
		}
		if entries, err := fault.SQLStore.LoadBoardEntries(projectID); err != nil || len(entries) != 0 {
			t.Fatalf("熔断写盘失败不得写入系统条目: entries=%+v err=%v", entries, err)
		}
		fault.setFail("append_board", 1)
		if err := e.guardProjectDispatchLocked(created.Project, "turn-guard", lead.ID, "parent", e.maxBoardRelayDepth+1, "Worker"); err == nil || !strings.Contains(err.Error(), "熔断") {
			t.Fatalf("熔断失败时派单入口必须透传写盘错误: %v", err)
		}
		if err := e.triggerBoardCircuitBreakLocked(projectID, lead.ID, "parent", "turn-break", e.maxBoardRelayDepth+1, "深度超限"); err != nil {
			t.Fatalf("恢复后熔断应成功: %v", err)
		}
		entries, err := fault.SQLStore.LoadBoardEntries(projectID)
		if err != nil || len(entries) == 0 || entries[0].Kind != store.BoardEntryKindSystem {
			t.Fatalf("熔断应写入系统条目: %+v err=%v", entries, err)
		}
		raw, err := os.ReadFile(fault.SQLStore.BoardFilePath(projectID))
		if err != nil || !strings.Contains(string(raw), "深度超限") {
			t.Fatalf("熔断后 board.jsonl 派生副本应可见: %q err=%v", string(raw), err)
		}
		if _, updated, err := fault.UpsertBoardState(projectID, func(state *store.BoardState) bool {
			state.DispatchCountByTurn["turn-budget"] = e.maxBoardWakes
			return true
		}); err != nil || !updated {
			t.Fatalf("写入派单预算状态失败: updated=%v err=%v", updated, err)
		}
		fault.setFail("append_board", 1)
		if err := e.guardProjectDispatchLocked(created.Project, "turn-budget", lead.ID, "parent", 1, "Worker"); err == nil || !strings.Contains(err.Error(), "熔断") {
			t.Fatalf("预算超限熔断失败时派单入口必须透传写盘错误: %v", err)
		}
		if err := e.guardProjectDispatchLocked(created.Project, "turn-budget", lead.ID, "parent", 1, "Worker"); err == nil || !strings.Contains(err.Error(), "已达上限") || !strings.Contains(err.Error(), "请 lead 收口处理") {
			t.Fatalf("预算超限应拒绝派单并返回原因: %v", err)
		}
	})

	t.Run("subagent report", func(t *testing.T) {
		e, fault, _, _ := newStageAEnv(t)
		entry := store.BoardEntry{
			Kind: store.BoardEntryKindSubagent, TaskID: "sub-1", FromName: "Subagent/sub-1",
			Text: "子代理汇报", DedupKey: "subagent-turn:sub-1:1",
		}
		mutate := func(state *store.BoardState) bool {
			state.Subagents["sub-1"] = store.SubagentWatch{SubagentID: "sub-1", Completed: true}
			return true
		}
		appendReport := func() (inserted, updated bool, err error) {
			err = e.withTx(func(s *txSession) error {
				_, ins, upd, appendErr := s.AppendSubagentBoardReport("board-sub", entry, mutate)
				if appendErr != nil {
					return appendErr
				}
				inserted, updated = ins, upd
				return nil
			})
			return inserted, updated, err
		}
		fault.setFail("append_subagent", 1)
		if _, _, err := appendReport(); err == nil {
			t.Fatal("子代理汇报写盘失败必须返回错误")
		}
		state, _ := fault.SQLStore.LoadBoardState("board-sub")
		if _, exists := state.Subagents["sub-1"]; exists {
			t.Fatalf("子代理汇报失败不得更新 watch 状态: %+v", state)
		}
		if inserted, updated, err := appendReport(); err != nil || !inserted || !updated {
			t.Fatalf("恢复后子代理汇报应成功: inserted=%v updated=%v err=%v", inserted, updated, err)
		}
		raw, err := os.ReadFile(fault.SQLStore.BoardFilePath("board-sub"))
		if err != nil || !strings.Contains(string(raw), "子代理汇报") {
			t.Fatalf("子代理汇报后 board.jsonl 应已发布: %q err=%v", string(raw), err)
		}
	})
}

func TestStageAP0ExternalWriteDoesNotFreezeMirror(t *testing.T) {
	e, fault, _, _ := newStageAEnv(t)
	lead := stageACreateLead(t, e)
	now := time.Now().UTC()
	// 模拟引擎外直接写库（占去一个 CommitSeq），引擎镜像尚未应用该提交
	ext := stageANewRunningTask("task-external", lead, lead.ID, now.Add(-time.Second))
	if err := fault.SQLStore.UpsertTask(ext); err != nil {
		t.Fatalf("引擎外写库失败: %v", err)
	}
	internal := stageANewRunningTask("task-internal", lead, lead.ID, now)
	stageAUpsertTask(t, e, internal)
	if got, ok := stageAMemoryTask(e, internal.ID); !ok || got.Prompt != internal.Prompt {
		t.Fatalf("外部提交造成序号缺口后镜像被冻结，缺少新任务: %+v", got)
	}
	if _, ok := stageAMemoryTask(e, ext.ID); !ok {
		t.Fatal("缺口触发的全量重载应恢复外部提交的任务")
	}
	assertStageAMirrorMatchesStore(t, e, fault.SQLStore)
}

func TestStageAEngineCommitBeforeBroadcastCrashRestartConsistent(t *testing.T) {
	root := t.TempDir()
	raw := openStageAStore(t, root)
	eng, fault, _, _ := startStageAEngine(t, root, raw, newStageAEngineRunner())
	lead := stageACreateLead(t, eng)
	task := stageANewRunningTask("task-crash", lead, lead.ID, time.Now().UTC())
	stageAUpsertTask(t, eng, task)

	// 直接提交存储事务，模拟“事务已提交、引擎镜像应用/广播前进程崩溃”
	res, err := fault.SQLStore.CommitTasks(func(tx store.TaskTx) error {
		rec, ok, getErr := tx.GetTask(task.ID)
		if getErr != nil || !ok {
			return getErr
		}
		cand := rec.Task
		cand.Reply = &protocol.TaskReply{Text: "崩溃前已提交", CreatedAt: protocol.NowTimestamp()}
		_, putErr := tx.PutTask(cand)
		return putErr
	})
	if err != nil || res.CommitSeq == 0 {
		t.Fatalf("直接提交任务失败: res=%+v err=%v", res, err)
	}
	if mem, ok := stageAMemoryTask(eng, task.ID); !ok || mem.Reply != nil {
		t.Fatalf("崩溃前引擎镜像不应看到尚未应用的结果: %+v", mem)
	}
	eng.Stop()
	if err := fault.SQLStore.Close(); err != nil {
		t.Fatalf("关闭旧存储失败: %v", err)
	}

	raw2 := openStageAStore(t, root)
	t.Cleanup(func() { _ = raw2.Close() })
	eng2, _, _, _ := startStageAEngine(t, root, raw2, newStageAEngineRunner())
	var got protocol.DispatchTask
	if !eng2.doSync(func() {
		for _, tk := range eng2.tasks {
			if tk.ID == task.ID {
				got = tk
				return
			}
		}
	}) {
		t.Fatal("重启引擎已停止")
	}
	if got.Reply == nil || got.Reply.Text != "崩溃前已提交" {
		t.Fatalf("重启后应从库恢复已提交回复: %+v", got)
	}
	diskVals := raw2.LoadTasks()
	if len(diskVals) != 1 || diskVals[0].Reply == nil || diskVals[0].Reply.Text != "崩溃前已提交" {
		t.Fatalf("重启后磁盘任务应与提交一致: %+v", diskVals)
	}
}

func stageAMemoryTaskIDs(e *Engine) []string {
	ids := make([]string, 0)
	e.doSync(func() {
		for _, tk := range e.tasks {
			ids = append(ids, tk.ID)
		}
	})
	return ids
}

func assertStageAMirrorMatchesStore(t *testing.T, e *Engine, st *store.SQLStore) {
	t.Helper()
	records, _, err := st.LoadTasksWithSeq()
	if err != nil {
		t.Fatalf("LoadTasksWithSeq 失败: %v", err)
	}
	var mem []protocol.DispatchTask
	var seqs map[string]int64
	e.doSync(func() {
		mem = append([]protocol.DispatchTask(nil), e.tasks...)
		seqs = make(map[string]int64, len(e.taskSeqs))
		for k, v := range e.taskSeqs {
			seqs[k] = v
		}
	})
	if len(mem) != len(records) {
		t.Fatalf("内存任务数 %d 与库 %d 不一致", len(mem), len(records))
	}
	for i, rec := range records {
		if mem[i].ID != rec.Task.ID {
			t.Fatalf("第 %d 条任务顺序不一致: mem=%s store=%s", i, mem[i].ID, rec.Task.ID)
		}
		if seqs[mem[i].ID] != rec.Seq {
			t.Fatalf("任务 %s seq 不一致: mem=%d store=%d", mem[i].ID, seqs[mem[i].ID], rec.Seq)
		}
		if mem[i].Prompt != rec.Task.Prompt || mem[i].Status != rec.Task.Status {
			t.Fatalf("任务 %s 内容不一致: mem=%+v store=%+v", mem[i].ID, mem[i], rec.Task)
		}
	}
}

func TestStageAEngineMirrorArchiveBoundaryAndOutOfOrder(t *testing.T) {
	root := t.TempDir()
	raw := openStageAStore(t, root)
	eng, fault, _, _ := startStageAEngine(t, root, raw, newStageAEngineRunner())
	lead := stageACreateLead(t, eng)
	sameTime := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)

	// 关联卡片：随最老任务（同毫秒 seq 最小）一起归档
	taskOneID := "task-001"
	if err := fault.SQLStore.UpsertSurface(protocol.BotSurface{
		ID: "sf-old", BotID: lead.ID, ThreadID: lead.ID, TaskID: &taskOneID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(sameTime), UpdatedAt: protocol.NewTimestamp(sameTime),
	}); err != nil {
		t.Fatal(err)
	}
	eng.doSync(func() { eng.reloadSurfacesLocked(false) })
	for i := 1; i <= 205; i++ {
		id := fmt.Sprintf("task-%03d", i)
		task := protocol.DispatchTask{
			ID: id, BotID: lead.ID, BotName: lead.Name, Prompt: "同毫秒任务", ThreadID: lead.ID,
			CreatedAt: protocol.NewTimestamp(sameTime), Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if i == 1 {
			task.Reply = &protocol.TaskReply{Text: "老回复", CreatedAt: protocol.NewTimestamp(sameTime), SurfaceIDs: []string{"sf-old"}}
		}
		stageAUpsertTask(t, eng, task)
	}
	records, _, err := fault.SQLStore.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 200 || records[0].Task.ID != "task-205" || records[len(records)-1].Task.ID != "task-006" {
		t.Fatalf("同毫秒 205 条应保留最新 200 条: len=%d first=%s last=%s", len(records), records[0].Task.ID, records[len(records)-1].Task.ID)
	}
	assertStageAMirrorMatchesStore(t, eng, fault.SQLStore)
	if surfaces := fault.SQLStore.LoadSurfaces(); len(surfaces) != 0 {
		t.Fatalf("随任务归档的卡片应从活跃卡片移除: %+v", surfaces)
	}
	var memSurfaces []protocol.BotSurface
	eng.doSync(func() { memSurfaces = append([]protocol.BotSurface(nil), eng.surfaces...) })
	if len(memSurfaces) != 0 {
		t.Fatalf("内存活跃卡片未移除: %+v", memSurfaces)
	}
	archTasks, archSurfaces, err := fault.SQLStore.LoadArchivedTasksForThread(lead.ID)
	if err != nil || len(archTasks) != 5 || len(archSurfaces) != 1 || archSurfaces[0].ID != "sf-old" {
		t.Fatalf("归档历史任务/卡片不符: tasks=%d surfaces=%+v err=%v", len(archTasks), archSurfaces, err)
	}

	// 跨页历史分页覆盖全部 205 条
	seen := make(map[string]struct{})
	var before *string
	pages := 0
	for {
		page := fault.SQLStore.LoadTaskHistory(lead.ID, before, 50)
		pages++
		for _, tk := range page.Tasks {
			seen[tk.ID] = struct{}{}
		}
		if !page.HasMore || len(page.Tasks) == 0 {
			break
		}
		first := page.Tasks[0].ID
		before = &first
		if pages > 10 {
			t.Fatal("历史分页死循环")
		}
	}
	if len(seen) != 205 {
		t.Fatalf("历史分页应覆盖全部 205 条，实际 %d", len(seen))
	}

	// 更新最大 seq 任务保持原 seq
	beforeSeq := int64(0)
	eng.doSync(func() { beforeSeq = eng.taskSeqs["task-205"] })
	if _, _, err := eng.mutateTaskCond("task-205", func(tk *protocol.DispatchTask) bool {
		tk.Prompt = "更新最大seq"
		return true
	}); err != nil {
		t.Fatal(err)
	}
	var afterSeq int64
	eng.doSync(func() { afterSeq = eng.taskSeqs["task-205"] })
	if afterSeq != beforeSeq {
		t.Fatalf("更新最大 seq 任务应保号: got=%d want=%d", afterSeq, beforeSeq)
	}
	// 删除最大 seq 后再插入不复用旧 seq
	var delErr error
	eng.doSync(func() {
		delErr = eng.commitLocked(func(s *txSession) error {
			return s.DeleteTask("task-205")
		})
	})
	if delErr != nil {
		t.Fatal(delErr)
	}
	newTask := protocol.DispatchTask{
		ID: "task-new", BotID: lead.ID, BotName: lead.Name, Prompt: "删最大后插入", ThreadID: lead.ID,
		CreatedAt: protocol.NewTimestamp(sameTime), Status: protocol.TaskStatusCompleted,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	stageAUpsertTask(t, eng, newTask)
	var newSeq int64
	eng.doSync(func() { newSeq = eng.taskSeqs["task-new"] })
	if newSeq <= beforeSeq {
		t.Fatalf("删除最大 seq 后插入不得复用旧 seq: got=%d oldMax=%d", newSeq, beforeSeq)
	}
	assertStageAMirrorMatchesStore(t, eng, fault.SQLStore)

	// 待完成任务的进行中 Steps 仅存内存，用于验证倒序回调应用与停机落盘
	stepsTask := stageANewRunningTask("task-steps", lead, lead.ID, sameTime)
	stepsTask.Prompt = "steps任务"
	stageAUpsertTask(t, eng, stepsTask)
	eng.doSync(func() {
		for i := range eng.tasks {
			if eng.tasks[i].ID == "task-steps" {
				eng.tasks[i].Steps = []protocol.TaskStep{{Text: "进行中步骤", CreatedAt: protocol.NewTimestamp(sameTime)}}
			}
		}
	})

	// 提交序号缺口（同一任务）：外部直接提交导致引擎提交序号落后，再提交触发缺口全量重载并保留内存 Steps
	expectedNext := uint64(0)
	eng.doSync(func() { expectedNext = eng.lastCommitSeq + 1 })
	directCommit := func(fn func(tx store.TaskTx) error) store.TaskCommitResult {
		t.Helper()
		res, commitErr := fault.SQLStore.CommitTasks(fn)
		if commitErr != nil {
			t.Fatalf("直接提交失败: %v", commitErr)
		}
		if res.CommitSeq != expectedNext {
			t.Fatalf("直接提交序号不连续: got=%d want=%d", res.CommitSeq, expectedNext)
		}
		expectedNext++
		return res
	}
	directCommit(func(tx store.TaskTx) error {
		rec, ok, err := tx.GetTask("task-steps")
		if err != nil || !ok {
			return err
		}
		cand := rec.Task
		cand.Prompt = "第10次改A"
		_, err = tx.PutTask(cand)
		return err
	})
	directCommit(func(tx store.TaskTx) error {
		rec, ok, err := tx.GetTask("task-steps")
		if err != nil || !ok {
			return err
		}
		cand := rec.Task
		cand.Prompt = "第11次改B"
		_, err = tx.PutTask(cand)
		return err
	})
	probe := stageANewRunningTask("task-gap-probe", lead, lead.ID, sameTime)
	probe.Status = protocol.TaskStatusCompleted
	stageAUpsertTask(t, eng, probe)
	eng.doSync(func() { expectedNext = eng.lastCommitSeq + 1 })
	if mem, _ := stageAMemoryTask(eng, "task-steps"); mem.Prompt != "第11次改B" || len(mem.Steps) != 1 {
		t.Fatalf("缺口提交应触发全量重载并保留内存 Steps: %+v", mem)
	}
	assertStageAMirrorMatchesStore(t, eng, fault.SQLStore)

	// 外部提交（不同任务）先删 A 再改 B：引擎随后提交触发缺口恢复，不丢 B 更新且不复活已删行
	var cursor protocol.EventCursor
	eng.doSync(func() { cursor = eng.eventLog.Cursor() })
	directCommit(func(tx store.TaskTx) error {
		return tx.DeleteTask("task-181")
	})
	directCommit(func(tx store.TaskTx) error {
		rec, ok, err := tx.GetTask("task-180")
		if err != nil || !ok {
			return err
		}
		cand := rec.Task
		cand.Prompt = "不同任务B更新"
		_, err = tx.PutTask(cand)
		return err
	})
	probe2 := stageANewRunningTask("task-gap-probe2", lead, lead.ID, sameTime)
	probe2.Status = protocol.TaskStatusCompleted
	stageAUpsertTask(t, eng, probe2)
	eng.doSync(func() { expectedNext = eng.lastCommitSeq + 1 })
	if mem, ok := stageAMemoryTask(eng, "task-181"); ok {
		t.Fatalf("已删任务不得因后续提交复活: %+v", mem)
	}
	if mem, ok := stageAMemoryTask(eng, "task-180"); !ok || mem.Prompt != "不同任务B更新" {
		t.Fatalf("缺口恢复不得丢失前序更新: %+v", mem)
	}
	assertStageAMirrorMatchesStore(t, eng, fault.SQLStore)
	var replayed string
	eng.doSync(func() {
		if missed, ok := eng.eventLog.EventsAfter(cursor); ok {
			for _, raw := range missed {
				replayed += string(raw) + "\n"
			}
		}
	})
	if !strings.Contains(replayed, "task-180") || !strings.Contains(replayed, "不同任务B更新") ||
		strings.Contains(replayed, `"id":"task-181"`) {
		t.Fatalf("缺口恢复客户端事件应包含最新任务更新且不含已删任务: %s", replayed)
	}

	// 停机落盘 Steps 后重启快照与库、增量回放保持一致
	eng.Stop()
	if err := fault.SQLStore.Close(); err != nil {
		t.Fatal(err)
	}
	reopened := openStageAStore(t, root)
	t.Cleanup(func() { _ = reopened.Close() })
	eng2, _, _, _ := startStageAEngine(t, root, reopened, newStageAEngineRunner())
	gotSteps, ok := stageAMemoryTask(eng2, "task-steps")
	if !ok || gotSteps.Prompt != "第11次改B" || len(gotSteps.Steps) != 1 || gotSteps.Steps[0].Text != "进行中步骤" {
		t.Fatalf("重启快照应包含已落盘 Steps 与最新任务内容: %+v", gotSteps)
	}
	assertStageAMirrorMatchesStore(t, eng2, reopened)
	if _, ok := stageAMemoryTask(eng2, "task-181"); ok {
		t.Fatal("重启后已删任务不应出现")
	}
}

func TestStageADeleteBotRetryWakeCleanupAndLateWrites(t *testing.T) {
	t.Run("lead guard and second thread close failure retry", func(t *testing.T) {
		root := t.TempDir()
		raw := openStageAStore(t, root)
		eng, fault, _, _ := startStageAEngine(t, root, raw, newStageAEngineRunner())
		lead := stageACreateLead(t, eng)
		worker, err := eng.createBotRecord("Worker", nil, lead.AgentID, nil, "")
		if err != nil {
			t.Fatal(err)
		}
		eng.doSync(func() { eng.reloadLocked(true) })
		extra, err := eng.createThread(worker.ID, "子话题", nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		// 写一条任务/卡片/定时任务/已读游标与项目成员，验证 DeletedBot 清理对齐
		task := stageANewRunningTask("task-worker", worker, worker.ID, time.Now().UTC())
		stageAUpsertTask(t, eng, task)
		now := protocol.NowTimestamp()
		if err := fault.SQLStore.UpsertSurface(protocol.BotSurface{
			ID: "sf-worker", BotID: worker.ID, ThreadID: worker.ID, Mode: protocol.SurfaceModeInteractive,
			Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now,
		}); err != nil {
			t.Fatal(err)
		}
		eng.doSync(func() { eng.reloadSurfacesLocked(false) })
		sched := protocol.BotSchedule{
			ID: "sc-worker", BotID: worker.ID, Name: "定时", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &now},
			Prompt: "p", SessionMode: protocol.ScheduleSessionMain, Enabled: true, CreatedAt: now,
		}
		if err := fault.SQLStore.UpsertSchedule(sched); err != nil {
			t.Fatal(err)
		}
		eng.doSync(func() { eng.reloadSchedulesLocked(false, false) })
		if err := fault.SQLStore.SaveReadCursors(map[string]time.Time{worker.ID: now.Time}); err != nil {
			t.Fatal(err)
		}
		eng.doSync(func() { eng.readCursors[worker.ID] = now.Time })

		// 双看板同目标的看板消费台账引用（依赖话题外键级联清理）
		for i, key := range []string{"board-one", "board-two"} {
			if _, err := fault.SQLStore.CommitTasks(func(tx store.TaskTx) error {
				_, err := tx.InsertBoardDelivery(store.BoardDelivery{
					BoardKey: key, EventSeq: i + 1, TargetThreadID: worker.ID, State: "pending",
				})
				return err
			}); err != nil {
				t.Fatal(err)
			}
		}
		project, err := eng.createProject(createProjectParams{Name: "项目甲", LeadBotID: &worker.ID})
		if err != nil {
			t.Fatal(err)
		}
		// 设置为员工为项目 lead：删除必须先被拒绝
		if err := eng.deleteBot(worker, false); err == nil || !strings.Contains(err.Error(), "lead") {
			t.Fatalf("活跃项目 lead 删除必须被拒绝: %v", err)
		}
		if got, ok := stageATaskByID(t, fault.SQLStore, task.ID); !ok || got.Status != protocol.TaskStatusRunning {
			t.Fatalf("拒绝删除不得关闭/修改任务: %+v", got)
		}
		// 移交项目 lead 并确保 worker 为成员
		projects, err := fault.SQLStore.LoadProjects()
		if err != nil {
			t.Fatal(err)
		}
		for i := range projects {
			if projects[i].ID == project.Project.ID {
				projects[i].LeadBotID = lead.ID
				if !containsString(projects[i].MemberBotIDs, lead.ID) {
					projects[i].MemberBotIDs = append(projects[i].MemberBotIDs, lead.ID)
				}
				if !containsString(projects[i].MemberBotIDs, worker.ID) {
					projects[i].MemberBotIDs = append(projects[i].MemberBotIDs, worker.ID)
				}
				if err := fault.SQLStore.UpsertProject(projects[i]); err != nil {
					t.Fatal(err)
				}
			}
		}
		eng.doSync(func() { eng.reloadProjectsLocked(false) })

		// 单事务删库失败：全部实体保持原状，恢复后幂等重试
		fault.setFail("delete_bot", 1)
		if err := eng.deleteBot(worker, false); err == nil {
			t.Fatal("删 Bot 事务失败应返回错误")
		}
		if got := loadThreadByID(t, fault.SQLStore, worker.ID); !got.IsOpen() {
			t.Fatalf("事务失败不得关闭话题: %+v", got)
		}
		if got := loadThreadByID(t, fault.SQLStore, extra.ID); !got.IsOpen() {
			t.Fatalf("事务失败不得关闭子话题: %+v", got)
		}
		if _, ok := stageATaskByID(t, fault.SQLStore, task.ID); !ok {
			t.Fatal("删 Bot 事务失败时不得删除任务")
		}
		fault.clearFail("delete_bot")
		lateTask := protocol.DispatchTask{
			ID: "late-task", BotID: worker.ID, BotName: worker.Name, Prompt: "迟到", ThreadID: worker.ID,
			CreatedAt: now, Status: protocol.TaskStatusQueued,
		}
		var raceWG sync.WaitGroup
		stopRace := make(chan struct{})
		raceWG.Add(1)
		go func() {
			defer raceWG.Done()
			for {
				select {
				case <-stopRace:
					return
				default:
					_ = fault.SQLStore.UpsertTask(lateTask)
					_ = fault.SQLStore.UpsertSchedule(sched)
				}
			}
		}()
		deleteRetryErr := eng.deleteBot(worker, false)
		close(stopRace)
		raceWG.Wait()
		if deleteRetryErr != nil {
			t.Fatalf("幂等重试删除应成功: %v", deleteRetryErr)
		}
		for _, b := range fault.SQLStore.LoadBots() {
			if b.ID == worker.ID {
				t.Fatal("Bot 行应被删除")
			}
		}
		if len(fault.SQLStore.LoadThreads()) != 1 {
			t.Fatalf("被删 Bot 的话题应全部删除: %+v", fault.SQLStore.LoadThreads())
		}
		if len(fault.SQLStore.LoadTasks()) != 0 || len(fault.SQLStore.LoadSurfaces()) != 0 || len(fault.SQLStore.LoadSchedules()) != 0 {
			t.Fatal("DeletedBot 应清理关联任务/卡片/定时任务")
		}
		if cur, _ := fault.SQLStore.LoadReadCursors(); len(cur) != 0 {
			t.Fatalf("DeletedBot 应清理话题已读游标: %+v", cur)
		}
		eng.doSync(func() {
			if _, exists := eng.readCursors[worker.ID]; exists {
				t.Fatal("内存已读游标应清理")
			}
		})
		projects, err = fault.SQLStore.LoadProjects()
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range projects {
			if containsString(p.MemberBotIDs, worker.ID) {
				t.Fatalf("项目成员应移除已删 Bot: %+v", p)
			}
		}
		if rows, err := fault.SQLStore.ListPendingBoardDeliveries(worker.ID); err != nil || len(rows) != 0 {
			t.Fatalf("已删 Bot 话题的 board_deliveries 引用应随级联清理: %+v err=%v", rows, err)
		}
		var memHasBot, memHasThread bool
		eng.doSync(func() {
			for _, b := range eng.bots {
				if b.ID == worker.ID {
					memHasBot = true
				}
			}
			for _, th := range eng.threads {
				if th.BotID == worker.ID {
					memHasThread = true
				}
			}
		})
		if memHasBot {
			t.Fatal("内存 bots 应移除已删 Bot")
		}
		if memHasThread {
			t.Fatal("内存 threads 应移除已删 Bot 话题")
		}

		// 迟到回写：已删 Bot 的任务/定时任务不得复活
		if err := fault.SQLStore.UpsertTask(lateTask); !errors.Is(err, store.ErrNotFound) {
			t.Fatalf("迟到任务应返回 ErrNotFound，实际 %v", err)
		}
		if err := fault.SQLStore.UpsertSchedule(sched); !errors.Is(err, store.ErrNotFound) {
			t.Fatalf("迟到定时任务回写应返回 ErrNotFound，实际 %v", err)
		}
		if len(fault.SQLStore.LoadTasks()) != 0 || len(fault.SQLStore.LoadSchedules()) != 0 {
			t.Fatal("迟到回写不得复活已删 Bot 数据")
		}
	})

	t.Run("delete transaction failure retry", func(t *testing.T) {
		root := t.TempDir()
		raw := openStageAStore(t, root)
		eng, fault, _, _ := startStageAEngine(t, root, raw, newStageAEngineRunner())
		lead := stageACreateLead(t, eng)
		worker, err := eng.createBotRecord("Worker2", nil, lead.AgentID, nil, "")
		if err != nil {
			t.Fatal(err)
		}
		eng.doSync(func() { eng.reloadLocked(true) })
		fault.setFail("delete_bot", 1)
		if err := eng.deleteBot(worker, false); err == nil {
			t.Fatal("删 Bot 事务失败应返回错误")
		}
		if got := loadThreadByID(t, fault.SQLStore, worker.ID); !got.IsOpen() {
			t.Fatalf("删 Bot 单事务失败不得关闭话题: %+v", got)
		}
		botStillInMemory := false
		eng.doSync(func() {
			_, botStillInMemory = eng.findBotLocked(worker.ID)
		})
		if !botStillInMemory {
			t.Fatal("删除事务失败时内存不得移除 Bot")
		}
		if err := eng.deleteBot(worker, false); err != nil {
			t.Fatalf("事务恢复后幂等重试应成功: %v", err)
		}
		if _, ok := fault.SQLStore.FindTaskByID(worker.ID, "any"); ok {
			t.Fatal("重试后不应残留任务")
		}
	})
}

func containsString(list []string, target string) bool {
	for _, item := range list {
		if item == target {
			return true
		}
	}
	return false
}

func TestStageAP1GapReloadRefreshesArchivedSurfacesBroadcast(t *testing.T) {
	e, fault, _, _ := newStageAEnv(t)
	lead := stageACreateLead(t, e)
	sameTime := time.Date(2026, 12, 27, 12, 0, 0, 0, time.UTC)
	taskOneID := "task-gap-001"
	if err := fault.SQLStore.UpsertSurface(protocol.BotSurface{
		ID: "sf-gap", BotID: lead.ID, ThreadID: lead.ID, TaskID: &taskOneID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(sameTime), UpdatedAt: protocol.NewTimestamp(sameTime),
	}); err != nil {
		t.Fatal(err)
	}
	eng := e
	eng.doSync(func() { eng.reloadSurfacesLocked(false) })
	for i := 1; i <= 200; i++ {
		task := protocol.DispatchTask{
			ID: fmt.Sprintf("task-gap-%03d", i), BotID: lead.ID, BotName: lead.Name, Prompt: "任务", ThreadID: lead.ID,
			CreatedAt: protocol.NewTimestamp(sameTime), Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if i == 1 {
			task.Reply = &protocol.TaskReply{Text: "旧", CreatedAt: protocol.NewTimestamp(sameTime), SurfaceIDs: []string{"sf-gap"}}
		}
		stageAUpsertTask(t, eng, task)
	}
	// 引擎外提交制造 CommitSeq 缺口，但引擎尚未应用对应镜像变化
	if _, err := fault.SQLStore.CommitTasks(func(tx store.TaskTx) error {
		rec, ok, err := tx.GetTask("task-gap-200")
		if err != nil || !ok {
			return err
		}
		cand := rec.Task
		cand.Prompt = "外部提交"
		_, err = tx.PutTask(cand)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	var cursor protocol.EventCursor
	eng.doSync(func() { cursor = eng.eventLog.Cursor() })
	stageAUpsertTask(t, eng, protocol.DispatchTask{
		ID: "task-gap-201", BotID: lead.ID, BotName: lead.Name, Prompt: "第 201 条", ThreadID: lead.ID,
		CreatedAt: protocol.NewTimestamp(sameTime), Status: protocol.TaskStatusCompleted,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	})
	if surfaces := fault.SQLStore.LoadSurfaces(); len(surfaces) != 0 {
		t.Fatalf("第 201 条触发归档后库内活跃卡片应为 0: %+v", surfaces)
	}
	var memSurfaces []protocol.BotSurface
	eng.doSync(func() { memSurfaces = append([]protocol.BotSurface(nil), eng.surfaces...) })
	if len(memSurfaces) != 0 {
		t.Fatalf("缺口重载后内存活跃卡片应为 0: %+v", memSurfaces)
	}
	var replayed string
	eng.doSync(func() {
		if missed, ok := eng.eventLog.EventsAfter(cursor); ok {
			for _, raw := range missed {
				replayed += string(raw) + "\n"
			}
		}
	})
	if !strings.Contains(replayed, `"event":"surfaces"`) || !strings.Contains(replayed, `"surfaces":[]`) {
		t.Fatalf("缺口重载应广播空活跃卡片事件: %s", replayed)
	}
	if _, _, err := fault.SQLStore.LoadArchivedTasksForThread(lead.ID); err != nil {
		t.Fatal(err)
	}
	archived, cards, err := fault.SQLStore.LoadArchivedTasksForThread(lead.ID)
	if err != nil || len(archived) != 1 || len(cards) != 1 || cards[0].ID != "sf-gap" {
		t.Fatalf("归档历史应保留卡片关联: tasks=%d cards=%+v err=%v", len(archived), cards, err)
	}
}
