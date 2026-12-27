package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

// b1Runner 可编程的确定性 herdr 假执行器，按命令名回调并记录调用。
type b1Runner struct {
	mu          sync.Mutex
	calls       []string
	sends       []string
	answers     []string
	keys        []string
	kills       []string
	interrupts  []string
	lsTerminals []map[string]any
	onRun       func(ctx context.Context, name string) error
	onSend      func(ctx context.Context, name, msg string) (string, error)
	onRead      func(ctx context.Context, name string) (string, error)
	onGet       func(ctx context.Context, name string) (string, error)
	onKill      func(ctx context.Context, name string, call int) error
	onSpawnCh   chan struct{}
}

func (r *b1Runner) record(cmd string) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.calls = append(r.calls, cmd)
	n := 0
	for _, c := range r.calls {
		if c == cmd {
			n++
		}
	}
	return n
}

func (r *b1Runner) count(cmd string) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := 0
	for _, c := range r.calls {
		if c == cmd {
			n++
		}
	}
	return n
}

func (r *b1Runner) snapshot(fn func(*b1Runner) []string) []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), fn(r)...)
}

func (r *b1Runner) Run(ctx context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	cmd := spec.Args[0]
	switch cmd {
	case "ls":
		r.record("ls")
		r.mu.Lock()
		terms := r.lsTerminals
		r.mu.Unlock()
		if terms == nil {
			terms = []map[string]any{}
		}
		raw, _ := json.Marshal(map[string]any{"terminals": terms})
		return string(raw), nil
	case "get":
		name := ""
		if len(spec.Args) > 1 {
			name = spec.Args[1]
		}
		r.record("get")
		if r.onGet != nil {
			return r.onGet(ctx, name)
		}
		return `{"name":"` + name + `","state":"live","status":{"state":"idle"},"turn":1}`, nil
	case "rm":
		r.record("rm")
		return "", nil
	case "run":
		name := ""
		for i := 0; i < len(spec.Args)-1; i++ {
			if spec.Args[i] == "--name" {
				name = spec.Args[i+1]
			}
		}
		r.record("run")
		if r.onRun != nil {
			if err := r.onRun(ctx, name); err != nil {
				return "", err
			}
		}
		return "", nil
	case "send":
		name, msg := "", ""
		force := len(spec.Args) > 1 && spec.Args[1] == "--force"
		if force {
			name = spec.Args[2]
			msg = spec.Args[3]
		} else {
			name = spec.Args[1]
			msg = spec.Args[2]
		}
		r.record("send")
		r.mu.Lock()
		if force {
			r.answers = append(r.answers, msg)
		} else {
			r.sends = append(r.sends, msg)
		}
		onSend := r.onSend
		r.mu.Unlock()
		if onSend != nil && !force {
			return onSend(ctx, name, msg)
		}
		return `{"turn":2,"status":"idle"}`, nil
	case "keys":
		name := spec.Args[1]
		keyStr := strings.Join(spec.Args[2:], ",")
		r.record("keys")
		r.mu.Lock()
		r.keys = append(r.keys, name+":"+keyStr)
		r.mu.Unlock()
		return "", nil
	case "interrupt":
		name := spec.Args[len(spec.Args)-1]
		r.record("interrupt")
		r.mu.Lock()
		r.interrupts = append(r.interrupts, name)
		r.mu.Unlock()
		return "", nil
	case "kill":
		name := spec.Args[1]
		call := r.record("kill")
		r.mu.Lock()
		r.kills = append(r.kills, name)
		onKill := r.onKill
		r.mu.Unlock()
		if onKill != nil {
			if err := onKill(ctx, name, call); err != nil {
				return "", err
			}
		}
		return "", nil
	case "read":
		name := ""
		if len(spec.Args) > 1 {
			name = spec.Args[1]
		}
		r.record("read")
		if r.onRead != nil {
			out, err := r.onRead(ctx, name)
			return out, err
		}
		return "", nil
	}
	r.record(cmd)
	return "", nil
}

func (r *b1Runner) StartStream(context.Context, rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func newB1EngineAt(t *testing.T, root string, runner rt.Runner, clock func() time.Time, mutate func(*Engine)) *Engine {
	t.Helper()
	st := mustOpenTestStore(t, root)
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	opts := Options{
		HomeDirectory:        root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "b1-test"}),
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		Clock:                clock,
	}
	eng := New(st, opts)
	if mutate != nil {
		mutate(eng)
	}
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	return eng
}

func newB1Engine(t *testing.T, runner rt.Runner, mutate func(*Engine)) (*Engine, *store.SQLStore) {
	t.Helper()
	root := t.TempDir()
	eng := newB1EngineAt(t, root, runner, nil, mutate)
	return eng, mustLoadB1Store(t, root)
}

