package engine

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/store"
)

func b3Task(id string, bot protocol.Bot, threadID, status string, now time.Time) protocol.DispatchTask {
	dp := "需求"
	return protocol.DispatchTask{
		ID: id, BotID: bot.ID, BotName: bot.Name, Prompt: dp, DisplayPrompt: &dp,
		ThreadID: threadID, TurnID: "old-turn", CreatedAt: protocol.NewTimestamp(now), Status: status,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
}

func b3Caller(bot protocol.Bot, thread protocol.Thread) mcp.Caller {
	term := ""
	gen := thread.Generation
	if thread.Run != nil {
		term = thread.Run.TerminalName
		gen = thread.Run.Generation
	}
	return mcp.Caller{Bot: bot, ThreadID: thread.ID, TerminalName: term, Generation: gen}
}

func b3SetTaskMeta(t *testing.T, eng *Engine, taskID string, epoch, attemptGen int) {
	t.Helper()
	eng.doSync(func() {
		if err := eng.commitLocked(func(s *txSession) error {
			if epoch > 0 {
				if err := s.SetTaskRetryEpoch(taskID, epoch); err != nil {
					return err
				}
			}
			if attemptGen >= 0 {
				if err := s.SetTaskAttemptGeneration(taskID, attemptGen); err != nil {
					return err
				}
			}
			return nil
		}); err != nil {
			t.Fatalf("写入任务元数据失败: %v", err)
		}
	})
}

func b3IntText(n int) string {
	if n == 0 {
		return "0"
	}
	neg := n < 0
	if neg {
		n = -n
	}
	var buf [20]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}

func b3InsertOldDeliver(t *testing.T, eng *Engine, task protocol.DispatchTask, epoch int, state string) store.Delivery {
	t.Helper()
	token := "old-token-" + task.ID
	payload := deliveryPayload{
		TaskID: task.ID, ThreadID: task.ThreadID,
		Message:   `<lulubot task="` + task.ID + `" attempt="` + b3IntText(epoch) + `">旧</lulubot>`,
		SendToken: token, RetryEpoch: epoch, BotID: task.BotID, BotName: task.BotName,
	}
	d := store.Delivery{
		ID: "old-dlv-" + task.ID, ThreadID: task.ThreadID, Kind: deliveryKindDeliver, Priority: deliveryPriorityNormal,
		TaskID: task.ID, RefID: b3IntText(epoch), DedupKey: task.ThreadID + ":deliver:" + task.ID + ":" + b3IntText(epoch),
		SendToken: token, State: state, Attempt: 1, Payload: marshalDeliveryPayload(payload),
		CreatedMs: 1, UpdatedMs: 1,
	}
	eng.doSync(func() {
		if err := eng.commitLocked(func(s *txSession) error {
			_, err := s.InsertDelivery(d)
			return err
		}); err != nil {
			t.Fatalf("写入旧投递失败: %v", err)
		}
	})
	rows, err := eng.store.ListDeliveriesForTask(task.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, row := range rows {
		if row.ID == d.ID {
			return row
		}
	}
	t.Fatalf("未找到旧投递行 %s", d.ID)
	return store.Delivery{}
}

func TestB3RetryOnlyFailedCancelledAndOwnership(t *testing.T) {
	runner := &b1Runner{}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	other, err := eng.createBotRecord("Other", nil, bot.AgentID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	eng.doSync(func() { eng.reloadLocked(true) })
	now := time.Now().UTC()

	for _, status := range []string{protocol.TaskStatusCompleted, protocol.TaskStatusRunning, protocol.TaskStatusQueued} {
		task := b3Task("reject-"+status, bot, bot.ID, status, now)
		if status == protocol.TaskStatusCompleted {
			task.Reply = &protocol.TaskReply{Text: "完成", CreatedAt: protocol.NewTimestamp(now)}
		}
		stageAUpsertTask(t, eng, task)
		before, _ := b1DeliveriesForThread(eng.store, bot.ID)
		eng.retryTask(task)
		got, ok := stageATaskByID(t, eng.store, task.ID)
		if !ok || got.Status != status {
			t.Fatalf("%s 任务不得被重试改写: %+v", status, got)
		}
		after, _ := b1DeliveriesForThread(eng.store, bot.ID)
		if len(after) != len(before) {
			t.Fatalf("%s 任务被拒重试不得写入投递行", status)
		}
	}

	closedTask := b3Task("reject-closed", bot, bot.ID, protocol.TaskStatusFailed, now)
	stageAUpsertTask(t, eng, closedTask)
	if _, _, err := eng.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
		cur.Status = protocol.ThreadStatusClosed
		return true
	}); err != nil {
		t.Fatal(err)
	}
	eng.retryTask(closedTask)
	if got, _ := stageATaskByID(t, eng.store, closedTask.ID); got.Status != protocol.TaskStatusFailed {
		t.Fatalf("关闭话题任务不得被重试: %+v", got)
	}
	if _, _, err := eng.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
		cur.Status = protocol.ThreadStatusOpen
		return true
	}); err != nil {
		t.Fatal(err)
	}

	ownershipTask := b3Task("reject-owner", other, bot.ID, protocol.TaskStatusFailed, now)
	stageAUpsertTask(t, eng, ownershipTask)
	eng.retryTask(ownershipTask)
	if got, _ := stageATaskByID(t, eng.store, ownershipTask.ID); got.Status != protocol.TaskStatusFailed {
		t.Fatalf("Bot 与话题归属不一致不得被重试: %+v", got)
	}
}

