package store

import (
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func testScheduleKind(now protocol.Timestamp) protocol.ScheduleKind {
	return protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &now}
}

func seedBotAndThread(t *testing.T, st *SQLStore, botID, threadID string) {
	t.Helper()
	now := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))
	if err := st.UpsertBot(protocol.Bot{
		ID: botID, Name: botID, AgentID: "codex", WorkspacePath: filepath.Join(st.RootDir(), "bots", botID),
		MemoryNamespace: "bot-" + botID, CreatedAt: now,
	}); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: threadID, BotID: botID, Title: threadID, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: filepath.Join(st.RootDir(), "bots", botID), LaunchMode: protocol.ThreadLaunchModeHosted,
		CreatedAt: now, UpdatedAt: now, LastActiveAt: now,
	}); err != nil {
		t.Fatalf("UpsertThread 失败: %v", err)
	}
}

func TestCommitTasksSeqCommitSeqAndArchiveBoundary(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	seedBotAndThread(t, st, "b1", "th1")
	base := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)

	// 1. 新增任务得到 seq=1，更新严格保号，CommitSeq 递增
	first := protocol.DispatchTask{ID: "task-1", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p1",
		Status: protocol.TaskStatusRunning, CreatedAt: protocol.NewTimestamp(base)}
	res, err := st.CommitTasks(func(tx TaskTx) error {
		rec, err := tx.PutTask(first)
		if err != nil {
			return err
		}
		if rec.Seq != 1 {
			t.Fatalf("首个任务 seq 应为 1，实际 %d", rec.Seq)
		}
		return nil
	})
	if err != nil || res.CommitSeq != 1 || len(res.Upserted) != 1 || res.Upserted[0].Seq != 1 {
		t.Fatalf("首次提交结果异常: res=%+v err=%v", res, err)
	}
	res2, err := st.CommitTasks(func(tx TaskTx) error {
		rec, ok, err := tx.GetTask("task-1")
		if err != nil || !ok {
			return err
		}
		updated := rec.Task
		updated.Status = protocol.TaskStatusCompleted
		updated.Reply = &protocol.TaskReply{Text: "结论", CreatedAt: protocol.NewTimestamp(base)}
		_, err = tx.PutTask(updated)
		return err
	})
	if err != nil || res2.CommitSeq != 2 || len(res2.Upserted) != 1 || res2.Upserted[0].Seq != 1 {
		t.Fatalf("更新应保号 seq=1 且 CommitSeq=2: res=%+v err=%v", res2, err)
	}

	// 2. 合法中间态：cancelled + Reply 原样保留
	mid := protocol.DispatchTask{ID: "task-mid", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p-mid",
		Status: protocol.TaskStatusCancelled, CreatedAt: protocol.NewTimestamp(base.Add(time.Second)),
		Reply: &protocol.TaskReply{Text: "不应清空", CreatedAt: protocol.NewTimestamp(base.Add(2 * time.Second))}}
	if err := st.UpsertTask(mid); err != nil {
		t.Fatalf("UpsertTask 中间态失败: %v", err)
	}
	got, ok := st.FindTaskByID("th1", "task-mid")
	if !ok || got.Reply == nil || got.Reply.Text != "不应清空" {
		t.Fatalf("非法状态迁移不得清空 Reply: %+v", got)
	}

	// 3. 删除最大 seq 后再插入绝不复用旧号
	records, commitSeq, err := st.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	var maxSeq int64
	for _, rec := range records {
		if rec.Seq > maxSeq {
			maxSeq = rec.Seq
		}
	}
	maxID := ""
	for _, rec := range records {
		if rec.Seq == maxSeq {
			maxID = rec.Task.ID
		}
	}
	if err := st.DeleteTask(maxID); err != nil {
		t.Fatal(err)
	}
	next := protocol.DispatchTask{ID: "task-after-delete", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p-next",
		Status: protocol.TaskStatusCompleted, CreatedAt: protocol.NewTimestamp(base.Add(3 * time.Second))}
	res3, err := st.CommitTasks(func(tx TaskTx) error {
		_, err := tx.PutTask(next)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if res3.Upserted[0].Seq <= maxSeq {
		t.Fatalf("删除最大 seq 后再插入不得复用旧号: maxSeq=%d newSeq=%d", maxSeq, res3.Upserted[0].Seq)
	}

	// 4. 同毫秒跨 200 条归档边界：任务与关联卡片同事务归档
	seedBotAndThread(t, st, "b2", "th2")
	sameMS := protocol.NewTimestamp(base.Add(10 * time.Second))
	surface := protocol.BotSurface{ID: "sf-old", BotID: "b2", ThreadID: "th2", Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusResolved, CreatedAt: sameMS, UpdatedAt: sameMS}
	if err := st.UpsertSurface(surface); err != nil {
		t.Fatal(err)
	}
	var archivedID string
	totalArchived := 0
	surfaceArchived := false
	for i := 0; i < 205; i++ {
		task := protocol.DispatchTask{ID: fmt.Sprintf("bulk-%03d", i), BotID: "b2", BotName: "B2", ThreadID: "th2",
			Prompt: fmt.Sprintf("p-%03d", i), Status: protocol.TaskStatusCompleted, CreatedAt: sameMS}
		if i == 0 {
			task.Reply = &protocol.TaskReply{Text: "old", CreatedAt: sameMS, SurfaceIDs: []string{"sf-old"}}
			archivedID = task.ID
		}
		res, err := st.CommitTasks(func(tx TaskTx) error {
			_, err := tx.PutTask(task)
			return err
		})
		if err != nil {
			t.Fatal(err)
		}
		totalArchived += len(res.Archived)
		for _, id := range res.Archived {
			if id == archivedID {
				if len(res.ArchivedSurfaces) != 1 || res.ArchivedSurfaces[0] != "sf-old" {
					t.Fatalf("任务归档应与关联卡片同事务: ArchivedSurfaces=%v", res.ArchivedSurfaces)
				}
				surfaceArchived = true
				for _, rec := range res.Upserted {
					if rec.Task.ID == archivedID {
						t.Fatalf("已归档任务不应留在 Upserted 中")
					}
				}
			}
		}
		for _, id := range res.ArchivedSurfaces {
			if id == "sf-old" {
				surfaceArchived = true
			}
		}
	}
	if totalArchived != 5 || !surfaceArchived {
		t.Fatalf("205 条同毫秒任务跨 200 边界应累计归档 5 条且归档关联卡片: total=%d surfaceArchived=%v", totalArchived, surfaceArchived)
	}
	activeTh2 := 0
	for _, tk := range st.LoadTasks() {
		if tk.ThreadID == "th2" {
			activeTh2++
		}
	}
	if activeTh2 != 200 {
		t.Fatalf("th2 活跃任务应保留 200 条，实际 %d", activeTh2)
	}
	if len(st.LoadSurfaces()) != 0 {
		t.Fatalf("归档卡片不应出现在活跃卡片列表")
	}
	// 活跃与归档跨页分页可正常读取
	page1 := st.LoadTaskHistory("th2", nil, 50)
	if len(page1.Tasks) != 50 || !page1.HasMore {
		t.Fatalf("归档分页第一页异常: len=%d hasMore=%v", len(page1.Tasks), page1.HasMore)
	}
	pageLast := st.LoadTaskHistory("th2", nil, 1000)
	if len(pageLast.Tasks) != 205 || pageLast.HasMore {
		t.Fatalf("归档全量应 205 条: len=%d", len(pageLast.Tasks))
	}
	if commitSeq == 0 {
		t.Fatalf("LoadTasksWithSeq 应返回非零 CommitSeq")
	}
}

func TestTaskCallbackReentryGuard(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	seedBotAndThread(t, st, "b1", "th1")
	base := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))

	err := st.RunTx(func(tx StoreTx) error {
		if _, err := tx.Exec(`INSERT INTO meta(key, value) VALUES('reentry-check','1')`); err != nil {
			return err
		}
		err := st.UpsertTask(protocol.DispatchTask{ID: "t-reentry", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p",
			Status: protocol.TaskStatusQueued, CreatedAt: base})
		if !errors.Is(err, ErrTxReentrant) {
			t.Fatalf("RunTx 回调重入 Store 应返回 ErrTxReentrant，实际 %v", err)
		}
		return err
	})
	if !errors.Is(err, ErrTxReentrant) {
		t.Fatalf("外层应收到 ErrTxReentrant，实际 %v", err)
	}
	if _, ok := st.FindTaskByID("th1", "t-reentry"); ok {
		t.Fatalf("重入失败应回滚整个事务")
	}

	_, err = st.CommitTasks(func(tx TaskTx) error {
		if _, err := tx.PutTask(protocol.DispatchTask{ID: "t-reentry-2", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p",
			Status: protocol.TaskStatusQueued, CreatedAt: base}); err != nil {
			return err
		}
		if _, _, err := st.LoadTasksWithSeq(); !errors.Is(err, ErrTxReentrant) {
			t.Fatalf("回调内读取也应被重入守卫阻断: %v", err)
		}
		_, _, err := st.AppendBoardEntry("board-x", BoardEntry{Kind: BoardEntryKindNote, Text: "x"})
		if !errors.Is(err, ErrTxReentrant) {
			t.Fatalf("CommitTasks 回调重入写应返回 ErrTxReentrant，实际 %v", err)
		}
		return err
	})
	if !errors.Is(err, ErrTxReentrant) {
		t.Fatalf("CommitTasks 外层应收到 ErrTxReentrant，实际 %v", err)
	}
	if _, ok := st.FindTaskByID("th1", "t-reentry-2"); ok {
		t.Fatalf("CommitTasks 重入失败应回滚任务写入")
	}
}

