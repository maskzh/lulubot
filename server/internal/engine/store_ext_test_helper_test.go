package engine_test

import (
	"database/sql"
	"fmt"
	"path/filepath"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func mustOpenTestStore(t testing.TB, root string) *store.SQLStore {
	t.Helper()
	st, err := store.Open(root)
	if err != nil {
		t.Fatalf("打开测试存储失败: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func upsertThreadsForTest(t testing.TB, st *store.SQLStore, threads []protocol.Thread) {
	t.Helper()
	for _, th := range threads {
		if err := st.UpsertThread(th); err != nil {
			t.Fatalf("写入话题 %s 失败: %v", th.ID, err)
		}
	}
}

func openRawStoreDBForTest(t testing.TB, root string) *sql.DB {
	t.Helper()
	path := filepath.Join(root, "state", store.SQLiteDBFileName)
	db, err := sql.Open("sqlite", "file:"+path+"?mode=rw&_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatalf("打开原始数据库失败: %v", err)
	}
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = db.Close() })
	return db
}

func execStoreSQLForTest(t testing.TB, root, query string, args ...any) {
	t.Helper()
	db := openRawStoreDBForTest(t, root)
	if _, err := db.Exec(query, args...); err != nil {
		t.Fatalf("执行原始 SQL 失败: %v", err)
	}
}

func insertLegacyBoardEventForTest(t testing.TB, root, boardKey, line string) {
	t.Helper()
	db := openRawStoreDBForTest(t, root)
	tx, err := db.Begin()
	if err != nil {
		t.Fatalf("开启事务失败: %v", err)
	}
	defer func() { _ = tx.Rollback() }()
	body := fmt.Sprintf(`{"rootTaskId":%q,"lastSeq":1,"readSeqByThread":{}}`, boardKey)
	if _, err := tx.Exec(`INSERT INTO board_state(board_key, last_seq, body) VALUES(?, 1, ?)
		ON CONFLICT(board_key) DO UPDATE SET last_seq=excluded.last_seq, body=excluded.body`, boardKey, body); err != nil {
		t.Fatalf("写入 board_state 失败: %v", err)
	}
	if _, err := tx.Exec(`INSERT INTO board_events(board_key, seq, kind, task_id, parent_task_id, from_thread_id, target_thread_id, turn_id, dedup_key, line)
		VALUES(?, 1, 'card', '', NULL, NULL, NULL, NULL, NULL, ?)`, boardKey, line); err != nil {
		t.Fatalf("写入 board_events 失败: %v", err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("提交事务失败: %v", err)
	}
}

func insertArchivedTaskForTest(t testing.TB, root string, task protocol.DispatchTask) {
	t.Helper()
	body, err := protocol.MarshalDisk(task, false)
	if err != nil {
		t.Fatalf("序列化归档任务失败: %v", err)
	}
	db := openRawStoreDBForTest(t, root)
	tx, err := db.Begin()
	if err != nil {
		t.Fatalf("开启事务失败: %v", err)
	}
	defer func() { _ = tx.Rollback() }()
	var next int64
	if err := tx.QueryRow(`SELECT CAST(value AS INTEGER) FROM meta WHERE key='next_task_seq'`).Scan(&next); err != nil {
		t.Fatalf("读取 next_task_seq 失败: %v", err)
	}
	next++
	if _, err := tx.Exec(`UPDATE meta SET value=? WHERE key='next_task_seq'`, fmt.Sprintf("%d", next)); err != nil {
		t.Fatalf("更新 next_task_seq 失败: %v", err)
	}
	if _, err := tx.Exec(`INSERT INTO tasks(id, seq, thread_id, bot_id, status, parent_task_id, root_task_id, created_ms, archived, body)
		VALUES(?,?,?,?,?,?,?,?,1,?)`, task.ID, next, task.ConversationID(), task.BotID, task.Status,
		nullableStringForTest(task.ParentTaskID), nullableStringForTest(task.RootTaskID), task.CreatedAt.UnixMilli(), string(body)); err != nil {
		t.Fatalf("写入归档任务失败: %v", err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("提交事务失败: %v", err)
	}
}

func nullableStringForTest(v *string) any {
	if v == nil {
		return nil
	}
	return *v
}