func mustLoadB1Store(t *testing.T, root string) *store.SQLStore {
	t.Helper()
	st, err := store.Open(root)
	if err != nil {
		t.Fatalf("打开存储失败: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

// seedB1TaskDelivery 在启动前向存储写入运行中任务与指定状态投递行。
func seedB1TaskDelivery(t *testing.T, st *store.SQLStore, task protocol.DispatchTask, d store.Delivery, payload deliveryPayload) {
	t.Helper()
	if err := st.UpsertTask(task); err != nil {
		t.Fatalf("写任务失败: %v", err)
	}
	d.Payload = marshalDeliveryPayload(payload)
	if d.SendToken == "" {
		d.SendToken = payload.SendToken
	}
	if d.DedupKey == "" {
		suffix := "1"
		switch d.Kind {
		case deliveryKindDeliver, deliveryKindReminder:
			suffix = fmt.Sprintf("%d", payload.RetryEpoch)
		case deliveryKindFollowup:
			suffix = payload.FollowUpID
		default:
			if d.RefID != "" {
				suffix = d.RefID
			}
		}
		d.DedupKey = fmt.Sprintf("%s:%s:%s:%s", d.ThreadID, d.Kind, d.ID, suffix)
	}
	if _, err := st.CommitTasks(func(tx store.TaskTx) error {
		_, err := tx.InsertDelivery(d)
		return err
	}); err != nil {
		t.Fatalf("写入投递行失败: %v", err)
	}
}

// b1DeliveriesForThread 通过事务读路径查询话题全部投递行（含终态）。
func b1DeliveriesForThread(st store.Store, threadID string) ([]store.Delivery, error) {
	var rows []store.Delivery
	_, err := st.CommitTasks(func(tx store.TaskTx) error {
		var err error
		rows, err = tx.ListDeliveriesForThread(threadID)
		return err
	})
	return rows, err
}

func b1RunningTask(id string, bot protocol.Bot, threadID string) protocol.DispatchTask {
	now := protocol.NowTimestamp()
	return protocol.DispatchTask{
		ID: id, BotID: bot.ID, BotName: bot.Name, Prompt: "任务", ThreadID: threadID,
		CreatedAt: now, Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
}

func b1Wait(t *testing.T, desc string, cond func() bool) {
	t.Helper()
	waitForCondition(t, 5*time.Second, cond, "等待条件超时："+desc)
}

func TestB1StartupPendingDeliverSendsExactlyOnceAndAckRetryDoesNotResend(t *testing.T) {
	runner := &b1Runner{}
	var ackFails atomic.Int32
	var ackCalls atomic.Int32
	root := t.TempDir()
	rawStore := mustOpenTestStore(t, root)
	if err := rawStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	bot := protocol.Bot{
		ID: "b1-bot", Name: "B1", AgentID: protocol.BuiltinAgents()[0].ID, IsLead: true,
		WorkspacePath: filepath.Join(root, "bots", "b1-bot"), CreatedAt: now,
	}
	if err := rawStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	th := protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		Session:   protocol.ThreadSession{Integration: string(protocol.IntegrationClaudeCode), ExternalID: "ext-1", State: protocol.ThreadSessionBound},
		CreatedAt: now, UpdatedAt: now, LastActiveAt: now,
	}
	if err := rawStore.UpsertThread(th); err != nil {
		t.Fatal(err)
	}
	task := b1RunningTask("task-pending", bot, bot.ID)
	token := "send-token-pending"
	payload := deliveryPayload{
		TaskID: task.ID, ThreadID: bot.ID, Message: "<lulubot send=\"" + token + "\">hello</lulubot>",
		SendToken: token, RetryEpoch: 1, BotID: bot.ID, BotName: bot.Name,
	}
	ackFails.Store(1)
	seedB1TaskDelivery(t, rawStore, task, store.Delivery{
		ID: "dlv-pending", ThreadID: bot.ID, Kind: deliveryKindDeliver, Priority: deliveryPriorityNormal,
		TaskID: task.ID, RefID: "1", SendToken: token, State: deliveryStatePending,
	}, payload)
	ackFails.Store(1)
	eng := newB1EngineAt(t, root, runner, nil, func(e *Engine) {
		if sq, ok := e.store.(*store.SQLStore); ok {
			sq.SetTxOpHook(func(op string) error {
				if op == "ack_delivery" {
					ackCalls.Add(1)
					if ackFails.Add(-1) >= 0 {
						return errors.New("injected ack failure")
					}
				}
				return nil
			})
		}
	})
	b1Wait(t, "pending 投递完成", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-pending")
		return err == nil && ok && d.State == deliveryStateDone
	})
	sends := runner.snapshot(func(r *b1Runner) []string { return r.sends })
	if len(sends) != 1 {
		t.Fatalf("发前崩溃恢复应恰好投递 1 次，实际 %d: %v", len(sends), sends)
	}
	if !strings.Contains(sends[0], token) {
		t.Fatalf("投递消息应携带 send_token，实际=%q", sends[0])
	}
	if ackCalls.Load() < 2 {
		t.Fatalf("ack 写库失败后应仅重试落库，实际 ack 调用=%d", ackCalls.Load())
	}
}

func TestB1StartupPendingFailureMarksFailed(t *testing.T) {
	runner := &b1Runner{onRun: func(context.Context, string) error { return errors.New("start failed") }}
	root := t.TempDir()
	rawStore := mustOpenTestStore(t, root)
	if err := rawStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	bot := protocol.Bot{ID: "b1-fail", Name: "Fail", AgentID: protocol.BuiltinAgents()[0].ID, IsLead: true, WorkspacePath: filepath.Join(root, "bots", "b1-fail"), CreatedAt: now}
	if err := rawStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	th := protocol.Thread{ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		Session: protocol.ThreadSession{Integration: string(protocol.IntegrationClaudeCode), ExternalID: "ext-fail", State: protocol.ThreadSessionBound}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now}
	if err := rawStore.UpsertThread(th); err != nil {
		t.Fatal(err)
	}
	task := b1RunningTask("task-fail", bot, bot.ID)
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, Message: "will fail", SendToken: "tok-f", RetryEpoch: 1, BotID: bot.ID}
	seedB1TaskDelivery(t, rawStore, task, store.Delivery{ID: "dlv-fail", ThreadID: bot.ID, Kind: deliveryKindDeliver, TaskID: task.ID, RefID: "1", SendToken: "tok-f", State: deliveryStatePending}, payload)
	eng := newB1EngineAt(t, root, runner, nil, nil)
	b1Wait(t, "启动失败 pending→failed", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-fail")
		return err == nil && ok && d.State == deliveryStateFailed
	})
	got, ok := eng.store.FindTaskByID(bot.ID, task.ID)
	if !ok || got.Status != protocol.TaskStatusFailed || got.ErrorMessage == nil {
		t.Fatalf("启动失败任务应标 failed 并带错误信息: %+v", got)
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
		t.Fatal("启动失败不得发送消息")
	}
}

