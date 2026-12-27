package store

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"
)

func openFreshSQLStoreForTest(t *testing.T, root string) *SQLStore {
	t.Helper()
	st, err := openSQLStoreForRoot(root, nil)
	if err != nil {
		t.Fatalf("打开 SQLStore 失败: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func TestSQLStoreOpenSchemaAndPragmas(t *testing.T) {
	root := t.TempDir()
	st := openFreshSQLStoreForTest(t, root)

	dbPath := filepath.Join(root, "state", SQLiteDBFileName)
	info, err := os.Stat(dbPath)
	if err != nil {
		t.Fatalf("数据库文件不存在: %v", err)
	}
	if info.Mode().Perm() != sqliteFilePerm {
		t.Fatalf("数据库文件权限应为 0600，实际 %o", info.Mode().Perm())
	}

	var version int
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != currentSQLiteSchemaVersion {
		t.Fatalf("user_version 应为 %d，实际 %d err=%v", currentSQLiteSchemaVersion, version, err)
	}

	wantTables := []string{
		"meta", "bots", "projects", "threads", "tasks", "surfaces",
		"schedules", "read_cursors", "board_state", "board_events",
	}
	for _, table := range wantTables {
		var name string
		if err := st.writeDB.QueryRow(`SELECT name FROM sqlite_master WHERE type='table' AND name=?`, table).Scan(&name); err != nil {
			t.Fatalf("缺少表 %s: %v", table, err)
		}
	}
	wantIndexes := []string{
		"threads_bot", "threads_project", "tasks_active", "tasks_thread", "tasks_bot",
		"tasks_pending", "tasks_parent", "tasks_root", "surfaces_live", "surfaces_task",
		"surfaces_archived_task", "surfaces_bot", "schedules_bot",
		"board_events_dedup", "board_events_task", "board_events_parent",
	}
	for _, idx := range wantIndexes {
		var name string
		if err := st.writeDB.QueryRow(`SELECT name FROM sqlite_master WHERE type='index' AND name=?`, idx).Scan(&name); err != nil {
			t.Fatalf("缺少索引 %s: %v", idx, err)
		}
	}

	// 写连接与读连接都必须具备固定 PRAGMA
	checkPragmas := func(db *sql.DB, mode string) {
		t.Helper()
		var journal string
		if err := db.QueryRow("PRAGMA journal_mode").Scan(&journal); err != nil || journal != "wal" {
			t.Fatalf("%s journal_mode 应为 wal，实际 %q err=%v", mode, journal, err)
		}
		var syncMode int
		if err := db.QueryRow("PRAGMA synchronous").Scan(&syncMode); err != nil || syncMode != 2 {
			t.Fatalf("%s synchronous 应为 FULL(2)，实际 %d err=%v", mode, syncMode, err)
		}
		var fk int
		if err := db.QueryRow("PRAGMA foreign_keys").Scan(&fk); err != nil || fk != 1 {
			t.Fatalf("%s foreign_keys 应为 ON(1)，实际 %d err=%v", mode, fk, err)
		}
		var busy int
		if err := db.QueryRow("PRAGMA busy_timeout").Scan(&busy); err != nil || busy != sqliteBusyTimeoutMs {
			t.Fatalf("%s busy_timeout 应为 %d，实际 %d err=%v", mode, sqliteBusyTimeoutMs, busy, err)
		}
		var temp int
		if err := db.QueryRow("PRAGMA temp_store").Scan(&temp); err != nil || temp != 2 {
			t.Fatalf("%s temp_store 应为 MEMORY(2)，实际 %d err=%v", mode, temp, err)
		}
		var limit int
		if err := db.QueryRow("PRAGMA journal_size_limit").Scan(&limit); err != nil || limit != sqliteJournalSizeLimitBytes {
			t.Fatalf("%s journal_size_limit 应为 %d，实际 %d err=%v", mode, sqliteJournalSizeLimitBytes, limit, err)
		}
	}
	checkPragmas(st.writeDB, "写连接")
	checkPragmas(st.readDB, "读连接")

	if got := st.writeDB.Stats().MaxOpenConnections; got != sqliteWritePoolMaxConns {
		t.Fatalf("写连接池上限应为 %d，实际 %d", sqliteWritePoolMaxConns, got)
	}
	if got := st.readDB.Stats().MaxOpenConnections; got != sqliteReadPoolMaxConns {
		t.Fatalf("读连接池上限应为 %d，实际 %d", sqliteReadPoolMaxConns, got)
	}
}

func TestSQLStoreRejectsFutureUserVersion(t *testing.T) {
	root := t.TempDir()
	st := openFreshSQLStoreForTest(t, root)
	if _, err := st.writeDB.Exec("PRAGMA user_version = 99"); err != nil {
		t.Fatalf("写入未来版本失败: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatalf("Close 失败: %v", err)
	}
	if _, err := openSQLiteWriteDB(filepath.Join(root, "state", SQLiteDBFileName)); err == nil {
		t.Fatalf("未来 user_version 应拒绝迁移")
	}
}

func TestSQLStoreCloseCheckpointsWALTruncate(t *testing.T) {
	root := t.TempDir()
	st, err := openSQLStoreForRoot(root, nil)
	if err != nil {
		t.Fatalf("打开 SQLStore 失败: %v", err)
	}
	if err := st.withWriteTx(func(tx *sql.Tx) error {
		_, err := tx.Exec(`INSERT INTO meta(key, value) VALUES('k1', 'v1')`)
		return err
	}); err != nil {
		t.Fatalf("写入失败: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatalf("Close 失败: %v", err)
	}
	dbPath := filepath.Join(root, "state", SQLiteDBFileName)
	if _, err := os.Stat(dbPath + "-wal"); !os.IsNotExist(err) {
		t.Fatalf("优雅停机后 WAL 文件应被截断移除，stat err=%v", err)
	}
}
