package engine

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestB1NeedEnsurePreemptionCancelsEnsureContext(t *testing.T) {
	ensureEntered := make(chan struct{}, 1)
	ensureCanceled := make(chan struct{}, 1)
	runner := &b1Runner{}
	runner.onRun = func(ctx context.Context, _ string) error {
		select {
		case ensureEntered <- struct{}{}:
		default:
		}
		<-ctx.Done()
		select {
		case ensureCanceled <- struct{}{}:
		default:
		}
		return ctx.Err()
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	task := b1RunningTask("task-ensure-preempt", bot, bot.ID)
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, Message: "冷启动消息", SendToken: "tok-ensure", RetryEpoch: 1, BotID: bot.ID}
	b1InsertPendingDelivery(t, eng, task, payload, "1")
	select {
	case <-ensureEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("EnsureSession 未进入阻塞命令")
	}
	eng.doSync(func() {
		at := eng.activeAttempts[bot.ID]
		if at == nil || at.deliveryID == "" || at.cancel == nil {
			t.Fatalf("needEnsure 路径必须登记可取消 attempt ctx: %+v", at)
		}
	})
	if err := eng.cancelTask(task); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ensureCanceled:
	case <-time.After(3 * time.Second):
		t.Fatal("取消任务未立即中止 needEnsure 的 context")
	}
	b1Wait(t, "取消后清理在途 attempt", func() bool {
		cleared := false
		eng.doSync(func() {
			cleared = eng.activeAttempts[bot.ID] == nil
		})
		return cleared
	})
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusCancelled {
		t.Fatalf("任务应保持取消: %+v", got)
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 0 {
		t.Fatal("被取消的冷启动不得继续发送消息")
	}
}

func TestB1MessageTimeoutConfirmsTokenDone(t *testing.T) {
	var mu sync.Mutex
	var sentMsg string
	runner := &b1Runner{}
	runner.onSend = func(_ context.Context, _, msg string) (string, error) {
		mu.Lock()
		sentMsg = msg
		mu.Unlock()
		return "", context.DeadlineExceeded
	}
	runner.onRead = func(context.Context, string) (string, error) {
		mu.Lock()
		defer mu.Unlock()
		return "output\n" + sentMsg + "\n", nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	if err := eng.dispatchUserMessage(bot.ID, bot, "超时已送达", "超时已送达", nil, nil, false); err != nil {
		t.Fatal(err)
	}
	task := b1LatestTask(t, eng, bot.ID)
	b1Wait(t, "按 send_token 确认 done", func() bool {
		rows, err := eng.store.ListDeliveriesForTask(task.ID)
		if err != nil {
			return false
		}
		for _, d := range rows {
			if d.Kind == deliveryKindDeliver && d.State == deliveryStateDone {
				return true
			}
		}
		return false
	})
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusRunning || got.ErrorMessage != nil {
		t.Fatalf("超时但已确认送达不得判失败: %+v", got)
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 1 {
		t.Fatal("已确认送达不得重发")
	}
}

func TestB1MessageTimeoutWithoutTokenMarksIndeterminate(t *testing.T) {
	runner := &b1Runner{}
	runner.onSend = func(context.Context, string, string) (string, error) {
		return "", context.DeadlineExceeded
	}
	runner.onRead = func(context.Context, string) (string, error) {
		return "没有任何 token 的旧输出", nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	if err := eng.dispatchUserMessage(bot.ID, bot, "超时未确认", "超时未确认", nil, nil, false); err != nil {
		t.Fatal(err)
	}
	task := b1LatestTask(t, eng, bot.ID)
	b1Wait(t, "消息超时记 indeterminate", func() bool {
		rows, err := eng.store.ListDeliveriesForTask(task.ID)
		if err != nil {
			return false
		}
		for _, d := range rows {
			if d.Kind == deliveryKindDeliver && d.State == deliveryStateIndeterminate {
				return true
			}
		}
		return false
	})
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusFailed || got.ErrorMessage == nil ||
		!strings.Contains(*got.ErrorMessage, deliveryTimeoutIndeterminateMessage) {
		t.Fatalf("无法确认送达时应以结果不明提示失败: %+v", got)
	}
	if strings.Contains(*got.ErrorMessage, "终端操作超时，请重试") {
		t.Fatalf("消息类超时不得直接判普通超时失败: %q", *got.ErrorMessage)
	}
	if len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 1 {
		t.Fatal("结果不明不得自动重发")
	}
}

func TestB2StartupCleanupRemovesExpiredTerminalDeliveries(t *testing.T) {
	root := t.TempDir()
	raw := openStageAStore(t, root)
	eng := b2StartEngine(t, root, raw, newStageAEngineRunner(), nil)
	lead := stageACreateLead(t, eng)
	eng.Stop()
	now := time.Now().UTC().UnixMilli()
	oldMs := now - int64((deliveryRetention+time.Hour)/time.Millisecond)
	recentMs := now - int64(time.Hour/time.Millisecond)
	seed := func(st *store.SQLStore) {
		if _, err := st.CommitTasks(func(tx store.TaskTx) error {
			if _, err := tx.InsertDelivery(store.Delivery{
				ID: "startup-old-failed", ThreadID: lead.ID, Kind: deliveryKindDeliver, DedupKey: "startup-old-failed",
				State: deliveryStateFailed, Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs,
			}); err != nil {
				return err
			}
			if _, err := tx.InsertDelivery(store.Delivery{
				ID: "startup-recent-done", ThreadID: lead.ID, Kind: deliveryKindDeliver, DedupKey: "startup-recent-done",
				State: deliveryStateDone, Payload: "{}", CreatedMs: recentMs, UpdatedMs: recentMs,
			}); err != nil {
				return err
			}
			if _, err := tx.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: "board-cleanup", EventSeq: 1, TargetThreadID: lead.ID, State: "dropped", CreatedMs: oldMs, UpdatedMs: oldMs,
			}); err != nil {
				return err
			}
			_, err := tx.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: "board-cleanup", EventSeq: 2, TargetThreadID: lead.ID, State: "delivered", CreatedMs: recentMs, UpdatedMs: recentMs,
			})
			return err
		}); err != nil {
			t.Fatalf("写入清理测试数据失败: %v", err)
		}
	}
	seed(raw)
	raw2 := openStageAStore(t, root)
	_ = b2StartEngine(t, root, raw2, newStageAEngineRunner(), nil)
	rows, err := raw2.ListOpenDeliveries("")
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range rows {
		if d.ID == "startup-old-failed" {
			t.Fatalf("启动清理应删除过期终态发件箱行: %+v", d)
		}
	}
	var deliveries []store.Delivery
	var boards []store.BoardDelivery
	if _, err := raw2.CommitTasks(func(tx store.TaskTx) error {
		var lerr error
		deliveries, lerr = tx.ListDeliveriesForThread(lead.ID)
		if lerr != nil {
			return lerr
		}
		boards, lerr = tx.ListAllBoardDeliveries(nil)
		return lerr
	}); err != nil {
		t.Fatal(err)
	}
	sawRecent := false
	for _, d := range deliveries {
		if d.ID == "startup-old-failed" {
			t.Fatalf("启动清理后仍残留过期发件箱行: %+v", d)
		}
		if d.ID == "startup-recent-done" {
			sawRecent = true
		}
	}
	if !sawRecent {
		t.Fatalf("7 天内终态发件箱行应保留: %+v", deliveries)
	}
	sawRecentBoard := false
	for _, b := range boards {
		if b.EventSeq == 1 {
			t.Fatalf("启动清理应删除过期终态看板台账行: %+v", b)
		}
		if b.EventSeq == 2 {
			sawRecentBoard = true
		}
	}
	if !sawRecentBoard {
		t.Fatalf("7 天内终态看板台账行应保留: %+v", boards)
	}
}