func TestB1ConfirmSendingBySendTokenNoResend(t *testing.T) {
	runner := &b1Runner{}
	root := t.TempDir()
	rawStore := mustOpenTestStore(t, root)
	if err := rawStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	bot := protocol.Bot{ID: "b1-confirm", Name: "C", AgentID: protocol.BuiltinAgents()[0].ID, IsLead: true, WorkspacePath: filepath.Join(root, "bots", "b1-confirm"), CreatedAt: now}
	if err := rawStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	term := protocol.ThreadTerminalName(bot.ID, 1)
	th := protocol.Thread{ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID, Generation: 1,
		Run:     &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: now},
		Session: protocol.ThreadSession{Integration: string(protocol.IntegrationClaudeCode), ExternalID: "ext-c", State: protocol.ThreadSessionBound}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now}
	if err := rawStore.UpsertThread(th); err != nil {
		t.Fatal(err)
	}
	task := b1RunningTask("task-confirm", bot, bot.ID)
	token := "tok-confirm"
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, Message: "sent-before-crash", SendToken: token, RetryEpoch: 1, BotID: bot.ID}
	seedB1TaskDelivery(t, rawStore, task, store.Delivery{ID: "dlv-confirm", ThreadID: bot.ID, Kind: deliveryKindDeliver, TaskID: task.ID, RefID: "1", SendToken: token, State: deliveryStateSending, Attempt: 1, Generation: 1}, payload)
	runner.onRead = func(context.Context, string) (string, error) {
		return "old output\n<lulubot send=\"" + token + "\" task=\"task-confirm\">x</lulubot>\n", nil
	}
	eng := newB1EngineAt(t, root, runner, nil, nil)
	b1Wait(t, "依赖 send_token 判 done", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-confirm")
		return err == nil && ok && d.State == deliveryStateDone
	})
	if got := runner.snapshot(func(r *b1Runner) []string { return r.sends }); len(got) != 0 {
		for _, msg := range got {
			if strings.Contains(msg, "tok-confirm") {
				rows, _ := b1DeliveriesForThread(eng.store, bot.ID)
				t.Fatalf("凭 send_token 确认已送达时不得重发原消息: sends=%v rows=%+v calls=%v", got, rows, runner.calls)
			}
		}
	}
	rows, _ := b1DeliveriesForThread(eng.store, bot.ID)
	deliverRows := 0
	for _, d := range rows {
		if d.Kind == deliveryKindDeliver {
			deliverRows++
			if d.State != deliveryStateDone {
				t.Fatalf("deliver 行应 done: %+v", d)
			}
		}
	}
	if deliverRows != 1 {
		t.Fatalf("确认完成不应产生重复 deliver 行: %+v", rows)
	}
}

func TestB1ConfirmSendingFollowupIndeterminateCreatesFailedTask(t *testing.T) {
	runner := &b1Runner{}
	root := t.TempDir()
	rawStore := mustOpenTestStore(t, root)
	if err := rawStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	bot := protocol.Bot{ID: "b1-fu", Name: "FU", AgentID: protocol.BuiltinAgents()[0].ID, IsLead: true, WorkspacePath: filepath.Join(root, "bots", "b1-fu"), CreatedAt: now}
	if err := rawStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	term := protocol.ThreadTerminalName(bot.ID, 1)
	th := protocol.Thread{ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID, Generation: 1,
		Run:     &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: now},
		Session: protocol.ThreadSession{Integration: string(protocol.IntegrationClaudeCode), ExternalID: "ext-fu", State: protocol.ThreadSessionBound}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now}
	if err := rawStore.UpsertThread(th); err != nil {
		t.Fatal(err)
	}
	fu := protocol.TaskFollowUp{ID: "fu-1", Prompt: "追问内容", CreatedAt: now}
	task := b1RunningTask("task-fu", bot, bot.ID)
	task.FollowUps = []protocol.TaskFollowUp{fu}
	turnBefore := 2
	token := "tok-fu"
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, FollowUpID: fu.ID, FollowUp: &fu, Message: "追问", SendToken: token, RetryEpoch: 0, BotID: bot.ID}
	seedB1TaskDelivery(t, rawStore, task, store.Delivery{ID: "dlv-fu", ThreadID: bot.ID, Kind: deliveryKindFollowup, TaskID: task.ID, RefID: fu.ID, SendToken: token, State: deliveryStateSending, Attempt: 1, Generation: 1, TurnBefore: &turnBefore}, payload)
	runner.onRead = func(context.Context, string) (string, error) {
		return "working screen without token", nil
	}
	eng := newB1EngineAt(t, root, runner, nil, nil)
	b1Wait(t, "追问发送中不明", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-fu")
		return err == nil && ok && d.State == deliveryStateIndeterminate
	})
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
		t.Fatal("发送中不明追问绝不可重发")
	}
	var failedTasks []protocol.DispatchTask
	var orig *protocol.DispatchTask
	for _, tk := range eng.store.LoadTasks() {
		if tk.ID == task.ID {
			cp := tk
			orig = &cp
		} else if tk.Status == protocol.TaskStatusFailed && tk.ErrorMessage != nil && strings.Contains(*tk.ErrorMessage, "服务重启时") {
			failedTasks = append(failedTasks, tk)
		}
	}
	if len(failedTasks) != 1 {
		t.Fatalf("应生成 1 条可重试 failed 追问任务，实际 %+v", eng.store.LoadTasks())
	}
	if orig == nil || len(orig.FollowUps) != 0 || orig.AwaitTurnAfter == nil || *orig.AwaitTurnAfter != turnBefore {
		t.Fatalf("原任务应移出追问并按 TurnBefore 恢复基线: %+v", orig)
	}
}

