package store

import (
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
)

func openFreshSQLStoreForTest(t *testing.T, root string) *SQLStore {
	t.Helper()
	st, err := Open(root)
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

	// 写连接与读连接具备各自固定 PRAGMA
	checkPragmas := func(db *sql.DB, mode string, write bool) {
		t.Helper()
		var journal string
		if err := db.QueryRow("PRAGMA journal_mode").Scan(&journal); err != nil || journal != "wal" {
			t.Fatalf("%s journal_mode 应为 wal，实际 %q err=%v", mode, journal, err)
		}
		if write {
			var syncMode int
			if err := db.QueryRow("PRAGMA synchronous").Scan(&syncMode); err != nil || syncMode != 2 {
				t.Fatalf("%s synchronous 应为 FULL(2)，实际 %d err=%v", mode, syncMode, err)
			}
			var limit int
			if err := db.QueryRow("PRAGMA journal_size_limit").Scan(&limit); err != nil || limit != sqliteJournalSizeLimitBytes {
				t.Fatalf("%s journal_size_limit 应为 %d，实际 %d err=%v", mode, sqliteJournalSizeLimitBytes, limit, err)
			}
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
	}
	checkPragmas(st.writeDB, "写连接", true)
	checkPragmas(st.readDB, "读连接", false)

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
	st, err := Open(root)
	if err != nil {
		t.Fatalf("打开 SQLStore 失败: %v", err)
	}
	st.EnableShutdownCheckpoint()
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

func TestOpenLegacyJSONNeedsMigrationWithoutCreatingDB(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stateDir, "bots.json"), []byte("[]"), 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := Open(root)
	if err == nil || !errors.Is(err, ErrLegacyDataNeedsMigration) {
		t.Fatalf("旧 JSON 数据应返回 ErrLegacyDataNeedsMigration: %v", err)
	}
	if !strings.Contains(err.Error(), "python3 scripts/oneoff/migrate_json_to_sqlite.py") {
		t.Fatalf("错误文案应提示 Python 迁移脚本: %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(stateDir, SQLiteDBFileName)); !os.IsNotExist(statErr) {
		t.Fatalf("拒绝迁移时不得创建数据库: %v", statErr)
	}
}

func TestOpenInitializesEmptyZeroVersionDBAndRejectsUnknownTables(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(stateDir, SQLiteDBFileName)
	db, err := sql.Open(sqliteDriverName, "file:"+dbPath+"?mode=rwc")
	if err != nil {
		t.Fatal(err)
	}
	if err := db.Ping(); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()
	st, err := Open(root)
	if err != nil {
		t.Fatalf("空库 user_version=0 应初始化成功: %v", err)
	}
	var version int
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != currentSQLiteSchemaVersion {
		t.Fatalf("初始化后 user_version 异常: %d err=%v", version, err)
	}
	_ = st.Close()

	badRoot := t.TempDir()
	badState := filepath.Join(badRoot, "state")
	if err := os.MkdirAll(badState, 0o755); err != nil {
		t.Fatal(err)
	}
	badDB, err := sql.Open(sqliteDriverName, "file:"+filepath.Join(badState, SQLiteDBFileName)+"?mode=rwc")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := badDB.Exec(`CREATE TABLE unknown_table (id TEXT)`); err != nil {
		t.Fatal(err)
	}
	_ = badDB.Close()
	if _, err := Open(badRoot); err == nil || !strings.Contains(err.Error(), "user_version=0") {
		t.Fatalf("user_version=0 且已存在表应拒绝启动: %v", err)
	}
}

func TestOpenRejectsEmptyZeroVersionDBWithLegacyStateAndNegativeVersion(t *testing.T) {
	makeEmptyDB := func(t *testing.T, root string, version int) string {
		t.Helper()
		stateDir := filepath.Join(root, "state")
		if err := os.MkdirAll(stateDir, 0o755); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(stateDir, SQLiteDBFileName)
		db, err := sql.Open(sqliteDriverName, "file:"+path+"?mode=rwc")
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec("PRAGMA user_version = " + strconv.Itoa(version)); err != nil {
			t.Fatal(err)
		}
		_ = db.Close()
		return path
	}
	for _, name := range []string{"projects.json", "surfaces.json", "schedules.json", "read-cursors.json"} {
		root := t.TempDir()
		makeEmptyDB(t, root, 0)
		if err := os.WriteFile(filepath.Join(root, "state", name), []byte("[]"), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := Open(root); err == nil || !errors.Is(err, ErrLegacyDataNeedsMigration) {
			t.Fatalf("空库与旧状态 %s 共存应拒绝: %v", name, err)
		}
	}
	root := t.TempDir()
	makeEmptyDB(t, root, 0)
	if err := os.WriteFile(filepath.Join(root, "state", schemaFileName), []byte(`{"version":2}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := Open(root); err == nil || !errors.Is(err, ErrLegacyDataNeedsMigration) {
		t.Fatalf("空库与 schema v2 共存应拒绝: %v", err)
	}
	negRoot := t.TempDir()
	negPath := makeEmptyDB(t, negRoot, -1)
	if _, err := Open(negRoot); err == nil || !strings.Contains(err.Error(), "负数") {
		t.Fatalf("负 user_version 应拒绝打开: %v", err)
	}
	if _, err := openSQLiteWriteDB(negPath); err == nil || !strings.Contains(err.Error(), "非法") {
		t.Fatalf("负 user_version 应拒绝迁移: %v", err)
	}
}

func TestOpenConcurrentFreshInitializationSingleSchema(t *testing.T) {
	root := t.TempDir()
	const workers = 8
	stores := make([]*SQLStore, workers)
	errs := make([]error, workers)
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			stores[i], errs[i] = Open(root)
		}(i)
	}
	wg.Wait()
	for i := 0; i < workers; i++ {
		if errs[i] != nil {
			t.Fatalf("并发 Open[%d] 失败: %v", i, errs[i])
		}
		defer stores[i].Close()
	}
	var tables int
	if err := stores[0].readDB.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='tasks'`).Scan(&tables); err != nil || tables != 1 {
		t.Fatalf("并发初始化后 tasks 表异常: count=%d err=%v", tables, err)
	}
}

func TestValidateExistingSQLiteReadsVersionAndTablesInOneReadTx(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(stateDir, SQLiteDBFileName)
	if err := ensureSQLiteFile(dbPath); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open(sqliteDriverName, "file:"+dbPath+"?mode=rw&_txlock=immediate")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(`CREATE TABLE tasks (id TEXT PRIMARY KEY)`); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(`PRAGMA user_version = 1`); err != nil {
		t.Fatal(err)
	}
	empty, err := validateExistingSQLite(dbPath)
	if err != nil {
		t.Fatalf("未提交建表不应导致误判损坏: %v", err)
	}
	if !empty {
		t.Fatal("未提交 schema 应视为空库")
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	empty, err = validateExistingSQLite(dbPath)
	if err != nil || empty {
		t.Fatalf("提交后应识别为已初始化库: empty=%v err=%v", empty, err)
	}
}

func TestValidateExistingSQLiteConcurrentSchemaInitNeverReportsCorruption(t *testing.T) {
	for iter := 0; iter < 20; iter++ {
		root := t.TempDir()
		stateDir := filepath.Join(root, "state")
		if err := os.MkdirAll(stateDir, 0o755); err != nil {
			t.Fatal(err)
		}
		dbPath := filepath.Join(stateDir, SQLiteDBFileName)
		if err := ensureSQLiteFile(dbPath); err != nil {
			t.Fatal(err)
		}
		stop := make(chan struct{})
		errCh := make(chan error, 4)
		var wg sync.WaitGroup
		for r := 0; r < 4; r++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for {
					select {
					case <-stop:
						return
					default:
					}
					if _, err := validateExistingSQLite(dbPath); err != nil {
						select {
						case errCh <- err:
						default:
						}
						return
					}
				}
			}()
		}
		writeDB, err := openSQLiteWriteDB(dbPath)
		if err != nil {
			t.Fatalf("初始化写入失败: %v", err)
		}
		if err := writeDB.Close(); err != nil {
			t.Fatal(err)
		}
		close(stop)
		wg.Wait()
		select {
		case err := <-errCh:
			t.Fatalf("并发初始化 reader 校验误判: %v", err)
		default:
		}
	}
}
