package store

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store/legacyjson"
)

func TestExportLegacyJSONLayoutAndPrecision(t *testing.T) {
	root := t.TempDir()
	st, err := Open(root, OpenOptions{Mode: OpenModeServer})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	base := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	msTime := base.Add(123 * time.Millisecond)
	if err := st.UpsertBot(protocol.Bot{
		ID: "b1", Name: "Lumi", AgentID: "codex", WorkspacePath: filepath.Join(root, "bots", "b1"),
		MemoryNamespace: "bot-lumi", CreatedAt: protocol.NewTimestamp(base), IsLead: true,
	}); err != nil {
		t.Fatal(err)
	}
	for _, th := range []protocol.Thread{
		{ID: "b1", BotID: "b1", Title: "Lumi", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
			RunDir: filepath.Join(root, "bots", "b1"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base)},
		{ID: "th-arch", BotID: "b1", Title: "归档", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen,
			RunDir: filepath.Join(root, "threads", "th-arch"), LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base)},
	} {
		if err := st.UpsertThread(th); err != nil {
			t.Fatal(err)
		}
	}
	// 毫秒精度活跃任务
	msTask := protocol.DispatchTask{
		ID: "task-ms", BotID: "b1", BotName: "Lumi", ThreadID: "b1", Prompt: "ms-task",
		Status: protocol.TaskStatusCompleted, CreatedAt: protocol.NewTimestamp(msTime),
		CompletedAt: func() *protocol.Timestamp { v := protocol.NewTimestamp(msTime.Add(time.Second)); return &v }(),
	}
	if err := st.UpsertTask(msTask); err != nil {
		t.Fatal(err)
	}
	// 活跃卡片
	activeSF := protocol.BotSurface{
		ID: "sf-active", BotID: "b1", ThreadID: "b1", Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}
	if err := st.UpsertSurface(activeSF); err != nil {
		t.Fatal(err)
	}
	// 归档卡片（关联最早任务）
	archSF := protocol.BotSurface{
		ID: "sf-arch", BotID: "b1", ThreadID: "th-arch", Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusResolved, CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}
	if err := st.UpsertSurface(archSF); err != nil {
		t.Fatal(err)
	}
	// 定时任务 / 项目 / 已读游标
	if err := st.UpsertSchedule(protocol.BotSchedule{
		ID: "sc-1", BotID: "b1", ThreadID: "b1", Name: "每日", Prompt: "p",
		Kind: testScheduleKind(protocol.NewTimestamp(base)), SessionMode: protocol.ScheduleSessionMain,
		Enabled: true, CreatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(protocol.Project{
		ID: "prj-export", Name: "Export", LeadBotID: "b1", MemberBotIDs: []string{"b1"},
		Status: protocol.ProjectStatusActive, CreatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveReadCursors(map[string]time.Time{"b1": time.Unix(1766707200, 500000000).UTC()}); err != nil {
		t.Fatal(err)
	}
	// 205 条同毫秒任务触发归档（前 5 条归档，task-000 关联 sf-arch）
	var archived []string
	_, err = st.CommitTasks(func(tx TaskTx) error {
		for i := 0; i < 205; i++ {
			task := protocol.DispatchTask{
				ID: fmt.Sprintf("bulk-%03d", i), BotID: "b1", BotName: "Lumi", ThreadID: "th-arch",
				Prompt: fmt.Sprintf("bulk-%03d", i), Status: protocol.TaskStatusCompleted,
				CreatedAt: protocol.NewTimestamp(base),
			}
			if i == 0 {
				task.Reply = &protocol.TaskReply{Text: "archived-reply", CreatedAt: protocol.NewTimestamp(base), SurfaceIDs: []string{"sf-arch"}}
				archived = append(archived, task.ID)
			}
			if _, err := tx.PutTask(task); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("批量归档提交失败: %v", err)
	}
	// 看板事件
	for i := 1; i <= 3; i++ {
		if _, _, err := st.AppendBoardEntry("prj-export", BoardEntry{
			Kind: BoardEntryKindNote, TaskID: "task-ms", FromName: "Lumi",
			Text: fmt.Sprintf("board-%d", i), DedupKey: fmt.Sprintf("n:%d", i),
		}); err != nil {
			t.Fatal(err)
		}
	}
	if err := st.MarkBoardRead("prj-export", "th-arch", 2); err != nil {
		t.Fatal(err)
	}
	// 取数据库原始看板行与状态作为比对预期
	var dbBoardLines []string
	rows, err := st.readDB.Query(`SELECT line FROM board_events WHERE board_key='prj-export' ORDER BY seq ASC`)
	if err != nil {
		t.Fatal(err)
	}
	for rows.Next() {
		var line string
		if err := rows.Scan(&line); err != nil {
			t.Fatal(err)
		}
		dbBoardLines = append(dbBoardLines, line)
	}
	rows.Close()
	dbBoardState, err := st.LoadBoardState("prj-export")
	if err != nil {
		t.Fatal(err)
	}

	// 线协议毫秒精度断言（导出前）
	foundMS, _ := st.FindTaskByID("b1", "task-ms")
	wireJSON, _ := json.Marshal(foundMS.CreatedAt)
	if string(wireJSON) != `"2026-12-27T10:00:00.123Z"` {
		t.Fatalf("SQL 线协议应保留毫秒精度: %s", wireJSON)
	}

	toDir := filepath.Join(t.TempDir(), "exported", "home")
	if err := st.ExportLegacyJSON(toDir); err != nil {
		t.Fatalf("ExportLegacyJSON 失败: %v", err)
	}

	// schema.json v2
	schemaRaw, err := os.ReadFile(filepath.Join(toDir, "state", "schema.json"))
	if err != nil {
		t.Fatal(err)
	}
	var schema map[string]any
	if err := json.Unmarshal(schemaRaw, &schema); err != nil || schema["version"] != float64(2) {
		t.Fatalf("导出 schema.json 应为 v2: %s err=%v", schemaRaw, err)
	}
	// tasks.json 磁盘整秒截断精度独立断言
	tasksRaw, err := os.ReadFile(filepath.Join(toDir, "state", "tasks.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(tasksRaw), `"createdAt":"2026-12-27T10:00:00Z"`) {
		t.Fatalf("导出 tasks.json 应按整秒截断: %s", tasksRaw)
	}
	if strings.Contains(string(tasksRaw), ".123Z") {
		t.Fatalf("导出 tasks.json 不应保留毫秒: %s", tasksRaw)
	}
	// read-cursors.json 数值浮点
	rcRaw, err := os.ReadFile(filepath.Join(toDir, "state", "read-cursors.json"))
	if err != nil {
		t.Fatal(err)
	}
	var rcMap map[string]float64
	if err := json.Unmarshal(rcRaw, &rcMap); err != nil || rcMap["b1"] != 1766707200.5 {
		t.Fatalf("导出 read-cursors 格式异常: %s err=%v", rcRaw, err)
	}
	// history.jsonl 相对路径与内容
	histRaw, err := os.ReadFile(filepath.Join(toDir, "threads", "th-arch", HistoryFileName))
	if err != nil {
		t.Fatalf("应在 threads/th-arch/history.jsonl 导出归档: %v", err)
	}
	histLines := strings.Split(strings.TrimSuffix(string(histRaw), "\n"), "\n")
	if len(histLines) != 5 {
		t.Fatalf("历史归档应 5 条: got %d", len(histLines))
	}
	var firstRec protocol.TaskHistoryRecord
	if err := json.Unmarshal([]byte(histLines[0]), &firstRec); err != nil {
		t.Fatalf("解析导出历史行失败: %v", err)
	}
	if firstRec.Task.ID != "bulk-000" || len(firstRec.Surfaces) != 1 || firstRec.Surfaces[0].ID != "sf-arch" {
		t.Fatalf("导出历史首条与关联卡片异常: %+v", firstRec)
	}
	// board.jsonl / board-state.json
	boardRaw, err := os.ReadFile(filepath.Join(toDir, "projects", "prj-export", BoardEntriesFileName))
	if err != nil {
		t.Fatal(err)
	}
	wantBoard := ""
	for _, line := range dbBoardLines {
		wantBoard += line + "\n"
	}
	if string(boardRaw) != wantBoard {
		t.Fatalf("导出 board.jsonl 与原始行不一致:\n got=%s\nwant=%s", boardRaw, wantBoard)
	}
	if _, err := os.Stat(filepath.Join(toDir, "projects", "prj-export", BoardStateFileName)); err != nil {
		t.Fatalf("应导出 board-state.json: %v", err)
	}

	// 旧 JSON 实现可直接读取导出的旧布局
	legacy := legacyjson.NewFileStore(toDir)
	if bots := legacy.LoadBots(); len(bots) != 1 || bots[0].ID != "b1" || bots[0].WorkspacePath != filepath.Join(root, "bots", "b1") {
		t.Fatalf("legacy LoadBots 异常: %+v", bots)
	}
	if projects, err := legacy.LoadProjects(); err != nil || len(projects) != 1 || projects[0].ID != "prj-export" {
		t.Fatalf("legacy LoadProjects 异常: %+v err=%v", projects, err)
	}
	if threads := legacy.LoadThreads(); len(threads) != 2 {
		t.Fatalf("legacy LoadThreads 异常: %+v", threads)
	}
	tasks := legacy.LoadTasks()
	if len(tasks) != 201 || tasks[0].ID != "task-ms" {
		t.Fatalf("legacy LoadTasks 异常: len=%d first=%s", len(tasks), tasks[0].ID)
	}
	for _, tk := range tasks {
		if tk.ID == "bulk-000" {
			t.Fatalf("已归档任务不应出现在活跃 tasks.json: %+v", tk)
		}
	}
	if surfaces := legacy.LoadSurfaces(); len(surfaces) != 1 || surfaces[0].ID != "sf-active" {
		t.Fatalf("legacy LoadSurfaces 异常: %+v", surfaces)
	}
	if schedules := legacy.LoadSchedules(); len(schedules) != 1 || schedules[0].ID != "sc-1" {
		t.Fatalf("legacy LoadSchedules 异常: %+v", schedules)
	}
	if cursors, ok := legacy.LoadReadCursors(); !ok || !cursors["b1"].Equal(time.Unix(1766707200, 500000000).UTC()) {
		t.Fatalf("legacy LoadReadCursors 异常: %+v ok=%v", cursors, ok)
	}
	entries, err := legacy.LoadBoardEntries("prj-export")
	if err != nil || len(entries) != 3 {
		t.Fatalf("legacy LoadBoardEntries 异常: %+v err=%v", entries, err)
	}
	legacyState, err := legacy.LoadBoardState("prj-export")
	if err != nil {
		t.Fatal(err)
	}
	if legacyState.LastSeq != dbBoardState.LastSeq || legacyState.LastSeq != 3 {
		t.Fatalf("导出 board-state lastSeq 语义不一致: legacy=%d sql=%d", legacyState.LastSeq, dbBoardState.LastSeq)
	}
}
