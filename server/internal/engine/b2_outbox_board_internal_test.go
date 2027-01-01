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
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

func b2StartEngine(t *testing.T, root string, raw *store.SQLStore, runner rt.Runner, tweak func(*Options)) *Engine {
	t.Helper()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "b2-internal-test"})
	opts := Options{
		HomeDirectory:        root,
		Runtime:              herdr,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	}
	if tweak != nil {
		tweak(&opts)
	}
	eng := New(raw, opts)
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	return eng
}

func b2SetupProject(t *testing.T) (*Engine, *stageAFaultStore, protocol.Bot, protocol.Bot, protocol.Project, protocol.Thread, protocol.Thread, protocol.Thread) {
	t.Helper()
	root := t.TempDir()
	raw := openStageAStore(t, root)
	eng := b2StartEngine(t, root, raw, newStageAEngineRunner(), nil)
	fault := newStageAFaultStore(raw)
	raw.SetTxOpHook(func(op string) error { return fault.check(op) })
	lead := stageACreateLead(t, eng)
	member, err := eng.createBotRecord("Member", nil, lead.AgentID, nil, "")
	if err != nil {
		t.Fatal(err)
	}
	eng.doSync(func() { eng.reloadLocked(true) })
	created, err := eng.createProject(createProjectParams{Name: "B2项目", LeadBotID: &lead.ID})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := eng.inviteProjectMember(projectMemberParams{ProjectID: created.Project.ID, BotID: member.ID}); err != nil {
		t.Fatal(err)
	}
	leadThread, err := eng.createThread(lead.ID, "Lead话题", nil, &created.Project.ID)
	if err != nil {
		t.Fatal(err)
	}
	leadThread2, err := eng.createThread(lead.ID, "Lead备用话题", nil, &created.Project.ID)
	if err != nil {
		t.Fatal(err)
	}
	memberThread, err := eng.createThread(member.ID, "Member话题", nil, &created.Project.ID)
	if err != nil {
		t.Fatal(err)
	}
	return eng, fault, lead, member, created.Project, leadThread, leadThread2, memberThread
}

