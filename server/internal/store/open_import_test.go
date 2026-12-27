package store

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func writeFileT(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("创建目录失败: %v", err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("写入文件 %s 失败: %v", path, err)
	}
}

type legacyImportFixture struct {
	root      string
	manifest  backupManifest
	backupDir string
}

// buildLegacyImportFixture 构造覆盖旧标志、历史三格式、卡片冲突、看板原始行与 PendingWake 裁决的 v2 旧数据目录。
func buildLegacyImportFixture(t *testing.T) legacyImportFixture {
	t.Helper()
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	wsB1 := filepath.Join(root, "bots", "b1")
	runT1u := filepath.Join(root, "threads", "t1u")
	wsB2 := filepath.Join(root, "bots", "b2")
	for _, dir := range []string{wsB1, runT1u, wsB2, stateDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	writeFileT(t, filepath.Join(stateDir, "bots.json"), `[
		{"id":"b1","name":"Lumi","agentId":"codex","workspacePath":"`+wsB1+`","memoryNamespace":"bot-lumi","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-01T10:00:00Z","isLead":true,"imChannels":[],"disabledToolGroups":[]},
		{"id":"b2","name":"Coder","agentId":"claude-code","workspacePath":"`+wsB2+`","memoryNamespace":"bot-coder","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-01T10:00:01Z","imChannels":[],"disabledToolGroups":[]}
	]`)
	writeFileT(t, filepath.Join(stateDir, "threads.json"), `[
		{"id":"b1","botId":"b1","title":"Lumi","kind":"default","status":"open","runDir":"`+wsB1+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z","lastActiveAt":"2026-12-01T10:00:00Z"},
		{"id":"t1u","botId":"b1","title":"用户话题","kind":"user","status":"open","runDir":"`+runT1u+`","launchMode":"hosted","agentId":"codex","createdAt":"2026-12-01T10:00:02Z","updatedAt":"2026-12-01T10:00:02Z","lastActiveAt":"2026-12-01T10:00:02Z"},
		{"id":"b2","botId":"b2","title":"Coder","kind":"default","status":"open","runDir":"`+wsB2+`","launchMode":"hosted","agentId":"claude-code","createdAt":"2026-12-01T10:00:01Z","updatedAt":"2026-12-01T10:00:01Z","lastActiveAt":"2026-12-01T10:00:01Z"}
	]`)
	writeFileT(t, filepath.Join(stateDir, "projects.json"), `[
		{"id":"prj-alpha","name":"Alpha","leadBotId":"b1","memberBotIds":["b1","b2"],"status":"active","createdAt":"2026-12-01T10:00:00Z"}
	]`)
	writeFileT(t, filepath.Join(stateDir, "schedules.json"), `[
		{"id":"sc-1","botId":"b1","threadId":"b1","name":"每日","kind":{"type":"once","fireAt":"2026-12-26T00:00:00Z"},"prompt":"p","sessionMode":"main","enabled":true,"createdAt":"2026-12-01T10:00:00Z"}
	]`)
	writeFileT(t, filepath.Join(stateDir, "surfaces.json"), `[
		{"id":"sf-hist-1","botId":"b1","threadId":"b1","mode":"interactive","status":"active","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z"},
		{"id":"sf-active-2","botId":"b1","threadId":"b1","mode":"blocking","status":"active","createdAt":"2026-12-01T10:00:00Z","updatedAt":"2026-12-01T10:00:00Z"}
	]`)
	writeFileT(t, filepath.Join(stateDir, "read-cursors.json"), `{"b1":1766707200.5}`)
	writeFileT(t, filepath.Join(stateDir, "schema.json"), `{"version":2}`)
	writeFileT(t, filepath.Join(stateDir, "agent-sessions.json"), `{"bot-old":"rec"}`)
	writeFileT(t, filepath.Join(stateDir, "groups.json"), `[]`)

	writeFileT(t, filepath.Join(stateDir, "tasks.json"), `[
		{"id":"a-task-1","botId":"b1","botName":"Lumi","threadId":"b1","prompt":"活跃一","createdAt":"2026-12-01T10:05:00Z","completedAt":"2026-12-01T10:05:10Z","status":"completed","followUps":[],"postReplies":[],"steps":[]},
		{"id":"h-task-1","botId":"b1","botName":"Lumi","threadId":"b1","prompt":"活跃优先","createdAt":"2026-12-01T10:06:00Z","status":"running","followUps":[],"postReplies":[],"steps":[]},
		{"id":12345}
	]`)

	// history.jsonl：包装记录（缺 threadId、cancelled+Reply、无 completedAt、surface 无 taskId）、裸任务重复 ID、残缺尾行
	histB1 := strings.Join([]string{
		`{"task":{"id":"h-task-1","botId":"b1","botName":"Lumi","prompt":"历史一","createdAt":"2026-12-01T10:01:00Z","status":"cancelled","reply":{"text":"旧回复","createdAt":"2026-12-01T10:02:00Z"},"followUps":[],"postReplies":[],"steps":[]},"surfaces":[{"id":"sf-hist-1","botId":"b1","mode":"interactive","status":"resolved","createdAt":"2026-12-01T10:01:00Z","updatedAt":"2026-12-01T10:01:00Z"},{"id":"sf-hist-only","botId":"b1","mode":"interactive","status":"resolved","createdAt":"2026-12-01T10:01:00Z","updatedAt":"2026-12-01T10:01:00Z"},{"id":"sf-hist-only","botId":"b1","mode":"interactive","status":"resolved","createdAt":"2026-12-01T10:01:00Z","updatedAt":"2026-12-01T10:01:00Z"}]}`,
		`{"id":"h-task-2","botId":"b1","botName":"Lumi","prompt":"历史二-首","createdAt":"2026-12-01T10:02:00Z","status":"completed","completedAt":"2026-12-01T10:02:30Z","followUps":[],"postReplies":[],"steps":[]}`,
		`{"task":{"id":"h-task-2","botId":"b1","botName":"Lumi","prompt":"历史二-末","createdAt":"2026-12-01T10:02:00Z","status":"completed","completedAt":"2026-12-01T10:02:30Z","followUps":[],"postReplies":[],"steps":[]},"surfaces":[{"id":"sf-hist-2","botId":"b1","mode":"interactive","status":"resolved","createdAt":"2026-12-01T10:02:00Z","updatedAt":"2026-12-01T10:02:00Z"}]}`,
	}, "\n") + "\n" + `{"task":{"id":"bad-tail","prompt":"残缺`
	writeFileT(t, filepath.Join(wsB1, HistoryFileName), histB1)
	writeFileT(t, filepath.Join(runT1u, HistoryFileName), `{"task":{"id":"h-task-3","botId":"b1","botName":"Lumi","prompt":"历史三","createdAt":"2026-12-01T10:03:00Z","status":"completed","completedAt":"2026-12-01T10:03:30Z"}}`+"\n")

	// 项目看板：历史 card 原始行（含扩展字段）、wake/read、重复 dedupKey、重复 seq、残缺尾行
	projectBoardDir := filepath.Join(root, "projects", "prj-alpha")
	cardLine := `{"seq":1,"ts":"2026-12-26T09:30:00Z","kind":"card","turnId":"turn-a","taskId":"task-a","text":"历史说明","card":{"id":"c-1","rev":1,"title":"历史事项","status":"todo","ownerBotId":"b1","extra":"keep"},"dedupKey":"card:c-1:1"}`
	boardRaw := strings.Join([]string{
		cardLine,
		`{"seq":2,"ts":"2026-12-26T09:31:00Z","kind":"wake","turnId":"turn-a","taskId":"task-b","text":"唤醒","dedupKey":"wake:turn-a:1"}`,
		`{"seq":3,"ts":"2026-12-26T09:31:30Z","kind":"wake","turnId":"turn-a","taskId":"task-b","text":"重复去重键","dedupKey":"wake:turn-a:1"}`,
		`{"seq":4,"ts":"2026-12-26T09:32:00Z","kind":"read","fromThreadId":"th-1","text":"已读","readSeq":4,"dedupKey":"read:th-1:4"}`,
		`{"seq":4,"ts":"2026-12-26T09:32:30Z","kind":"note","text":"重复seq","dedupKey":"note:dup-seq"}`,
	}, "\n") + "\n" + `{"seq":99,"kind":"wake"`
	writeFileT(t, filepath.Join(projectBoardDir, BoardEntriesFileName), boardRaw)
	writeFileT(t, filepath.Join(projectBoardDir, BoardStateFileName), `{
		"rootTaskId":"prj-alpha",
		"lastSeq":4,
		"readSeqByThread":{"th-new":5},
		"readSeqByBot":{"th-old":6,"th-new":3},
		"pendingWakeByThread":{"th-new":false},
		"pendingWakeByBot":{"th-new":true,"th-old":true},
		"pendingWakeRequesterByThread":{"th-new":"bot-new"},
		"pendingWakeRequesterByBot":{"th-new":"bot-old","th-old":"bot-old-q"},
		"pendingWakeTaskIdByThread":{"th-new":"task-new"},
		"subagents":{"sub-1":{"subagentId":"sub-1","ownerBotId":"b1","awaitTurnAfter":1}}
	}`)

	// 共享看板（非项目键）：验证 readSeq 旧新键冲突合并
	sharedBoardDir := filepath.Join(root, "bots", "shared", "task-root-1")
	writeFileT(t, filepath.Join(sharedBoardDir, BoardEntriesFileName), `{"seq":1,"ts":"2026-12-26T09:30:00Z","kind":"root","taskId":"task-root-1","fromBotId":"b1","fromName":"Lumi","text":"shared"}`+"\n")
	writeFileT(t, filepath.Join(sharedBoardDir, BoardStateFileName), `{
		"rootTaskId":"task-root-1",
		"lastSeq":1,
		"readSeqByBot":{"th-1":7},
		"readSeqByThread":{"th-1":8},
		"pendingWakeByThread":{"th-x":true},
		"pendingWakeByBot":{"th-x":true}
	}`)

	return legacyImportFixture{root: root}
}

func countBackupDirs(t *testing.T, root string) int {
	t.Helper()
	entries, err := os.ReadDir(filepath.Join(root, backupsDirName))
	if err != nil {
		if os.IsNotExist(err) {
			return 0
		}
		t.Fatalf("读取备份目录失败: %v", err)
	}
	count := 0
	for _, e := range entries {
		if e.IsDir() && strings.HasPrefix(e.Name(), importBackupPrefix) {
			count++
		}
	}
	return count
}

func readSingleManifest(t *testing.T, root string) (backupManifest, string) {
	t.Helper()
	entries, err := os.ReadDir(filepath.Join(root, backupsDirName))
	if err != nil {
		t.Fatalf("读取备份目录失败: %v", err)
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		dir := filepath.Join(root, backupsDirName, e.Name())
		data, err := os.ReadFile(filepath.Join(dir, manifestFileName))
		if err != nil {
			continue
		}
		var m backupManifest
		if err := json.Unmarshal(data, &m); err != nil {
			t.Fatalf("解析 manifest 失败: %v", err)
		}
		return m, dir
	}
	t.Fatalf("未找到 manifest")
	return backupManifest{}, ""
}

func TestOpenFreshCreatesSchemaV3AndIsIdempotent(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatalf("Open 空目录失败: %v", err)
	}
	schemaPath := filepath.Join(root, "state", "schema.json")
	data, err := os.ReadFile(schemaPath)
	if err != nil {
		t.Fatalf("应写入 schema.json: %v", err)
	}
	var marker sqliteSchemaMarker
	if err := json.Unmarshal(data, &marker); err != nil || marker.Version != 3 || marker.Storage != "sqlite" {
		t.Fatalf("schema.json 应为 v3 sqlite: %s err=%v", data, err)
	}
	if stage, ok, err := stringMetaDB(st.writeDB, metaKeyCleanupStage); err != nil || !ok || stage != cleanupStageDone {
		t.Fatalf("cleanup_stage 应为 done: %q ok=%v err=%v", stage, ok, err)
	}
	if err := st.Close(); err != nil {
		t.Fatalf("Close 失败: %v", err)
	}
	st2, err := Open(root, OpenOptions{Mode: OpenModeCLI})
	if err != nil {
		t.Fatalf("再次 Open 失败: %v", err)
	}
	defer st2.Close()
	if countBackupDirs(t, root) != 0 {
		t.Fatalf("空目录不需要生成导入备份")
	}
}

func TestOpenRejectsBrokenStates(t *testing.T) {
	// 1. 坏库
	root := t.TempDir()
	dbPath := filepath.Join(root, "state", SQLiteDBFileName)
	writeFileT(t, dbPath, "not a sqlite database at all")
	if _, err := Open(root, OpenOptions{}); err == nil {
		t.Fatalf("坏库必须拒绝启动")
	}
	raw, _ := os.ReadFile(dbPath)
	if string(raw) != "not a sqlite database at all" {
		t.Fatalf("坏库不应被改写")
	}

	// 2. user_version == 0（有效空库但未初始化）
	root0 := t.TempDir()
	db0 := filepath.Join(root0, "state", SQLiteDBFileName)
	writeFileT(t, db0, "")
	if _, err := Open(root0, OpenOptions{}); err == nil || !strings.Contains(err.Error(), "user_version") {
		t.Fatalf("user_version=0 必须拒绝启动，实际 err=%v", err)
	}

	// 3. 未来版本
	rootFuture := t.TempDir()
	st, err := Open(rootFuture, OpenOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.writeDB.Exec("PRAGMA user_version = 99"); err != nil {
		t.Fatal(err)
	}
	_ = st.Close()
	if _, err := Open(rootFuture, OpenOptions{}); err == nil || !strings.Contains(err.Error(), "高于当前支持版本") {
		t.Fatalf("未来版本必须拒绝启动，实际 err=%v", err)
	}

	// 4. schema v3 缺库
	rootV3 := t.TempDir()
	writeFileT(t, filepath.Join(rootV3, "state", "schema.json"), `{"version":3,"storage":"sqlite"}`)
	if _, err := Open(rootV3, OpenOptions{}); err == nil || !strings.Contains(err.Error(), "缺失") {
		t.Fatalf("schema v3 缺库必须拒绝启动，实际 err=%v", err)
	}

	// 5. schema v2 缺 threads.json / 损坏 threads.json，且拒绝前不得生成备份
	rootMissing := t.TempDir()
	writeFileT(t, filepath.Join(rootMissing, "state", "schema.json"), `{"version":2}`)
	writeFileT(t, filepath.Join(rootMissing, "state", "bots.json"), `[]`)
	if _, err := Open(rootMissing, OpenOptions{}); err == nil {
		t.Fatalf("schema v2 缺 threads.json 必须拒绝启动")
	}
	if countBackupDirs(t, rootMissing) != 0 {
		t.Fatalf("拒绝启动前不得生成备份")
	}
	rootCorrupt := t.TempDir()
	writeFileT(t, filepath.Join(rootCorrupt, "state", "schema.json"), `{"version":2}`)
	writeFileT(t, filepath.Join(rootCorrupt, "state", "bots.json"), `[]`)
	writeFileT(t, filepath.Join(rootCorrupt, "state", "threads.json"), `{bad-json`)
	if _, err := Open(rootCorrupt, OpenOptions{}); err == nil {
		t.Fatalf("损坏 threads.json 必须拒绝启动")
	}
}

func TestOpenImportsLegacyDataFullyAndIdempotently(t *testing.T) {
	fixture := buildLegacyImportFixture(t)
	root := fixture.root
	// 注入残留 .importing* 文件，验证导入前清理
	writeFileT(t, filepath.Join(root, "state", SQLiteDBFileName+importingDBSuffix), "stale")
	writeFileT(t, filepath.Join(root, "state", SQLiteDBFileName+importingDBSuffix+"-wal"), "stale-wal")
	writeFileT(t, filepath.Join(root, "state", SQLiteDBFileName+importingDBSuffix+"-shm"), "stale-shm")

	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatalf("Open 导入旧数据失败: %v", err)
	}
	defer st.Close()

	// 残留 .importing* 应被清理
	for _, suffix := range []string{"", "-wal", "-shm"} {
		if _, err := os.Stat(filepath.Join(root, "state", SQLiteDBFileName+importingDBSuffix+suffix)); !os.IsNotExist(err) {
			t.Fatalf("残留 .importing%s 应被清理", suffix)
		}
	}

	// 备份与清单
	if n := countBackupDirs(t, root); n != 1 {
		t.Fatalf("应生成 1 个导入备份，实际 %d", n)
	}
	manifest, backupDir := readSingleManifest(t, root)
	metaManifest, _, _ := stringMetaDB(st.writeDB, metaKeyManifestID)
	if manifest.ManifestID == "" || metaManifest != manifest.ManifestID {
		t.Fatalf("meta.manifest_id 应与 manifest 一致: meta=%q manifest=%q", metaManifest, manifest.ManifestID)
	}
	if manifest.Counts.Bots != 2 || manifest.Counts.Threads != 3 || manifest.Counts.Projects != 1 ||
		manifest.Counts.ActiveTasks != 2 || manifest.Counts.ArchivedTasks != 2 ||
		manifest.Counts.ActiveSurfaces != 2 || manifest.Counts.ArchivedSurfaces != 2 ||
		manifest.Counts.Schedules != 1 || manifest.Counts.ReadCursors != 1 ||
		manifest.Counts.Boards != 2 || manifest.Counts.BoardEvents != 4 {
		t.Fatalf("manifest 实体计数不符: %+v", manifest.Counts)
	}
	// 备份保留原始文件
	backedBots, err := os.ReadFile(filepath.Join(backupDir, "state", "bots.json"))
	if err != nil || !strings.Contains(string(backedBots), `"workspacePath"`) {
		t.Fatalf("备份应保留原始 bots.json: err=%v", err)
	}

	// 导入报告
	reportRaw, err := os.ReadFile(filepath.Join(backupDir, importReportFileName))
	if err != nil {
		t.Fatalf("应生成 import-report.json: %v", err)
	}
	var report importReport
	if err := json.Unmarshal(reportRaw, &report); err != nil {
		t.Fatalf("解析 import-report.json 失败: %v", err)
	}
	categories := map[string]int{}
	for _, a := range report.Anomalies {
		categories[a.Category]++
	}
	for _, want := range []string{
		"history_thread_id_filled", "reply_in_non_completed_status", "missing_completed_at",
		"history_tail_dropped", "malformed_record", "duplicate_history_task",
		"active_history_task_conflict", "surface_active_wins", "duplicate_archived_surface",
		"board_duplicate_dedup_key", "board_duplicate_seq", "board_tail_dropped",
		"board_pending_wake_conflict",
	} {
		if categories[want] == 0 {
			t.Fatalf("import-report 缺少异常类别 %s: %+v", want, categories)
		}
	}
	if !strings.Contains(string(reportRaw), "旧值=true") && !strings.Contains(string(reportRaw), "旧值=\"bot-old\"") {
		t.Fatalf("报告应记录旧新 PendingWake 冲突旧值: %s", reportRaw)
	}

	// 清理清单：7 个 state 旧文件 + history + board-state 删除；board.jsonl 保留；遗留 agent-sessions/groups 保留
	for _, rel := range []string{
		"state/bots.json", "state/threads.json", "state/projects.json", "state/tasks.json",
		"state/surfaces.json", "state/schedules.json", "state/read-cursors.json",
		"bots/b1/history.jsonl", "threads/t1u/history.jsonl",
		"projects/prj-alpha/board-state.json", "bots/shared/task-root-1/board-state.json",
	} {
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); !os.IsNotExist(err) {
			t.Fatalf("旧文件 %s 应已被清理: err=%v", rel, err)
		}
	}
	for _, rel := range []string{
		"projects/prj-alpha/board.jsonl", "bots/shared/task-root-1/board.jsonl",
		"state/agent-sessions.json", "state/groups.json",
	} {
		if _, err := os.Stat(filepath.Join(root, filepath.FromSlash(rel))); err != nil {
			t.Fatalf("文件 %s 应保留: %v", rel, err)
		}
	}
	schemaRaw, err := os.ReadFile(filepath.Join(root, "state", "schema.json"))
	if err != nil {
		t.Fatalf("应写入 schema.json v3: %v", err)
	}
	var marker sqliteSchemaMarker
	if err := json.Unmarshal(schemaRaw, &marker); err != nil || marker.Version != 3 || marker.Storage != "sqlite" {
		t.Fatalf("schema.json 应为 v3 sqlite: %s", schemaRaw)
	}
	if stage, _, _ := stringMetaDB(st.writeDB, metaKeyCleanupStage); stage != cleanupStageDone {
		t.Fatalf("cleanup_stage 应为 done，实际 %q", stage)
	}

	// 实体导入验证
	if bots := st.LoadBots(); len(bots) != 2 || bots[0].ID != "b1" || !bots[0].IsLead {
		t.Fatalf("Bots 导入异常: %+v", bots)
	}
	threads := st.LoadThreads()
	if len(threads) != 3 {
		t.Fatalf("Threads 导入异常: %+v", threads)
	}
	active := st.LoadTasks()
	if len(active) != 2 {
		t.Fatalf("活跃任务应 2 条: %+v", active)
	}
	if found, ok := st.FindTaskByID("b1", "h-task-1"); !ok || found.Prompt != "活跃优先" || found.Status != protocol.TaskStatusRunning {
		t.Fatalf("活跃任务应覆盖 history 同名任务: %+v ok=%v", found, ok)
	}
	// 历史归档：h-task-2 取最后出现（历史二-末），sf-hist-2 随归档任务保留关联
	histPage := st.LoadTaskHistory("b1", nil, 50)
	var foundH2 bool
	for _, tk := range histPage.Tasks {
		if tk.ID == "h-task-2" {
			foundH2 = true
			if tk.Prompt != "历史二-末" || tk.ThreadID != "b1" {
				t.Fatalf("重复历史任务取最后出现且补齐 threadId: %+v", tk)
			}
		}
	}
	if !foundH2 {
		t.Fatalf("历史分页缺少 h-task-2: %+v", histPage.Tasks)
	}
	foundHistSurface := false
	for _, sf := range histPage.Surfaces {
		if sf.ID == "sf-hist-2" {
			foundHistSurface = true
		}
		if sf.ID == "sf-hist-1" {
			t.Fatalf("活跃卡片冲突时归档卡片不应保留: %+v", sf)
		}
	}
	if !foundHistSurface {
		t.Fatalf("历史卡片 sf-hist-2 应随归档任务返回: %+v", histPage.Surfaces)
	}
	// 验证 archived_task_id 关联（即使卡片自身 taskId 为空）
	surfaces := st.LoadSurfaces()
	if len(surfaces) != 2 {
		t.Fatalf("活跃卡片应 2 张: %+v", surfaces)
	}
	var archivedTaskID string
	if err := st.readDB.QueryRow(`SELECT archived_task_id FROM surfaces WHERE id='sf-hist-2' AND archived=1`).Scan(&archivedTaskID); err != nil || archivedTaskID != "h-task-2" {
		t.Fatalf("归档卡片应记录 archived_task_id=h-task-2: got=%q err=%v", archivedTaskID, err)
	}
	// 已读游标、定时任务、项目
	cursors, exists := st.LoadReadCursors()
	if !exists || !cursors["b1"].Equal(protocol.UnixSecondsToTime(1766707200.5)) {
		t.Fatalf("已读游标导入异常: %+v exists=%v", cursors, exists)
	}
	if schedules := st.LoadSchedules(); len(schedules) != 1 || schedules[0].ID != "sc-1" {
		t.Fatalf("定时任务导入异常: %+v", schedules)
	}
	if projects, err := st.LoadProjects(); err != nil || len(projects) != 1 || projects[0].ID != "prj-alpha" {
		t.Fatalf("项目导入异常: %+v err=%v", projects, err)
	}

	// 看板事件：保留首次出现，原始 card 行扩展字段逐字节保留
	entries, err := st.LoadBoardEntries("prj-alpha")
	if err != nil || len(entries) != 3 || entries[0].Seq != 1 || entries[1].Seq != 2 || entries[2].Seq != 4 {
		t.Fatalf("项目看板事件导入异常: %+v err=%v", entries, err)
	}
	boardContent, err := os.ReadFile(st.BoardFilePath("prj-alpha"))
	if err != nil {
		t.Fatalf("应生成派生 board.jsonl: %v", err)
	}
	if !strings.Contains(string(boardContent), `"status":"todo"`) || !strings.Contains(string(boardContent), `"extra":"keep"`) {
		t.Fatalf("历史 card 原始行扩展字段应原样保留: %s", boardContent)
	}
	if strings.Contains(string(boardContent), "重复去重键") || strings.Contains(string(boardContent), "重复seq") {
		t.Fatalf("去重/重复 seq 行不应写入: %s", boardContent)
	}
	if !strings.HasSuffix(string(boardContent), "\n") {
		t.Fatalf("派生 board.jsonl 应以换行结尾")
	}
	// 看板状态：旧新 PendingWake 按键合并、新键优先、项目看板读水位按事件重算
	state, err := st.LoadBoardState("prj-alpha")
	if err != nil {
		t.Fatal(err)
	}
	if state.PendingWakeByThread["th-new"] {
		t.Fatalf("新键 pendingWakeByThread[th-new]=false 应优先于旧键 true: %+v", state.PendingWakeByThread)
	}
	if !state.PendingWakeByThread["th-old"] {
		t.Fatalf("旧键独有 key 应无损合并: %+v", state.PendingWakeByThread)
	}
	if state.PendingWakeRequesterByThread["th-new"] != "bot-new" || state.PendingWakeRequesterByThread["th-old"] != "bot-old-q" {
		t.Fatalf("Requester 合并异常: %+v", state.PendingWakeRequesterByThread)
	}
	if state.PendingWakeTaskIDByThread["th-new"] != "task-new" {
		t.Fatalf("TaskID 合并异常: %+v", state.PendingWakeTaskIDByThread)
	}
	if state.ReadSeqByThread["th-1"] != 4 || state.LastSeq != 4 || state.WakeCountByTurn["turn-a"] != 1 {
		t.Fatalf("项目看板状态应按日志重算: %+v", state)
	}
	if _, ok := state.Subagents["sub-1"]; !ok {
		t.Fatalf("子代理 watch 应保留: %+v", state.Subagents)
	}
	sharedState, err := st.LoadBoardState("task-root-1")
	if err != nil {
		t.Fatal(err)
	}
	if sharedState.ReadSeqByThread["th-1"] != 8 {
		t.Fatalf("非项目看板 readSeq 新键应优先合并: %+v", sharedState.ReadSeqByThread)
	}

	// 幂等重开：不重复备份、不重导
	manifestBefore := manifest.ManifestID
	boardBefore := string(boardContent)
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st2, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatalf("幂等重开失败: %v", err)
	}
	defer st2.Close()
	if n := countBackupDirs(t, root); n != 1 {
		t.Fatalf("重开不得重复备份，实际 %d", n)
	}
	if meta, _, _ := stringMetaDB(st2.writeDB, metaKeyManifestID); meta != manifestBefore {
		t.Fatalf("重开不得重导（manifest_id 变化）")
	}
	boardAfter, _ := os.ReadFile(st2.BoardFilePath("prj-alpha"))
	if string(boardAfter) != boardBefore {
		t.Fatalf("幂等重开不应改变 board.jsonl")
	}
}

