package engine

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/group"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

func TestDerivedCleanupOwnership(t *testing.T) {
	e, _ := newAuditEngine(t)
	sid := "main-session"
	bot := protocol.Bot{ID: "lead-own", Name: "Lead", AgentID: "claude-code", HerdrSessionName: "bot-lead-own", SessionID: &sid}
	sc := protocol.BotSchedule{ID: "plan-own", BotID: bot.ID, SessionMode: protocol.ScheduleSessionIsolated, SessionEpoch: 1}
	e.doSync(func() {
		e.bots = []protocol.Bot{bot}
		e.schedules = []protocol.BotSchedule{sc}
	})
	if !e.pendingCleanupOwnerValid(pendingTerminalCleanup{OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(bot)}) {
		t.Fatalf("主会话归属校验应通过")
	}
	schedSess := adapter.ScheduleSession(bot, sc, false)
	if !e.pendingCleanupOwnerValid(pendingTerminalCleanup{
		OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(schedSess), ScheduleID: sc.ID, ScheduleEpoch: sc.SessionEpoch,
	}) {
		t.Fatalf("同 Bot 同计划同代次的独立定时会话归属应通过")
	}
	if e.pendingCleanupOwnerValid(pendingTerminalCleanup{
		OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(schedSess), ScheduleID: sc.ID, ScheduleEpoch: sc.SessionEpoch + 1,
	}) {
		t.Fatalf("计划已轮换代次后旧独立定时会话待清理应被拒绝")
	}
	grpSess := group.GroupSession(bot, "group-own", false)
	if !e.pendingCleanupOwnerValid(pendingTerminalCleanup{
		OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(grpSess), GroupID: "group-own",
	}) {
		t.Fatalf("群派生会话归属应按群派生规则通过")
	}
	if e.pendingCleanupOwnerValid(pendingTerminalCleanup{
		OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(grpSess), GroupID: "other-group",
	}) {
		t.Fatalf("群派生依据不一致时应拒绝")
	}
	// 未携带 GroupID 时严格只比较当前主会话 ID，不得把派生 UUID 当主会话放行
	if e.pendingCleanupOwnerValid(pendingTerminalCleanup{OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(grpSess)}) {
		t.Fatalf("未携带 GroupID 的派生会话待清理应被拒绝")
	}
}

func TestCleanupRejectsOldPrimaryUUID(t *testing.T) {
	e, _ := newAuditEngine(t)
	oldID, curID := util.NewUUID(), util.NewUUID()
	e.doSync(func() {
		e.bots = []protocol.Bot{{ID: "bot-uuid", SessionID: &curID}}
	})
	if e.pendingCleanupOwnerValid(pendingTerminalCleanup{OwnerBotID: "bot-uuid", ExpectedSessionID: oldID}) {
		t.Fatalf("旧主会话 UUID 不应被当作有效归属")
	}
	if !e.pendingCleanupOwnerValid(pendingTerminalCleanup{OwnerBotID: "bot-uuid", ExpectedSessionID: curID}) {
		t.Fatalf("当前主会话 UUID 应通过归属校验")
	}
}

func TestStaleStoppingNoKill(t *testing.T) {
	e, st := newAuditEngine(t)
	_, _, err := st.UpsertBoardState("root-stale-stop", func(state *store.BoardState) bool {
		state.Subagents = map[string]store.SubagentWatch{
			"sub-stale": {SubagentID: "sub-stale", LaunchID: "new", Starting: false},
		}
		return true
	})
	if err != nil {
		t.Fatalf("构造登记失败: %v", err)
	}
	runner := &blockingCleanupRunner{entered: make(chan struct{}), release: make(chan struct{})}
	close(runner.release)
	e.runtime = rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: "/bin/sh", SessionName: "mock"})
	if err := e.finishStoppingSubagent(context.Background(), "sub-stale", "root-stale-stop", "old"); err != nil {
		t.Fatalf("过期 Stopping 快照应直接返回不报错: %v", err)
	}
	if got := runner.calls.Load(); got != 0 {
		t.Fatalf("过期 Stopping 快照不得调用 StopTerminal，实际 kill %d 次", got)
	}
	// 同一 LaunchID 但已不再处于 Stopping 的旧快照同样不得 kill
	if _, _, err := st.UpdateBoardState("root-stale-stop", func(state *store.BoardState) bool {
		w := state.Subagents["sub-stale"]
		w.LaunchID = "same"
		w.Stopping = false
		state.Subagents["sub-stale"] = w
		return true
	}); err != nil {
		t.Fatalf("更新登记失败: %v", err)
	}
	if err := e.finishStoppingSubagent(context.Background(), "sub-stale", "root-stale-stop", "same"); err != nil {
		t.Fatalf("非 Stopping 快照应直接返回不报错: %v", err)
	}
	if got := runner.calls.Load(); got != 0 {
		t.Fatalf("非 Stopping 登记不得调用 StopTerminal，实际 kill %d 次", got)
	}
}