func TestB1CanceledSendingFollowupRestartIndeterminateKeepsCancelled(t *testing.T) {
	runner := &b1Runner{onRead: func(context.Context, string) (string, error) { return "no token", nil }}
	root := t.TempDir()
	rawStore := mustOpenTestStore(t, root)
	if err := rawStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	bot := protocol.Bot{ID: "b1-cancel-fu", Name: "CF", AgentID: protocol.BuiltinAgents()[0].ID, IsLead: true, WorkspacePath: filepath.Join(root, "bots", "b1-cancel-fu"), CreatedAt: now}
	if err := rawStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	term := protocol.ThreadTerminalName(bot.ID, 1)
	th := protocol.Thread{ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID, Generation: 1,
		Run:     &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: now},
		Session: protocol.ThreadSession{Integration: string(protocol.IntegrationClaudeCode), ExternalID: "ext-cf", State: protocol.ThreadSessionBound}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now}
	if err := rawStore.UpsertThread(th); err != nil {
		t.Fatal(err)
	}
	fu := protocol.TaskFollowUp{ID: "fu-cancel", Prompt: "被取消的追问", CreatedAt: now}
	task := b1RunningTask("task-cancel-fu", bot, bot.ID)
	task.Status = protocol.TaskStatusCancelled
	task.FollowUps = []protocol.TaskFollowUp{fu}
	token := "tok-cancel-fu"
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, FollowUpID: fu.ID, FollowUp: &fu, Message: "被取消的追问", SendToken: token, RetryEpoch: 0, BotID: bot.ID, ReconcileOnly: true}
	seedB1TaskDelivery(t, rawStore, task, store.Delivery{ID: "dlv-cancel-fu", ThreadID: bot.ID, Kind: deliveryKindFollowup, TaskID: task.ID, RefID: fu.ID, SendToken: token, State: deliveryStateSending, Attempt: 1, Generation: 1}, payload)
	eng := newB1EngineAt(t, root, runner, nil, nil)
	b1Wait(t, "取消后 sending 追问对账不明", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-cancel-fu")
		return err == nil && ok && d.State == deliveryStateIndeterminate
	})
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
		t.Fatal("取消后的发送中追问绝不重发")
	}
	var orig *protocol.DispatchTask
	failedCount := 0
	for _, tk := range eng.store.LoadTasks() {
		if tk.ID == task.ID {
			cp := tk
			orig = &cp
		} else if tk.Status == protocol.TaskStatusFailed {
			failedCount++
		}
	}
	if orig == nil || orig.Status != protocol.TaskStatusCancelled {
		t.Fatalf("原任务应保持 cancelled: %+v", orig)
	}
	if failedCount != 1 {
		t.Fatalf("应对账生成 1 条 failed 追问任务，实际 tasks=%+v", eng.store.LoadTasks())
	}
}

func TestB1ConfirmQueryFailureRetriesIndependentlyWithoutReplay(t *testing.T) {
	var reads atomic.Int32
	runner := &b1Runner{}
	runner.onRead = func(context.Context, string) (string, error) {
		reads.Add(1)
		return "", errors.New("hc read failed")
	}
	root := t.TempDir()
	rawStore := mustOpenTestStore(t, root)
	if err := rawStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	now := protocol.NowTimestamp()
	bot := protocol.Bot{ID: "b1-retry", Name: "R", AgentID: protocol.BuiltinAgents()[0].ID, IsLead: true, WorkspacePath: filepath.Join(root, "bots", "b1-retry"), CreatedAt: now}
	if err := rawStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	term := protocol.ThreadTerminalName(bot.ID, 1)
	th := protocol.Thread{ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID, Generation: 1,
		Run:     &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: now},
		Session: protocol.ThreadSession{Integration: string(protocol.IntegrationClaudeCode), ExternalID: "ext-r", State: protocol.ThreadSessionBound}, CreatedAt: now, UpdatedAt: now, LastActiveAt: now}
	if err := rawStore.UpsertThread(th); err != nil {
		t.Fatal(err)
	}
	task := b1RunningTask("task-retry", bot, bot.ID)
	token := "tok-retry"
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, Message: "m", SendToken: token, RetryEpoch: 1, BotID: bot.ID}
	seedB1TaskDelivery(t, rawStore, task, store.Delivery{ID: "dlv-retry", ThreadID: bot.ID, Kind: deliveryKindDeliver, TaskID: task.ID, RefID: "1", SendToken: token, State: deliveryStateSending, Attempt: 1, Generation: 1}, payload)
	eng := newB1EngineAt(t, root, runner, nil, func(e *Engine) { e.confirmRetryDelay = time.Millisecond })
	b1Wait(t, "查询失败重查后 indeterminate", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-retry")
		return err == nil && ok && d.State == deliveryStateIndeterminate
	})
	if got := reads.Load(); got != int32(1+confirmQueryMaxRetries) {
		t.Fatalf("查询失败应独立重查 %d 次，实际总查询=%d", confirmQueryMaxRetries, got)
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
		t.Fatal("查询失败收口 indeterminate 不得重发")
	}
}

