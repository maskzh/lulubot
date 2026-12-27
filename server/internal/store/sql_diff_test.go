package store

import (
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store/legacyjson"
)

func strPtrSQL(s string) *string { return &s }

func intPtrSQL(v int) *int { return &v }

// jsonNormalized 将实体编码为线协议 JSON 并把不同测试根目录归一为占位符用于逐轮比对。
func jsonNormalized(t *testing.T, v any, roots ...string) string {
	t.Helper()
	raw, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("编码比对对象失败: %v", err)
	}
	out := string(raw)
	for _, root := range roots {
		if root != "" {
			out = strings.ReplaceAll(out, root, "<ROOT>")
		}
	}
	return out
}

func assertDiffEqual(t *testing.T, label, legacyJSON, sqlJSON string) {
	t.Helper()
	if legacyJSON != sqlJSON {
		t.Fatalf("%s 差分不一致:\n legacy=%s\n sql   =%s", label, legacyJSON, sqlJSON)
	}
}

func TestSQLStoreFixedClockDifferential(t *testing.T) {
	legacyRoot := t.TempDir()
	sqlRoot := t.TempDir()
	legacy := legacyjson.NewFileStore(legacyRoot)
	if err := legacy.Bootstrap(); err != nil {
		t.Fatalf("legacy Bootstrap 失败: %v", err)
	}
	// 固定时钟：统一整秒推进，确保旧磁盘整秒截断与库内线协议毫秒编码可比
	now := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	clock := func() protocol.Timestamp { return protocol.NewTimestamp(now) }
	legacy.SetNowFunc(clock)
	sq := openFreshSQLStoreForTest(t, sqlRoot)
	sq.now = clock

	roots := []string{legacyRoot, sqlRoot}
	legacyPath := func(parts ...string) string { return filepath.Join(append([]string{legacyRoot}, parts...)...) }
	sqlPath := func(parts ...string) string { return filepath.Join(append([]string{sqlRoot}, parts...)...) }
	_ = sqlPath

	compareAll := func(stage string) {
		t.Helper()
		assertDiffEqual(t, stage+"/bots", jsonNormalized(t, legacy.LoadBots(), roots...), jsonNormalized(t, sq.LoadBots(), roots...))
		assertDiffEqual(t, stage+"/threads", jsonNormalized(t, legacy.LoadThreads(), roots...), jsonNormalized(t, sq.LoadThreads(), roots...))
		assertDiffEqual(t, stage+"/projects", jsonNormalized(t, mustProjects(legacy), roots...), jsonNormalized(t, mustProjectsSQL(sq), roots...))
		assertDiffEqual(t, stage+"/tasks", jsonNormalized(t, legacy.LoadTasks(), roots...), jsonNormalized(t, sq.LoadTasks(), roots...))
		assertDiffEqual(t, stage+"/surfaces", jsonNormalized(t, legacy.LoadSurfaces(), roots...), jsonNormalized(t, sq.LoadSurfaces(), roots...))
		assertDiffEqual(t, stage+"/schedules", jsonNormalized(t, legacy.LoadSchedules(), roots...), jsonNormalized(t, sq.LoadSchedules(), roots...))
		lc, lok := legacy.LoadReadCursors()
		sc, sok := sq.LoadReadCursors()
		if lok != sok {
			t.Fatalf("%s/read_cursors exists 不一致: legacy=%v sql=%v", stage, lok, sok)
		}
		assertDiffEqual(t, stage+"/read_cursors", jsonNormalized(t, lc, roots...), jsonNormalized(t, sc, roots...))
		for _, threadID := range []string{"b1", "t1u", "b2", "sched-th"} {
			for _, limit := range []int{5, 50} {
				lpage := legacy.LoadTaskHistory(threadID, nil, limit)
				spage := sq.LoadTaskHistory(threadID, nil, limit)
				assertDiffEqual(t, stage+"/history/"+threadID, jsonNormalized(t, lpage, roots...), jsonNormalized(t, spage, roots...))
			}
		}
		assertDiffEqual(t, stage+"/search", jsonNormalized(t, legacy.LoadSearchableMessages(), roots...), jsonNormalized(t, sq.LoadSearchableMessages(), roots...))
		for _, rootID := range []string{"prj-alpha", "task-root-1"} {
			lentries, lerr := legacy.LoadBoardEntries(rootID)
			sentries, serr := sq.LoadBoardEntries(rootID)
			if (lerr != nil) != (serr != nil) {
				t.Fatalf("%s/board/%s entries err 不一致: legacy=%v sql=%v", stage, rootID, lerr, serr)
			}
			assertDiffEqual(t, stage+"/board/"+rootID, jsonNormalized(t, lentries, roots...), jsonNormalized(t, sentries, roots...))
			if lerr == nil {
				lstate, _ := legacy.LoadBoardState(rootID)
				sstate, _ := sq.LoadBoardState(rootID)
				assertDiffEqual(t, stage+"/board_state/"+rootID, jsonNormalized(t, lstate, roots...), jsonNormalized(t, sstate, roots...))
			}
			if legacy.BoardExists(rootID) != sq.BoardExists(rootID) {
				t.Fatalf("%s/board_exists/%s 不一致: legacy=%v sql=%v", stage, rootID, legacy.BoardExists(rootID), sq.BoardExists(rootID))
			}
		}
		lp, _ := legacy.ListPendingBoardsForThread("t1u")
		sp, _ := sq.ListPendingBoardsForThread("t1u")
		assertDiffEqual(t, stage+"/pending_boards", jsonNormalized(t, lp, roots...), jsonNormalized(t, sp, roots...))
		lw, _ := legacy.ListWatchedSubagents()
		sw, _ := sq.ListWatchedSubagents()
		assertDiffEqual(t, stage+"/watched_subagents", jsonNormalized(t, lw, roots...), jsonNormalized(t, sw, roots...))
	}

	// 1. Bot / 话题 / 项目
	b1 := protocol.Bot{
		ID: "b1", Name: "Lumi", AgentID: "codex", WorkspacePath: legacyPath("bots", "b1"),
		MemoryNamespace: "bot-lumi", CreatedAt: protocol.NewTimestamp(now), IsLead: true,
	}
	b2 := protocol.Bot{
		ID: "b2", Name: "Coder", AgentID: "claude-code", WorkspacePath: legacyPath("bots", "b2"),
		MemoryNamespace: "bot-coder", CreatedAt: protocol.NewTimestamp(now),
	}
	b1SQL := b1
	b1SQL.WorkspacePath = sqlPath("bots", "b1")
	b2SQL := b2
	b2SQL.WorkspacePath = sqlPath("bots", "b2")
	if err := legacy.SaveBots([]protocol.Bot{b1, b2}); err != nil {
		t.Fatal(err)
	}
	if err := sq.SaveBots([]protocol.Bot{b1SQL, b2SQL}); err != nil {
		t.Fatal(err)
	}

	legacyThreads := []protocol.Thread{
		{ID: "b1", BotID: "b1", Title: "Lumi", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
			RunDir: legacyPath("bots", "b1"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now)},
		{ID: "t1u", BotID: "b1", Title: "用户话题", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen,
			RunDir: legacyPath("threads", "t1u"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now)},
		{ID: "b2", BotID: "b2", Title: "Coder", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
			RunDir: legacyPath("bots", "b2"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now)},
		{ID: "sched-th", BotID: "b1", Title: "定时", Kind: protocol.ThreadKindSchedule, Status: protocol.ThreadStatusOpen,
			RunDir: legacyPath("threads", "sched-th"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now)},
	}
	sqlThreads := make([]protocol.Thread, len(legacyThreads))
	copy(sqlThreads, legacyThreads)
	sqlThreads[0].RunDir = sqlPath("bots", "b1")
	sqlThreads[1].RunDir = sqlPath("threads", "t1u")
	sqlThreads[2].RunDir = sqlPath("bots", "b2")
	sqlThreads[3].RunDir = sqlPath("threads", "sched-th")
	if err := legacy.SaveThreads(legacyThreads); err != nil {
		t.Fatal(err)
	}
	if err := sq.SaveThreads(sqlThreads); err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-alpha", Name: "Alpha", LeadBotID: "b1", MemberBotIDs: []string{"b1", "b2"}, Status: protocol.ProjectStatusActive, CreatedAt: protocol.NewTimestamp(now)}
	if err := legacy.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	if err := sq.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	compareAll("setup")

	// 2. 任务增改删、同毫秒顺序
	now = now.Add(time.Second)
	baseTask := func(id, threadID, botID string) protocol.DispatchTask {
		return protocol.DispatchTask{
			ID: id, BotID: botID, BotName: "Lumi", ThreadID: threadID,
			Prompt: "prompt-" + id, Status: protocol.TaskStatusRunning,
			CreatedAt: protocol.NewTimestamp(now),
		}
	}
	upsertBoth := func(task protocol.DispatchTask) {
		t.Helper()
		if err := legacy.UpsertTask(task); err != nil {
			t.Fatalf("legacy UpsertTask 失败: %v", err)
		}
		if err := sq.UpsertTask(task); err != nil {
			t.Fatalf("sql UpsertTask 失败: %v", err)
		}
	}
	t1 := baseTask("t1", "b1", "b1")
	upsertBoth(t1)
	// 更新为完成并附带回复与合法中间态
	updateBoth := func(id string, mutate func(*protocol.DispatchTask) bool) {
		t.Helper()
		lres, lok, lerr := legacy.UpdateTask(id, mutate)
		sres, sok, serr := sq.UpdateTask(id, mutate)
		if lerr != nil || serr != nil || lok != sok {
			t.Fatalf("UpdateTask %s 不一致: legacy(%v,%v,%v) sql(%v,%v,%v)", id, lres, lok, lerr, sres, sok, serr)
		}
		if lok {
			assertDiffEqual(t, "update/"+id, jsonNormalized(t, lres, roots...), jsonNormalized(t, sres, roots...))
		}
	}
	updateBoth("t1", func(tk *protocol.DispatchTask) bool {
		tk.Status = protocol.TaskStatusCompleted
		completed := protocol.NewTimestamp(now)
		tk.CompletedAt = &completed
		tk.Reply = &protocol.TaskReply{Text: "done", CreatedAt: protocol.NewTimestamp(now), SurfaceIDs: []string{"sf-1"}}
		return true
	})
	// 合法中间态：running + Reply 不应被清空
	tmid := baseTask("t-mid", "b1", "b1")
	tmid.Reply = &protocol.TaskReply{Text: "中间回复", CreatedAt: protocol.NewTimestamp(now)}
	upsertBoth(tmid)
	compareAll("tasks-basic")

	// 同毫秒多条任务与更新保号
	tA := baseTask("tA", "b1", "b1")
	tB := baseTask("tB", "b1", "b1")
	tC := baseTask("tC", "b1", "b1")
	upsertBoth(tA)
	upsertBoth(tB)
	upsertBoth(tC)
	assertDiffEqual(t, "same-ms/order", jsonNormalized(t, legacy.LoadTasks(), roots...), jsonNormalized(t, sq.LoadTasks(), roots...))
	updateBoth("tA", func(tk *protocol.DispatchTask) bool {
		tk.Prompt = "tA-updated"
		return true
	})
	updateBoth("tB", func(tk *protocol.DispatchTask) bool { return false })
	// 删除最大 seq 后再插入：绝不复用旧 seq
	if err := legacy.DeleteTask("tC"); err != nil {
		t.Fatal(err)
	}
	if err := sq.DeleteTask("tC"); err != nil {
		t.Fatal(err)
	}
	tD := baseTask("tD", "b1", "b1")
	upsertBoth(tD)
	if _, ok := legacy.FindTaskByID("b1", "tD"); !ok {
		t.Fatalf("legacy 找不到 tD")
	}
	if _, ok := sq.FindTaskByID("b1", "tD"); !ok {
		t.Fatalf("sql 找不到 tD")
	}
	records, _, err := sq.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	seqByID := map[string]int64{}
	for _, rec := range records {
		seqByID[rec.Task.ID] = rec.Seq
	}
	if seqByID["tD"] <= seqByID["tA"] {
		t.Fatalf("新任务 seq 应严格大于旧任务: %+v", seqByID)
	}
	compareAll("tasks-same-ms")

	// 3. 卡片增改与 dismiss
	now = now.Add(time.Second)
	sf1 := protocol.BotSurface{ID: "sf-1", BotID: "b1", ThreadID: "b1", TaskID: strPtrSQL("t1"), Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now)}
	sf2 := protocol.BotSurface{ID: "sf-2", BotID: "b1", ThreadID: "b1", Mode: protocol.SurfaceModeBlocking, Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now)}
	for _, sf := range []protocol.BotSurface{sf1, sf2} {
		if err := legacy.UpsertSurface(sf); err != nil {
			t.Fatal(err)
		}
		if err := sq.UpsertSurface(sf); err != nil {
			t.Fatal(err)
		}
	}
	now = now.Add(time.Second)
	sf1.UpdatedAt = protocol.NewTimestamp(now)
	sf1.Status = protocol.SurfaceStatusResolved
	if err := legacy.UpsertSurface(sf1); err != nil {
		t.Fatal(err)
	}
	if err := sq.UpsertSurface(sf1); err != nil {
		t.Fatal(err)
	}
	ldismiss, lerr := legacy.DismissActiveBlockingSurfaces(func(sf protocol.BotSurface) bool { return sf.ID == "sf-2" })
	sdismiss, serr := sq.DismissActiveBlockingSurfaces(func(sf protocol.BotSurface) bool { return sf.ID == "sf-2" })
	if lerr != nil || serr != nil || ldismiss != sdismiss {
		t.Fatalf("dismiss 不一致: legacy(%v,%v) sql(%v,%v)", ldismiss, lerr, sdismiss, serr)
	}
	compareAll("surfaces")

	// 4. 定时任务
	now = now.Add(time.Second)
	schedule := protocol.BotSchedule{
		ID: "sched-1", BotID: "b1", ThreadID: "sched-th", Name: "每日任务", Prompt: "跑一下",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtrSQL("0 9 * * *")},
		SessionMode: protocol.ScheduleSessionIsolated, Enabled: true, CreatedAt: protocol.NewTimestamp(now),
	}
	if err := legacy.UpsertSchedule(schedule); err != nil {
		t.Fatal(err)
	}
	if err := sq.UpsertSchedule(schedule); err != nil {
		t.Fatal(err)
	}
	now = now.Add(time.Second)
	schedule.FireCount = 1
	schedule.Name = "每日任务-改"
	if err := legacy.UpsertSchedule(schedule); err != nil {
		t.Fatal(err)
	}
	if err := sq.UpsertSchedule(schedule); err != nil {
		t.Fatal(err)
	}
	compareAll("schedules")

	// 5. 已读游标
	cursors := map[string]time.Time{
		"b1":  time.Date(2026, 12, 27, 10, 0, 0, 999000000, time.UTC),
		"t1u": time.Date(2026, 12, 27, 10, 0, 1, 500000000, time.UTC),
	}
	if err := legacy.SaveReadCursors(cursors); err != nil {
		t.Fatal(err)
	}
	if err := sq.SaveReadCursors(cursors); err != nil {
		t.Fatal(err)
	}
	compareAll("cursors")

	// 6. 跨 200 条归档（任务与关联卡片同事务）与跨页分页
	now = now.Add(time.Second)
	for i := 0; i < 205; i++ {
		ts := now.Add(time.Duration(i) * time.Second)
		tk := protocol.DispatchTask{
			ID: "bulk-" + pad3(i), BotID: "b1", BotName: "Lumi", ThreadID: "t1u",
			Prompt: "bulk-prompt-" + pad3(i), Status: protocol.TaskStatusCompleted,
			CreatedAt: protocol.NewTimestamp(ts),
			CompletedAt: func() *protocol.Timestamp {
				v := protocol.NewTimestamp(ts)
				return &v
			}(),
		}
		if i == 0 {
			linked := protocol.BotSurface{ID: "sf-archived", BotID: "b1", ThreadID: "t1u", Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusResolved, CreatedAt: protocol.NewTimestamp(ts), UpdatedAt: protocol.NewTimestamp(ts)}
			if err := legacy.UpsertSurface(linked); err != nil {
				t.Fatal(err)
			}
			if err := sq.UpsertSurface(linked); err != nil {
				t.Fatal(err)
			}
			tk.Reply = &protocol.TaskReply{Text: "bulk-reply", CreatedAt: protocol.NewTimestamp(ts), SurfaceIDs: []string{"sf-archived"}}
		}
		if err := legacy.UpsertTask(tk); err != nil {
			t.Fatal(err)
		}
		if err := sq.UpsertTask(tk); err != nil {
			t.Fatal(err)
		}
	}
	compareAll("archive-205")
	// 跨页分页：按创建时间正序，limit=37 连续翻页直到取完
	var before *string
	for pageIdx := 0; pageIdx < 10; pageIdx++ {
		lpage := legacy.LoadTaskHistory("t1u", before, 37)
		spage := sq.LoadTaskHistory("t1u", before, 37)
		assertDiffEqual(t, "archive-page/"+pad3(pageIdx), jsonNormalized(t, lpage, roots...), jsonNormalized(t, spage, roots...))
		if !lpage.HasMore || len(lpage.Tasks) == 0 {
			break
		}
		firstID := lpage.Tasks[0].ID
		before = &firstID
	}

	// 7. 看板：追加、去重、mark read、状态更新、子代理汇报
	now = now.Add(time.Second)
	appendBoardBoth := func(rootID string, entry BoardEntry) {
		t.Helper()
		lres, lins, lerr := legacy.AppendBoardEntry(rootID, entry)
		sres, sins, serr := sq.AppendBoardEntry(rootID, entry)
		if lerr != nil || serr != nil || lins != sins {
			t.Fatalf("AppendBoardEntry %s 不一致: legacy(%v,%v,%v) sql(%v,%v,%v)", rootID, lres, lins, lerr, sres, sins, serr)
		}
		assertDiffEqual(t, "append/"+rootID, jsonNormalized(t, lres, roots...), jsonNormalized(t, sres, roots...))
	}
	appendBoardBoth("prj-alpha", BoardEntry{Kind: BoardEntryKindRoot, TaskID: "t1", FromBotID: "b1", FromName: "Lumi", Text: "root", DedupKey: "root:t1", Timestamp: protocol.NewTimestamp(now)})
	appendBoardBoth("prj-alpha", BoardEntry{Kind: BoardEntryKindNote, TaskID: "t1", FromName: "Lumi", Text: "note", DedupKey: "note:1"})
	appendBoardBoth("prj-alpha", BoardEntry{Kind: BoardEntryKindNote, TaskID: "t1", FromName: "Lumi", Text: "note-dup", DedupKey: "note:1"})
	appendBoardBoth("prj-alpha", BoardEntry{Kind: BoardEntryKindWake, TurnID: "turn-1", TaskID: "t1", FromName: "Lumi", DedupKey: "wake:turn-1"})
	appendBoardBoth("prj-alpha", BoardEntry{Kind: BoardEntryKindRead, FromThreadID: "t1u", Text: "read", ReadSeq: 4, DedupKey: "read:t1u:4"})
	appendBoardBoth("task-root-1", BoardEntry{Kind: BoardEntryKindRoot, TaskID: "t1", FromBotID: "b1", FromName: "Lumi", Text: "shared-root", DedupKey: "root:t1", Timestamp: protocol.NewTimestamp(now)})
	if err := legacy.MarkBoardRead("prj-alpha", "t1u", 6); err != nil {
		t.Fatal(err)
	}
	if err := sq.MarkBoardRead("prj-alpha", "t1u", 6); err != nil {
		t.Fatal(err)
	}
	updateStateBoth := func(rootID string, mutate func(*BoardState) bool) {
		t.Helper()
		lst, lupd, lerr := legacy.UpdateBoardState(rootID, mutate)
		sst, supd, serr := sq.UpdateBoardState(rootID, mutate)
		if lerr != nil || serr != nil || lupd != supd {
			t.Fatalf("UpdateBoardState %s 不一致: legacy(%v,%v) sql(%v,%v)", rootID, lupd, lerr, supd, serr)
		}
		assertDiffEqual(t, "board_state_update/"+rootID, jsonNormalized(t, lst, roots...), jsonNormalized(t, sst, roots...))
	}
	updateStateBoth("prj-alpha", func(s *BoardState) bool {
		s.PendingWakeByThread = map[string]bool{"t1u": true}
		s.PendingWakeRequesterByThread = map[string]string{"t1u": "b1"}
		s.PendingWakeTaskIDByThread = map[string]string{"t1u": "t1"}
		return true
	})
	upsertStateBoth := func(rootID string, mutate func(*BoardState) bool) {
		t.Helper()
		lst, lupd, lerr := legacy.UpsertBoardState(rootID, mutate)
		sst, supd, serr := sq.UpsertBoardState(rootID, mutate)
		if lerr != nil || serr != nil || lupd != supd {
			t.Fatalf("UpsertBoardState %s 不一致: legacy(%v,%v) sql(%v,%v)", rootID, lupd, lerr, supd, serr)
		}
		assertDiffEqual(t, "board_state_upsert/"+rootID, jsonNormalized(t, lst, roots...), jsonNormalized(t, sst, roots...))
	}
	upsertStateBoth("prj-empty-state", func(s *BoardState) bool {
		s.CoordinatorBotID = "b1"
		return true
	})
	subEntry := BoardEntry{Kind: BoardEntryKindSubagent, TaskID: "t1", FromName: "sub", Text: "sub-report", DedupKey: "sub:1"}
	lins, lupd, lerr := legacy.AppendSubagentBoardReport("prj-alpha", subEntry, func(s *BoardState) bool {
		s.Subagents = map[string]SubagentWatch{"sub-1": {SubagentID: "sub-1", OwnerBotID: "b1", AwaitTurnAfter: 1, StartedAt: func() *protocol.Timestamp { v := protocol.NewTimestamp(now); return &v }()}}
		return true
	})
	sins, supd, serr := sq.AppendSubagentBoardReport("prj-alpha", subEntry, func(s *BoardState) bool {
		s.Subagents = map[string]SubagentWatch{"sub-1": {SubagentID: "sub-1", OwnerBotID: "b1", AwaitTurnAfter: 1, StartedAt: func() *protocol.Timestamp { v := protocol.NewTimestamp(now); return &v }()}}
		return true
	})
	if lerr != nil || serr != nil || lins != sins || lupd != supd {
		t.Fatalf("AppendSubagentBoardReport 不一致: legacy(%v,%v,%v) sql(%v,%v,%v)", lins, lupd, lerr, sins, supd, serr)
	}
	// 重复 dedupKey 子代理汇报应幂等
	lins2, lupd2, _ := legacy.AppendSubagentBoardReport("prj-alpha", subEntry, func(s *BoardState) bool { return true })
	sins2, supd2, _ := sq.AppendSubagentBoardReport("prj-alpha", subEntry, func(s *BoardState) bool { return true })
	if lins2 != sins2 || lupd2 != supd2 || lins2 {
		t.Fatalf("重复子代理汇报幂等不一致: legacy(%v,%v) sql(%v,%v)", lins2, lupd2, sins2, supd2)
	}
	compareAll("boards")

	// 8. DeleteBot：删除 Bot 及其话题/任务/卡片/定时任务/游标
	if err := legacy.DeleteBot("b2"); err != nil {
		t.Fatal(err)
	}
	deleted, err := sq.DeleteBotWithResult("b2")
	if err != nil {
		t.Fatalf("sql DeleteBot 失败: %v", err)
	}
	if deleted.CommitSeq == 0 || len(deleted.ThreadIDs) != 1 || deleted.ThreadIDs[0] != "b2" {
		t.Fatalf("DeletedBot 结果异常: %+v", deleted)
	}
	compareAll("delete-bot")
	if seq2 := legacy.LoadBots(); len(seq2) != 1 || seq2[0].ID != "b1" {
		t.Fatalf("legacy 删除后 Bot 异常: %+v", seq2)
	}
	// 已删 Bot 的迟到写必须返回 ErrNotFound（SQL 侧归属校验）
	lateTask := baseTask("t-late", "b2", "b2")
	if err := sq.UpsertTask(lateTask); err == nil {
		t.Fatalf("已删 Bot 的迟到任务写入应返回错误")
	}
	// ListWatchedSubagents / Pending 仍一致
	compareAll("delete-bot-final")

	// 9. 删除后再次插入（seq 不复用由 tD 测试覆盖），以及 DeleteBot CommitSeq 递增
	if deleted.CommitSeq == 0 {
		t.Fatalf("DeleteBot 应返回递增 CommitSeq")
	}
}

