package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

type p1R2Runner struct {
	getErr  error
	killErr error
	sent    chan string
	lsJSON  string
	killed  []string
}

func (r *p1R2Runner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	switch spec.Args[0] {
	case "ls":
		if r.lsJSON != "" {
			return r.lsJSON, nil
		}
		return `{"terminals":[]}`, nil
	case "get":
		if r.getErr != nil {
			return "", r.getErr
		}
		return `{"state":"live","status":{"state":"idle"},"turn":1}`, nil
	case "send":
		msg := spec.Args[len(spec.Args)-1]
		if strings.Contains(msg, "do-not-send") && r.sent != nil {
			select {
			case r.sent <- msg:
			default:
			}
		}
		return `{"turn":2,"status":"idle"}`, nil
	case "kill":
		if r.killErr != nil {
			return "", r.killErr
		}
		if len(spec.Args) > 1 {
			r.killed = append(r.killed, spec.Args[1])
		}
		return "", nil
	case "read":
		return "ready", nil
	}
	return "", nil
}

func (r *p1R2Runner) StartStream(context.Context, rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func newP1R2Engine(t *testing.T, runner rt.Runner) (*Engine, *store.SQLStore) {
	t.Helper()
	root := t.TempDir()
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	eng := New(st, Options{
		HomeDirectory:        root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "p1-r2-test"}),
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	return eng, st
}

func TestP1ReconcileMissingTerminalClearsAllRunStates(t *testing.T) {
	e, _ := newP1R2Engine(t, &p1R2Runner{getErr: fmt.Errorf("terminal not found")})
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	for _, state := range []string{protocol.ThreadRunStarting, protocol.ThreadRunRunning, protocol.ThreadRunStopping} {
		th, err := e.createThread(bot.ID, state, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		e.doSync(func() {
			if _, beginErr := e.beginThreadRunStartingLocked(th.ID); beginErr != nil {
				t.Errorf("begin %s: %v", state, beginErr)
				return
			}
			if _, _, writeErr := e.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
				cur.Run.State = state
				return true
			}); writeErr != nil {
				t.Errorf("set %s: %v", state, writeErr)
			}
		})
		if err := e.reconcileThreadRuns(context.Background()); err != nil {
			t.Fatalf("reconcile %s: %v", state, err)
		}
		e.doSync(func() {
			cur, _, _ := e.findThreadLocked(th.ID)
			if cur.Run != nil {
				t.Errorf("not_found 终端应清空 %s 状态 Run，实际保留 %+v", state, cur.Run)
			}
		})
	}
}

func TestP1ReconcileUnknownTerminalsDoNotNotifyTaskFailed(t *testing.T) {
	runner := &p1R2Runner{}
	e, _ := newP1R2Engine(t, runner)
	// 启动完成后再注入遗留终端快照，聚焦本次对账行为
	runner.lsJSON = `{"terminals":[
		{"name":"bot-63810a","state":"finished"},
		{"name":"bot-730f7f","state":"finished"},
		{"name":"unknown-live","state":"live"},
		{"name":"th-orphan-g1","state":"live"},
		{"name":"th-finished-g1","state":"finished"},
		{"name":"sub-123","state":"live"}
	]}`
	if _, err := e.createLead(protocol.BuiltinAgents()[0]); err != nil {
		t.Fatal(err)
	}
	beforeCursor := e.eventLog.Cursor()
	if err := e.reconcileThreadRuns(context.Background()); err != nil {
		t.Fatalf("reconcile: %v", err)
	}
	events, ok := e.eventLog.EventsAfter(beforeCursor)
	if !ok {
		t.Fatalf("无法读取事件日志（after=%+v）", beforeCursor)
	}
	for _, raw := range events {
		var env struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
		}
		if json.Unmarshal(raw, &env) != nil || env.Event != protocol.EventNotify {
			continue
		}
		var data protocol.NotifyEventData
		if json.Unmarshal(env.Data, &data) != nil {
			continue
		}
		if data.Notification.Kind == protocol.NotifyKindTaskFailed {
			t.Fatalf("对账不应发出任务执行失败通知: %+v", data)
		}
	}
	if len(runner.killed) != 1 || runner.killed[0] != "th-orphan-g1" {
		t.Fatalf("仅应回收旧代次存活 th- 终端，实际回收 %v", runner.killed)
	}
}