func TestArchivingProjectRunningReplyTaskSettlesWithoutBoardRollback(t *testing.T) {
	for _, mode := range []string{"cancel", "settle"} {
		t.Run(mode, func(t *testing.T) {
			eng, _, lead, member, project, leadThread, _, memberThread := b2SetupProject(t)
			now := time.Now().UTC()
			task := b2ProjectTask("task-arch-"+mode, lead, member, leadThread, memberThread, now)
			task.Reply = &protocol.TaskReply{Text: "归档窗口结论", CreatedAt: protocol.NewTimestamp(now)}
			stageAUpsertTask(t, eng, task)
			eng.doSync(func() {
				for i := range eng.projects {
					if eng.projects[i].ID == project.ID {
						eng.projects[i].Status = protocol.ProjectStatusArchiving
					}
				}
			})
			var settleErr error
			var routeNotice string
			switch mode {
			case "cancel":
				eng.doSync(func() { settleErr = eng.cancelTaskInternalLocked(task, false, "") })
			case "settle":
				eng.doSync(func() {
					settleErr = eng.withTx(func(s *txSession) error {
						_, _, notice, err := eng.completeTaskInTx(s, task.ID, 0)
						routeNotice = notice
						return err
					})
				})
			}
			if settleErr != nil {
				t.Fatalf("归档中项目 running+Reply 任务不得回滚报错: %v", settleErr)
			}
			got, ok := stageATaskByID(t, eng.store, task.ID)
			if !ok || got.Status != protocol.TaskStatusCompleted || got.Reply == nil || got.Reply.Text != "归档窗口结论" {
				t.Fatalf("任务应正常结单 completed 并保留回复: %+v", got)
			}
			if mode == "settle" && !strings.Contains(routeNotice, "未回传") {
				t.Fatalf("归档冻结看板时 settle 应返回可见提示: %q", routeNotice)
			}
			if entries, err := eng.store.LoadBoardEntries(project.ID); err != nil || len(entries) != 0 {
				t.Fatalf("归档中冻结看板不得写入事件: entries=%+v err=%v", entries, err)
			}
		})
	}
}

func TestB1MessageTimeoutDoneKeepsTurnBeforeBaseline(t *testing.T) {
	var mu sync.Mutex
	var sentMsg string
	runner := &b1Runner{}
	runner.onSend = func(_ context.Context, _, msg string) (string, error) {
		mu.Lock()
		sentMsg = msg
		mu.Unlock()
		return "", context.DeadlineExceeded
	}
	runner.onRead = func(context.Context, string) (string, error) {
		mu.Lock()
		defer mu.Unlock()
		return "output\n" + sentMsg + "\n", nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	eng.doSync(func() {
		st := eng.threadStatuses[bot.ID]
		v := 7
		st.Turn = &v
		eng.threadStatuses[bot.ID] = st
	})
	if err := eng.dispatchUserMessage(bot.ID, bot, "超时已送达保基线", "超时已送达保基线", nil, nil, false); err != nil {
		t.Fatal(err)
	}
	task := b1LatestTask(t, eng, bot.ID)
	b1Wait(t, "按 send_token 确认 done", func() bool {
		rows, err := eng.store.ListDeliveriesForTask(task.ID)
		if err != nil {
			return false
		}
		for _, d := range rows {
			if d.Kind == deliveryKindDeliver && d.State == deliveryStateDone {
				return true
			}
		}
		return false
	})
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.AwaitTurnAfter == nil || *got.AwaitTurnAfter != 7 {
		t.Fatalf("超时确认 done 应保留发送前 TurnBefore=7，不得覆盖为超时后查询 turn: %+v", got.AwaitTurnAfter)
	}
}