func TestB1KeysFingerprintMismatchRejected(t *testing.T) {
	runner := &b1Runner{}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	term := protocol.ThreadTerminalName(bot.ID, 1)
	eng.doSync(func() {
		_, _, _ = eng.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
			cur.Generation = 1
			cur.Run = &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning}
			return true
		})
	})
	msg := "确认执行"
	since := protocol.NewTimestamp(time.Now())
	stA := protocol.BotRuntimeStatus{State: protocol.BotStateBlocked, Blocked: &protocol.BotBlockedPrompt{Kind: "permission", Message: &msg}, StatusSince: &since, Turn: intPtrCopy(intPtr(3))}
	stB := stA
	other := "另一请求"
	stB.Blocked = &protocol.BotBlockedPrompt{Kind: "permission", Message: &other}
	eng.doSync(func() {
		eng.threadStatuses[bot.ID] = stA
		eng.answerBlocked(bot.ID, "yes")
		eng.threadStatuses[bot.ID] = stB
	})
	b1Wait(t, "keys 指纹不符被 superseded", func() bool {
		rows, err := eng.store.ListOpenDeliveries(bot.ID)
		if err != nil || len(rows) > 0 {
			return false
		}
		all, _ := eng.store.ListDeliveriesForTask("")
		_ = all
		raw, err := b1DeliveriesForThread(eng.store, bot.ID)
		if err != nil {
			return false
		}
		for _, d := range raw {
			if d.Kind == deliveryKindKeys && d.State == deliveryStateSuperseded {
				return true
			}
		}
		return false
	})
	if runner.count("keys")+runner.count("send") != 0 {
		t.Fatalf("指纹不符不得发送按键/作答，实际 keys=%v sends=%v", runner.keys, runner.sends)
	}
}

func intPtr(v int) *int { return &v }

func b1InstallRunningThread(t *testing.T, eng *Engine, bot protocol.Bot) protocol.Thread {
	t.Helper()
	term := protocol.ThreadTerminalName(bot.ID, 1)
	var out protocol.Thread
	eng.doSync(func() {
		th, _, _ := eng.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
			cur.Generation = 1
			cur.Run = &protocol.ThreadRun{Generation: 1, TerminalName: term, State: protocol.ThreadRunRunning, StartedAt: protocol.NowTimestamp()}
			return true
		})
		since := protocol.NowTimestamp()
		eng.threadStatuses[bot.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateIdle, StatusSince: &since, Turn: intPtr(1)}
		out = th
	})
	return out
}

func b1LatestTask(t *testing.T, eng *Engine, threadID string) protocol.DispatchTask {
	t.Helper()
	var latest protocol.DispatchTask
	found := false
	eng.doSync(func() {
		for _, tk := range eng.tasks {
			if tk.ThreadID == threadID && !found {
				latest = tk
				found = true
			}
		}
	})
	if !found {
		t.Fatalf("未找到话题 %s 的任务", threadID)
	}
	return latest
}

func b1InsertPendingDelivery(t *testing.T, eng *Engine, task protocol.DispatchTask, payload deliveryPayload, dedupSuffix string) {
	t.Helper()
	var insertErr error
	eng.doSync(func() {
		if err := eng.upsertTaskLocked(task); err != nil {
			insertErr = err
			return
		}
		insertErr = eng.commitLocked(func(s *txSession) error {
			_, err := s.InsertDelivery(store.Delivery{
				ID: newDeliveryID(), ThreadID: task.ThreadID, Kind: deliveryKindDeliver, Priority: deliveryPriorityNormal,
				TaskID: task.ID, RefID: dedupSuffix,
				DedupKey:  fmt.Sprintf("%s:deliver:%s:%s", task.ThreadID, task.ID, dedupSuffix),
				SendToken: payload.SendToken, State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			})
			return err
		})
		if insertErr == nil {
			eng.kickThreadWorkerLocked(task.ThreadID)
		}
	})
	if insertErr != nil {
		t.Fatalf("插入 pending 投递失败: %v", insertErr)
	}
}

func TestB1ControlPreemptsStuckMessageAttempt(t *testing.T) {
	sendEntered := make(chan struct{}, 1)
	runner := &b1Runner{}
	runner.onSend = func(ctx context.Context, _, _ string) (string, error) {
		select {
		case sendEntered <- struct{}{}:
		default:
		}
		<-ctx.Done()
		return "", ctx.Err()
	}
	eng, _ := newB1Engine(t, runner, func(e *Engine) { e.preemptTimeout = 200 * time.Millisecond })
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	if err := eng.dispatchUserMessage(bot.ID, bot, "stuck", "stuck", nil, nil, false); err != nil {
		t.Fatal(err)
	}
	select {
	case <-sendEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("消息发送未开始")
	}
	task := b1LatestTask(t, eng, bot.ID)
	if err := eng.cancelTask(task); err != nil {
		t.Fatal(err)
	}
	b1Wait(t, "取消后 control interrupt 立即执行", func() bool {
		return runner.count("interrupt") == 1
	})
	b1Wait(t, "任务已取消", func() bool {
		got, ok := eng.store.FindTaskByID(bot.ID, task.ID)
		return ok && got.Status == protocol.TaskStatusCancelled
	})
	rows, err := b1DeliveriesForThread(eng.store, bot.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range rows {
		if d.Kind == deliveryKindDeliver && d.State == deliveryStatePending || d.Kind == deliveryKindDeliver && d.State == deliveryStateSending {
			t.Fatalf("取消后旧 deliver 行不得保持未决: %+v", d)
		}
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 1 {
		t.Fatal("被抢占的旧消息不得重发")
	}
}

func TestB1PreemptTimeoutIsolatesOldWorkerAndForcesStop(t *testing.T) {
	sendEntered := make(chan struct{}, 1)
	releaseSend := make(chan struct{})
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(releaseSend) }) }
	defer release()
	runner := &b1Runner{}
	runner.onSend = func(ctx context.Context, _, _ string) (string, error) {
		select {
		case sendEntered <- struct{}{}:
		default:
		}
		<-releaseSend
		return `{"turn":3,"status":"idle"}`, nil
	}
	eng, _ := newB1Engine(t, runner, func(e *Engine) { e.preemptTimeout = 40 * time.Millisecond })
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	if err := eng.dispatchUserMessage(bot.ID, bot, "stuck-ignore-ctx", "stuck-ignore-ctx", nil, nil, false); err != nil {
		t.Fatal(err)
	}
	select {
	case <-sendEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("消息发送未开始")
	}
	if err := eng.enqueueStopThread(bot.ID, 1, true, "test-force"); err != nil {
		t.Fatal(err)
	}
	b1Wait(t, "超时隔离旧代后由新 Worker 执行强停", func() bool {
		if runner.count("kill") < 1 {
			return false
		}
		cleared := false
		eng.doSync(func() {
			th, _, ok := eng.findThreadLocked(bot.ID)
			cleared = ok && th.Run == nil
		})
		return cleared
	})
	release()
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 1 {
		t.Fatalf("旧代被隔离后不得再次发送消息: %v", runner.sends)
	}
}

