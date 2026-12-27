package store

import (
	"database/sql"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestMigrateV1ToV3PreservesDataAndIntegrity(t *testing.T) {
	root := t.TempDir()
	dbPath := filepath.Join(root, "state", SQLiteDBFileName)
	if err := ensureSQLiteFile(dbPath); err != nil {
		t.Fatalf("创建数据库文件失败: %v", err)
	}
	raw, err := sql.Open(sqliteDriverName, sqliteWriteDSN(dbPath))
	if err != nil {
		t.Fatalf("打开原始数据库失败: %v", err)
	}
	raw.SetMaxOpenConns(1)
	tx, err := raw.Begin()
	if err != nil {
		t.Fatalf("开启事务失败: %v", err)
	}
	if err := migrateSQLiteV1(tx); err != nil {
		t.Fatalf("执行 v1 迁移失败: %v", err)
	}
	if _, err := tx.Exec("PRAGMA user_version = 1"); err != nil {
		t.Fatalf("写入 user_version=1 失败: %v", err)
	}
	if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES('b1', 1, 1, 0, '{"id":"b1","name":"Lulu","agentId":"codex"}')`); err != nil {
		t.Fatalf("写入 v1 bot 失败: %v", err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("提交 v1 事务失败: %v", err)
	}
	_ = raw.Close()

	st, err := Open(root)
	if err != nil {
		t.Fatalf("打开并迁移 v1 数据库失败: %v", err)
	}
	defer func() { _ = st.Close() }()
	var version int
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != 3 {
		t.Fatalf("迁移后 user_version 应为 3，实际 %d err=%v", version, err)
	}
	if bots := st.LoadBots(); len(bots) != 1 || bots[0].ID != "b1" {
		t.Fatalf("迁移应保留 v1 数据，实际 %+v", bots)
	}
	for _, table := range []string{"deliveries", "board_deliveries"} {
		var name string
		if err := st.writeDB.QueryRow(`SELECT name FROM sqlite_master WHERE type='table' AND name=?`, table).Scan(&name); err != nil {
			t.Fatalf("缺少表 %s: %v", table, err)
		}
	}
	var integrity string
	if err := st.writeDB.QueryRow("PRAGMA integrity_check").Scan(&integrity); err != nil || integrity != "ok" {
		t.Fatalf("integrity_check 失败: %q err=%v", integrity, err)
	}
	rows, err := st.writeDB.Query("PRAGMA foreign_key_check")
	if err != nil {
		t.Fatalf("foreign_key_check 失败: %v", err)
	}
	defer rows.Close()
	if rows.Next() {
		t.Fatal("foreign_key_check 应无违规行")
	}
}

func TestMigrateV2ToV3PreservesMainV2AndData(t *testing.T) {
	root := t.TempDir()
	dbPath := filepath.Join(root, "state", SQLiteDBFileName)
	if err := ensureSQLiteFile(dbPath); err != nil {
		t.Fatalf("创建数据库文件失败: %v", err)
	}
	raw, err := sql.Open(sqliteDriverName, sqliteWriteDSN(dbPath))
	if err != nil {
		t.Fatalf("打开原始数据库失败: %v", err)
	}
	raw.SetMaxOpenConns(1)
	tx, err := raw.Begin()
	if err != nil {
		t.Fatalf("开启事务失败: %v", err)
	}
	if err := migrateSQLiteV1(tx); err != nil {
		t.Fatalf("执行 v1 迁移失败: %v", err)
	}
	if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES('b2', 1, 1, 0, '{"id":"b2","name":"Lulu","agentId":"codex","disabledToolGroups":["magpieImage","magpieVideo"]}')`); err != nil {
		t.Fatalf("写入 v1 bot 失败: %v", err)
	}
	if err := migrateSQLiteV2(tx); err != nil {
		t.Fatalf("执行 main v2 迁移失败: %v", err)
	}
	if _, err := tx.Exec("PRAGMA user_version = 2"); err != nil {
		t.Fatalf("写入 user_version=2 失败: %v", err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("提交 v2 事务失败: %v", err)
	}
	_ = raw.Close()

	st, err := Open(root)
	if err != nil {
		t.Fatalf("打开并迁移 v2 数据库失败: %v", err)
	}
	defer func() { _ = st.Close() }()
	var version int
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != 3 {
		t.Fatalf("v2→v3 迁移后 user_version 应为 3，实际 %d err=%v", version, err)
	}
	bots := st.LoadBots()
	if len(bots) != 1 || len(bots[0].DisabledToolGroups) != 2 ||
		bots[0].DisabledToolGroups[0] != protocol.ToolGroupArtifactImage ||
		bots[0].DisabledToolGroups[1] != protocol.ToolGroupArtifactVideo {
		t.Fatalf("v2 工具组迁移结果应保留，实际 %+v", bots)
	}
	for _, table := range []string{"deliveries", "board_deliveries"} {
		var name string
		if err := st.writeDB.QueryRow(`SELECT name FROM sqlite_master WHERE type='table' AND name=?`, table).Scan(&name); err != nil {
			t.Fatalf("v2→v3 缺少表 %s: %v", table, err)
		}
	}
	var integrity string
	if err := st.writeDB.QueryRow("PRAGMA integrity_check").Scan(&integrity); err != nil || integrity != "ok" {
		t.Fatalf("integrity_check 失败: %q err=%v", integrity, err)
	}
	rows, err := st.writeDB.Query("PRAGMA foreign_key_check")
	if err != nil {
		t.Fatalf("foreign_key_check 失败: %v", err)
	}
	defer rows.Close()
	if rows.Next() {
		t.Fatal("foreign_key_check 应无违规行")
	}
}

func TestDeliveriesCRUDCASAndCleanup(t *testing.T) {
	root := t.TempDir()
	st := openFreshSQLStoreForTest(t, root)
	if err := st.UpsertBot(protocolBotForTest("b1")); err != nil {
		t.Fatalf("写入 bot 失败: %v", err)
	}
	if err := st.UpsertThread(protocolThreadForTest("t1", "b1")); err != nil {
		t.Fatalf("写入话题失败: %v", err)
	}
	base := Delivery{
		ID: "dlv-1", ThreadID: "t1", Kind: "deliver", Priority: 0, TaskID: "task-1",
		DedupKey: "t1:deliver:task-1:1", State: "pending", SendToken: "tok-1", Payload: "{}",
	}
	inserted, err := st.EnqueueDelivery(base)
	if err != nil || inserted.Seq == 0 {
		t.Fatalf("入队失败: %+v err=%v", inserted, err)
	}
	if _, err := st.EnqueueDelivery(base); err == nil {
		t.Fatal("重复 dedup_key 的未决行应被部分唯一索引拒绝")
	}
	dup := base
	dup.ID, dup.DedupKey = "dlv-2", "t1:deliver:task-1:2"
	if _, err := st.EnqueueDelivery(dup); err != nil {
		t.Fatalf("不同 dedup_key 应允许入队: %v", err)
	}

	open, err := st.ListOpenDeliveries("t1")
	if err != nil || len(open) != 2 {
		t.Fatalf("应有 2 条未决行，实际 %d err=%v", len(open), err)
	}
	claimed, err := st.ClaimDelivery("dlv-1", 3, nil)
	if err != nil || !claimed {
		t.Fatalf("claim 应成功: %v %v", claimed, err)
	}
	if again, _ := st.ClaimDelivery("dlv-1", 3, nil); again {
		t.Fatal("非 pending 行不可重复 claim")
	}
	got, ok, err := st.GetDelivery("dlv-1")
	if err != nil || !ok || got.State != "sending" || got.Attempt != 1 || got.Generation != 3 {
		t.Fatalf("claim 后状态不符: %+v ok=%v err=%v", got, ok, err)
	}
	if acked, _ := st.AckDelivery("dlv-1", 99, "done", ""); acked {
		t.Fatal("attempt 不匹配的 ack 必须失败")
	}
	if acked, err := st.AckDelivery("dlv-1", 1, "done", ""); err != nil || !acked {
		t.Fatalf("正确 attempt 的 ack 应成功: %v %v", acked, err)
	}
	// 终态后同 dedup_key 可重新入队（防重靠业务记录）
	retry := base
	retry.ID, retry.State, retry.SendToken = "dlv-3", "pending", "tok-2"
	if _, err := st.EnqueueDelivery(retry); err != nil {
		t.Fatalf("终态后复用同 dedup_key 应允许: %v", err)
	}

	old := int64(1000)
	if _, err := st.EnqueueDelivery(Delivery{
		ID: "dlv-old", ThreadID: "t1", Kind: "deliver", DedupKey: "t1:deliver:old:1", State: "failed",
		Payload: "{}", CreatedMs: old, UpdatedMs: old,
	}); err != nil {
		t.Fatalf("写入过期终态行失败: %v", err)
	}
	now := time.Now().UTC().UnixMilli()
	removed, err := st.CleanupTerminalDeliveries(now, int64((7 * 24 * time.Hour).Milliseconds()))
	if err != nil || removed != 1 {
		t.Fatalf("应仅清理 1 条超过 7 天的终态行，实际 %d err=%v", removed, err)
	}
}

func protocolBotForTest(id string) protocol.Bot {
	return protocol.Bot{ID: id, Name: id, AgentID: "codex", CreatedAt: protocol.NowTimestamp()}
}

func protocolThreadForTest(id, botID string) protocol.Thread {
	now := protocol.NowTimestamp()
	return protocol.Thread{ID: id, BotID: botID, Title: id, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen, CreatedAt: now, UpdatedAt: now}
}