func TestOpenImportV1StagingUpgrade(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	writeFileT(t, filepath.Join(stateDir, "bots.json"), `[{
		"id":"bot1","name":"旧机器人","agentId":"claude-code","workspacePath":"`+filepath.Join(root, "bots", "bot1")+`",
		"memoryNamespace":"legacy-mem","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-01-01T00:00:00Z",
		"imChannels":[],"disabledToolGroups":[],"herdrSessionName":"bot-legacy","sessionId":"sess-direct","hasConversation":true
	}]`)
	writeFileT(t, filepath.Join(stateDir, "tasks.json"), `[
		{"id":"task-normal","botId":"bot1","botName":"旧机器人","prompt":"历史问题","createdAt":"2026-01-01T00:00:01Z","status":"completed","followUps":[],"postReplies":[],"steps":[]},
		{"id":"task-group","botId":"bot1","botName":"旧机器人","groupId":"grp-1","prompt":"群聊任务","createdAt":"2026-01-01T00:00:02Z","status":"completed","followUps":[],"postReplies":[],"steps":[]},
		{"id":"task-threaded","botId":"bot1","botName":"旧机器人","threadId":"existing-thread","prompt":"已带话题","createdAt":"2026-01-01T00:00:03Z","status":"completed","followUps":[],"postReplies":[],"steps":[]}
	]`)
	writeFileT(t, filepath.Join(stateDir, "schedules.json"), `[
		{"id":"sched-iso","botId":"bot1","name":"独立任务","kind":{"type":"cron","expression":"0 * * * *"},"prompt":"独立任务内容","sessionMode":"isolated","enabled":true,"createdAt":"2026-01-01T00:00:00Z"}
	]`)
	writeFileT(t, filepath.Join(stateDir, "surfaces.json"), `[{"id":"sf-1","botId":"bot1","mode":"interactive","status":"active","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z"}]`)
	writeFileT(t, filepath.Join(stateDir, "read-cursors.json"), `{"bot1":1766707200.5}`)
	writeFileT(t, filepath.Join(stateDir, "schema.json"), `{"version":1}`)
	writeFileT(t, filepath.Join(stateDir, "history.jsonl"), `{"id":"h1"}`+"\n")

	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatalf("v1 旧数据 staging 导入失败: %v", err)
	}
	defer st.Close()

	threads := st.LoadThreads()
	var defaultThread, scheduleThread *protocol.Thread
	for i := range threads {
		switch threads[i].ID {
		case "bot1":
			defaultThread = &threads[i]
		case protocol.ScheduleThreadIDPrefix + "sched-iso":
			scheduleThread = &threads[i]
		}
	}
	if defaultThread == nil || scheduleThread == nil {
		t.Fatalf("staging v1→v2 应生成默认与独立定时话题: %+v", threads)
	}
	if defaultThread.Session.State != protocol.ThreadSessionBound || defaultThread.Session.ExternalID != "sess-direct" {
		t.Fatalf("默认话题会话绑定异常: %+v", defaultThread)
	}
	// staging 内 schedule RunDir 应被重定位回真实 HOME 而非临时目录
	if !strings.HasPrefix(scheduleThread.RunDir, root) {
		t.Fatalf("独立定时话题 RunDir 应重定位到真实 HOME: %s", scheduleThread.RunDir)
	}
	active := st.LoadTasks()
	if len(active) != 2 {
		t.Fatalf("v2 迁移应保留 2 条单聊任务（丢弃群聊任务）: %+v", active)
	}
	for _, tk := range active {
		if tk.ID == "task-group" {
			t.Fatalf("群聊任务应被丢弃")
		}
		if tk.ID == "task-normal" && tk.ThreadID != "bot1" {
			t.Fatalf("旧任务应补默认话题 ID: %+v", tk)
		}
	}
	// 原始 v1 文件应在备份中保留原貌（含 herdrSessionName）
	manifest, backupDir := readSingleManifest(t, root)
	if manifest.SchemaBefore != 1 {
		t.Fatalf("manifest.schema_before 应为 1: %+v", manifest)
	}
	backed, err := os.ReadFile(filepath.Join(backupDir, "state", "bots.json"))
	if err != nil || !strings.Contains(string(backed), "herdrSessionName") {
		t.Fatalf("备份应保留 v1 原始 bots.json: err=%v content=%s", err, backed)
	}
}