func TestB1StopForceFailureKeepsBarrierAndRetriesBeforeMessage(t *testing.T) {
	var kills atomic.Int32
	var kill1, kill2 chan struct{} = make(chan struct{}), make(chan struct{})
	runner := &b1Runner{}
	runner.onKill = func(_ context.Context, _ string, call int) error {
		kills.Add(1)
		if call == 1 {
			close(kill1)
			return errors.New("kill failed")
		}
		select {
		case <-kill2:
		default:
			close(kill2)
		}
		return nil
	}
	eng, _ := newB1Engine(t, runner, func(e *Engine) { e.stopRetryBaseDelay = 10 * time.Millisecond })
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	term := protocol.ThreadTerminalName(bot.ID, 1)
	runner.mu.Lock()
	runner.lsTerminals = []map[string]any{{"name": term, "state": "live"}}
	runner.mu.Unlock()
	if err := eng.enqueueStopThread(bot.ID, 1, true, "force-fail"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-kill1:
	case <-time.After(3 * time.Second):
		t.Fatal("首次强停未执行")
	}
	b1Wait(t, "强停失败行回到 pending 保持屏障", func() bool {
		rows, err := b1DeliveriesForThread(eng.store, bot.ID)
		if err != nil {
			return false
		}
		for _, d := range rows {
			if d.Kind == deliveryKindStop && d.State == deliveryStatePending {
				return true
			}
		}
		return false
	})
	task := protocol.DispatchTask{
		ID: "task-after-stop", BotID: bot.ID, BotName: bot.Name, Prompt: "after", ThreadID: bot.ID,
		CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusRunning, FollowUps: []protocol.TaskFollowUp{},
	}
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, Message: "after-stop-msg", SendToken: "tok-after", RetryEpoch: 1, BotID: bot.ID}
	b1InsertPendingDelivery(t, eng, task, payload, "1")
	select {
	case <-kill2:
	case <-time.After(3 * time.Second):
		t.Fatal("强停未按退避重试成功")
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
		t.Fatal("强停屏障期间普通消息不得插队发送")
	}
	b1Wait(t, "强停成功后放行普通消息", func() bool {
		return len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) == 1
	})
	if !strings.Contains(runner.snapshot(func(r *b1Runner) []string { return r.sends })[0], "after-stop-msg") {
		t.Fatal("强停后应发送等待中的普通消息")
	}
}

func TestB1StopIfIdleInvalidRestoresRunAndDoesNotBlockMessage(t *testing.T) {
	runner := &b1Runner{}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th := b1InstallRunningThread(t, eng, bot)
	task := protocol.DispatchTask{
		ID: "task-ifidle", BotID: bot.ID, BotName: bot.Name, Prompt: "msg", ThreadID: th.ID,
		CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusRunning, FollowUps: []protocol.TaskFollowUp{},
	}
	payload := deliveryPayload{TaskID: task.ID, ThreadID: th.ID, Message: "ifidle-message", SendToken: "tok-ifidle", RetryEpoch: 1, BotID: bot.ID}
	eng.doSync(func() {
		if err := eng.upsertTaskLocked(task); err != nil {
			t.Errorf("写入任务失败: %v", err)
			return
		}
		if err := eng.commitLocked(func(s *txSession) error {
			if _, err := s.InsertDelivery(store.Delivery{
				ID: newDeliveryID(), ThreadID: th.ID, Kind: deliveryKindDeliver, TaskID: task.ID, RefID: "1",
				DedupKey: fmt.Sprintf("%s:deliver:%s:1", th.ID, task.ID), SendToken: payload.SendToken,
				State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
			}); err != nil {
				return err
			}
			return eng.enqueueStopTxLocked(s, th.ID, 1, false, "idle-invalid", timeNowMs(eng))
		}); err != nil {
			t.Errorf("入队 ifIdle 失败: %v", err)
			return
		}
		eng.kickThreadWorkerLocked(th.ID)
	})
	b1Wait(t, "ifIdle 作废恢复 running 并放行消息", func() bool {
		return len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) == 1
	})
	rows, _ := b1DeliveriesForThread(eng.store, th.ID)
	stopSuperseded := false
	for _, d := range rows {
		if d.Kind == deliveryKindStop && d.State == deliveryStateSuperseded {
			stopSuperseded = true
		}
	}
	if !stopSuperseded {
		t.Fatalf("ifIdle 行应被作废: %+v", rows)
	}
	eng.doSync(func() {
		cur, _, _ := eng.findThreadLocked(th.ID)
		if cur.Run == nil || cur.Run.State != protocol.ThreadRunRunning {
			t.Errorf("ifIdle 作废后 Run.State 应恢复 running: %+v", cur.Run)
		}
	})
}