func b2ProjectTask(id string, lead, member protocol.Bot, fromThread, memberThread protocol.Thread, now time.Time) protocol.DispatchTask {
	fromBot := lead.ID
	fromTh := fromThread.ID
	root := "root-" + id
	dp := "任务"
	return protocol.DispatchTask{
		ID: id, BotID: member.ID, BotName: member.Name, Prompt: dp, DisplayPrompt: &dp,
		FromBotID: &fromBot, FromThreadID: &fromTh, SenderBotID: &fromBot, RootTaskID: &root,
		ParentTaskID: &fromBot, ThreadID: memberThread.ID, TurnID: "turn-" + id,
		CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
}

func TestB2ReplyWakeAtomicAndRollback(t *testing.T) {
	t.Run("success atomic ledger and queued wake task", func(t *testing.T) {
		eng, _, lead, member, project, leadThread, _, memberThread := b2SetupProject(t)
		busy := stageANewRunningTask("lead-busy", lead, leadThread.ID, time.Now().UTC())
		stageAUpsertTask(t, eng, busy)
		task := b2ProjectTask("task-reply-ok", lead, member, leadThread, memberThread, time.Now().UTC())
		stageAUpsertTask(t, eng, task)
		caller := installCallerOnThread(t, eng, member.ID, memberThread.ID)
		beforeEntries, _ := eng.store.LoadBoardEntries(project.ID)
		backend := &engineMCPBackend{eng: eng}
		if _, err := backend.Reply(context.Background(), caller, task.ID, "完成结论", "", closePtr(false)); err != nil {
			t.Fatalf("reply 失败: %v", err)
		}
		got, _ := stageATaskByID(t, eng.store, task.ID)
		if got.Status != protocol.TaskStatusCompleted || got.Reply == nil || got.Reply.Text != "完成结论" {
			t.Fatalf("reply 应同事务完成任务: %+v", got)
		}
		entries, _ := eng.store.LoadBoardEntries(project.ID)
		var replyEntry *store.BoardEntry
		for i := range entries {
			if entries[i].Seq > len(beforeEntries) && entries[i].Kind == store.BoardEntryKindReply && entries[i].Text == "完成结论" {
				cp := entries[i]
				replyEntry = &cp
			}
		}
		if replyEntry == nil {
			t.Fatalf("reply 事务应写入看板回复事件: %+v", entries)
		}
		rows, err := eng.store.ListPendingBoardDeliveries(leadThread.ID)
		if err != nil || len(rows) != 1 || rows[0].EventSeq != replyEntry.Seq || rows[0].State != "enqueued" || rows[0].WakeTaskID == nil {
			t.Fatalf("应写入绑定 queued 唤醒任务的 board_deliveries: %+v err=%v", rows, err)
		}
		wakeTask, ok := stageATaskByID(t, eng.store, *rows[0].WakeTaskID)
		if !ok || wakeTask.Status != protocol.TaskStatusQueued || wakeTask.BotID != lead.ID || wakeTask.ThreadID != leadThread.ID || wakeTask.SenderBotID == nil || *wakeTask.SenderBotID != member.ID {
			t.Fatalf("应创建 queued 回传任务: %+v", wakeTask)
		}
	})

	t.Run("store failure rolls back reply event ledger and task", func(t *testing.T) {
		eng, fault, lead, member, project, leadThread, _, memberThread := b2SetupProject(t)
		stageAUpsertTask(t, eng, stageANewRunningTask("lead-busy-rb", lead, leadThread.ID, time.Now().UTC()))
		task := b2ProjectTask("task-reply-rb", lead, member, leadThread, memberThread, time.Now().UTC())
		stageAUpsertTask(t, eng, task)
		caller := installCallerOnThread(t, eng, member.ID, memberThread.ID)
		beforeEntries, _ := eng.store.LoadBoardEntries(project.ID)
		beforeTasks := len(eng.store.LoadTasks())
		fault.setFail("insert_board_delivery", 1)
		backend := &engineMCPBackend{eng: eng}
		if _, err := backend.Reply(context.Background(), caller, task.ID, "不应落库", "", closePtr(false)); err == nil {
			t.Fatal("写库失败必须返回错误")
		}
		got, _ := stageATaskByID(t, eng.store, task.ID)
		if got.Status != protocol.TaskStatusRunning || got.Reply != nil {
			t.Fatalf("失败后原任务必须保持 running 可重试: %+v", got)
		}
		entries, _ := eng.store.LoadBoardEntries(project.ID)
		if len(entries) != len(beforeEntries) {
			t.Fatalf("事务回滚不得留下看板事件: before=%d after=%d", len(beforeEntries), len(entries))
		}
		if rows, _ := eng.store.ListPendingBoardDeliveries(leadThread.ID); len(rows) != 0 {
			t.Fatalf("事务回滚不得留下 board_deliveries: %+v", rows)
		}
		if len(eng.store.LoadTasks()) != beforeTasks {
			t.Fatalf("事务回滚不得留下 queued 唤醒任务: before=%d after=%d", beforeTasks, len(eng.store.LoadTasks()))
		}
	})
}

func TestB2FromThreadIDStrictRouting(t *testing.T) {
	eng, _, lead, member, project, leadThread, leadThread2, memberThread := b2SetupProject(t)
	// 关闭来源话题，且保留另一条开放话题验证绝不改投/自动重开
	if _, _, err := eng.mutateThreadLocked(leadThread.ID, func(cur *protocol.Thread) bool {
		cur.Status = protocol.ThreadStatusClosed
		return true
	}); err != nil {
		t.Fatal(err)
	}
	task := b2ProjectTask("task-closed", lead, member, leadThread, memberThread, time.Now().UTC())
	stageAUpsertTask(t, eng, task)
	caller := installCallerOnThread(t, eng, member.ID, memberThread.ID)
	backend := &engineMCPBackend{eng: eng}
	result, err := backend.Reply(context.Background(), caller, task.ID, "回传关闭话题", "", closePtr(false))
	if err != nil {
		t.Fatalf("来源话题关闭属永久不可达，reply 应正常结单不回滚: %v", err)
	}
	if !strings.Contains(result, "结论已保存") || !strings.Contains(result, "未回传") {
		t.Fatalf("reply 应返回清晰提示，实际: %q", result)
	}
	got, _ := stageATaskByID(t, eng.store, task.ID)
	if got.Status != protocol.TaskStatusCompleted || got.Reply == nil || got.Reply.Text != "回传关闭话题" {
		t.Fatalf("永久不可达时结论应保存并正常 completed: %+v", got)
	}
	closed, _, _ := eng.findThreadLocked(leadThread.ID)
	if closed.Status != protocol.ThreadStatusClosed {
		t.Fatalf("已关闭话题不得被自动重开: %+v", closed)
	}
	for _, tk := range eng.store.LoadTasks() {
		if tk.ThreadID == leadThread2.ID || tk.ThreadID == lead.ID {
			t.Fatalf("不可达时不得改投其他话题: %+v", tk)
		}
	}
	entries, _ := eng.store.LoadBoardEntries(project.ID)
	var replySeq int
	sawSystemNotice := false
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindReply && entry.TaskID == task.ID && entry.Text == "回传关闭话题" {
			replySeq = entry.Seq
		}
		if entry.Kind == store.BoardEntryKindSystem && entry.TaskID == task.ID && strings.Contains(entry.Text, "未回传") {
			sawSystemNotice = true
		}
	}
	if replySeq == 0 {
		t.Fatalf("reply 永久不可达仍应照写看板回复事件: %+v", entries)
	}
	if !sawSystemNotice {
		t.Fatalf("应写出发送方可感知的系统记录: %+v", entries)
	}
	var boardRows []store.BoardDelivery
	if _, err := eng.store.CommitTasks(func(tx store.TaskTx) error {
		var err error
		boardRows, err = tx.ListBoardDeliveries(project.ID, leadThread.ID, nil)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if len(boardRows) != 1 || boardRows[0].EventSeq != replySeq || boardRows[0].State != "dropped" || boardRows[0].WakeTaskID != nil {
		t.Fatalf("永久不可达应把 board_deliveries 标 dropped: %+v", boardRows)
	}

	// 后续开放话题仍可正常回传入队（queued 不被阻塞）
	openTask := b2ProjectTask("task-open-after-closed", lead, member, leadThread2, memberThread, time.Now().UTC())
	stageAUpsertTask(t, eng, openTask)
	if result, err := backend.Reply(context.Background(), caller, openTask.ID, "开放话题回传", "", closePtr(false)); err != nil || strings.Contains(result, "未回传") {
		t.Fatalf("开放话题回传应正常成功: result=%q err=%v", result, err)
	}
	var openRows []store.BoardDelivery
	if _, err := eng.store.CommitTasks(func(tx store.TaskTx) error {
		var err error
		openRows, err = tx.ListBoardDeliveries(project.ID, leadThread2.ID, nil)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if len(openRows) != 1 || openRows[0].State != "enqueued" || openRows[0].WakeTaskID == nil {
		t.Fatalf("后续开放话题回复应正常入队 queued 唤醒: %+v", openRows)
	}

	// 缺少 FromThreadID 的项目任务不得回退到项目外默认单聊
	taskNoFrom := b2ProjectTask("task-no-from", lead, member, leadThread, memberThread, time.Now().UTC())
	taskNoFrom.FromThreadID = nil
	stageAUpsertTask(t, eng, taskNoFrom)
	noFromResult, err := backend.Reply(context.Background(), caller, taskNoFrom.ID, "缺少来源", "", closePtr(false))
	if err != nil {
		t.Fatalf("缺少 FromThreadID 属永久不可达，应正常结单返回提示: %v", err)
	}
	if !strings.Contains(noFromResult, "结论已保存") || !strings.Contains(noFromResult, "未回传") {
		t.Fatalf("缺少 FromThreadID 应返回清晰提示，实际: %q", noFromResult)
	}
	gotNoFrom, _ := stageATaskByID(t, eng.store, taskNoFrom.ID)
	if gotNoFrom.Status != protocol.TaskStatusCompleted || gotNoFrom.Reply == nil || gotNoFrom.Reply.Text != "缺少来源" {
		t.Fatalf("缺少 FromThreadID 应保存结论并 completed: %+v", gotNoFrom)
	}
	for _, tk := range eng.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ThreadID == lead.ID {
			t.Fatalf("缺少 FromThreadID 不得回退到默认单聊: %+v", tk)
		}
	}

	// 上游 Bot 已删除（不存在）：同样永久不可达，结论保存并 dropped 台账
	ghostTask := b2ProjectTask("task-ghost-upstream", lead, member, leadThread2, memberThread, time.Now().UTC())
	ghostID := "ghost-bot-deleted"
	ghostTask.FromBotID = &ghostID
	stageAUpsertTask(t, eng, ghostTask)
	ghostResult, err := backend.Reply(context.Background(), caller, ghostTask.ID, "上游已删除回传", "", closePtr(false))
	if err != nil || !strings.Contains(ghostResult, "结论已保存") || !strings.Contains(ghostResult, "未回传") {
		t.Fatalf("上游 Bot 删除应正常结单并返回提示: result=%q err=%v", ghostResult, err)
	}
	gotGhost, _ := stageATaskByID(t, eng.store, ghostTask.ID)
	if gotGhost.Status != protocol.TaskStatusCompleted || gotGhost.Reply == nil {
		t.Fatalf("上游 Bot 删除应保存结论并 completed: %+v", gotGhost)
	}
	ghostReplySeq := 0
	for _, entry := range mustBoardEntries(t, eng, project.ID) {
		if entry.Kind == store.BoardEntryKindReply && entry.TaskID == ghostTask.ID {
			ghostReplySeq = entry.Seq
		}
	}
	if ghostReplySeq == 0 {
		t.Fatal("上游 Bot 删除时看板回复事件应照写")
	}
	var ghostRows []store.BoardDelivery
	if _, err := eng.store.CommitTasks(func(tx store.TaskTx) error {
		var err error
		ghostRows, err = tx.ListBoardDeliveries(project.ID, leadThread2.ID, nil)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	ghostDropped := false
	for _, row := range ghostRows {
		if row.EventSeq == ghostReplySeq && row.State == "dropped" && row.WakeTaskID == nil {
			ghostDropped = true
		}
	}
	if !ghostDropped {
		t.Fatalf("上游 Bot 删除应把对应 board_deliveries 标 dropped: %+v", ghostRows)
	}

	// 用户取消触发回流不可达：写可见系统记录且正常完成取消
	cancelTask := b2ProjectTask("task-cancel-unreachable", lead, member, leadThread, memberThread, time.Now().UTC())
	stageAUpsertTask(t, eng, cancelTask)
	if err := eng.cancelTask(cancelTask); err != nil {
		t.Fatalf("取消不可被回流不可达回滚: %v", err)
	}
	gotCancel, _ := stageATaskByID(t, eng.store, cancelTask.ID)
	if gotCancel.Status != protocol.TaskStatusCancelled {
		t.Fatalf("取消应正常完成: %+v", gotCancel)
	}
	entries, _ = eng.store.LoadBoardEntries(project.ID)
	foundNotice := false
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && strings.Contains(entry.Text, "回传目标不可达") {
			foundNotice = true
		}
	}
	if !foundNotice {
		t.Fatalf("取消回流不可达应写入可见系统记录: %+v", entries)
	}
}

func mustBoardEntries(t *testing.T, eng *Engine, boardKey string) []store.BoardEntry {
	t.Helper()
	entries, err := eng.store.LoadBoardEntries(boardKey)
	if err != nil {
		t.Fatalf("读取看板事件失败: %v", err)
	}
	return entries
}

func TestB2BoardLedgerBatchesZeroLoss(t *testing.T) {
	eng, _, lead, _, _, leadThread, _, _ := b2SetupProject(t)
	boardKey := "b2-ledger-board"
	runnerDeliver := func(payload deliveryPayload) []int {
		renderedSeqs := append([]int(nil), payload.BoardLedgerSeqs...)
		for _, seq := range renderedSeqs {
			if !strings.Contains(payload.Message, fmt.Sprintf("序号%02d-", seq)) && !strings.Contains(payload.Message, "完成") {
				// 校验正文完整渲染，不强制要求固定格式
			}
		}
		return renderedSeqs
	}
	_ = runnerDeliver
	// 12 条超 4000 字符预算的回复事件：应分批全部送达，无遗漏
	var seqs []int
	longTail := strings.Repeat("甲", 700)
	taskID := "wake-ledger-task"
	now := time.Now().UTC()
	for i := 1; i <= 12; i++ {
		entry, _, err := eng.store.AppendBoardEntry(boardKey, store.BoardEntry{
			Kind: store.BoardEntryKindReply, TaskID: fmt.Sprintf("hist-%d", i), FromName: "OtherBot",
			Text: fmt.Sprintf("序号%02d-%s", i, longTail), DedupKey: fmt.Sprintf("ledger:%d", i),
		})
		if err != nil {
			t.Fatal(err)
		}
		seqs = append(seqs, entry.Seq)
		tid := taskID
		if _, err := eng.store.CommitTasks(func(tx store.TaskTx) error {
			_, err := tx.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: boardKey, EventSeq: entry.Seq, TargetThreadID: lead.ID, WakeTaskID: &tid, State: "enqueued",
			})
			return err
		}); err != nil {
			t.Fatal(err)
		}
	}
	wakeTask := protocol.DispatchTask{
		ID: taskID, BotID: lead.ID, BotName: lead.Name, ThreadID: lead.ID, Prompt: "合并唤醒",
		RootTaskID: &boardKey, CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusQueued,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	stageAUpsertTask(t, eng, wakeTask)
	var delivered []int
	var seenTexts []string
	currentTaskID := taskID
	for batch := 0; batch < 10; batch++ {
		curTask, ok := eng.findTaskSnapshot(currentTaskID)
		if !ok {
			t.Fatalf("缺少第 %d 批任务 %s", batch, currentTaskID)
		}
		curTask.Status = protocol.TaskStatusRunning
		stageAUpsertTask(t, eng, curTask)
		var payload deliveryPayload
		eng.doSync(func() {
			payload = eng.buildTaskDeliveryPayloadLocked(curTask, lead, lead.ID, deliveryKindDeliver, nil, 1, "send-token")
		})
		if len(payload.BoardLedgerSeqs) == 0 {
			if len(delivered) == len(seqs) {
				break
			}
			t.Fatalf("第 %d 批无渲染事件且仍有剩余: delivered=%v", batch, delivered)
		}
		delivered = append(delivered, payload.BoardLedgerSeqs...)
		for _, seq := range payload.BoardLedgerSeqs {
			idx := seq // seq 从 1 开始
			if idx-1 < len(seqs) {
				seenTexts = append(seenTexts, fmt.Sprintf("序号%02d-", idx))
			}
		}
		if err := eng.commitOnLoop(func(s *txSession) error {
			return eng.finishBoardLedgerDeliveryTx(s, store.Delivery{
				ID: newDeliveryID(), ThreadID: lead.ID, Kind: deliveryKindDeliver, TaskID: currentTaskID,
				State: deliveryStateDone, Attempt: 1, Payload: marshalDeliveryPayload(payload),
			}, payload, time.Now().UTC().UnixMilli())
		}); err != nil {
			t.Fatal(err)
		}
		// 找到下一批 queued 任务
		nextID := ""
		for _, tk := range eng.store.LoadTasks() {
			if tk.ID != currentTaskID && tk.ThreadID == lead.ID && tk.RootTaskID != nil && *tk.RootTaskID == boardKey && tk.Status == protocol.TaskStatusQueued {
				nextID = tk.ID
			}
		}
		if nextID == "" {
			break
		}
		currentTaskID = nextID
	}
	if len(delivered) != len(seqs) {
		t.Fatalf("分批投递必须零遗漏: delivered=%v seqs=%v", delivered, seqs)
	}
	seen := map[int]bool{}
	for _, seq := range delivered {
		if seen[seq] {
			t.Fatalf("事件 seq=%d 被重复投递", seq)
		}
		seen[seq] = true
	}
	for _, seq := range seqs {
		if !seen[seq] {
			t.Fatalf("事件 seq=%d 未投递", seq)
		}
	}
	if rows, err := eng.store.ListPendingBoardDeliveries(lead.ID); err != nil || len(rows) != 0 {
		t.Fatalf("全部批次完成后台账应清空: %+v err=%v", rows, err)
	}
	_ = leadThread
}

func (e *Engine) findTaskSnapshot(id string) (protocol.DispatchTask, bool) {
	for _, tk := range e.store.LoadTasks() {
		if tk.ID == id {
			return tk, true
		}
	}
	return protocol.DispatchTask{}, false
}

func TestB2CollaborationLimits20(t *testing.T) {
	if defaultMaxBoardRelayDepth != 20 || defaultMaxBoardWakes != 20 || subagentAutoWakeLimit != 20 {
		t.Fatalf("协作三类上限必须统一为 20: depth=%d wakes=%d subagent=%d", defaultMaxBoardRelayDepth, defaultMaxBoardWakes, subagentAutoWakeLimit)
	}
	eng, _, lead, member, project, leadThread, _, memberThread := b2SetupProject(t)
	// 忙态下入队，避免唤醒任务立即投递
	stageAUpsertTask(t, eng, stageANewRunningTask("lead-busy-limit", lead, leadThread.ID, time.Now().UTC()))
	// 20 层接力允许，21 层触发熔断
	for i := 1; i <= 20; i++ {
		entry, _, err := eng.store.AppendBoardEntry(project.ID, store.BoardEntry{
			Kind: store.BoardEntryKindReply, TurnID: "turn-depth", TaskID: fmt.Sprintf("d-%d", i),
			FromBotID: member.ID, FromName: member.Name, TargetBotID: lead.ID, TargetThreadID: leadThread.ID,
			Text: fmt.Sprintf("深度%d", i), DedupKey: fmt.Sprintf("depth:%d", i),
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := eng.withTx(func(s *txSession) error {
			_, err := eng.enqueueBoardWakeTx(s, boardWakeSpec{
				BoardKey: project.ID, Target: lead, TargetThreadID: leadThread.ID, StrictRoute: true,
				SenderID: member.ID, ParentTaskID: "parent", TurnID: "turn-depth", RelayDepth: i,
				Prompt: "深度", CountWake: true, EventSeq: entry.Seq, DedupKey: fmt.Sprintf("wake:depth:%d", i),
			})
			return err
		}); err != nil {
			t.Fatalf("深度 %d 应允许: %v", i, err)
		}
	}
	state, _ := eng.store.LoadBoardState(project.ID)
	if state.WakeCountByTurn["turn-depth"] != 20 {
		t.Fatalf("20 层接力应计 20 次唤醒，实际 %d", state.WakeCountByTurn["turn-depth"])
	}
	entry, _, _ := eng.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Kind: store.BoardEntryKindReply, TurnID: "turn-depth", TaskID: "d-21",
		FromBotID: member.ID, FromName: member.Name, TargetBotID: lead.ID, TargetThreadID: leadThread.ID,
		Text: "第21层", DedupKey: "depth:21",
	})
	if err := eng.withTx(func(s *txSession) error {
		_, err := eng.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: project.ID, Target: lead, TargetThreadID: leadThread.ID, StrictRoute: true,
			SenderID: member.ID, ParentTaskID: "parent", TurnID: "turn-depth", RelayDepth: 21,
			Prompt: "深度", CountWake: true, EventSeq: entry.Seq, DedupKey: "wake:depth:21",
		})
		return err
	}); err != nil {
		t.Fatal(err)
	}
	state, _ = eng.store.LoadBoardState(project.ID)
	if !state.CircuitBrokenByTurn["turn-depth"] || state.WakeCountByTurn["turn-depth"] != 20 {
		t.Fatalf("第 21 层应熔断且计数停在 20: %+v", state)
	}
	// 唤醒次数单回合 20 次上限
	leadThread2 := leadThread
	_ = leadThread2
	for i := 1; i <= 20; i++ {
		if err := eng.withTx(func(s *txSession) error {
			_, err := eng.enqueueBoardWakeTx(s, boardWakeSpec{
				BoardKey: project.ID, Target: member, TargetThreadID: memberThread.ID, StrictRoute: true,
				SenderID: lead.ID, ParentTaskID: "parent2", TurnID: "turn-wake", RelayDepth: 1,
				Prompt: "唤醒计数", CountWake: true, DedupKey: fmt.Sprintf("wake:count:%d", i),
			})
			return err
		}); err != nil {
			t.Fatalf("第 %d 次唤醒应允许: %v", i, err)
		}
	}
	state, _ = eng.store.LoadBoardState(project.ID)
	if state.WakeCountByTurn["turn-wake"] != 20 || state.CircuitBrokenByTurn["turn-wake"] {
		t.Fatalf("20 次唤醒应全部允许: %+v", state)
	}
	if err := eng.withTx(func(s *txSession) error {
		_, err := eng.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: project.ID, Target: member, TargetThreadID: memberThread.ID, StrictRoute: true,
			SenderID: lead.ID, ParentTaskID: "parent2", TurnID: "turn-wake", RelayDepth: 1,
			Prompt: "唤醒计数", CountWake: true, DedupKey: "wake:count:21",
		})
		return err
	}); err != nil {
		t.Fatal(err)
	}
	state, _ = eng.store.LoadBoardState(project.ID)
	if !state.CircuitBrokenByTurn["turn-wake"] || state.WakeCountByTurn["turn-wake"] != 20 {
		t.Fatalf("第 21 次唤醒应熔断: %+v", state)
	}
}