func TestReplaceAPIsDiffDeleteAndArchivedIsolation(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	now := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))
	// 两个 Bot 与话题
	seedBotAndThread(t, st, "b1", "t1")
	seedBotAndThread(t, st, "b2", "t2")
	bots := st.LoadBots()
	if err := st.SaveBots(bots[:1]); err != nil {
		t.Fatalf("SaveBots 差集失败: %v", err)
	}
	threads := st.LoadThreads()
	if len(threads) != 1 || threads[0].ID != "t1" {
		t.Fatalf("SaveBots 删除 b2 只应级联 b2 话题且保留 b1: %+v", threads)
	}
	// SaveThreads 差集删除不误伤其他话题与任务
	seedBotAndThread(t, st, "b2", "t2")
	taskT1 := protocol.DispatchTask{ID: "task-t1", BotID: "b1", BotName: "B1", ThreadID: "t1", Prompt: "p", Status: protocol.TaskStatusCompleted, CreatedAt: now}
	if err := st.UpsertTask(taskT1); err != nil {
		t.Fatal(err)
	}
	threads = st.LoadThreads()
	var onlyT1 []protocol.Thread
	for _, th := range threads {
		if th.ID == "t1" {
			onlyT1 = append(onlyT1, th)
		}
	}
	if err := st.SaveThreads(onlyT1); err != nil {
		t.Fatal(err)
	}
	if _, ok := st.FindTaskByID("t1", "task-t1"); !ok {
		t.Fatalf("SaveThreads 不应影响其他话题任务")
	}

	// 归档卡片隔离：SaveSurfaces 仅替换活跃集合
	archived := protocol.BotSurface{ID: "sf-arch", BotID: "b1", ThreadID: "t1", Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusResolved, CreatedAt: now, UpdatedAt: now}
	if err := st.UpsertSurface(archived); err != nil {
		t.Fatal(err)
	}
	if err := st.withWriteTx(func(tx *sql.Tx) error {
		_, err := tx.Exec(`UPDATE surfaces SET archived=1, archived_task_id='old-task' WHERE id='sf-arch'`)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	active := protocol.BotSurface{ID: "sf-active", BotID: "b1", ThreadID: "t1", Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now}
	if err := st.SaveSurfaces([]protocol.BotSurface{active}); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveSurfaces([]protocol.BotSurface{}); err != nil {
		t.Fatal(err)
	}
	var archivedCount int
	if err := st.readDB.QueryRow(`SELECT COUNT(*) FROM surfaces WHERE id='sf-arch' AND archived=1`).Scan(&archivedCount); err != nil || archivedCount != 1 {
		t.Fatalf("SaveSurfaces 不得误伤已归档卡片: count=%d err=%v", archivedCount, err)
	}

	// PruneOrphanedState 仅清理 archived=0 的孤儿卡片
	orphanActive := protocol.BotSurface{ID: "sf-orphan", BotID: "b1", ThreadID: "t1", Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now}
	if err := st.UpsertSurface(orphanActive); err != nil {
		t.Fatal(err)
	}
	if err := st.withWriteTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec(`UPDATE surfaces SET bot_id='gone-bot' WHERE id='sf-orphan'`); err != nil {
			return err
		}
		_, err := tx.Exec(`INSERT INTO surfaces(id, bot_id, thread_id, task_id, archived_task_id, status, mode, updated_ms, archived, ord, body)
			VALUES('sf-orphan-arch', 'gone-bot', 't1', NULL, 'old-task', 'resolved', 'interactive', 1, 1, 99, '{}')`)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.PruneOrphanedState(); err != nil {
		t.Fatal(err)
	}
	var orphanActiveCount, orphanArchivedCount int
	if err := st.readDB.QueryRow(`SELECT COUNT(*) FROM surfaces WHERE id='sf-orphan'`).Scan(&orphanActiveCount); err != nil || orphanActiveCount != 0 {
		t.Fatalf("PruneOrphanedState 应删除活跃孤儿卡片: count=%d err=%v", orphanActiveCount, err)
	}
	if err := st.readDB.QueryRow(`SELECT COUNT(*) FROM surfaces WHERE id='sf-orphan-arch' AND archived=1`).Scan(&orphanArchivedCount); err != nil || orphanArchivedCount != 1 {
		t.Fatalf("PruneOrphanedState 不得删除已归档卡片: count=%d err=%v", orphanArchivedCount, err)
	}
}

func TestWeakFKOwnershipLateWritesAndDeleteBot(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	seedBotAndThread(t, st, "b1", "th1")
	now := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))

	// 缺失 Bot/Thread 的新增写入返回 ErrNotFound
	if err := st.UpsertTask(protocol.DispatchTask{ID: "t-gone", BotID: "missing", ThreadID: "th1", Prompt: "p", Status: protocol.TaskStatusQueued, CreatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("缺失 Bot 任务写入应 ErrNotFound，实际 %v", err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{ID: "t-gone2", BotID: "b1", ThreadID: "missing", Prompt: "p", Status: protocol.TaskStatusQueued, CreatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("缺失 Thread 任务写入应 ErrNotFound，实际 %v", err)
	}
	if err := st.UpsertSurface(protocol.BotSurface{ID: "sf-gone", BotID: "missing", ThreadID: "th1", CreatedAt: now, UpdatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("缺失 Bot 卡片写入应 ErrNotFound，实际 %v", err)
	}
	if err := st.UpsertSurface(protocol.BotSurface{ID: "sf-gone2", BotID: "b1", ThreadID: "missing", CreatedAt: now, UpdatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("缺失 Thread 卡片写入应 ErrNotFound，实际 %v", err)
	}
	if err := st.UpsertThread(protocol.Thread{ID: "th-bad", BotID: "missing", Kind: protocol.ThreadKindUser}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("缺失 Bot 话题写入应 ErrNotFound，实际 %v", err)
	}
	if err := st.UpsertSchedule(protocol.BotSchedule{ID: "sc-gone", BotID: "missing", Kind: testScheduleKind(now), CreatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("缺失 Bot 定时任务写入应 ErrNotFound，实际 %v", err)
	}

	// 删除定时任务后迟到回写返回 ErrNotFound
	sched := protocol.BotSchedule{ID: "sc-1", BotID: "b1", ThreadID: "th1", Name: "s", Prompt: "p", Kind: testScheduleKind(now), CreatedAt: now, Enabled: true, SessionMode: protocol.ScheduleSessionMain}
	if err := st.UpsertSchedule(sched); err != nil {
		t.Fatal(err)
	}
	deleted, err := st.DeleteSchedule("sc-1")
	if err != nil || !deleted {
		t.Fatalf("DeleteSchedule 异常: deleted=%v err=%v", deleted, err)
	}
	if deleted2, err := st.DeleteSchedule("sc-1"); err != nil || deleted2 {
		t.Fatalf("二次删除应返回 false: deleted=%v err=%v", deleted2, err)
	}
	sched.FireCount = 5
	if err := st.UpsertSchedule(sched); !errors.Is(err, ErrNotFound) {
		t.Fatalf("已删定时任务迟到回写应 ErrNotFound，实际 %v", err)
	}
	if items := st.LoadSchedules(); len(items) != 0 {
		t.Fatalf("已删定时任务不得复活: %+v", items)
	}

	// DeleteBotWithResult：任务（活跃+归档）、卡片、定时任务、已读游标、头像文件后置删除
	task := protocol.DispatchTask{ID: "t1", BotID: "b1", BotName: "B1", ThreadID: "th1", Prompt: "p", Status: protocol.TaskStatusCompleted, CreatedAt: now}
	if err := st.UpsertTask(task); err != nil {
		t.Fatal(err)
	}
	surface := protocol.BotSurface{ID: "sf1", BotID: "b1", ThreadID: "th1", Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now}
	if err := st.UpsertSurface(surface); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertSchedule(protocol.BotSchedule{ID: "sc-2", BotID: "b1", ThreadID: "th1", Name: "s2", Prompt: "p", Kind: testScheduleKind(now), CreatedAt: now, Enabled: true}); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveReadCursors(map[string]time.Time{"th1": now.Time}); err != nil {
		t.Fatal(err)
	}
	avatarPath := filepath.Join(st.AvatarsDir(), "avatar-b1.png")
	if err := os.MkdirAll(st.AvatarsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(avatarPath, []byte("img"), 0o644); err != nil {
		t.Fatal(err)
	}
	bots := st.LoadBots()
	bots[0].Avatar = &avatarPath
	if err := st.SaveBots(bots); err != nil {
		t.Fatal(err)
	}
	delRes, err := st.DeleteBotWithResult("b1")
	if err != nil {
		t.Fatalf("DeleteBotWithResult 失败: %v", err)
	}
	if delRes.CommitSeq == 0 || len(delRes.ThreadIDs) != 1 || len(delRes.TaskIDs) != 1 || len(delRes.SurfaceIDs) != 1 || len(delRes.ScheduleIDs) != 1 {
		t.Fatalf("DeletedBot 结果不完整: %+v", delRes)
	}
	if _, err := os.Stat(avatarPath); !os.IsNotExist(err) {
		t.Fatalf("DeleteBot 提交后应删除头像文件: %v", err)
	}
	if bots := st.LoadBots(); len(bots) != 0 {
		t.Fatalf("Bot 应被删除: %+v", bots)
	}
	if len(st.LoadTasks()) != 0 || len(st.LoadThreads()) != 0 || len(st.LoadSurfaces()) != 0 || len(st.LoadSchedules()) != 0 {
		t.Fatalf("DeleteBot 应清理关联数据")
	}
	if _, exists := st.LoadReadCursors(); !exists {
		t.Fatalf("已读游标初始化标记不应被清理")
	}
	if cur, _ := st.LoadReadCursors(); len(cur) != 0 {
		t.Fatalf("删除话题的已读游标应被清理: %+v", cur)
	}

	// 已删 Bot 的迟到任务/卡片/定时任务写入返回 ErrNotFound
	if err := st.UpsertTask(protocol.DispatchTask{ID: "t-late", BotID: "b1", ThreadID: "th1", Prompt: "p", CreatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("已删 Bot 迟到任务写入应 ErrNotFound，实际 %v", err)
	}
	if err := st.UpsertSchedule(protocol.BotSchedule{ID: "sc-3", BotID: "b1", Kind: testScheduleKind(now), CreatedAt: now}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("已删 Bot 迟到定时任务写入应 ErrNotFound，实际 %v", err)
	}

	// 并发删除与迟到回写：最终不得留下幽灵定时任务
	seedBotAndThread(t, st, "b3", "th3")
	if err := st.UpsertSchedule(protocol.BotSchedule{ID: "sc-race", BotID: "b3", ThreadID: "th3", Kind: testScheduleKind(now), CreatedAt: now, Enabled: true}); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			_ = st.UpsertSchedule(protocol.BotSchedule{ID: "sc-race", BotID: "b3", ThreadID: "th3", Prompt: fmt.Sprintf("late-%d", i), Kind: testScheduleKind(now), CreatedAt: now, Enabled: true})
		}(i)
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		_, _ = st.DeleteSchedule("sc-race")
	}()
	wg.Wait()
	// 无论顺序如何，删除后迟到写返回 ErrNotFound；若删除先完成则不会有任务残留
	for _, sc := range st.LoadSchedules() {
		if sc.ID == "sc-race" {
			// 允许删除前最后一次更新发生在删除之前；再执行一次删除后迟到写必须被拒
			_, _ = st.DeleteSchedule("sc-race")
			if err := st.UpsertSchedule(protocol.BotSchedule{ID: "sc-race", BotID: "b3", ThreadID: "th3", Kind: testScheduleKind(now), CreatedAt: now}); !errors.Is(err, ErrNotFound) {
				t.Fatalf("并发删除后迟到写应 ErrNotFound，实际 %v", err)
			}
		}
	}
	if items := st.LoadSchedules(); len(items) != 0 {
		t.Fatalf("并发删除后不应残留定时任务: %+v", items)
	}
}

func TestBoardSingleTransactionAndSeqColumns(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	rootID := "prj-board-sql"
	entry, inserted, err := st.AppendBoardEntry(rootID, BoardEntry{Kind: BoardEntryKindNote, Text: "first", DedupKey: "n1"})
	if err != nil || !inserted || entry.Seq != 1 {
		t.Fatalf("首次追加异常: entry=%+v inserted=%v err=%v", entry, inserted, err)
	}
	// 去重幂等
	dup, inserted, err := st.AppendBoardEntry(rootID, BoardEntry{Kind: BoardEntryKindNote, Text: "dup", DedupKey: "n1"})
	if err != nil || inserted || dup.Seq != 1 || dup.Text != "first" {
		t.Fatalf("去重结果异常: dup=%+v inserted=%v err=%v", dup, inserted, err)
	}
	// MarkBoardRead 推进逻辑 LastSeq 但不改 event_tail_seq
	if err := st.MarkBoardRead(rootID, "th-1", 5); err != nil {
		t.Fatal(err)
	}
	var lastSeq, tailSeq int
	if err := st.readDB.QueryRow(`SELECT last_seq, event_tail_seq FROM board_state WHERE board_key=?`, rootID).Scan(&lastSeq, &tailSeq); err != nil {
		t.Fatal(err)
	}
	if lastSeq != 5 || tailSeq != 1 {
		t.Fatalf("逻辑 last_seq 与事件 event_tail_seq 应独立维护: last=%d tail=%d", lastSeq, tailSeq)
	}
	// 下一条事件 seq 必须避开已推进的逻辑水位
	next, inserted, err := st.AppendBoardEntry(rootID, BoardEntry{Kind: BoardEntryKindNote, Text: "second", DedupKey: "n2"})
	if err != nil || !inserted || next.Seq != 6 {
		t.Fatalf("逻辑水位推进后新事件 seq 应为 6: %+v err=%v", next, err)
	}
	if err := st.readDB.QueryRow(`SELECT last_seq, event_tail_seq FROM board_state WHERE board_key=?`, rootID).Scan(&lastSeq, &tailSeq); err != nil {
		t.Fatal(err)
	}
	if lastSeq != 6 || tailSeq != 6 {
		t.Fatalf("追加后 last_seq 与 event_tail_seq 均应为 6: last=%d tail=%d", lastSeq, tailSeq)
	}
	// 不存在看板 UpdateBoardState 返回零值且不创建
	zero, updated, err := st.UpdateBoardState("missing-board", func(s *BoardState) bool { s.CoordinatorBotID = "x"; return true })
	if err != nil || updated || zero.RootTaskID != "" || st.BoardExists("missing-board") {
		t.Fatalf("不存在看板 UpdateBoardState 行为异常: zero=%+v updated=%v err=%v", zero, updated, err)
	}
	// UpsertBoardState mutate=false 不创建
	_, updated, err = st.UpsertBoardState("missing-board-2", func(s *BoardState) bool { return false })
	if err != nil || updated || st.BoardExists("missing-board-2") {
		t.Fatalf("UpsertBoardState mutate=false 不应创建: updated=%v err=%v", updated, err)
	}
}

func TestCommitSequencerOutOfOrderCallbacks(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	seedBotAndThread(t, st, "b1", "th1")
	seedBotAndThread(t, st, "b2", "th2")
	now := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))

	// 两个不同任务：第 11 次改 B 先于第 10 次改 A 到达
	taskA := protocol.DispatchTask{ID: "task-A", BotID: "b1", BotName: "B1", ThreadID: "th1", Prompt: "a", Status: protocol.TaskStatusRunning, CreatedAt: now}
	taskB := protocol.DispatchTask{ID: "task-B", BotID: "b2", BotName: "B2", ThreadID: "th2", Prompt: "b", Status: protocol.TaskStatusRunning, CreatedAt: now}
	if err := st.UpsertTask(taskA); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(taskB); err != nil {
		t.Fatal(err)
	}
	// 记录初始 commit seq
	_, startSeq, err := st.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	resA, err := st.CommitTasks(func(tx TaskTx) error {
		rec, ok, err := tx.GetTask("task-A")
		if err != nil || !ok {
			return err
		}
		rec.Task.Status = protocol.TaskStatusCompleted
		_, err = tx.PutTask(rec.Task)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	resB, err := st.CommitTasks(func(tx TaskTx) error {
		rec, ok, err := tx.GetTask("task-B")
		if err != nil || !ok {
			return err
		}
		rec.Task.Status = protocol.TaskStatusFailed
		_, err = tx.PutTask(rec.Task)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if resB.CommitSeq != resA.CommitSeq+1 {
		t.Fatalf("CommitSeq 应严格递增: A=%d B=%d", resA.CommitSeq, resB.CommitSeq)
	}

	var applied []uint64
	seq := NewCommitSequencer(startSeq+1, func(res TaskCommitResult) { applied = append(applied, res.CommitSeq) })
	// 倒序到达：B(seq+1) 先到，必须暂存等待 A(seq)
	if got := seq.Push(resB); len(got) != 0 || seq.PendingCount() != 1 {
		t.Fatalf("缺口提交不应直接应用: got=%v pending=%d", got, seq.PendingCount())
	}
	// A 到达后按 A→B 连续应用，A 不丢
	got := seq.Push(resA)
	if len(got) != 2 || got[0].CommitSeq != resA.CommitSeq || got[1].CommitSeq != resB.CommitSeq {
		t.Fatalf("缺口补齐后应按序应用 A→B: %+v", got)
	}
	if seq.PendingCount() != 0 || seq.NextSeq() != resB.CommitSeq+1 {
		t.Fatalf("应用后水位异常: pending=%d next=%d", seq.PendingCount(), seq.NextSeq())
	}

	// 同一任务：先删后到的旧更新不得复活删除行
	resUpdate, err := st.CommitTasks(func(tx TaskTx) error {
		rec, ok, err := tx.GetTask("task-A")
		if err != nil || !ok {
			return err
		}
		rec.Task.Prompt = "A-older-update"
		_, err = tx.PutTask(rec.Task)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	resDelete, err := st.CommitTasks(func(tx TaskTx) error {
		return tx.DeleteTask("task-A")
	})
	if err != nil {
		t.Fatal(err)
	}
	var mirrorApplied []TaskCommitResult
	seq2 := NewCommitSequencer(resUpdate.CommitSeq, nil)
	mirror := map[string]protocol.DispatchTask{}
	seq2.apply = func(r TaskCommitResult) {
		mirrorApplied = append(mirrorApplied, r)
		for _, rec := range r.Upserted {
			mirror[rec.Task.ID] = rec.Task
		}
		for _, id := range r.Deleted {
			delete(mirror, id)
		}
	}
	if got := seq2.Push(resDelete); len(got) != 0 {
		t.Fatalf("删除提交先到且缺口未补时不应应用: %+v", got)
	}
	got = seq2.Push(resUpdate)
	if len(got) != 2 || len(mirrorApplied) != 2 {
		t.Fatalf("同任务倒序提交补齐后应按序应用两条: got=%d", len(got))
	}
	if _, exists := mirror["task-A"]; exists {
		t.Fatalf("同任务按序应用后删除行不得因旧更新复活")
	}
}