func TestB1FollowupReplyCreatesNewQueuedTaskAndCancelDoesNotRevive(t *testing.T) {
	t.Run("reply creates new task", func(t *testing.T) {
		runner := &b1Runner{}
		eng, _ := newB1Engine(t, runner, nil)
		bot, err := eng.createLead(protocol.BuiltinAgents()[0])
		if err != nil {
			t.Fatal(err)
		}
		now := protocol.NowTimestamp()
		fu := protocol.TaskFollowUp{ID: "fu-reply", Prompt: "新追问", CreatedAt: now}
		replyText := "已回复"
		task := b1RunningTask("task-orig-reply", bot, bot.ID)
		task.Status = protocol.TaskStatusCompleted
		task.Reply = &protocol.TaskReply{Text: replyText}
		task.FollowUps = []protocol.TaskFollowUp{fu}
		payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, FollowUpID: fu.ID, FollowUp: &fu, Message: "新追问", SendToken: "tok-fu-r", RetryEpoch: 0, BotID: bot.ID}
		var insertErr error
		eng.doSync(func() {
			if err := eng.upsertTaskLocked(task); err != nil {
				insertErr = err
				return
			}
			insertErr = eng.commitLocked(func(s *txSession) error {
				_, err := s.InsertDelivery(store.Delivery{
					ID: newDeliveryID(), ThreadID: bot.ID, Kind: deliveryKindFollowup, TaskID: task.ID, RefID: fu.ID,
					DedupKey: fmt.Sprintf("%s:followup:%s:%s", bot.ID, task.ID, fu.ID), SendToken: payload.SendToken,
					State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
				})
				return err
			})
			eng.kickThreadWorkerLocked(bot.ID)
		})
		if insertErr != nil {
			t.Fatal(insertErr)
		}
		b1Wait(t, "追问遇回复生成新任务", func() bool {
			for _, tk := range eng.store.LoadTasks() {
				if tk.ID != task.ID && tk.Prompt == "新追问" {
					return true
				}
			}
			return false
		})
		b1Wait(t, "新追问任务被正常投递", func() bool {
			for _, msg := range runner.snapshot(func(r *b1Runner) []string { return r.sends }) {
				if strings.Contains(msg, "新追问") {
					return true
				}
			}
			return false
		})
		orig, _ := eng.store.FindTaskByID(bot.ID, task.ID)
		if orig.Status != protocol.TaskStatusCompleted || len(orig.FollowUps) != 0 {
			t.Fatalf("原任务应保持 completed 且移出追问: %+v", orig)
		}
	})
	t.Run("cancel does not revive", func(t *testing.T) {
		runner := &b1Runner{}
		eng, _ := newB1Engine(t, runner, nil)
		bot, err := eng.createLead(protocol.BuiltinAgents()[0])
		if err != nil {
			t.Fatal(err)
		}
		now := protocol.NowTimestamp()
		fu := protocol.TaskFollowUp{ID: "fu-cancel", Prompt: "不该复活", CreatedAt: now}
		task := b1RunningTask("task-orig-cancel", bot, bot.ID)
		task.Status = protocol.TaskStatusCancelled
		task.FollowUps = []protocol.TaskFollowUp{fu}
		payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, FollowUpID: fu.ID, FollowUp: &fu, Message: "不该复活", SendToken: "tok-fu-c", RetryEpoch: 0, BotID: bot.ID}
		var insertErr error
		eng.doSync(func() {
			if err := eng.upsertTaskLocked(task); err != nil {
				insertErr = err
				return
			}
			insertErr = eng.commitLocked(func(s *txSession) error {
				_, err := s.InsertDelivery(store.Delivery{
					ID: newDeliveryID(), ThreadID: bot.ID, Kind: deliveryKindFollowup, TaskID: task.ID, RefID: fu.ID,
					DedupKey: fmt.Sprintf("%s:followup:%s:%s", bot.ID, task.ID, fu.ID), SendToken: payload.SendToken,
					State: deliveryStatePending, Payload: marshalDeliveryPayload(payload),
				})
				return err
			})
			eng.kickThreadWorkerLocked(bot.ID)
		})
		if insertErr != nil {
			t.Fatal(insertErr)
		}
		b1Wait(t, "追问随取消任务作废", func() bool {
			rows, _ := b1DeliveriesForThread(eng.store, bot.ID)
			for _, d := range rows {
				if d.Kind == deliveryKindFollowup && d.State == deliveryStateSuperseded {
					return true
				}
			}
			return false
		})
		tasks := eng.store.LoadTasks()
		if len(tasks) != 1 || tasks[0].Status != protocol.TaskStatusCancelled || len(tasks[0].FollowUps) != 0 {
			t.Fatalf("取消任务不得复活追问或新建任务: %+v", tasks)
		}
		if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
			t.Fatal("已取消任务的追问不得发送")
		}
	})
}