func TestB3RetryIsolatesOldRunResetsFieldsAndRejectsOldCaller(t *testing.T) {
	killEntered := make(chan struct{}, 1)
	releaseKill := make(chan struct{})
	sendCh := make(chan string, 2)
	runner := &b1Runner{}
	runner.onKill = func(_ context.Context, _ string, _ int) error {
		select {
		case killEntered <- struct{}{}:
		default:
		}
		<-releaseKill
		return nil
	}
	runner.onSend = func(_ context.Context, _, msg string) (string, error) {
		sendCh <- msg
		return `{"turn":2,"status":"idle"}`, nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th := b1InstallRunningThread(t, eng, bot)
	oldCaller := b3Caller(bot, th)
	now := time.Now().UTC()
	task := b3Task("retry-reset", bot, bot.ID, protocol.TaskStatusCancelled, now)
	task.Reply = &protocol.TaskReply{Text: "旧回复", CreatedAt: protocol.NewTimestamp(now)}
	task.ErrorMessage = new(string)
	task.CompletedAt = &protocol.Timestamp{Time: now}
	await := 3
	task.AwaitTurnAfter = &await
	task.ReplyReminded = true
	task.Steps = []protocol.TaskStep{{Text: "旧步骤"}}
	task.PostReplies = []protocol.TaskReply{{Text: "过程补充", CreatedAt: protocol.NewTimestamp(now)}}
	task.FollowUps = []protocol.TaskFollowUp{{ID: "fu-1", Prompt: "追问"}}
	task.TurnID = "old-turn"
	stageAUpsertTask(t, eng, task)
	b3SetTaskMeta(t, eng, task.ID, 1, 1)

	eng.retryTask(task)
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusQueued || got.Reply != nil || got.ErrorMessage != nil || got.CompletedAt != nil ||
		got.AwaitTurnAfter != nil || got.ReplyReminded || len(got.Steps) != 0 {
		t.Fatalf("重试必须清空陈旧字段并回到 queued: %+v", got)
	}
	if len(got.PostReplies) != 1 || got.PostReplies[0].Text != "过程补充" || len(got.FollowUps) != 1 {
		t.Fatalf("重试必须保留 PostReplies 与追问: %+v", got)
	}
	if got.TurnID == "old-turn" {
		t.Fatalf("重试应生成新的执行轮次标识: %+v", got)
	}
	meta, err := eng.store.TaskRetryEpoch(task.ID)
	if err != nil || meta != 2 {
		t.Fatalf("RetryEpoch 应持久化为 2，实际=%d err=%v", meta, err)
	}
	rows, _ := b1DeliveriesForThread(eng.store, bot.ID)
	hasStop := false
	for _, d := range rows {
		if d.Kind == deliveryKindDeliver {
			t.Fatalf("停机隔离完成前不得先入队新投递: %+v", d)
		}
		if d.Kind == deliveryKindStop {
			p := unmarshalDeliveryPayload(d.Payload)
			if p.Mode == "force" && p.Reason == "retry-isolate" {
				hasStop = true
			}
		}
	}
	if !hasStop {
		t.Fatalf("重试前应入队 stop(force) 隔离旧代: %+v", rows)
	}
	select {
	case <-killEntered:
	case <-time.After(5 * time.Second):
		t.Fatal("强停未开始")
	}
	close(releaseKill)
	var sentMsg string
	select {
	case sentMsg = <-sendCh:
	case <-time.After(5 * time.Second):
		t.Fatal("重试消息未发送")
	}
	if !strings.Contains(sentMsg, `attempt="2"`) {
		t.Fatalf("重试信封应带 attempt=2: %s", sentMsg)
	}
	var newRow store.Delivery
	var newPayload deliveryPayload
	b1Wait(t, "新投递完成", func() bool {
		all, _ := eng.store.ListDeliveriesForTask(task.ID)
		for _, d := range all {
			if d.Kind == deliveryKindDeliver && strings.HasSuffix(d.DedupKey, ":2") && d.State == deliveryStateDone {
				newRow = d
				newPayload = unmarshalDeliveryPayload(d.Payload)
				return true
			}
		}
		return false
	})
	if newRow.RefID != "2" || newPayload.RetryEpoch != 2 {
		t.Fatalf("新投递行轮次应为 2: row=%+v payload=%+v", newRow, newPayload)
	}
	got, _ = stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusRunning || got.TurnID == "" || got.TurnID == "old-turn" {
		t.Fatalf("重试后任务应 running 且换新 TurnID: %+v", got)
	}
	backend := &engineMCPBackend{eng: eng}
	if _, err := backend.Reply(context.Background(), oldCaller, task.ID, "旧代迟到", "", closePtr(false)); err == nil {
		t.Fatal("旧代迟到 reply 必须被拒收")
	}
	if got, _ := stageATaskByID(t, eng.store, task.ID); got.Status != protocol.TaskStatusRunning || got.Reply != nil {
		t.Fatalf("旧代 reply 不得写入新轮次: %+v", got)
	}
	beforePosts := len(got.PostReplies)
	if _, err := backend.Post(context.Background(), oldCaller, task.ID, "旧代 post", ""); err == nil {
		t.Fatal("旧代迟到 post 必须被拒收")
	}
	if got, _ := stageATaskByID(t, eng.store, task.ID); len(got.PostReplies) != beforePosts {
		t.Fatalf("旧代 post 不得写入新轮次: %+v", got)
	}
}

func TestB3RetryOldAckCannotOverwriteNewAttempt(t *testing.T) {
	runner := &b1Runner{}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	task := b3Task("retry-old-ack", bot, bot.ID, protocol.TaskStatusFailed, now)
	task.ErrorMessage = new(string)
	stageAUpsertTask(t, eng, task)
	oldRow := b3InsertOldDeliver(t, eng, task, 1, deliveryStateSending)
	oldPayload := unmarshalDeliveryPayload(oldRow.Payload)
	b3SetTaskMeta(t, eng, task.ID, 1, 1)

	eng.retryTask(task)
	rows, err := eng.store.ListDeliveriesForTask(task.ID)
	if err != nil {
		t.Fatal(err)
	}
	foundNew := false
	for _, d := range rows {
		if d.Kind == deliveryKindDeliver && strings.HasSuffix(d.DedupKey, ":2") {
			p := unmarshalDeliveryPayload(d.Payload)
			if p.RetryEpoch != 2 || !strings.Contains(p.Message, `attempt="2"`) {
				t.Fatalf("新投递应使用 retry_epoch=2 与 attempt=2: %+v", p)
			}
			foundNew = true
		}
	}
	if !foundNew {
		t.Fatalf("重试应写入 epoch=2 的独立投递行、不与旧 sending 行撞唯一键: %+v", rows)
	}
	if err := eng.ackDelivery(&deliveryJob{Delivery: oldRow, Payload: oldPayload}, deliveryOutcome{
		State: deliveryStateFailed, Result: "旧代失败",
	}); err != nil {
		t.Fatalf("旧 ack 落库本身不应报错: %v", err)
	}
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusRunning || got.ErrorMessage != nil || got.Reply != nil {
		t.Fatalf("旧代 ack 不得把新重试轮次覆写为 failed: %+v", got)
	}
	newRow, _ := eng.store.FindTaskByID(task.ID, task.ID)
	_ = newRow
	updatedOld, _, err := eng.store.GetDelivery(oldRow.ID)
	if err == nil {
		_ = updatedOld
	}
}

func TestB3AttemptGenerationRejectsOldReplyAndPost(t *testing.T) {
	runner := &b1Runner{}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th := b1InstallRunningThread(t, eng, bot)
	caller := b3Caller(bot, th)
	now := time.Now().UTC()
	backend := &engineMCPBackend{eng: eng}

	task := b3Task("old-attempt", bot, bot.ID, protocol.TaskStatusRunning, now)
	stageAUpsertTask(t, eng, task)
	// 当前任务有效执行代次为 2，旧代调用方代次仍为 1：必须拒绝 reply/post。
	b3SetTaskMeta(t, eng, task.ID, 1, 2)
	if _, err := backend.Reply(context.Background(), caller, task.ID, "旧代回执", "", closePtr(false)); err == nil ||
		!strings.Contains(err.Error(), "旧的执行轮次") {
		t.Fatalf("旧代 reply 应返回旧的执行轮次错误，实际: %v", err)
	}
	if got, _ := stageATaskByID(t, eng.store, task.ID); got.Status != protocol.TaskStatusRunning || got.Reply != nil {
		t.Fatalf("旧代 reply 不得写入 Reply: %+v", got)
	}
	if _, err := backend.Post(context.Background(), caller, task.ID, "旧代过程", ""); err == nil ||
		!strings.Contains(err.Error(), "旧的执行轮次") {
		t.Fatalf("旧代 post 应返回旧的执行轮次错误，实际: %v", err)
	}
	if got, _ := stageATaskByID(t, eng.store, task.ID); len(got.PostReplies) != 0 {
		t.Fatalf("旧代 post 不得写入 PostReplies: %+v", got)
	}

	queued := b3Task("queued-reply", bot, bot.ID, protocol.TaskStatusQueued, now)
	stageAUpsertTask(t, eng, queued)
	if _, err := backend.Reply(context.Background(), caller, queued.ID, "排队回执", "", closePtr(false)); err == nil ||
		!strings.Contains(err.Error(), "尚未开始") {
		t.Fatalf("排队任务 reply 应被拒绝，实际: %v", err)
	}
	if got, _ := stageATaskByID(t, eng.store, queued.ID); got.Status != protocol.TaskStatusQueued || got.Reply != nil {
		t.Fatalf("排队任务 reply 不得写入 Reply: %+v", got)
	}
}

func TestB3CancelledReplyRejectedWithoutWrite(t *testing.T) {
	runner := &b1Runner{}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th := b1InstallRunningThread(t, eng, bot)
	caller := b3Caller(bot, th)
	task := b3Task("cancelled-reply", bot, bot.ID, protocol.TaskStatusCancelled, time.Now().UTC())
	stageAUpsertTask(t, eng, task)
	backend := &engineMCPBackend{eng: eng}
	if _, err := backend.Reply(context.Background(), caller, task.ID, "迟到回复", "", closePtr(false)); err == nil ||
		!strings.Contains(err.Error(), "任务已停止") {
		t.Fatalf("已取消任务 reply 应报任务已停止，实际: %v", err)
	}
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusCancelled || got.Reply != nil {
		t.Fatalf("已取消任务 reply 不得写入 Reply: %+v", got)
	}
}

func TestB3CancelAfterReplyIsIdempotentAndDoesNotInterruptNext(t *testing.T) {
	sendEntered := make(chan struct{}, 1)
	releaseSend := make(chan struct{})
	runner := &b1Runner{}
	runner.onSend = func(_ context.Context, _, _ string) (string, error) {
		select {
		case sendEntered <- struct{}{}:
		default:
		}
		<-releaseSend
		return `{"turn":2,"status":"idle"}`, nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th := b1InstallRunningThread(t, eng, bot)
	now := time.Now().UTC()
	first := b3Task("reply-then-cancel-1", bot, bot.ID, protocol.TaskStatusRunning, now.Add(-2*time.Second))
	second := b3Task("reply-then-cancel-2", bot, bot.ID, protocol.TaskStatusQueued, now)
	stageAUpsertTask(t, eng, first)
	stageAUpsertTask(t, eng, second)
	backend := &engineMCPBackend{eng: eng}
	if _, err := backend.Reply(context.Background(), b3Caller(bot, th), first.ID, "完成", "", closePtr(false)); err != nil {
		t.Fatalf("reply 失败: %v", err)
	}
	select {
	case <-sendEntered:
	case <-time.After(5 * time.Second):
		t.Fatal("下一单未开始发送")
	}
	gotSecond, _ := stageATaskByID(t, eng.store, second.ID)
	if gotSecond.Status != protocol.TaskStatusRunning {
		t.Fatalf("reply 后应已拉起同话题下一单: %+v", gotSecond)
	}
	if err := eng.cancelTask(first); err != nil {
		t.Fatalf("cancel 应幂等返回: %v", err)
	}
	if runner.count("interrupt") != 0 {
		t.Fatalf("reply 后的迟到 cancel 不得打断同话题下一单: interrupts=%d", runner.count("interrupt"))
	}
	afterCancel, _ := stageATaskByID(t, eng.store, second.ID)
	if afterCancel.Status != protocol.TaskStatusRunning {
		t.Fatalf("下一单必须保持运行: %+v", afterCancel)
	}
	close(releaseSend)
	b1Wait(t, "下一单投递完成", func() bool {
		rows, _ := eng.store.ListDeliveriesForTask(second.ID)
		for _, d := range rows {
			if d.Kind == deliveryKindDeliver && d.State == deliveryStateDone {
				return true
			}
		}
		return false
	})
	if runner.count("interrupt") != 0 || len(runner.snapshot(func(r *b1Runner) []string { return r.sends })) != 1 {
		t.Fatalf("迟到 cancel 不应产生中断或重发: interrupts=%d sends=%v", runner.count("interrupt"), runner.sends)
	}
}

type b3InterruptBlockRunner struct {
	*b1Runner
	entered chan<- struct{}
	release <-chan struct{}
}

func (r *b3InterruptBlockRunner) Run(ctx context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) > 0 && spec.Args[0] == "interrupt" {
		select {
		case r.entered <- struct{}{}:
		default:
		}
		<-r.release
	}
	return r.b1Runner.Run(ctx, spec)
}

func TestB3HistoricalRunningReplyCancelCompletesOnceAndInterruptsBeforeNext(t *testing.T) {
	interruptEntered := make(chan struct{}, 1)
	releaseInterrupt := make(chan struct{})
	sendEntered := make(chan struct{}, 1)
	base := &b1Runner{}
	base.onSend = func(_ context.Context, _, _ string) (string, error) {
		select {
		case sendEntered <- struct{}{}:
		default:
		}
		return `{"turn":2,"status":"idle"}`, nil
	}
	runner := &b3InterruptBlockRunner{b1Runner: base, entered: interruptEntered, release: releaseInterrupt}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	now := time.Now().UTC()
	first := b3Task("hist-cancel-1", bot, bot.ID, protocol.TaskStatusRunning, now.Add(-2*time.Second))
	first.Reply = &protocol.TaskReply{Text: "历史回复", CreatedAt: protocol.NewTimestamp(now)}
	second := b3Task("hist-cancel-2", bot, bot.ID, protocol.TaskStatusQueued, now)
	stageAUpsertTask(t, eng, first)
	stageAUpsertTask(t, eng, second)

	if err := eng.cancelTask(first); err != nil {
		t.Fatalf("历史 running+Reply 取消失败: %v", err)
	}
	gotFirst, _ := stageATaskByID(t, eng.store, first.ID)
	if gotFirst.Status != protocol.TaskStatusCompleted || gotFirst.Reply == nil || gotFirst.Reply.Text != "历史回复" || gotFirst.CompletedAt == nil {
		t.Fatalf("running+Reply 遇取消应结单 completed 且保留回复: %+v", gotFirst)
	}
	select {
	case <-interruptEntered:
	case <-time.After(5 * time.Second):
		t.Fatal("取消应先执行 interrupt")
	}
	select {
	case <-sendEntered:
		t.Fatal("interrupt 完成前不得先发送同话题下一单")
	default:
	}
	gotSecond, _ := stageATaskByID(t, eng.store, second.ID)
	if gotSecond.Status != protocol.TaskStatusRunning {
		t.Fatalf("取消历史中间态后应排入下一单等待 interrupt 后再发: %+v", gotSecond)
	}
	close(releaseInterrupt)
	select {
	case <-sendEntered:
	case <-time.After(5 * time.Second):
		t.Fatal("interrupt 后下一单未发送")
	}
	b1Wait(t, "下一单投递完成", func() bool {
		rows, _ := eng.store.ListDeliveriesForTask(second.ID)
		for _, d := range rows {
			if d.Kind == deliveryKindDeliver && d.State == deliveryStateDone {
				return true
			}
		}
		return false
	})
	if base.count("interrupt") != 1 || base.count("send") != 1 {
		t.Fatalf("副作用应仅执行一次: interrupts=%d sends=%d", base.count("interrupt"), base.count("send"))
	}
	calls := base.snapshot(func(r *b1Runner) []string { return r.calls })
	interruptIdx, sendIdx := -1, -1
	for i, c := range calls {
		if c == "interrupt" && interruptIdx < 0 {
			interruptIdx = i
		}
		if c == "send" && sendIdx < 0 {
			sendIdx = i
		}
	}
	if interruptIdx < 0 || sendIdx < 0 || interruptIdx > sendIdx {
		t.Fatalf("必须先 interrupt 再 flush 下一单: %v", calls)
	}
	completedAt := gotFirst.CompletedAt
	if err := eng.cancelTask(first); err != nil {
		t.Fatalf("重复取消应幂等: %v", err)
	}
	gotAgain, _ := stageATaskByID(t, eng.store, first.ID)
	if gotAgain.Status != protocol.TaskStatusCompleted || gotAgain.Reply == nil || !gotAgain.CompletedAt.Time.Equal(completedAt.Time) {
		t.Fatalf("重复取消不得再次触发结单副作用: %+v", gotAgain)
	}
	if base.count("interrupt") != 1 || base.count("send") != 1 {
		t.Fatalf("重复取消不得追加 interrupt 或发送: interrupts=%d sends=%d", base.count("interrupt"), base.count("send"))
	}
}

func TestB3ClaimWritesAttemptGenerationBeforeAck(t *testing.T) {
	sendEntered := make(chan struct{}, 1)
	releaseSend := make(chan struct{})
	runner := &b1Runner{}
	runner.onSend = func(context.Context, string, string) (string, error) {
		select {
		case sendEntered <- struct{}{}:
		default:
		}
		<-releaseSend
		return `{"turn":2,"status":"idle"}`, nil
	}
	eng, _ := newB1Engine(t, runner, nil)
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	b1InstallRunningThread(t, eng, bot)
	eng.doSync(func() {
		if _, _, err := eng.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
			cur.Generation = 2
			cur.Run.Generation = 2
			cur.Run.TerminalName = protocol.ThreadTerminalName(bot.ID, 2)
			return true
		}); err != nil {
			t.Errorf("提升话题代次失败: %v", err)
		}
	})
	task := b1RunningTask("task-claim-window", bot, bot.ID)
	payload := deliveryPayload{TaskID: task.ID, ThreadID: bot.ID, Message: "claim 窗口消息", SendToken: "tok-window", RetryEpoch: 1, BotID: bot.ID}
	b1InsertPendingDelivery(t, eng, task, payload, "1")
	select {
	case <-sendEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("消息发送未开始")
	}
	var gen int
	if _, err := eng.store.CommitTasks(func(tx store.TaskTx) error {
		var gerr error
		gen, gerr = tx.TaskAttemptGeneration(task.ID)
		return gerr
	}); err != nil {
		t.Fatal(err)
	}
	if gen != 2 {
		t.Fatalf("claim 后应立即把 attempt_generation 写为当前代次 2，实际 %d", gen)
	}
	oldCaller := mcp.Caller{Bot: bot, ThreadID: bot.ID, Generation: 1}
	backend := &engineMCPBackend{eng: eng}
	if _, err := backend.Reply(context.Background(), oldCaller, task.ID, "旧代回执", "", closePtr(false)); err == nil ||
		!strings.Contains(err.Error(), "旧的执行轮次") {
		t.Fatalf("claim 后 ack 前旧代 reply 应被拦截，实际: %v", err)
	}
	if _, err := backend.Post(context.Background(), oldCaller, task.ID, "旧代过程", ""); err == nil ||
		!strings.Contains(err.Error(), "旧的执行轮次") {
		t.Fatalf("claim 后 ack 前旧代 post 应被拦截，实际: %v", err)
	}
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Reply != nil || len(got.PostReplies) != 0 {
		t.Fatalf("旧代 reply/post 不得写入任务: %+v", got)
	}
	close(releaseSend)
	b1Wait(t, "消息投递完成", func() bool {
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
}
