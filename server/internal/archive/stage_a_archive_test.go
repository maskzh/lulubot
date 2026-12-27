package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func readTarEntries(t *testing.T, data []byte) map[string][]byte {
	t.Helper()
	gzr, err := gzip.NewReader(bytes.NewReader(data))
	if err != nil {
		t.Fatalf("gzip 解析失败: %v", err)
	}
	defer gzr.Close()
	tr := tar.NewReader(gzr)
	entries := make(map[string][]byte)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatalf("读取 tar 条目失败: %v", err)
		}
		raw, err := io.ReadAll(tr)
		if err != nil {
			t.Fatalf("读取 tar 内容 %s 失败: %v", hdr.Name, err)
		}
		entries[hdr.Name] = raw
	}
	return entries
}

func buildLegacyBotArchive(t *testing.T, bot protocol.Bot, tasks []protocol.DispatchTask, surfaces []protocol.BotSurface, schedules []protocol.BotSchedule) []byte {
	t.Helper()
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	write := func(name string, v any) {
		t.Helper()
		data, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		hdr := &tar.Header{Name: name, Mode: 0o644, Size: int64(len(data)), ModTime: time.Now()}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	write(manifestEntryName, Manifest{
		FormatVersion: FormatVersion, BotID: bot.ID, BotName: bot.Name,
		Counts: ManifestCounts{Tasks: len(tasks), Surfaces: len(surfaces), Schedules: len(schedules)},
	})
	write(botEntryName, bot)
	write(memoriesEntryName, []memory.Record{})
	write(tasksEntryName, tasks)
	write(surfacesEntryName, surfaces)
	write(schedulesEntryName, schedules)
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestStageAArchiveExportIncludesArchivedHistory(t *testing.T) {
	srcRoot := t.TempDir()
	src, err := store.Open(srcRoot)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	if err := src.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	ws := filepath.Join(srcRoot, "bots", "bot-lumi")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	bot := protocol.Bot{
		ID: "bot-lumi", Name: "Lumi", AgentID: "pi", WorkspacePath: ws, MemoryNamespace: "bot-lumi",
		CreatedAt: protocol.NewTimestamp(base), EnabledMCPs: []string{}, EnabledSkills: []string{}, IMChannels: []protocol.IMChannelConfig{},
	}
	if err := src.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := src.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: ws, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	oldTaskID := "task-001"
	if err := src.UpsertSurface(protocol.BotSurface{
		ID: "sf-old", BotID: bot.ID, ThreadID: bot.ID, TaskID: &oldTaskID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 205; i++ {
		ts := protocol.NewTimestamp(base.Add(time.Duration(i) * time.Minute))
		task := protocol.DispatchTask{
			ID: "task-" + fmt.Sprintf("%03d", i), BotID: bot.ID, BotName: bot.Name,
			Prompt: "任务", ThreadID: bot.ID, CreatedAt: ts, Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if i == 1 {
			task.Reply = &protocol.TaskReply{Text: "旧回复", CreatedAt: ts, SurfaceIDs: []string{"sf-old"}}
		}
		if err := src.UpsertTask(task); err != nil {
			t.Fatalf("写入任务 %d 失败: %v", i, err)
		}
	}
	archivedTasks, archivedSurfaces, err := src.LoadArchivedTasksForThread(bot.ID)
	if err != nil || len(archivedTasks) != 5 || len(archivedSurfaces) != 1 {
		t.Fatalf("源库归档历史不符: tasks=%d surfaces=%+v err=%v", len(archivedTasks), archivedSurfaces, err)
	}

	var buf bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{
		Store: src, GeneratedContentStore: src.GeneratedContentStore(),
	}, bot.ID, &buf, ExportOptions{IncludeGeneratedContents: false})
	if err != nil {
		t.Fatalf("Export 失败: %v", err)
	}
	if manifest.Counts.Tasks != 205 || manifest.Counts.Surfaces != 1 {
		t.Fatalf("归档包计数应包含归档历史: %+v", manifest.Counts)
	}
	entries := readTarEntries(t, buf.Bytes())
	var packTasks []protocol.DispatchTask
	if err := json.Unmarshal(entries[tasksEntryName], &packTasks); err != nil {
		t.Fatalf("解析归档 tasks.json 失败: %v", err)
	}
	if len(packTasks) != 205 {
		t.Fatalf("归档 tasks.json 应包含活跃+归档任务: %d", len(packTasks))
	}
	foundOld := false
	for _, tk := range packTasks {
		if tk.ID == "task-001" {
			foundOld = true
		}
	}
	if !foundOld {
		t.Fatal("归档 tasks.json 缺少默认话题归档任务 task-001")
	}
	var packSurfaces []protocol.BotSurface
	if err := json.Unmarshal(entries[surfacesEntryName], &packSurfaces); err != nil {
		t.Fatalf("解析归档 surfaces.json 失败: %v", err)
	}
	if len(packSurfaces) != 1 || packSurfaces[0].ID != "sf-old" {
		t.Fatalf("归档 surfaces.json 应包含归档卡片: %+v", packSurfaces)
	}

	dstRoot := t.TempDir()
	dst, err := store.Open(dstRoot)
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	mem := &fakeMemoryBackend{}
	res, err := Import(context.Background(), Dependencies{
		Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: mem,
	}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err != nil {
		t.Fatalf("导入 SQLStore 失败: %v", err)
	}
	if res.Counts.Tasks != 205 || res.Counts.Surfaces != 1 {
		t.Fatalf("导入计数不符: %+v", res.Counts)
	}
	active, _, err := dst.LoadTasksWithSeq()
	if err != nil || len(active) != 200 {
		t.Fatalf("导入后活跃任务应为 200: len=%d err=%v", len(active), err)
	}
	importedArch, importedArchSurfaces, err := dst.LoadArchivedTasksForThread(bot.ID)
	if err != nil || len(importedArch) != 5 {
		t.Fatalf("导入后应保留 5 条归档任务: tasks=%d err=%v", len(importedArch), err)
	}
	if len(importedArchSurfaces) != 1 || importedArchSurfaces[0].ID != "sf-old" || importedArchSurfaces[0].TaskID == nil || *importedArchSurfaces[0].TaskID != "task-001" {
		t.Fatalf("导入后归档历史应绑定关联卡片 sf-old: %+v", importedArchSurfaces)
	}
	if activeSurfaces := dst.LoadSurfaces(); len(activeSurfaces) != 0 {
		t.Fatalf("归档任务关联卡片不应残留活跃卡片: %+v", activeSurfaces)
	}
}

func TestStageAOldPackageOverwritePreservesTopicsAndReverseExport(t *testing.T) {
	root := t.TempDir()
	st, err := store.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 21, 9, 0, 0, 0, time.UTC)
	ws := filepath.Join(root, "bots", "bot-old")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: "bot-old", Name: "OldName", AgentID: "pi", WorkspacePath: ws, MemoryNamespace: "bot-old",
		CreatedAt: protocol.NewTimestamp(base), EnabledMCPs: []string{}, EnabledSkills: []string{}, IMChannels: []protocol.IMChannelConfig{},
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	extraThread := protocol.Thread{
		ID: "thread-extra", BotID: bot.ID, Title: "保留话题", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen,
		RunDir: filepath.Join(root, "threads", "thread-extra"), LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: ws, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertThread(extraThread); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID: "t-old", BotID: bot.ID, BotName: bot.Name, Prompt: "旧任务", ThreadID: bot.ID,
		CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertSurface(protocol.BotSurface{
		ID: "sf-old", BotID: bot.ID, ThreadID: bot.ID, Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	oldSchedFire := protocol.NewTimestamp(base.Add(time.Hour))
	if err := st.UpsertSchedule(protocol.BotSchedule{
		ID: "sc-old", BotID: bot.ID, Name: "旧定时", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &oldSchedFire},
		Prompt: "旧", SessionMode: protocol.ScheduleSessionMain, Enabled: true, CreatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.SaveReadCursors(map[string]time.Time{bot.ID: base, extraThread.ID: base}); err != nil {
		t.Fatal(err)
	}

	archiveBot := bot
	archiveBot.Name = "NewName"
	archiveBot.WorkspacePath = WorkspacePathPlaceholder
	archiveBot.MemoryNamespace = ""
	archiveBytes := buildLegacyBotArchive(t, archiveBot,
		[]protocol.DispatchTask{{
			ID: "t-new", BotID: bot.ID, BotName: "NewName", Prompt: "新任务", ThreadID: bot.ID,
			CreatedAt: protocol.NewTimestamp(base.Add(2 * time.Hour)), Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}},
		[]protocol.BotSurface{{
			ID: "sf-new", BotID: bot.ID, ThreadID: bot.ID, Mode: protocol.SurfaceModeInteractive,
			Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
		}},
		[]protocol.BotSchedule{{
			ID: "sc-new", BotID: bot.ID, Name: "新定时", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &oldSchedFire},
			Prompt: "新", SessionMode: protocol.ScheduleSessionMain, Enabled: true, CreatedAt: protocol.NewTimestamp(base),
		}},
	)
	res, err := Import(context.Background(), Dependencies{
		Store: st, GeneratedContentStore: st.GeneratedContentStore(), Memory: &fakeMemoryBackend{},
	}, bytes.NewReader(archiveBytes), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if err != nil {
		t.Fatalf("旧格式 Bot 包覆盖导入失败: %v", err)
	}
	if res.Counts.Tasks != 1 || res.Counts.Surfaces != 1 || res.Counts.Schedules != 1 {
		t.Fatalf("覆盖导入计数不符: %+v", res.Counts)
	}

	// 原话题与 Bot 行必须保留；原任务/卡片/定时任务/游标被替换清理
	var extraFound, botFound bool
	for _, th := range st.LoadThreads() {
		if th.ID == extraThread.ID && th.Title == extraThread.Title && th.IsOpen() {
			extraFound = true
		}
	}
	for _, b := range st.LoadBots() {
		if b.ID == bot.ID {
			botFound = b.Name == "NewName"
		}
	}
	if !extraFound {
		t.Fatalf("覆盖导入不得删除原有非默认话题: %+v", st.LoadThreads())
	}
	if !botFound {
		t.Fatalf("覆盖导入应保留 Bot 行并更新配置: %+v", st.LoadBots())
	}
	tasks := st.LoadTasks()
	if len(tasks) != 1 || tasks[0].ID != "t-new" {
		t.Fatalf("覆盖导入应替换旧任务: %+v", tasks)
	}
	surfaces := st.LoadSurfaces()
	if len(surfaces) != 1 || surfaces[0].ID != "sf-new" || surfaces[0].ThreadID != bot.ID {
		t.Fatalf("覆盖导入应替换旧卡片: %+v", surfaces)
	}
	schedules := st.LoadSchedules()
	if len(schedules) != 1 || schedules[0].ID != "sc-new" {
		t.Fatalf("覆盖导入应替换旧定时任务: %+v", schedules)
	}
	if cursors, exists := st.LoadReadCursors(); !exists || len(cursors) != 0 {
		t.Fatalf("覆盖导入应清理该 Bot 话题已读游标: exists=%v cursors=%+v", exists, cursors)
	}

	// 反导校验：重新导出后包内应只有新数据且保持旧版布局
	var out bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{
		Store: st, GeneratedContentStore: st.GeneratedContentStore(),
	}, bot.ID, &out, ExportOptions{IncludeGeneratedContents: false})
	if err != nil {
		t.Fatalf("覆盖导入后反导失败: %v", err)
	}
	if manifest.Counts.Tasks != 1 || manifest.Counts.Surfaces != 1 || manifest.Counts.Schedules != 1 {
		t.Fatalf("反导计数不符: %+v", manifest.Counts)
	}
	entries := readTarEntries(t, out.Bytes())
	var reTasks []protocol.DispatchTask
	if err := json.Unmarshal(entries[tasksEntryName], &reTasks); err != nil || len(reTasks) != 1 || reTasks[0].ID != "t-new" {
		t.Fatalf("反导 tasks.json 不符: %+v err=%v", reTasks, err)
	}
	var reSurfaces []protocol.BotSurface
	if err := json.Unmarshal(entries[surfacesEntryName], &reSurfaces); err != nil || len(reSurfaces) != 1 || reSurfaces[0].ID != "sf-new" {
		t.Fatalf("反导 surfaces.json 不符: %+v err=%v", reSurfaces, err)
	}
	var reSchedules []protocol.BotSchedule
	if err := json.Unmarshal(entries[schedulesEntryName], &reSchedules); err != nil || len(reSchedules) != 1 || reSchedules[0].ID != "sc-new" {
		t.Fatalf("反导 schedules.json 不符: %+v err=%v", reSchedules, err)
	}
}

func TestStageAArchiveSameMillisecondRoundtripAndCloneRemap(t *testing.T) {
	srcRoot := t.TempDir()
	src, err := store.Open(srcRoot)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	if err := src.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	ws := filepath.Join(srcRoot, "bots", "bot-lumi")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 22, 10, 0, 0, 0, time.UTC)
	bot := protocol.Bot{
		ID: "bot-lumi", Name: "Lumi", AgentID: "pi", WorkspacePath: ws, MemoryNamespace: "bot-lumi",
		CreatedAt: protocol.NewTimestamp(base), EnabledMCPs: []string{}, EnabledSkills: []string{}, IMChannels: []protocol.IMChannelConfig{},
	}
	if err := src.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := src.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: ws, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	oldTaskID := "task-001"
	if err := src.UpsertSurface(protocol.BotSurface{
		ID: "sf-001", BotID: bot.ID, ThreadID: bot.ID, TaskID: &oldTaskID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	ts := protocol.NewTimestamp(base)
	for i := 1; i <= 205; i++ {
		task := protocol.DispatchTask{
			ID: fmt.Sprintf("task-%03d", i), BotID: bot.ID, BotName: bot.Name,
			Prompt: fmt.Sprintf("任务-%03d", i), ThreadID: bot.ID, CreatedAt: ts, Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if i == 1 {
			task.Reply = &protocol.TaskReply{Text: "旧回复", CreatedAt: ts, SurfaceIDs: []string{"sf-001"}}
		}
		if i == 205 {
			task.Reply = &protocol.TaskReply{Text: "新回复", CreatedAt: ts, SurfaceIDs: []string{"sf-205"}}
		}
		if err := src.UpsertTask(task); err != nil {
			t.Fatalf("写入同毫秒任务 %d 失败: %v", i, err)
		}
	}
	newTaskID := "task-205"
	if err := src.UpsertSurface(protocol.BotSurface{
		ID: "sf-205", BotID: bot.ID, ThreadID: bot.ID, TaskID: &newTaskID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: ts, UpdatedAt: ts,
	}); err != nil {
		t.Fatal(err)
	}
	srcRecords, _, err := src.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	if len(srcRecords) != 200 || srcRecords[0].Task.ID != "task-205" || srcRecords[199].Task.ID != "task-006" {
		t.Fatalf("同毫秒源活跃顺序不符: len=%d first=%s last=%s", len(srcRecords), srcRecords[0].Task.ID, srcRecords[199].Task.ID)
	}

	var buf bytes.Buffer
	if _, err := Export(context.Background(), Dependencies{
		Store: src, GeneratedContentStore: src.GeneratedContentStore(),
	}, bot.ID, &buf, ExportOptions{}); err != nil {
		t.Fatal(err)
	}
	entries := readTarEntries(t, buf.Bytes())
	var packTasks []protocol.DispatchTask
	if err := json.Unmarshal(entries[tasksEntryName], &packTasks); err != nil {
		t.Fatal(err)
	}
	if len(packTasks) != 205 || packTasks[0].ID != "task-205" || packTasks[204].ID != "task-001" {
		t.Fatalf("导出应按 (created_ms DESC, seq DESC) 排列: first=%s last=%s len=%d", packTasks[0].ID, packTasks[len(packTasks)-1].ID, len(packTasks))
	}

	dstRoot := t.TempDir()
	dst, err := store.Open(dstRoot)
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	if _, err := Import(context.Background(), Dependencies{
		Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{},
	}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}}); err != nil {
		t.Fatal(err)
	}
	restoredRecords, _, err := dst.LoadTasksWithSeq()
	if err != nil || len(restoredRecords) != 200 {
		t.Fatalf("恢复活跃任务数量不符: len=%d err=%v", len(restoredRecords), err)
	}
	if restoredRecords[0].Task.ID != "task-205" || restoredRecords[199].Task.ID != "task-006" {
		t.Fatalf("同毫秒恢复活跃顺序被反转: first=%s last=%s", restoredRecords[0].Task.ID, restoredRecords[199].Task.ID)
	}
	archivedRecords, archivedSurfaces, err := dst.LoadArchivedTaskRecordsForThread(bot.ID)
	if err != nil || len(archivedRecords) != 5 || len(archivedSurfaces) != 1 {
		t.Fatalf("恢复归档历史不符: tasks=%d surfaces=%d err=%v", len(archivedRecords), len(archivedSurfaces), err)
	}
	if archivedRecords[0].Task.ID != "task-001" || archivedRecords[4].Task.ID != "task-005" {
		t.Fatalf("同毫秒恢复归档顺序不符: first=%s last=%s", archivedRecords[0].Task.ID, archivedRecords[4].Task.ID)
	}
	if archivedSurfaces[0].ID != "sf-001" || archivedSurfaces[0].TaskID == nil || *archivedSurfaces[0].TaskID != "task-001" {
		t.Fatalf("归档卡片未绑定 archived_task_id: %+v", archivedSurfaces)
	}
	activeSurfaces := dst.LoadSurfaces()
	if len(activeSurfaces) != 1 || activeSurfaces[0].ID != "sf-205" {
		t.Fatalf("活跃卡片不应包含归档卡片: %+v", activeSurfaces)
	}
	beforeTask006 := "task-006"
	history := dst.LoadTaskHistory(bot.ID, &beforeTask006, 5)
	if len(history.Tasks) != 5 || len(history.Surfaces) != 1 || history.Surfaces[0].ID != "sf-001" {
		t.Fatalf("历史页应能看到归档卡片: tasks=%d surfaces=%+v", len(history.Tasks), history.Surfaces)
	}

	cloneRes, err := Import(context.Background(), Dependencies{
		Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{},
	}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeClone})
	if err != nil {
		t.Fatal(err)
	}
	cloneID := cloneRes.Bot.ID
	cloneActive, _, err := dst.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	var cloneTasks []protocol.DispatchTask
	for _, rec := range cloneActive {
		if rec.Task.BotID == cloneID {
			cloneTasks = append(cloneTasks, rec.Task)
		}
	}
	if len(cloneTasks) != 200 || cloneTasks[0].Prompt != "任务-205" || cloneTasks[199].Prompt != "任务-006" {
		t.Fatalf("克隆活跃任务顺序不符: len=%d first=%q last=%q", len(cloneTasks), cloneTasks[0].Prompt, cloneTasks[199].Prompt)
	}
	cloneArch, cloneArchSurfaces, err := dst.LoadArchivedTasksForThread(cloneID)
	if err != nil || len(cloneArch) != 5 || len(cloneArchSurfaces) != 1 {
		t.Fatalf("克隆归档历史不符: tasks=%d surfaces=%d err=%v", len(cloneArch), len(cloneArchSurfaces), err)
	}
	if cloneArch[0].Prompt != "任务-001" || cloneArch[0].Reply == nil || len(cloneArch[0].Reply.SurfaceIDs) != 1 {
		t.Fatalf("克隆归档任务回复卡片 ID 未重映射: %+v", cloneArch[0])
	}
	if cloneArch[0].Reply.SurfaceIDs[0] == "sf-001" || cloneArch[0].Reply.SurfaceIDs[0] != cloneArchSurfaces[0].ID {
		t.Fatalf("克隆卡片 ID 应重映射到新 ID: reply=%v archived=%s", cloneArch[0].Reply.SurfaceIDs, cloneArchSurfaces[0].ID)
	}
	cloneActiveSurfaces := dst.LoadSurfaces()
	var cloneSF205 string
	for _, sf := range cloneActiveSurfaces {
		if sf.BotID == cloneID {
			if sf.ID == "sf-205" {
				t.Fatalf("克隆卡片 ID 未重映射")
			}
			cloneSF205 = sf.ID
		}
	}
	if cloneTasks[0].Reply == nil || len(cloneTasks[0].Reply.SurfaceIDs) != 1 || cloneSF205 == "" || cloneTasks[0].Reply.SurfaceIDs[0] != cloneSF205 {
		t.Fatalf("克隆活跃任务回复卡片 ID 未重映射: reply=%+v activeSurface=%s", cloneTasks[0].Reply, cloneSF205)
	}
}

func TestStageAArchiveOverwriteBadPackagePreservesOldState(t *testing.T) {
	root := t.TempDir()
	st, err := store.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 23, 9, 0, 0, 0, time.UTC)
	ws := filepath.Join(root, "bots", "bot-old")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("old-workspace"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, ".mcp.json"), []byte(`{"keep":true}`), 0o644); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: "bot-old", Name: "OldName", AgentID: "pi", WorkspacePath: ws, MemoryNamespace: "bot-old",
		CreatedAt: protocol.NewTimestamp(base), EnabledMCPs: []string{}, EnabledSkills: []string{}, IMChannels: []protocol.IMChannelConfig{},
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: ws, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	oldTaskID := "task-001"
	if err := st.UpsertSurface(protocol.BotSurface{
		ID: "sf-old", BotID: bot.ID, ThreadID: bot.ID, TaskID: &oldTaskID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 205; i++ {
		ts := protocol.NewTimestamp(base.Add(time.Duration(i) * time.Minute))
		task := protocol.DispatchTask{
			ID: fmt.Sprintf("task-%03d", i), BotID: bot.ID, BotName: bot.Name, Prompt: "旧任务",
			ThreadID: bot.ID, CreatedAt: ts, Status: protocol.TaskStatusCompleted,
			FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
		}
		if i == 1 {
			task.Reply = &protocol.TaskReply{Text: "旧回复", CreatedAt: ts, SurfaceIDs: []string{"sf-old"}}
		}
		if err := st.UpsertTask(task); err != nil {
			t.Fatal(err)
		}
	}
	if err := st.UpsertSchedule(protocol.BotSchedule{
		ID: "sc-old", BotID: bot.ID, Name: "旧定时", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")},
		Prompt: "旧", SessionMode: protocol.ScheduleSessionIsolated, Enabled: true, CreatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}

	buildBad := func(tasksJSON []byte) []byte {
		var buf bytes.Buffer
		gzw := gzip.NewWriter(&buf)
		tw := tar.NewWriter(gzw)
		writeRaw := func(name string, data []byte) {
			hdr := &tar.Header{Name: name, Mode: 0o644, Size: int64(len(data)), ModTime: time.Now()}
			if err := tw.WriteHeader(hdr); err != nil {
				t.Fatal(err)
			}
			if _, err := tw.Write(data); err != nil {
				t.Fatal(err)
			}
		}
		manifestBytes, _ := json.Marshal(Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName"})
		botBytes, _ := json.Marshal(bot)
		writeRaw(manifestEntryName, manifestBytes)
		writeRaw(botEntryName, botBytes)
		writeRaw(memoriesEntryName, []byte("[]"))
		writeRaw(tasksEntryName, tasksJSON)
		writeRaw(surfacesEntryName, []byte("[]"))
		writeRaw(schedulesEntryName, []byte("[]"))
		if err := tw.Close(); err != nil {
			t.Fatal(err)
		}
		if err := gzw.Close(); err != nil {
			t.Fatal(err)
		}
		return buf.Bytes()
	}
	assertOldIntact := func() {
		t.Helper()
		active, _, err := st.LoadTasksWithSeq()
		if err != nil || len(active) != 200 || active[0].Task.ID != "task-205" || active[199].Task.ID != "task-006" {
			t.Fatalf("旧活跃任务受损: len=%d err=%v", len(active), err)
		}
		archived, archSurfaces, err := st.LoadArchivedTasksForThread(bot.ID)
		if err != nil || len(archived) != 5 || len(archSurfaces) != 1 || archSurfaces[0].ID != "sf-old" {
			t.Fatalf("旧默认归档受损: tasks=%d surfaces=%+v err=%v", len(archived), archSurfaces, err)
		}
		schedules := st.LoadSchedules()
		if len(schedules) != 1 || schedules[0].ID != "sc-old" {
			t.Fatalf("旧定时任务受损: %+v", schedules)
		}
		if data, err := os.ReadFile(filepath.Join(ws, "old.txt")); err != nil || string(data) != "old-workspace" {
			t.Fatalf("旧工作区文件受损: err=%v data=%q", err, string(data))
		}
		if data, err := os.ReadFile(filepath.Join(ws, ".mcp.json")); err != nil || string(data) != `{"keep":true}` {
			t.Fatalf("旧工作区托管文件受损: err=%v data=%q", err, string(data))
		}
		if bots := st.LoadBots(); len(bots) != 1 || bots[0].Name != "OldName" {
			t.Fatalf("旧 Bot 配置受损: %+v", bots)
		}
	}
	for _, tasksJSON := range [][]byte{[]byte(`[{"id":"bad"`), []byte(`[{"id":""}]`), []byte(`[{"id":"new","createdAt":"not-a-time"}]`)} {
		_, err := Import(context.Background(), Dependencies{
			Store: st, GeneratedContentStore: st.GeneratedContentStore(), Memory: &fakeMemoryBackend{},
		}, bytes.NewReader(buildBad(tasksJSON)), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
		if !errors.Is(err, ErrInvalidArchive) {
			t.Fatalf("坏包应返回 ErrInvalidArchive，实际：%v", err)
		}
		assertOldIntact()
	}
}
