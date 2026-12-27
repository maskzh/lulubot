package store

import (
	"database/sql"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestOpenMigratesLegacyGeneratedContentDirToArtifacts(t *testing.T) {
	root := t.TempDir()
	legacyDir := filepath.Join(root, legacyArtifactDirName, "web-1", "v1")
	if err := os.MkdirAll(legacyDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacyDir, "index.html"), []byte("<h1>ok</h1>"), 0o644); err != nil {
		t.Fatal(err)
	}
	st, err := Open(root)
	if err != nil {
		t.Fatalf("打开目录迁移后的存储失败: %v", err)
	}
	defer st.Close()

	if _, err := os.Stat(filepath.Join(root, legacyArtifactDirName)); !os.IsNotExist(err) {
		t.Fatalf("旧目录应已迁移移除: %v", err)
	}
	data, err := os.ReadFile(filepath.Join(root, ArtifactsDirName, "web-1", "v1", "index.html"))
	if err != nil || string(data) != "<h1>ok</h1>" {
		t.Fatalf("制品文件应迁移到 artifacts/: data=%q err=%v", data, err)
	}
}

func TestOpenRejectsBothLegacyAndArtifactDirs(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, legacyArtifactDirName), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, ArtifactsDirName), 0o755); err != nil {
		t.Fatal(err)
	}
	_, err := Open(root)
	if err == nil || !strings.Contains(err.Error(), "同时存在") {
		t.Fatalf("旧目录与 artifacts/ 同时存在应拒绝启动: %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(root, "state", SQLiteDBFileName)); !os.IsNotExist(statErr) {
		t.Fatalf("拒绝启动时不得创建数据库: %v", statErr)
	}
}

func TestOpenKeepsArtifactDirWithoutLegacy(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, ArtifactsDirName, "img-1"), 0o755); err != nil {
		t.Fatal(err)
	}
	st, err := Open(root)
	if err != nil {
		t.Fatalf("仅存在 artifacts/ 应正常打开: %v", err)
	}
	_ = st.Close()
	if _, err := os.Stat(filepath.Join(root, ArtifactsDirName, "img-1")); err != nil {
		t.Fatalf("artifacts/ 应保持不变: %v", err)
	}
}

// createV1SQLiteWithBots 构造 v1 版 SQLite 数据库并写入指定原始 Bot body，模拟旧版本存量数据。
func createV1SQLiteWithBots(t *testing.T, root string, botBodies map[string]string) {
	t.Helper()
	stateDir := filepath.Join(root, "state")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(stateDir, SQLiteDBFileName)
	db, err := sql.Open(sqliteDriverName, "file:"+dbPath+"?mode=rwc")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if err := migrateSQLiteV1(tx); err != nil {
		t.Fatal(err)
	}
	ord := 0
	for id, body := range botBodies {
		if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES(?,?,?,?,?)`, id, 0, 1700000000000, ord, body); err != nil {
			t.Fatal(err)
		}
		ord++
	}
	if _, err := tx.Exec(`PRAGMA user_version = 1`); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
}

func TestSQLiteV2MigratesLegacyGeneratedMediaToolGroupsFailSafe(t *testing.T) {
	root := t.TempDir()
	botBody := func(id string, disabled []string) string {
		raw := map[string]any{
			"id":                 id,
			"name":               "Bot " + id,
			"agentId":            "pi",
			"workspacePath":      "/tmp/" + id,
			"memoryNamespace":    "bot-" + id,
			"disabledToolGroups": disabled,
			"createdAt":          "2026-12-01T08:00:00Z",
		}
		data, err := json.Marshal(raw)
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
	createV1SQLiteWithBots(t, root, map[string]string{
		"bot-image-video-off": botBody("bot-image-video-off", []string{"memory", "magpieImage", "magpieVideo", "artifacts"}),
		"bot-dedup":           botBody("bot-dedup", []string{"magpieImage", "artifactImage", "magpieVideo"}),
		"bot-unrelated":       botBody("bot-unrelated", []string{"cards", "schedules"}),
	})

	st, err := Open(root)
	if err != nil {
		t.Fatalf("v1 数据库升级到 v2 失败: %v", err)
	}
	defer st.Close()
	var version int
	if err := st.writeDB.QueryRow("PRAGMA user_version").Scan(&version); err != nil || version != currentSQLiteSchemaVersion {
		t.Fatalf("升级后 user_version 应为 %d，实际 %d err=%v", currentSQLiteSchemaVersion, version, err)
	}

	bots := st.LoadBots()
	disabledByID := map[string][]string{}
	for _, bot := range bots {
		disabledByID[bot.ID] = bot.DisabledToolGroups
	}
	has := func(list []string, target string) bool {
		for _, item := range list {
			if item == target {
				return true
			}
		}
		return false
	}
	first := disabledByID["bot-image-video-off"]
	for _, group := range []string{"memory", "artifacts", "artifactImage", "artifactVideo"} {
		if !has(first, group) {
			t.Fatalf("升级后 %q 应保留在 disabledToolGroups 中（防 fail-open），实际 %v", group, first)
		}
	}
	if has(first, "magpieImage") || has(first, "magpieVideo") {
		t.Fatalf("旧工具组名不应残留: %v", first)
	}
	dedup := disabledByID["bot-dedup"]
	if len(dedup) != 2 || !has(dedup, "artifactImage") || !has(dedup, "artifactVideo") {
		t.Fatalf("去重后应只剩 artifactImage 与 artifactVideo: %v", dedup)
	}
	if unrelated := disabledByID["bot-unrelated"]; len(unrelated) != 2 || !has(unrelated, "cards") || !has(unrelated, "schedules") {
		t.Fatalf("无关禁用项不应变化: %v", unrelated)
	}

	// 迁移写回的原始 body 应保持顺序且仅替换/去重目标项。
	var rawBody string
	if err := st.readDB.QueryRow(`SELECT body FROM bots WHERE id=?`, "bot-dedup").Scan(&rawBody); err != nil {
		t.Fatal(err)
	}
	var decoded struct {
		DisabledToolGroups []string `json:"disabledToolGroups"`
	}
	if err := json.Unmarshal([]byte(rawBody), &decoded); err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"artifactImage", "artifactVideo"}
	if len(decoded.DisabledToolGroups) != len(wantOrder) {
		t.Fatalf("原始 body 去重结果不符: %v", decoded.DisabledToolGroups)
	}
	for i, item := range wantOrder {
		if decoded.DisabledToolGroups[i] != item {
			t.Fatalf("原始 body 应保序替换: got %v", decoded.DisabledToolGroups)
		}
	}
	if !strings.Contains(rawBody, `"name":"Bot bot-dedup"`) {
		t.Fatalf("迁移写回不应丢失其他字段: %s", rawBody)
	}
}