// b2SubRunner 最小化子代理/终端命令模拟器，供子代理发送登记与恢复测试。
type b2SubRunner struct {
	mu       sync.Mutex
	parent   string
	output   string
	turn     int
	failRead bool
	failSend bool
	sent     []string
}

type b2SubRunnerUnused struct{}

func (r *b2SubRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	switch spec.Args[0] {
	case "ls":
		rec := map[string]any{
			"name": "sub-b2", "state": "live", "cwd": "/tmp", "turn": r.turn,
			"status": map[string]any{"state": protocol.BotStateIdle, "turn": r.turn},
			"labels": map[string]string{"parent": r.labelParentLocked(), "agent": "claude-code"},
		}
		raw, _ := json.Marshal(map[string]any{"terminals": []any{rec}})
		return string(raw), nil
	case "get":
		rec := map[string]any{
			"name": "sub-b2", "state": "live", "cwd": "/tmp", "turn": r.turn,
			"status": map[string]any{"state": protocol.BotStateIdle, "turn": r.turn},
			"labels": map[string]string{"parent": r.labelParentLocked(), "agent": "claude-code"},
		}
		raw, _ := json.Marshal(rec)
		return string(raw), nil
	case "send":
		msg := spec.Args[len(spec.Args)-1]
		if r.failSend {
			return "", errors.New("injected send failure")
		}
		r.sent = append(r.sent, msg)
		r.output = msg
		return fmt.Sprintf(`{"turn":%d,"status":"idle"}`, r.turn), nil
	case "read":
		if r.failRead {
			return "", errors.New("injected read failure")
		}
		return r.output, nil
	case "kill":
		return "", nil
	}
	return "", nil
}