func TestB1ScheduleLastRoundPausedManualAndPauseResumeNoRevive(t *testing.T) {
	runner := &b1Runner{}
	var nowMu sync.Mutex
	now := time.Date(2026, 12, 28, 10, 0, 0, 0, time.UTC)
	clock := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return now
	}
	root := t.TempDir()
	eng := newB1EngineAt(t, root, runner, clock, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	addSchedule := func(sc protocol.BotSchedule) {
		eng.doSync(func() {
			if err := eng.commitLocked(func(s *txSession) error { return s.UpsertSchedule(sc) }); err != nil {
				t.Errorf("写定时任务失败: %v", err)
			}
			eng.reloadSchedulesLocked(true, false)
		})
	}
	past := protocol.NewTimestamp(now.Add(-time.Minute))
	future := protocol.NewTimestamp(now.Add(time.Hour))
	// 1. once 最后一轮自动暂停也必须正常投递
	once := protocol.BotSchedule{
		ID: "sc-once", BotID: bot.ID, Name: "once", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &past},
		Prompt: "once-prompt-body", SessionMode: protocol.ScheduleSessionMain, Enabled: true, NextFireAt: &past, CreatedAt: protocol.NewTimestamp(now),
	}
	addSchedule(once)
	eng.scheduler.CheckDue(context.Background())
	b1Wait(t, "once 最后一轮投递", func() bool {
		return len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) >= 1
	})
	if !strings.Contains(runner.snapshot(func(r *b1Runner) []string { return r.sends })[0], "once-prompt-body") {
		t.Fatalf("once 最后一轮未携带完整指令: %v", runner.sends)
	}
	// 2. maxRuns 最后一轮自动暂停也不漏投
	two := 2
	maxRuns := protocol.BotSchedule{
		ID: "sc-max", BotID: bot.ID, Name: "max", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: ptrStr("0 9 * * *")},
		Prompt: "max-prompt-body", SessionMode: protocol.ScheduleSessionMain, Enabled: true, NextFireAt: &past, FireCount: 1, MaxRuns: &two, CreatedAt: protocol.NewTimestamp(now),
	}
	addSchedule(maxRuns)
	eng.scheduler.CheckDue(context.Background())
	b1Wait(t, "maxRuns 最后一轮投递", func() bool {
		return len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) >= 2
	})
	if !strings.Contains(runner.snapshot(func(r *b1Runner) []string { return r.sends })[1], "max-prompt-body") {
		t.Fatalf("maxRuns 最后一轮未携带完整指令: %v", runner.sends)
	}
	// 3. 暂停态手动运行正常投递
	paused := protocol.BotSchedule{
		ID: "sc-paused", BotID: bot.ID, Name: "paused", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &future},
		Prompt: "paused-manual-body", SessionMode: protocol.ScheduleSessionMain, Enabled: false, CreatedAt: protocol.NewTimestamp(now),
	}
	addSchedule(paused)
	if err := eng.scheduler.RunNow(context.Background(), paused.ID); err != nil {
		t.Fatalf("暂停态手动运行失败: %v", err)
	}
	b1Wait(t, "暂停态手动投递", func() bool {
		return len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) >= 3
	})
	foundManual := false
	for _, msg := range runner.snapshot(func(r *b1Runner) []string { return r.sends }) {
		if strings.Contains(msg, "paused-manual-body") {
			foundManual = true
		}
	}
	if !foundManual {
		t.Fatalf("暂停态手动运行应正常投递: %v", runner.sends)
	}
	// 4. 暂停作废旧批次，恢复后不复活旧批次（未实际发送的 pending 行保持 superseded）
	sched := protocol.BotSchedule{
		ID: "sc-pause", BotID: bot.ID, Name: "pause", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: ptrStr("0 9 * * *")},
		Prompt: "pause-body", SessionMode: protocol.ScheduleSessionMain, Enabled: true, NextFireAt: &future, CreatedAt: protocol.NewTimestamp(now),
	}
	addSchedule(sched)
	oldToken := "tok-old-batch"
	oldPayload := deliveryPayload{
		ThreadID: bot.ID, Message: "<lulubot send=\"" + oldToken + "\">old batch</lulubot>", SendToken: oldToken,
		BotID: bot.ID, ScheduleID: sched.ID, BatchID: "old-batch", PauseVersion: 0, Generation: 1,
	}
	eng.doSync(func() {
		if err := eng.commitLocked(func(s *txSession) error {
			_, err := s.InsertDelivery(store.Delivery{
				ID: "dlv-old-batch", ThreadID: bot.ID, Kind: deliveryKindSchedule, Priority: deliveryPriorityNormal,
				RefID: "old-batch", DedupKey: bot.ID + ":schedule:" + sched.ID + ":old-batch", SendToken: oldToken,
				State: deliveryStatePending, Payload: marshalDeliveryPayload(oldPayload),
			})
			return err
		}); err != nil {
			t.Errorf("写入旧批次失败: %v", err)
		}
	})
	if _, err := eng.scheduler.ToggleEnabled(sched.ID); err != nil {
		t.Fatalf("暂停失败: %v", err)
	}
	b1Wait(t, "暂停作废旧批次", func() bool {
		d, ok, err := eng.store.GetDelivery("dlv-old-batch")
		return err == nil && ok && d.State == deliveryStateSuperseded
	})
	if _, err := eng.scheduler.ToggleEnabled(sched.ID); err != nil {
		t.Fatalf("恢复失败: %v", err)
	}
	d, ok, err := eng.store.GetDelivery("dlv-old-batch")
	if err != nil || !ok || d.State != deliveryStateSuperseded {
		t.Fatalf("恢复后旧批次不得复活: %+v err=%v", d, err)
	}
	ver := eng.store.LoadSchedulePauseVersion(sched.ID)
	if ver != 1 {
		t.Fatalf("暂停应递增暂停版本到 1，实际 %d", ver)
	}
	countBefore := len(runner.snapshot(func(r *b1Runner) []string { return r.sends }))
	if countBefore != 3 {
		t.Fatalf("暂停/恢复不应触发旧批次投递，实际发送=%d: %v", countBefore, runner.sends)
	}
}