func TestP1ReconcileGenericQueryErrorKeepsRun(t *testing.T) {
	e, _ := newP1R2Engine(t, &p1R2Runner{getErr: fmt.Errorf("hc connection refused")})
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	for _, state := range []string{protocol.ThreadRunStarting, protocol.ThreadRunRunning} {
		th, err := e.createThread(bot.ID, state, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		e.doSync(func() {
			_, _ = e.beginThreadRunStartingLocked(th.ID)
			_, _, _ = e.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
				cur.Run.State = state
				return true
			})
		})
		if err := e.reconcileThreadRuns(context.Background()); err != nil {
			t.Fatalf("reconcile %s: %v", state, err)
		}
		e.doSync(func() {
			cur, _, _ := e.findThreadLocked(th.ID)
			if cur.Run == nil || cur.Run.State != state {
				t.Errorf("普通查询失败应保留 %s 状态: %+v", state, cur.Run)
			}
		})
	}
}

func TestP1CancelBeforeLaunchSkipsTerminalStartAndSend(t *testing.T) {
	runner := &p1R2Runner{sent: make(chan string, 3)}
	e, st := newP1R2Engine(t, runner)
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "child", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	task := protocol.DispatchTask{
		ID: "r2-cancel", ThreadID: th.ID, BotID: bot.ID, Prompt: "do-not-send",
		FromThreadID: &bot.ID, FromBotID: &bot.ID, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusQueued,
	}
	if err := st.UpsertTask(task); err != nil {
		t.Fatal(err)
	}
	lock := e.threadOpMutex(th.ID)
	lock.Lock()
	e.doSync(func() {
		e.reloadTasksLocked(false)
		e.enqueueOrDeliverTaskLocked(task, bot)
	})
	backend := engineMCPBackend{eng: e}
	msg, err := backend.CancelBotMessage(context.Background(), mcp.Caller{Bot: bot, ThreadID: bot.ID}, task.ID, "cancel-before-start")
	lock.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(msg, "已中断目标话题") {
		t.Fatalf("无 Run 时取消不应回报已中断目标话题: %q", msg)
	}
	for _, tk := range st.LoadTasks() {
		if tk.ID == task.ID && tk.Status != protocol.TaskStatusCancelled {
			t.Fatalf("任务应已取消，实际状态 %s", tk.Status)
		}
	}
	select {
	case got := <-runner.sent:
		t.Fatalf("已取消任务仍被发送到终端: %s", got)
	case <-time.After(500 * time.Millisecond):
	}
}

func TestP1StaleSurfaceRequestRejectedAndDismissValidated(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	e.doSync(func() {
		_, _, err = e.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
			cur.Generation = 2
			cur.Run = &protocol.ThreadRun{Generation: 2, TerminalName: "g2", State: protocol.ThreadRunRunning}
			return true
		})
	})
	if err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	current := protocol.BotSurface{
		ID: "form", BotID: bot.ID, ThreadID: bot.ID, Generation: 2, Mode: protocol.SurfaceModeBlocking,
		Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now,
	}
	if err := st.UpsertSurface(current); err != nil {
		t.Fatal(err)
	}
	stale := current
	stale.Generation = 1
	e.submitSurfaceAction(stale, "submit-g1", nil, nil)
	e.dismissSurface(stale)
	got := st.LoadSurfaces()[0]
	if got.LastAction != nil || got.Status != protocol.SurfaceStatusActive {
		t.Fatalf("旧代次请求不得修改或关闭当前卡片: %+v", got)
	}
	e.dismissSurface(current)
	if got = st.LoadSurfaces()[0]; got.Status != protocol.SurfaceStatusDismissed {
		t.Fatalf("当前代次关闭应生效: %+v", got)
	}
}

func TestP1InteractiveCardCallbackQueuesBehindRunningTask(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "child", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	lock := e.threadOpMutex(th.ID)
	lock.Lock()
	defer lock.Unlock()
	e.doSync(func() {
		_, _, err = e.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
			cur.Generation = 2
			cur.Run = &protocol.ThreadRun{Generation: 2, TerminalName: "g2", State: protocol.ThreadRunRunning}
			return true
		})
	})
	if err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	if err := st.UpsertTask(protocol.DispatchTask{
		ID: "active", ThreadID: th.ID, BotID: bot.ID, Prompt: "active", CreatedAt: now, Status: protocol.TaskStatusRunning,
	}); err != nil {
		t.Fatal(err)
	}
	e.doSync(func() { e.reloadTasksLocked(false) })
	sf := protocol.BotSurface{
		ID: "form", BotID: bot.ID, ThreadID: th.ID, Generation: 2, Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now,
	}
	if err := st.UpsertSurface(sf); err != nil {
		t.Fatal(err)
	}
	e.submitSurfaceAction(sf, "ok", nil, nil)
	var running, queued int
	for _, tk := range st.LoadTasks() {
		if tk.ThreadID != th.ID {
			continue
		}
		switch tk.Status {
		case protocol.TaskStatusRunning:
			running++
		case protocol.TaskStatusQueued:
			queued++
		}
	}
	if running != 1 || queued != 1 {
		t.Fatalf("交互卡片回调应串行入队，running=%d queued=%d", running, queued)
	}
}