func mustProjects(s *legacyjson.FileStore) []protocol.Project {
	p, _ := s.LoadProjects()
	return p
}

func mustProjectsSQL(s *SQLStore) []protocol.Project {
	p, _ := s.LoadProjects()
	return p
}

func pad3(i int) string {
	s := []byte{'0', '0', '0'}
	for pos := 2; pos >= 0 && i > 0; pos-- {
		s[pos] = byte('0' + i%10)
		i /= 10
	}
	return string(s)
}

// TestSQLStorePrecisionWireVsDisk 独立断言线协议毫秒四舍五入与旧磁盘整秒截断精度。
func TestSQLStorePrecisionWireVsDisk(t *testing.T) {
	legacyRoot := t.TempDir()
	sqlRoot := t.TempDir()
	legacy := legacyjson.NewFileStore(legacyRoot)
	if err := legacy.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	at := time.Date(2026, 12, 27, 10, 0, 0, 900*int(time.Millisecond), time.UTC)
	clock := func() protocol.Timestamp { return protocol.NewTimestamp(at) }
	legacy.SetNowFunc(clock)
	sq := openFreshSQLStoreForTest(t, sqlRoot)
	sq.now = clock

	bot := protocol.Bot{ID: "b1", Name: "Lumi", AgentID: "codex", WorkspacePath: filepath.Join(sqlRoot, "bots", "b1"), MemoryNamespace: "bot-lumi", CreatedAt: protocol.NewTimestamp(at), IsLead: true}
	legacyBot := bot
	legacyBot.WorkspacePath = filepath.Join(legacyRoot, "bots", "b1")
	if err := legacy.UpsertBot(legacyBot); err != nil {
		t.Fatal(err)
	}
	if err := sq.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	// 旧磁盘 JSON 按整秒截断
	legacyWire, _ := json.Marshal(legacy.LoadBots()[0].CreatedAt)
	if string(legacyWire) != `"2026-12-27T10:00:00.000Z"` {
		t.Fatalf("旧磁盘应整秒截断，实际 %s", legacyWire)
	}
	// SQL 库内 body 按线协议毫秒四舍五入
	sqlWire, _ := json.Marshal(sq.LoadBots()[0].CreatedAt)
	if string(sqlWire) != `"2026-12-27T10:00:00.900Z"` {
		t.Fatalf("SQL 应保留线协议毫秒精度，实际 %s", sqlWire)
	}
}