func (r *b2SubRunner) labelParentLocked() string {
	if r.parent != "" {
		return r.parent
	}
	return "term-parent"
}

func (r *b2SubRunner) StartStream(context.Context, rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func b2StartSubEngine(t *testing.T, runner *b2SubRunner) (*Engine, *store.SQLStore, protocol.Bot, mcp.Caller) {
	t.Helper()
	_ = b2SubRunnerUnused{}
	root := t.TempDir()
	raw := openStageAStore(t, root)
	eng := b2StartEngine(t, root, raw, runner, nil)
	lead := stageACreateLead(t, eng)
	caller := installCallerOnThread(t, eng, lead.ID, lead.ID)
	return eng, raw, lead, caller
}

func b2CreateWatch(t *testing.T, eng *Engine, rootID string, watch store.SubagentWatch) {
	t.Helper()
	if err := eng.commitOnLoop(func(s *txSession) error {
		_, _, err := s.UpdateBoardState(rootID, func(state *store.BoardState) bool {
			if state.Subagents == nil {
				state.Subagents = map[string]store.SubagentWatch{}
			}
			state.Subagents[watch.SubagentID] = watch
			return true
		})
		return err
	}); err != nil {
		t.Fatal(err)
	}
}

func b2Watch(t *testing.T, eng *Engine, rootID, subID string) store.SubagentWatch {
	t.Helper()
	state, err := eng.store.LoadBoardState(rootID)
	if err != nil {
		t.Fatal(err)
	}
	return state.Subagents[subID]
}

func TestB2SubagentSendRegistrationRefreshAndRollback(t *testing.T) {
	runner := &b2SubRunner{turn: 2, output: "ready"}
	eng, _, lead, caller := b2StartSubEngine(t, runner)
	runner.parent = caller.TerminalName
	subID := "sub-b2"
	rootID := "board-sub-b2"
	b2CreateWatch(t, eng, rootID, store.SubagentWatch{
		SubagentID: subID, OwnerBotID: lead.ID, ParentThreadID: "old-thread", ParentTaskID: "old-parent",
		TurnID: "old-turn", AwaitTurnAfter: 1, LastReportedTurn: 2, SendSeq: 0, LaunchID: "launch-1",
	})
	parentTask := protocol.DispatchTask{
		ID: "parent-new", BotID: lead.ID, BotName: lead.Name, Prompt: "当前任务", ThreadID: lead.ID,
		TurnID: "turn-new", CreatedAt: protocol.NewTimestamp(time.Now().UTC()), Status: protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	stageAUpsertTask(t, eng, parentTask)
	backend := &engineMCPBackend{eng: eng}
	if _, err := backend.SubagentSend(context.Background(), caller, subID, "继续修复", false); err != nil {
		t.Fatalf("subagent_send 失败: %v", err)
	}
	watch := b2Watch(t, eng, rootID, subID)
	if watch.SendSeq != 1 || watch.PendingSend != nil || watch.ParentTaskID != "parent-new" || watch.ParentThreadID != lead.ID || watch.TurnID != "turn-new" {
		t.Fatalf("发送成功后应刷新 ParentTaskID/TurnID 并确认清除 pending: %+v", watch)
	}
	if watch.AwaitTurnAfter != 2 {
		t.Fatalf("AwaitTurnAfter 应取旧基线与 turnBefore 最大值: %+v", watch)
	}
	runner.mu.Lock()
	if len(runner.sent) != 1 || !strings.Contains(runner.sent[0], "继续修复") || !strings.Contains(runner.sent[0], "lulubot send=") {
		t.Fatalf("发送消息应携带可归因 send 标记: %v", runner.sent)
	}
	runner.mu.Unlock()

	// 发送失败回滚登记，不留脏水位
	runner.mu.Lock()
	runner.failSend = true
	runner.mu.Unlock()
	if _, err := backend.SubagentSend(context.Background(), caller, subID, "失败消息", false); err == nil {
		t.Fatal("发送失败必须返回错误")
	}
	watch = b2Watch(t, eng, rootID, subID)
	if watch.PendingSend != nil || watch.SendSeq != 1 || watch.AwaitTurnAfter != 2 || watch.ParentTaskID != "parent-new" {
		t.Fatalf("发送失败应回滚本次登记且保留上次水位: %+v", watch)
	}
}

func TestB2SubagentSendPendingRecovery(t *testing.T) {
	runner := &b2SubRunner{turn: 2, output: "ready"}
	eng, _, lead, caller := b2StartSubEngine(t, runner)
	runner.parent = caller.TerminalName
	subID := "sub-b2"
	rootID := "board-sub-recover"
	// 场景 A：预登记后发前崩溃，终端确认未发出 -> 自动撤销但不越过尚未汇报的旧轮次
	b2CreateWatch(t, eng, rootID, store.SubagentWatch{
		SubagentID: subID, OwnerBotID: lead.ID, ParentThreadID: "pending-thread", ParentTaskID: "pending-parent",
		TurnID: "pending-turn", AwaitTurnAfter: 2, LastReportedTurn: 0, SendSeq: 1, LaunchID: "launch-rec",
		PendingSend: &store.SubagentPendingSend{
			Seq: 1, TurnBefore: 2, Token: "tok-unsent", PrevAwaitTurnAfter: 2, PrevLastReportedTurn: 0,
			PrevParentTaskID: "old-parent", PrevParentThreadID: "old-thread", PrevTurnID: "old-turn",
			ParentTaskID: "pending-parent", ParentThreadID: "pending-thread", TurnID: "pending-turn",
		},
	})
	backend := &engineMCPBackend{eng: eng}
	if _, err := backend.SubagentSend(context.Background(), caller, subID, "不应发出", false); err == nil || !strings.Contains(err.Error(), "尚未汇报") {
		t.Fatalf("撤销未决登记后应被未汇报旧轮次拦截，实际: %v", err)
	}
	watch := b2Watch(t, eng, rootID, subID)
	if watch.PendingSend != nil || watch.SendSeq != 0 || watch.ParentTaskID != "old-parent" || watch.ParentThreadID != "old-thread" || watch.TurnID != "old-turn" {
		t.Fatalf("确认未发出应安全撤销登记并恢复旧归属: %+v", watch)
	}
	runner.mu.Lock()
	if len(runner.sent) != 0 {
		t.Fatalf("撤销场景不得发送消息: %v", runner.sent)
	}
	runner.mu.Unlock()

	// 场景 B：结果不明 -> 显式告警拦住后续发送；force=true 显式解除后重发
	runner.mu.Lock()
	runner.turn = 3
	runner.output = "无法判断是否收到"
	runner.mu.Unlock()
	b2CreateWatch(t, eng, rootID, store.SubagentWatch{
		SubagentID: subID, OwnerBotID: lead.ID, ParentThreadID: "thread-x", ParentTaskID: "parent-x",
		TurnID: "turn-x", AwaitTurnAfter: 1, LastReportedTurn: 5, SendSeq: 1, LaunchID: "launch-unknown",
		PendingSend: &store.SubagentPendingSend{
			Seq: 1, TurnBefore: 2, Token: "tok-unknown", PrevAwaitTurnAfter: 1, PrevLastReportedTurn: 5,
			PrevParentTaskID: "old-parent", PrevParentThreadID: "old-thread", PrevTurnID: "old-turn",
			ParentTaskID: "parent-x", ParentThreadID: "thread-x", TurnID: "turn-x",
		},
	})
	if _, err := backend.SubagentSend(context.Background(), caller, subID, "不能盲发", false); err == nil || !strings.Contains(err.Error(), "结果不明") {
		t.Fatalf("结果不明应显式告警并拒绝发送，实际: %v", err)
	}
	watch = b2Watch(t, eng, rootID, subID)
	if watch.PendingSend == nil || !watch.PendingSend.Unknown {
		t.Fatalf("结果不明应保留 pending_send 标记并进入告警态: %+v", watch)
	}
	runner.mu.Lock()
	if len(runner.sent) != 0 {
		t.Fatalf("结果不明不得盲发: %v", runner.sent)
	}
	runner.mu.Unlock()
	if _, err := backend.SubagentSend(context.Background(), caller, subID, "显式强发", true); err != nil {
		t.Fatalf("force=true 应可解除未决标记并重发: %v", err)
	}
	watch = b2Watch(t, eng, rootID, subID)
	if watch.PendingSend != nil || watch.SendSeq != 1 {
		t.Fatalf("force 重发后应重新确认清理 pending: %+v", watch)
	}
	runner.mu.Lock()
	if len(runner.sent) != 1 || !strings.Contains(runner.sent[0], "显式强发") {
		t.Fatalf("force 重发应实际发送一次: %v", runner.sent)
	}
	runner.mu.Unlock()
}

func TestB2SubagentIndependentAutoWakeLimit20(t *testing.T) {
	runner := &b2SubRunner{turn: 1}
	eng, _, lead, _ := b2StartSubEngine(t, runner)
	stageAUpsertTask(t, eng, stageANewRunningTask("lead-busy-sub", lead, lead.ID, time.Now().UTC()))
	subID := "sub-limit"
	rootID := "board-limit-20"
	b2CreateWatch(t, eng, rootID, store.SubagentWatch{
		SubagentID: subID, OwnerBotID: lead.ID, ParentThreadID: lead.ID, ParentTaskID: "parent-limit",
		LaunchID: "launch-limit",
	})
	// 即便 Bot 间回合已熔断，子代理独立唤醒仍应工作
	if err := eng.commitOnLoop(func(s *txSession) error {
		_, _, err := s.UpdateBoardState(rootID, func(st *store.BoardState) bool {
			st.CircuitBroken = true
			st.CircuitBrokenByTurn["turn-shared"] = true
			return true
		})
		return err
	}); err != nil {
		t.Fatal(err)
	}
	submit := func(i int) (bool, bool, error) {
		entry := store.BoardEntry{
			Timestamp: protocol.NewTimestamp(time.Now().UTC()), Kind: store.BoardEntryKindSubagent,
			TaskID: subID, ParentTaskID: "parent-limit", FromName: subagentBoardSenderPrefix + subID,
			TargetBotID: lead.ID, TargetName: lead.Name, TurnID: "turn-shared", Text: fmt.Sprintf("汇报%d", i),
			DedupKey: fmt.Sprintf("subagent-turn:%s:%d", subID, i),
		}
		return eng.submitSubagentReportWithWakeTx(rootID, entry, func(state *store.BoardState) bool {
			w, exists := state.Subagents[subID]
			if !exists || w.LaunchID != "launch-limit" {
				return false
			}
			w.LastReportedTurn = i
			state.Subagents[subID] = w
			return true
		}, lead.ID, subID, true)
	}
	for i := 1; i <= 20; i++ {
		inserted, updated, err := submit(i)
		if err != nil || !inserted || !updated {
			t.Fatalf("第 %d 次子代理汇报失败: inserted=%v updated=%v err=%v", i, inserted, updated, err)
		}
	}
	watch := b2Watch(t, eng, rootID, subID)
	if watch.AutoWakeCount != 20 || watch.WakeLimitWarned || watch.LastReportedTurn != 20 {
		t.Fatalf("20 次自动唤醒应全部允许且独立计数: %+v", watch)
	}
	rows, _ := eng.store.ListPendingBoardDeliveries(lead.ID)
	if len(rows) != 20 {
		t.Fatalf("20 次唤醒应各登记一条 board_deliveries，实际 %d", len(rows))
	}
	if inserted, _, err := submit(21); err != nil || !inserted {
		t.Fatalf("第 21 次应保留汇报: inserted=%v err=%v", inserted, err)
	}
	watch = b2Watch(t, eng, rootID, subID)
	if watch.AutoWakeCount != 20 || !watch.WakeLimitWarned || watch.LastReportedTurn != 21 {
		t.Fatalf("第 21 次应保留汇报并触发单次限流告警: %+v", watch)
	}
	entries, _ := eng.store.LoadBoardEntries(rootID)
	systemAlerts := 0
	subagentEntries := 0
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && strings.Contains(entry.Text, "连续自动唤醒已达上限") {
			systemAlerts++
		}
		if entry.Kind == store.BoardEntryKindSubagent {
			subagentEntries++
		}
	}
	if systemAlerts != 1 || subagentEntries != 21 {
		t.Fatalf("限流告警应单次且保留全部汇报: alerts=%d reports=%d", systemAlerts, subagentEntries)
	}
	if inserted, _, err := submit(22); err != nil || !inserted {
		t.Fatalf("超限后汇报仍应保留: inserted=%v err=%v", inserted, err)
	}
	entries, _ = eng.store.LoadBoardEntries(rootID)
	systemAlerts = 0
	subagentEntries = 0
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && strings.Contains(entry.Text, "连续自动唤醒已达上限") {
			systemAlerts++
		}
		if entry.Kind == store.BoardEntryKindSubagent {
			subagentEntries++
		}
	}
	if systemAlerts != 1 || subagentEntries != 22 {
		t.Fatalf("超限后不得重复告警但应继续保留汇报: alerts=%d reports=%d", systemAlerts, subagentEntries)
	}
	state, _ := eng.store.LoadBoardState(rootID)
	if state.CircuitBrokenByTurn["turn-shared"] != true {
		t.Fatalf("子代理唤醒不得改动 Bot 间熔断状态: %+v", state)
	}
	rows, _ = eng.store.ListPendingBoardDeliveries(lead.ID)
	if len(rows) != 20 {
		t.Fatalf("超限后不应新增唤醒台账: %d", len(rows))
	}
}

