package store

import (
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestWALConcurrencyLongReadersSecondWriterAndCheckpointReclaim(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	seedBotAndThread(t, st, "b1", "th1")
	now := protocol.NewTimestamp(time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC))
	if err := st.UpsertTask(protocol.DispatchTask{ID: "t1", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "p", Status: protocol.TaskStatusRunning, CreatedAt: now}); err != nil {
		t.Fatal(err)
	}

	// 4 个并发长读事务占满读连接池并持有旧快照
	ctx := context.Background()
	readers := make([]*sql.Tx, 0, 4)
	for i := 0; i < 4; i++ {
		tx, err := st.readDB.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
		if err != nil {
			t.Fatalf("开启长读事务失败: %v", err)
		}
		var count int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM tasks`).Scan(&count); err != nil {
			t.Fatalf("长读查询失败: %v", err)
		}
		readers = append(readers, tx)
	}

	// 长读存在时 TRUNCATE 截断被阻塞（busy=1）
	res, err := st.WALCheckpointTruncate()
	if err != nil {
		t.Fatalf("checkpoint 查询失败: %v", err)
	}
	if res.Busy == 0 {
		t.Fatalf("长读事务应阻塞 TRUNCATE 截断: %+v", res)
	}

	// 第二写者持有写锁，st 的写入在 busy_timeout 内有界失败（SQLITE_BUSY），不静默吞错
	dbPath := filepath.Join(root, "state", SQLiteDBFileName)
	second, err := sql.Open(sqliteDriverName, sqliteWriteDSN(dbPath))
	if err != nil {
		t.Fatal(err)
	}
	second.SetMaxOpenConns(1)
	if err := second.Ping(); err != nil {
		t.Fatal(err)
	}
	wtx, err := second.BeginTx(ctx, &sql.TxOptions{})
	if err != nil {
		_ = second.Close()
		t.Fatal(err)
	}
	if _, err := wtx.Exec(`INSERT INTO meta(key, value) VALUES('second-writer', '1')`); err != nil {
		_ = wtx.Rollback()
		_ = second.Close()
		t.Fatalf("第二写者获取写锁失败: %v", err)
	}
	start := time.Now()
	writeErr := st.UpsertTask(protocol.DispatchTask{ID: "t-busy", BotID: "b1", BotName: "B", ThreadID: "th1", Prompt: "busy", Status: protocol.TaskStatusQueued, CreatedAt: protocol.NewTimestamp(now.Add(time.Second))})
	elapsed := time.Since(start)
	_ = wtx.Rollback()
	_ = second.Close()
	if writeErr == nil {
		t.Fatalf("第二写者持锁时写入必须返回 SQLITE_BUSY 错误")
	}
	if !strings.Contains(strings.ToUpper(writeErr.Error()), "BUSY") && !strings.Contains(strings.ToLower(writeErr.Error()), "locked") {
		t.Fatalf("写入失败应为 SQLITE_BUSY，实际: %v", writeErr)
	}
	if elapsed < 4*time.Second || elapsed > 12*time.Second {
		t.Fatalf("busy_timeout 应有界等待约 5s，实际耗时 %v", elapsed)
	}
	// 失败写入不能留下半提交数据（4 个长读占满读池，此时改用写连接检查）
	var busyTaskCount int
	if err := st.writeDB.QueryRow(`SELECT COUNT(*) FROM tasks WHERE id='t-busy'`).Scan(&busyTaskCount); err != nil || busyTaskCount != 0 {
		t.Fatalf("SQLITE_BUSY 失败不应产生成功副作用: count=%d err=%v", busyTaskCount, err)
	}

	// 释放长读后 TRUNCATE 成功且三列归零、WAL 文件回收
	for _, tx := range readers {
		_ = tx.Rollback()
	}
	res2, err := st.WALCheckpointTruncate()
	if err != nil {
		t.Fatalf("释放读者后 checkpoint 失败: %v", err)
	}
	if res2.Busy != 0 || res2.Log != 0 {
		t.Fatalf("读者退出后 TRUNCATE busy/log 应归零: %+v", res2)
	}
	walPath := dbPath + "-wal"
	if info, err := os.Stat(walPath); err == nil && info.Size() != 0 {
		t.Fatalf("WAL 文件应被截断回收，实际大小 %d", info.Size())
	}
	// 回收后数据仍完整可读
	if _, ok := st.FindTaskByID("th1", "t1"); !ok {
		t.Fatalf("checkpoint 后已提交任务应可读")
	}
}

func TestRunTxRealCommitFailureRollsBackAtomically(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	err := st.RunTx(func(tx StoreTx) error {
		if _, err := tx.Exec(`PRAGMA defer_foreign_keys = ON`); err != nil {
			return err
		}
		_, err := tx.Exec(`INSERT INTO board_events(board_key, seq, kind, dedup_key, line) VALUES('missing-board', 1, 'note', '', '{}')`)
		return err
	})
	if err == nil {
		t.Fatalf("外键约束应在 COMMIT 时真实失败并回滚")
	}
	if !strings.Contains(strings.ToUpper(err.Error()), "FOREIGN KEY") {
		t.Fatalf("应返回外键约束错误，实际: %v", err)
	}
	var count int
	if err := st.readDB.QueryRow(`SELECT COUNT(*) FROM board_events WHERE board_key='missing-board'`).Scan(&count); err != nil || count != 0 {
		t.Fatalf("COMMIT 失败后不应残留数据: count=%d err=%v", count, err)
	}
	// 连接可继续正常开启新写事务
	if err := st.withWriteTx(func(tx *sql.Tx) error {
		_, err := tx.Exec(`INSERT INTO meta(key, value) VALUES('after-fail', '1')`)
		return err
	}); err != nil {
		t.Fatalf("COMMIT 失败后连接应可继续写入: %v", err)
	}
}