func TestOpenImportFailureDeletesImportingFilesAndLeavesLegacyUntouched(t *testing.T) {
	fixture := buildLegacyImportFixture(t)
	root := fixture.root
	// 中间行损坏使导入失败
	boardPath := filepath.Join(root, "projects", "prj-alpha", BoardEntriesFileName)
	origBoard, err := os.ReadFile(boardPath)
	if err != nil {
		t.Fatal(err)
	}
	corruptBoard := append([]byte("not-json-middle\n"), origBoard...)
	if err := os.WriteFile(boardPath, corruptBoard, 0o644); err != nil {
		t.Fatal(err)
	}
	botsBefore, _ := os.ReadFile(filepath.Join(root, "state", "bots.json"))
	if _, err := Open(root, OpenOptions{Mode: OpenModeServer}); err == nil {
		t.Fatalf("损坏看板中间行应拒绝导入")
	}
	if _, err := os.Stat(filepath.Join(root, "state", SQLiteDBFileName)); !os.IsNotExist(err) {
		t.Fatalf("导入失败不得生成正式库")
	}
	for _, suffix := range []string{"", "-wal", "-shm"} {
		if _, err := os.Stat(filepath.Join(root, "state", SQLiteDBFileName+importingDBSuffix+suffix)); !os.IsNotExist(err) {
			t.Fatalf("导入失败应清理 .importing%s", suffix)
		}
	}
	botsAfter, _ := os.ReadFile(filepath.Join(root, "state", "bots.json"))
	if string(botsAfter) != string(botsBefore) {
		t.Fatalf("导入失败旧文件必须纹丝不动")
	}
	afterBoard, _ := os.ReadFile(boardPath)
	if string(afterBoard) != string(corruptBoard) {
		t.Fatalf("导入失败不得改写旧 board.jsonl")
	}
}