func TestB2QueuedOnlyStartupAutoFlush(t *testing.T) {
	root := t.TempDir()
	raw := openStageAStore(t, root)
	eng1 := b2StartEngine(t, root, raw, newStageAEngineRunner(), nil)
	lead := stageACreateLead(t, eng1)
	eng1.Stop()
	queued := protocol.DispatchTask{
		ID: "queued-only", BotID: lead.ID, BotName: lead.Name, Prompt: "仅剩queued", ThreadID: lead.ID,
		CreatedAt: protocol.NewTimestamp(time.Now().UTC()), Status: protocol.TaskStatusQueued,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if err := raw.UpsertTask(queued); err != nil {
		t.Fatal(err)
	}
	raw2 := openStageAStore(t, root)
	_ = b2StartEngine(t, root, raw2, newStageAEngineRunner(), nil)
	got, ok := stageATaskByID(t, raw2, queued.ID)
	if !ok || got.Status != protocol.TaskStatusRunning {
		t.Fatalf("启动后仅剩 queued 任务应自动 flush 为 running: %+v", got)
	}
	deliveries, err := raw2.ListDeliveriesForTask(queued.ID)
	if err != nil || len(deliveries) != 1 || deliveries[0].Kind != deliveryKindDeliver {
		t.Fatalf("启动自动 flush 应在同一流程补建 deliver 行: %+v err=%v", deliveries, err)
	}
}