func TestPendingTokenClear(t *testing.T) {
	e, _ := newAuditEngine(t)
	e.doSync(func() {
		e.pendingTerminalCleanups["term-token"] = pendingTerminalCleanup{Token: "new-token"}
	})
	if e.clearPendingTerminalCleanupForToken("term-token", "old-token") {
		t.Fatalf("旧清理标识不应清除新的待清理记录")
	}
	e.doSync(func() {
		if _, ok := e.pendingTerminalCleanups["term-token"]; !ok {
			t.Fatalf("新待清理记录应保留")
		}
	})
	if !e.clearPendingTerminalCleanupForToken("term-token", "new-token") {
		t.Fatalf("匹配标识应清除待清理记录")
	}
}

func TestWatchLaunchIDGuards(t *testing.T) {
	e, st := newAuditEngine(t)
	e.clock = func() time.Time { return time.Now().UTC() }
	caller := protocol.Bot{ID: "caller-1", Name: "Caller"}
	rootID := "root-guard-001"
	launch1, err := e.registerAsyncSubagentWatch(caller, "sub-guard", "codex", "/tmp", rootID, "", "")
	if err != nil || launch1 == "" {
		t.Fatalf("首次登记应成功: launch=%q err=%v", launch1, err)
	}
	if _, err := e.registerAsyncSubagentWatch(caller, "sub-guard", "codex", "/tmp", rootID, "", ""); err == nil {
		t.Fatalf("同名活登记不得被覆盖")
	}
	state, _ := st.LoadBoardState(rootID)
	if state.Subagents["sub-guard"].LaunchID != launch1 {
		t.Fatalf("活登记启动标识不应被覆盖: %+v", state.Subagents["sub-guard"])
	}
	if err := e.unregisterAsyncSubagentWatch("sub-guard", rootID, "other-launch"); err == nil {
		t.Fatalf("启动标识不匹配时注销应返回错误")
	}
	state, _ = st.LoadBoardState(rootID)
	if state.Subagents["sub-guard"].Completed {
		t.Fatalf("启动标识不匹配时不应注销登记")
	}
	if err := e.unregisterAsyncSubagentWatch("sub-guard", rootID, launch1); err != nil {
		t.Fatalf("匹配启动标识注销应成功: %v", err)
	}
	state, _ = st.LoadBoardState(rootID)
	if !state.Subagents["sub-guard"].Completed {
		t.Fatalf("注销后登记应标记 Completed")
	}

	// 注销写盘失败应返回错误
	launch2, err := e.registerAsyncSubagentWatch(caller, "sub-guard-2", "codex", "/tmp", rootID, "", "")
	if err != nil {
		t.Fatalf("登记第二个子代理失败: %v", err)
	}
	boardDir := filepath.Join(e.store.RootDir(), "bots", store.BotsSharedDirName, rootID)
	if err := os.Chmod(boardDir, 0o555); err != nil {
		t.Fatalf("设置只读目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(boardDir, 0o755) })
	if err := e.unregisterAsyncSubagentWatch("sub-guard-2", rootID, launch2); err == nil {
		t.Fatalf("注销写盘失败应返回错误")
	}
	_ = os.Chmod(boardDir, 0o755)
	state, _ = st.LoadBoardState(rootID)
	if state.Subagents["sub-guard-2"].Completed {
		t.Fatalf("注销失败不应提前标记 Completed")
	}
}

func TestColdStartEnvelopeFinalMessages(t *testing.T) {
	e := &Engine{store: store.NewFileStore(t.TempDir())}
	bot := protocol.Bot{ID: "bot-envelope"}
	task := protocol.DispatchTask{
		ID:     "task-envelope",
		BotID:  bot.ID,
		Prompt: "ORIGINAL_7",
		FollowUps: []protocol.TaskFollowUp{
			{ID: "fu-1", Prompt: "FIRST_8"},
			{ID: "fu-2", Prompt: "SECOND_9"},
		},
	}
	checkCounts := func(label, got string) {
		t.Helper()
		for _, word := range []string{"ORIGINAL_7", "FIRST_8", "SECOND_9"} {
			if n := strings.Count(got, word); n != 1 {
				t.Fatalf("%s 中 %s 出现 %d 次，期望 1 次:\n%s", label, word, n, got)
			}
		}
	}
	// 提醒：保留未答原题与全部历史追问题，顺序一致
	reminderMsg := formatReplyReminderEnvelope(task, nil)
	reminder := e.augmentColdStartMessage(bot, reminderMsg, e.coldStartHistoryInputForSend(task, coldStartEnvelopeReminder, ""))
	checkCounts("reminder", reminder)
	if !(strings.Index(reminder, "ORIGINAL_7") < strings.Index(reminder, "FIRST_8") &&
		strings.Index(reminder, "FIRST_8") < strings.Index(reminder, "SECOND_9")) {
		t.Fatalf("提醒中未答原题与历史追问顺序不符:\n%s", reminder)
	}
	// 带追问的重试：原题与历史追问各出现一次且顺序一致
	retryMsg := formatDispatchEnvelopeWithBoard(task, nil, "")
	retry := e.augmentColdStartMessage(bot, retryMsg, e.coldStartHistoryInputForSend(task, coldStartEnvelopeDispatch, ""))
	checkCounts("retry", retry)
	if !(strings.Index(retry, "ORIGINAL_7") < strings.Index(retry, "FIRST_8") &&
		strings.Index(retry, "FIRST_8") < strings.Index(retry, "SECOND_9")) {
		t.Fatalf("重试消息中原题与历史追问顺序不符:\n%s", retry)
	}
	// 普通追问：排除本次追问，只补原题与更早追问
	cur := task.FollowUps[1]
	followMsg := formatFollowUpEnvelope(cur, task, nil)
	follow := e.augmentColdStartMessage(bot, followMsg, e.coldStartHistoryInputForSend(task, coldStartEnvelopeFollowUp, cur.ID))
	if n := strings.Count(follow, "SECOND_9"); n != 1 {
		t.Fatalf("普通追问中当前追问只能由信封出现一次，实际 %d:\n%s", n, follow)
	}
	for _, word := range []string{"ORIGINAL_7", "FIRST_8"} {
		if n := strings.Count(follow, word); n != 1 {
			t.Fatalf("普通追问应补 %s 一次，实际 %d:\n%s", word, n, follow)
		}
	}
}

type blockingCleanupRunner struct {
	rt.Runner
	entered    chan struct{}
	release    chan struct{}
	calls      atomic.Int32
	newSession atomic.Bool
	killedNew  atomic.Bool
}

func (r *blockingCleanupRunner) Run(ctx context.Context, spec rt.CommandSpec) (string, error) {
	switch spec.Args[0] {
	case "get":
		return `{"name":"term-lock","state":"live","status":{"state":"idle"},"address":"old"}`, nil
	case "kill":
		if r.calls.Add(1) == 1 {
			close(r.entered)
			select {
			case <-r.release:
			case <-time.After(3 * time.Second):
				return "", context.DeadlineExceeded
			}
		}
		if r.newSession.Load() {
			r.killedNew.Store(true)
		}
	}
	return "", nil
}

func TestCleanupSerializesFlush(t *testing.T) {
	runner := &blockingCleanupRunner{entered: make(chan struct{}), release: make(chan struct{})}
	e := &Engine{
		ctx:     context.Background(),
		cmdCh:   make(chan func()),
		stopCh:  make(chan struct{}),
		runtime: rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: "/bin/sh", SessionName: "mock"}),
		bots:    []protocol.Bot{{ID: "bot-lock", HerdrSessionName: "term-lock"}},
		pendingTerminalCleanups: map[string]pendingTerminalCleanup{
			"term-lock": {OwnerBotID: "bot-lock", ExpectedSessionID: "bot-lock", ExpectedAddress: "old", ExpectedLive: true},
		},
		reclaimingTerminalCleanups: map[string]struct{}{},
	}
	go func() {
		for {
			select {
			case f := <-e.cmdCh:
				f()
			case <-e.stopCh:
				return
			}
		}
	}()
	defer close(e.stopCh)
	e.doSync(e.retryPendingTerminalCleanupsLocked)
	select {
	case <-runner.entered:
	case <-time.After(time.Second):
		t.Fatalf("后台待清理重试未启动")
	}
	done := make(chan error, 1)
	go func() {
		done <- e.flushPendingTerminalCleanupFor(context.Background(), "term-lock")
	}()
	select {
	case err := <-done:
		if err == nil {
			runner.newSession.Store(true)
		}
	case <-time.After(200 * time.Millisecond):
		// flush 已在等待同终端后台清理，符合串行互斥预期
	}
	close(runner.release)
	e.bgWG.Wait()
	if runner.killedNew.Load() {
		t.Errorf("flush 不应在后台第一次 kill 完成前返回并允许启动同名新会话，kills=%d", runner.calls.Load())
	}
	if got := runner.calls.Load(); got != 1 {
		t.Errorf("同一终端的后台清理与 flush 应串行，不应重复 kill，实际 %d 次", got)
	}
}
