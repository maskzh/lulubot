package store

import (
	"database/sql"
	"encoding/json"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestMigrateV1ToV4PreservesDataAndIntegrity(t *testing.T) {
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
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != currentSQLiteSchemaVersion {
		t.Fatalf("迁移后 user_version 应为 %d，实际 %d err=%v", currentSQLiteSchemaVersion, version, err)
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

func TestMigrateV2ToCurrentPreservesMainV2AndData(t *testing.T) {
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
	if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES('b2', 1, 1, 0, '{"id":"b2","name":"Lulu","agentId":"codex","disabledToolGroups":["magpieImage","artifacts","magpieVideo","cards"]}')`); err != nil {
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
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != currentSQLiteSchemaVersion {
		t.Fatalf("迁移后 user_version 应为 %d，实际 %d err=%v", currentSQLiteSchemaVersion, version, err)
	}
	bots := st.LoadBots()
	if len(bots) != 1 || len(bots[0].DisabledToolGroups) != 2 ||
		bots[0].DisabledToolGroups[0] != protocol.ToolGroupArtifacts ||
		bots[0].DisabledToolGroups[1] != protocol.ToolGroupCards {
		t.Fatalf("v2 工具组旧名应迁移并在 v4 剥离，其余禁用项保序保留，实际 %+v", bots)
	}
	for _, table := range []string{"deliveries", "board_deliveries"} {
		var name string
		if err := st.writeDB.QueryRow(`SELECT name FROM sqlite_master WHERE type='table' AND name=?`, table).Scan(&name); err != nil {
			t.Fatalf("缺少表 %s: %v", table, err)
		}
	}
	for _, col := range []string{"retry_epoch", "attempt_generation"} {
		var name, colType string
		var cid, notNull, pk int
		var dflt sql.NullString
		rows, err := st.writeDB.Query(`PRAGMA table_info(tasks)`)
		if err != nil {
			t.Fatalf("读取 tasks 列失败: %v", err)
		}
		found := false
		for rows.Next() {
			if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err != nil {
				rows.Close()
				t.Fatalf("扫描 tasks 列失败: %v", err)
			}
			if name == col {
				found = true
				if notNull != 1 || dflt.String != "0" {
					rows.Close()
					t.Fatalf("tasks.%s 应为 NOT NULL DEFAULT 0，实际 notNull=%d dflt=%q", col, notNull, dflt.String)
				}
			}
		}
		rows.Close()
		if !found {
			t.Fatalf("tasks 缺少列 %s", col)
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

func TestMigrateV3ToV4StripsArtifactMediaToolGroups(t *testing.T) {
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
	if err := migrateSQLiteV3(tx); err != nil {
		t.Fatalf("执行 v3 迁移失败: %v", err)
	}
	bodies := map[string]string{
		"bot-strip":    `{"id":"bot-strip","name":"Strip","agentId":"codex","summary":"保留摘要","isPinned":true,"disabledToolGroups":["cards","artifactImage","artifactVideo","magpieImage","magpieVideo","schedules","cards","artifacts"]}`,
		"bot-no-field": `{"id":"bot-no-field","name":"NoField","agentId":"codex"}`,
		"bot-null":     `{"id":"bot-null","name":"Null","agentId":"codex","disabledToolGroups":null}`,
	}
	ord := 0
	for id, body := range bodies {
		if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES(?,?,?,?,?)`, id, 0, 1700000000000, ord, body); err != nil {
			t.Fatalf("写入 v3 bot %s 失败: %v", id, err)
		}
		ord++
	}
	if _, err := tx.Exec("PRAGMA user_version = 3"); err != nil {
		t.Fatalf("写入 user_version=3 失败: %v", err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatalf("提交 v3 事务失败: %v", err)
	}
	_ = raw.Close()

	st, err := Open(root)
	if err != nil {
		t.Fatalf("打开并迁移 v3 数据库失败: %v", err)
	}
	defer func() { _ = st.Close() }()
	var version int
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != 4 {
		t.Fatalf("v3→v4 迁移后 user_version 应为 4，实际 %d err=%v", version, err)
	}

	bots := st.LoadBots()
	if len(bots) != 3 {
		t.Fatalf("迁移后应正常解码全部 Bot（不因旧工具组名失败），实际 %+v", bots)
	}
	disabledByID := map[string][]string{}
	for _, bot := range bots {
		disabledByID[bot.ID] = bot.DisabledToolGroups
	}
	want := []string{"cards", "schedules", "artifacts"}
	got := disabledByID["bot-strip"]
	if len(got) != len(want) {
		t.Fatalf("剥离旧名并去重后应为 %v，实际 %v", want, got)
	}
	for _, item := range want {
		if !slices.Contains(got, item) {
			t.Fatalf("剩余禁用项应保留 %v，实际 %v", want, got)
		}
	}
	if list := disabledByID["bot-no-field"]; len(list) != 0 {
		t.Fatalf("没有 disabledToolGroups 的 Bot 不应变化: %v", list)
	}
	if list := disabledByID["bot-null"]; len(list) != 0 {
		t.Fatalf("disabledToolGroups 为 null 的 Bot 不应变化: %v", list)
	}

	var rawBody, rawNoField, rawNull string
	if err := st.writeDB.QueryRow(`SELECT body FROM bots WHERE id=?`, "bot-strip").Scan(&rawBody); err != nil {
		t.Fatal(err)
	}
	for _, banned := range []string{"artifactImage", "artifactVideo", "magpieImage", "magpieVideo"} {
		if strings.Contains(rawBody, banned) {
			t.Fatalf("v4 写回的 body 不应残留 %q: %s", banned, rawBody)
		}
	}
	var decoded map[string]any
	if err := json.Unmarshal([]byte(rawBody), &decoded); err != nil {
		t.Fatalf("v4 写回的 body 应为合法 JSON: %v", err)
	}
	if decoded["summary"] != "保留摘要" || decoded["isPinned"] != true || decoded["name"] != "Strip" || decoded["agentId"] != "codex" {
		t.Fatalf("其他 JSON 字段应原样保留: %s", rawBody)
	}
	var rawGroups struct {
		DisabledToolGroups []string `json:"disabledToolGroups"`
	}
	if err := json.Unmarshal([]byte(rawBody), &rawGroups); err != nil {
		t.Fatalf("解析写回 body 失败: %v", err)
	}
	if len(rawGroups.DisabledToolGroups) != len(want) {
		t.Fatalf("写回 body 的 disabledToolGroups 应为 %v，实际 %v", want, rawGroups.DisabledToolGroups)
	}
	for i, item := range want {
		if rawGroups.DisabledToolGroups[i] != item {
			t.Fatalf("剩余禁用项应保序保留 %v，实际 %v", want, rawGroups.DisabledToolGroups)
		}
	}
	if err := st.writeDB.QueryRow(`SELECT body FROM bots WHERE id=?`, "bot-no-field").Scan(&rawNoField); err != nil {
		t.Fatal(err)
	}
	if rawNoField != bodies["bot-no-field"] {
		t.Fatalf("无需迁移的 Bot body 应原样保留: got=%s want=%s", rawNoField, bodies["bot-no-field"])
	}
	if err := st.writeDB.QueryRow(`SELECT body FROM bots WHERE id=?`, "bot-null").Scan(&rawNull); err != nil {
		t.Fatal(err)
	}
	if rawNull != bodies["bot-null"] {
		t.Fatalf("disabledToolGroups 为 null 的 Bot body 应原样保留: got=%s want=%s", rawNull, bodies["bot-null"])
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
	insertDeliveryTxTest := func(d Delivery) (Delivery, error) {
		var out Delivery
		_, err := st.CommitTasks(func(tx TaskTx) error {
			var err error
			out, err = tx.InsertDelivery(d)
			return err
		})
		return out, err
	}
	inserted, err := insertDeliveryTxTest(base)
	if err != nil || inserted.Seq == 0 {
		t.Fatalf("入队失败: %+v err=%v", inserted, err)
	}
	if _, err := insertDeliveryTxTest(base); err == nil {
		t.Fatal("重复 dedup_key 的未决行应被部分唯一索引拒绝")
	}
	dup := base
	dup.ID, dup.DedupKey = "dlv-2", "t1:deliver:task-1:2"
	if _, err := insertDeliveryTxTest(dup); err != nil {
		t.Fatalf("不同 dedup_key 应允许入队: %v", err)
	}

	open, err := st.ListOpenDeliveries("t1")
	if err != nil || len(open) != 2 {
		t.Fatalf("应有 2 条未决行，实际 %d err=%v", len(open), err)
	}
	markSending := func(id string, gen int) (bool, error) {
		var ok bool
		_, err := st.CommitTasks(func(tx TaskTx) error {
			_, marked, err := tx.MarkDeliverySending(id, gen, nil, time.Now().UTC().UnixMilli())
			ok = marked
			return err
		})
		return ok, err
	}
	claimed, err := markSending("dlv-1", 3)
	if err != nil || !claimed {
		t.Fatalf("claim 应成功: %v %v", claimed, err)
	}
	if again, _ := markSending("dlv-1", 3); again {
		t.Fatal("非 pending 行不可重复 claim")
	}
	got, ok, err := st.GetDelivery("dlv-1")
	if err != nil || !ok || got.State != "sending" || got.Attempt != 1 || got.Generation != 3 {
		t.Fatalf("claim 后状态不符: %+v ok=%v err=%v", got, ok, err)
	}
	ack := func(id string, attempt int, state string) (bool, error) {
		var acked bool
		_, err := st.CommitTasks(func(tx TaskTx) error {
			var err error
			acked, err = tx.AckDelivery(id, attempt, state, "", time.Now().UTC().UnixMilli())
			return err
		})
		return acked, err
	}
	if acked, _ := ack("dlv-1", 99, "done"); acked {
		t.Fatal("attempt 不匹配的 ack 必须失败")
	}
	if acked, err := ack("dlv-1", 1, "done"); err != nil || !acked {
		t.Fatalf("正确 attempt 的 ack 应成功: %v %v", acked, err)
	}
	// 终态后同 dedup_key 可重新入队（防重靠业务记录）
	retry := base
	retry.ID, retry.State, retry.SendToken = "dlv-3", "pending", "tok-2"
	if _, err := insertDeliveryTxTest(retry); err != nil {
		t.Fatalf("终态后复用同 dedup_key 应允许: %v", err)
	}

	old := int64(1000)
	if _, err := insertDeliveryTxTest(Delivery{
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

func TestCleanupTerminalDeliveriesRetention(t *testing.T) {
	root := t.TempDir()
	st := openFreshSQLStoreForTest(t, root)
	if err := st.UpsertBot(protocolBotForTest("b1")); err != nil {
		t.Fatalf("写入 bot 失败: %v", err)
	}
	if err := st.UpsertThread(protocolThreadForTest("t1", "b1")); err != nil {
		t.Fatalf("写入话题失败: %v", err)
	}
	now := time.Now().UTC().UnixMilli()
	week := int64((7 * 24 * time.Hour).Milliseconds())
	oldMs := now - week - int64(time.Hour/time.Millisecond)
	recentMs := now - week + int64(time.Hour/time.Millisecond)
	deliveryRows := []Delivery{
		{ID: "old-failed", ThreadID: "t1", Kind: "deliver", DedupKey: "k-old-failed", State: "failed", Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs},
		{ID: "old-done", ThreadID: "t1", Kind: "deliver", DedupKey: "k-old-done", State: "done", Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs},
		{ID: "old-indeterminate", ThreadID: "t1", Kind: "deliver", DedupKey: "k-old-ind", State: "indeterminate", Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs},
		{ID: "old-superseded", ThreadID: "t1", Kind: "deliver", DedupKey: "k-old-sup", State: "superseded", Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs},
		{ID: "old-pending", ThreadID: "t1", Kind: "deliver", DedupKey: "k-old-pending", State: "pending", Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs},
		{ID: "old-sending", ThreadID: "t1", Kind: "deliver", DedupKey: "k-old-sending", State: "sending", Payload: "{}", CreatedMs: oldMs, UpdatedMs: oldMs},
		{ID: "recent-done", ThreadID: "t1", Kind: "deliver", DedupKey: "k-recent-done", State: "done", Payload: "{}", CreatedMs: recentMs, UpdatedMs: recentMs},
	}
	boardRows := []BoardDelivery{
		{BoardKey: "b", EventSeq: 1, TargetThreadID: "t1", State: "delivered", CreatedMs: oldMs, UpdatedMs: oldMs},
		{BoardKey: "b", EventSeq: 2, TargetThreadID: "t1", State: "dropped", CreatedMs: oldMs, UpdatedMs: oldMs},
		{BoardKey: "b", EventSeq: 3, TargetThreadID: "t1", State: "pending", CreatedMs: oldMs, UpdatedMs: oldMs},
		{BoardKey: "b", EventSeq: 4, TargetThreadID: "t1", State: "enqueued", CreatedMs: oldMs, UpdatedMs: oldMs},
		{BoardKey: "b", EventSeq: 5, TargetThreadID: "t1", State: "delivered", CreatedMs: recentMs, UpdatedMs: recentMs},
	}
	if _, err := st.CommitTasks(func(tx TaskTx) error {
		for _, d := range deliveryRows {
			if _, err := tx.InsertDelivery(d); err != nil {
				return err
			}
		}
		for _, b := range boardRows {
			if _, err := tx.InsertBoardDelivery(b); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatalf("写入测试数据失败: %v", err)
	}
	removed, err := st.CleanupTerminalDeliveries(now, week)
	if err != nil {
		t.Fatalf("清理失败: %v", err)
	}
	if removed != 6 {
		t.Fatalf("应清理 4 条终态发件箱与 2 条终态看板台账共 6 条，实际 %d", removed)
	}
	if _, err := st.CommitTasks(func(tx TaskTx) error {
		rows, err := tx.ListDeliveriesForThread("t1")
		if err != nil {
			return err
		}
		got := map[string]bool{}
		for _, d := range rows {
			got[d.ID] = true
		}
		for _, keep := range []string{"old-pending", "old-sending", "recent-done"} {
			if !got[keep] {
				t.Fatalf("应保留 %s，实际剩余: %+v", keep, got)
			}
		}
		if len(got) != 3 {
			t.Fatalf("应只保留 3 条发件箱行，实际: %+v", got)
		}
		boards, err := tx.ListAllBoardDeliveries(nil)
		if err != nil {
			return err
		}
		kept := map[int]bool{}
		for _, b := range boards {
			kept[b.EventSeq] = true
		}
		for _, seq := range []int{3, 4, 5} {
			if !kept[seq] {
				t.Fatalf("应保留看板台账 seq=%d，实际: %+v", seq, kept)
			}
		}
		if len(kept) != 3 {
			t.Fatalf("应只保留 3 条看板台账行，实际: %+v", kept)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}
