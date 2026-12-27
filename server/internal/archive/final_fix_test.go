package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func buildRawTestArchive(t *testing.T, manifest Manifest, bot protocol.Bot, files map[string][]byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	write := func(name string, data []byte) {
		t.Helper()
		hdr := &tar.Header{Name: name, Mode: 0o644, Size: int64(len(data)), ModTime: time.Now()}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	manifestBytes, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	botBytes, err := json.Marshal(bot)
	if err != nil {
		t.Fatal(err)
	}
	write(manifestEntryName, manifestBytes)
	write(botEntryName, botBytes)
	for name, data := range files {
		write(name, data)
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func archiveTestBot(id, name string) protocol.Bot {
	return protocol.Bot{
		ID: id, Name: name, AgentID: "pi", WorkspacePath: WorkspacePathPlaceholder,
		MemoryNamespace: "bot-" + id, CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)),
	}
}

func seedTestBotAndThread(t *testing.T, st *store.SQLStore, root, botID, name string) (protocol.Bot, string, time.Time) {
	t.Helper()
	base := time.Date(2026, 12, 24, 9, 0, 0, 0, time.UTC)
	ws := filepath.Join(root, "bots", botID)
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: botID, Name: name, AgentID: "pi", WorkspacePath: ws, MemoryNamespace: "bot-" + botID,
		CreatedAt: protocol.NewTimestamp(base),
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: botID, BotID: botID, Title: name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: ws, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: "pi",
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	return bot, ws, base
}

func TestImportOverwriteManifestMismatchPreservesOldState(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-WORKSPACE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{
		ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID,
		CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertSurface(protocol.BotSurface{
		ID: "old-surface", BotID: bot.ID, ThreadID: bot.ID, Mode: protocol.SurfaceModeInteractive,
		Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertSchedule(protocol.BotSchedule{
		ID: "old-schedule", BotID: bot.ID, Name: "old", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")},
		Prompt: "old", Enabled: true, CreatedAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}

	archiveBot := bot
	archiveBot.WorkspacePath = WorkspacePathPlaceholder
	manifestBase := Manifest{
		FormatVersion: FormatVersion, BotID: bot.ID, BotName: bot.Name,
		Counts: ManifestCounts{Tasks: 1, WorkspaceFiles: 1},
	}
	memories := []byte("[]")
	surfaces := []byte("[]")
	schedules := []byte("[]")
	validTask := []byte(`[{"id":"new-task","botId":"bot-old","botName":"OldName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`)
	cases := []struct {
		name  string
		files map[string][]byte
	}{
		{"missing_required_tasks_and_workspace", map[string][]byte{
			memoriesEntryName: memories, surfacesEntryName: surfaces, schedulesEntryName: schedules,
		}},
		{"tasks_count_mismatch", map[string][]byte{
			memoriesEntryName: memories, surfacesEntryName: surfaces, schedulesEntryName: schedules, tasksEntryName: []byte("[]"),
		}},
		{"workspace_count_mismatch", map[string][]byte{
			memoriesEntryName: memories, surfacesEntryName: surfaces, schedulesEntryName: schedules, tasksEntryName: validTask,
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			data := buildRawTestArchive(t, manifestBase, archiveBot, tc.files)
			_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
				bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
			if !errors.Is(err, ErrInvalidArchive) {
				t.Fatalf("坏清单包应返回 ErrInvalidArchive，实际：%v", err)
			}
			tasks := dst.LoadTasks()
			if len(tasks) != 1 || tasks[0].ID != "old-task" {
				t.Fatalf("旧任务应完好: %+v", tasks)
			}
			for _, tk := range tasks {
				if tk.ID == "new-task" {
					t.Fatal("坏包新任务不应落库")
				}
			}
			surfs := dst.LoadSurfaces()
			if len(surfs) != 1 || surfs[0].ID != "old-surface" {
				t.Fatalf("旧卡片应完好: %+v", surfs)
			}
			scheds := dst.LoadSchedules()
			if len(scheds) != 1 || scheds[0].ID != "old-schedule" {
				t.Fatalf("旧定时任务应完好: %+v", scheds)
			}
			if data, err := os.ReadFile(filepath.Join(ws, "old.txt")); err != nil || string(data) != "OLD-WORKSPACE" {
				t.Fatalf("旧工作区应完好: err=%v data=%q", err, string(data))
			}
		})
	}
}

func TestImportOverwriteRejectsCrossBotIDConflictsAndRollsBack(t *testing.T) {
	for _, kind := range []string{"task", "surface", "schedule"} {
		t.Run(kind, func(t *testing.T) {
			root := t.TempDir()
			dst := mustOpenTestStore(t, root)
			if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
				t.Fatal(err)
			}
			botB, wsB, base := seedTestBotAndThread(t, dst, root, "bot-b", "B")
			botC, _, _ := seedTestBotAndThread(t, dst, root, "bot-c", "C")
			if err := os.WriteFile(filepath.Join(wsB, "old.txt"), []byte("B-OLD"), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-b-task", BotID: botB.ID, BotName: botB.Name, Prompt: "old-b", ThreadID: botB.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
				t.Fatal(err)
			}
			if err := dst.UpsertSurface(protocol.BotSurface{ID: "old-b-surface", BotID: botB.ID, ThreadID: botB.ID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base)}); err != nil {
				t.Fatal(err)
			}
			if err := dst.UpsertSchedule(protocol.BotSchedule{ID: "old-b-schedule", BotID: botB.ID, Name: "old-b", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")}, Prompt: "old", Enabled: true, CreatedAt: protocol.NewTimestamp(base)}); err != nil {
				t.Fatal(err)
			}
			if err := dst.UpsertTask(protocol.DispatchTask{ID: "conflict-task", BotID: botC.ID, BotName: botC.Name, Prompt: "C-TASK", ThreadID: botC.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
				t.Fatal(err)
			}
			if err := dst.UpsertSurface(protocol.BotSurface{ID: "conflict-surface", BotID: botC.ID, ThreadID: botC.ID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, Title: strPtr("C-SURFACE"), CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base)}); err != nil {
				t.Fatal(err)
			}
			if err := dst.UpsertSchedule(protocol.BotSchedule{ID: "conflict-schedule", BotID: botC.ID, Name: "C-SCHEDULE", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")}, Prompt: "C", Enabled: true, CreatedAt: protocol.NewTimestamp(base)}); err != nil {
				t.Fatal(err)
			}

			tasksJSON := []byte("[]")
			surfacesJSON := []byte("[]")
			schedulesJSON := []byte("[]")
			counts := ManifestCounts{}
			if kind == "task" {
				tasksJSON = []byte(`[{"id":"conflict-task","botId":"bot-b","botName":"B","prompt":"steal","threadId":"bot-b","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`)
				counts.Tasks = 1
			}
			if kind == "surface" {
				surfacesJSON = []byte(`[{"id":"conflict-surface","botId":"bot-b","threadId":"bot-b","mode":"interactive","status":"active","createdAt":"2026-12-24T09:00:00Z","updatedAt":"2026-12-24T09:00:00Z"}]`)
				counts.Surfaces = 1
			}
			if kind == "schedule" {
				schedulesJSON = []byte(`[{"id":"conflict-schedule","botId":"bot-b","name":"steal","kind":{"type":"cron","expression":"0 9 * * *"},"prompt":"steal","enabled":true,"createdAt":"2026-12-24T09:00:00Z"}]`)
				counts.Schedules = 1
			}
			manifest := Manifest{FormatVersion: FormatVersion, BotID: "bot-b", BotName: "B", Counts: counts}
			archiveBot := archiveTestBot("bot-b", "B")
			data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
				memoriesEntryName: []byte("[]"), tasksEntryName: tasksJSON, surfacesEntryName: surfacesJSON, schedulesEntryName: schedulesJSON,
			})
			_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
				bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
			if err == nil {
				t.Fatal("跨 Bot 同 ID 记录应冲突失败")
			}
			if !errors.Is(err, store.ErrPreconditionFailed) {
				t.Fatalf("应返回归属冲突错误，实际：%v", err)
			}
			assertTask := func(id, botID, prompt string) {
				t.Helper()
				rec, ok, loadErr := taskByIDForTest(dst, id)
				if loadErr != nil || !ok || rec.BotID != botID || rec.Prompt != prompt {
					t.Fatalf("任务 %s 归属/内容变化: found=%v task=%+v err=%v", id, ok, rec, loadErr)
				}
			}
			assertTask("conflict-task", botC.ID, "C-TASK")
			assertTask("old-b-task", botB.ID, "old-b")
			var foundCSurf, foundBSurf, foundCSched, foundBSched bool
			for _, sf := range dst.LoadSurfaces() {
				if sf.ID == "conflict-surface" && sf.BotID == botC.ID && sf.Title != nil && *sf.Title == "C-SURFACE" {
					foundCSurf = true
				}
				if sf.ID == "old-b-surface" && sf.BotID == botB.ID {
					foundBSurf = true
				}
			}
			if !foundCSurf || !foundBSurf {
				t.Fatalf("卡片归属/回滚不完整: c=%v b=%v", foundCSurf, foundBSurf)
			}
			for _, sc := range dst.LoadSchedules() {
				if sc.ID == "conflict-schedule" && sc.BotID == botC.ID && sc.Name == "C-SCHEDULE" {
					foundCSched = true
				}
				if sc.ID == "old-b-schedule" && sc.BotID == botB.ID {
					foundBSched = true
				}
			}
			if !foundCSched || !foundBSched {
				t.Fatalf("定时任务归属/回滚不完整: c=%v b=%v", foundCSched, foundBSched)
			}
			if data, err := os.ReadFile(filepath.Join(wsB, "old.txt")); err != nil || string(data) != "B-OLD" {
				t.Fatalf("Bot B 旧工作区应回滚: err=%v data=%q", err, string(data))
			}
		})
	}
}

func taskByIDForTest(st store.Store, id string) (protocol.DispatchTask, bool, error) {
	for _, tk := range st.LoadTasks() {
		if tk.ID == id {
			return tk, true, nil
		}
	}
	return protocol.DispatchTask{}, false, nil
}

func TestImportOverwriteAvatarStageFailureLeavesOldDataIntact(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(dst.AvatarsDir()); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(dst.AvatarsDir(), []byte("block-avatars"), 0o644); err != nil {
		t.Fatal(err)
	}
	avatarPlaceholder := avatarPlaceholderPrefix + "pic.png"
	archiveBot := bot
	archiveBot.Name = "NewName"
	archiveBot.WorkspacePath = WorkspacePathPlaceholder
	archiveBot.Avatar = &avatarPlaceholder
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName:           []byte("[]"),
		tasksEntryName:              []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName:           []byte("[]"),
		schedulesEntryName:          []byte("[]"),
		avatarDirPrefix + "pic.png": []byte("AVATAR-PNG"),
	})
	_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if err == nil {
		t.Fatal("avatars 为普通文件时导入应失败")
	}
	tasks := dst.LoadTasks()
	if len(tasks) != 1 || tasks[0].ID != "old-task" {
		t.Fatalf("头像暂存失败后旧任务应完好且新任务未落库: %+v", tasks)
	}
	if bots := dst.LoadBots(); len(bots) != 1 || bots[0].Name != "OldName" {
		t.Fatalf("旧 Bot 配置应完好: %+v", bots)
	}
	if data, err := os.ReadFile(filepath.Join(ws, "old.txt")); err != nil || string(data) != "OLD-FILE" {
		t.Fatalf("旧工作区应完好: err=%v data=%q", err, string(data))
	}
}

type failingMemoryBackend struct {
	*fakeMemoryBackend
}

func (f *failingMemoryBackend) Save(context.Context, string, string, string, []string, string) (memory.Record, error) {
	return memory.Record{}, errors.New("memory save failed")
}

func TestImportPostCommitOptionalFailureReturnsPartialSuccessWarning(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{piCommandForTest()}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(dst.GeneratedContentStore().Dir(), []byte("block-generated-content"), 0o644); err != nil {
		if os.IsNotExist(err) {
			if mkErr := os.MkdirAll(filepath.Dir(dst.GeneratedContentStore().Dir()), 0o755); mkErr != nil {
				t.Fatal(mkErr)
			}
			if writeErr := os.WriteFile(dst.GeneratedContentStore().Dir(), []byte("block-generated-content"), 0o644); writeErr != nil {
				t.Fatal(writeErr)
			}
		} else {
			t.Fatal(err)
		}
	}
	bot := archiveTestBot("bot-partial", "Partial")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: bot.Name, Counts: ManifestCounts{Memories: 1, Tasks: 1, GeneratedContents: 1}}
	meta := []byte(`{"id":"gc-1","title":"GC","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-24T09:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":5}],"createdAt":"2026-12-24T09:00:00Z","updatedAt":"2026-12-24T09:00:00Z"}`)
	data := buildRawTestArchive(t, manifest, bot, map[string][]byte{
		memoriesEntryName:                      []byte(`[{"id":"m1","namespace":"bot-bot-partial","title":"t","content":"c","tags":[]}]`),
		tasksEntryName:                         []byte(`[{"id":"t-partial","botId":"bot-partial","botName":"Partial","prompt":"p","threadId":"bot-partial","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName:                      []byte("[]"),
		schedulesEntryName:                     []byte("[]"),
		"generatedContents/gc-1/meta.json":     meta,
		"generatedContents/gc-1/v1/index.html": []byte("hello"),
	})
	mem := &failingMemoryBackend{fakeMemoryBackend: &fakeMemoryBackend{}}
	res, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: mem},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err != nil {
		t.Fatalf("提交后可选步骤失败应返回部分成功而非整单失败: %v", err)
	}
	if res.Bot.ID != bot.ID || res.Counts.Tasks != 1 {
		t.Fatalf("已提交数据计数异常: %+v", res)
	}
	joined := strings.Join(res.Warnings, "\n")
	if !strings.Contains(joined, "恢复长期记忆") || !strings.Contains(joined, "恢复生成内容") {
		t.Fatalf("应明确记录记忆/生成内容部分成功警告: %+v", res.Warnings)
	}
	if len(dst.LoadTasks()) != 1 || dst.LoadTasks()[0].ID != "t-partial" {
		t.Fatalf("SQL 已提交任务应保留: %+v", dst.LoadTasks())
	}
}

func piCommandForTest() string { return "pi" }

func TestImportFinalEvictionBindsCardsAcrossSameSecondSubMillisecondTasks(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot := archiveTestBot("bot-round", "Round")
	tasks := make([]map[string]any, 0, 201)
	for i := 1; i <= 199; i++ {
		ts := time.Date(2026, 12, 24, 10, 10+i, 0, 0, time.UTC).Format(time.RFC3339)
		tasks = append(tasks, map[string]any{
			"id": fmt.Sprintf("task-%03d", i), "botId": bot.ID, "botName": bot.Name,
			"prompt": "future", "threadId": bot.ID, "createdAt": ts, "status": "completed",
		})
	}
	tasks = append(tasks, map[string]any{
		"id": "task-200", "botId": bot.ID, "botName": bot.Name, "prompt": "boundary-old",
		"threadId": bot.ID, "createdAt": "2026-12-24T10:00:00.0001Z", "status": "completed",
	})
	tasks = append(tasks, map[string]any{
		"id": "task-201", "botId": bot.ID, "botName": bot.Name, "prompt": "boundary-new",
		"threadId": bot.ID, "createdAt": "2026-12-24T10:00:00.0009Z", "status": "completed",
	})
	tasksJSON, err := json.Marshal(tasks)
	if err != nil {
		t.Fatal(err)
	}
	surfaces := []protocol.BotSurface{
		{ID: "sf-200", BotID: bot.ID, ThreadID: bot.ID, TaskID: strPtr("task-200"), Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)), UpdatedAt: protocol.NewTimestamp(time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC))},
		{ID: "sf-201", BotID: bot.ID, ThreadID: bot.ID, TaskID: strPtr("task-201"), Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)), UpdatedAt: protocol.NewTimestamp(time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC))},
	}
	surfacesJSON, err := json.Marshal(surfaces)
	if err != nil {
		t.Fatal(err)
	}
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: bot.Name, Counts: ManifestCounts{Tasks: 201, Surfaces: 2}}
	data := buildRawTestArchive(t, manifest, bot, map[string][]byte{
		memoriesEntryName: []byte("[]"), tasksEntryName: tasksJSON, surfacesEntryName: surfacesJSON, schedulesEntryName: []byte("[]"),
	})
	if _, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}}); err != nil {
		t.Fatal(err)
	}
	active, _, err := dst.LoadTasksWithSeq()
	if err != nil {
		t.Fatal(err)
	}
	activeIDs := make(map[string]bool)
	for _, rec := range active {
		activeIDs[rec.Task.ID] = true
	}
	if len(active) != 200 || activeIDs["task-200"] || !activeIDs["task-201"] {
		t.Fatalf("活跃任务边界不符: len=%d has200=%v has201=%v", len(active), activeIDs["task-200"], activeIDs["task-201"])
	}
	archived, archivedSurfaces, err := dst.LoadArchivedTasksForThread(bot.ID)
	if err != nil || len(archived) != 1 || archived[0].ID != "task-200" {
		t.Fatalf("归档任务应为 task-200: tasks=%+v err=%v", archived, err)
	}
	if len(archivedSurfaces) != 1 || archivedSurfaces[0].ID != "sf-200" || archivedSurfaces[0].TaskID == nil || *archivedSurfaces[0].TaskID != "task-200" {
		t.Fatalf("归档卡片应绑定 task-200: %+v", archivedSurfaces)
	}
	activeSurfaces := dst.LoadSurfaces()
	if len(activeSurfaces) != 1 || activeSurfaces[0].ID != "sf-201" {
		t.Fatalf("活跃卡片应仅 sf-201: %+v", activeSurfaces)
	}
	before201 := "task-201"
	history := dst.LoadTaskHistory(bot.ID, &before201, 1)
	if len(history.Tasks) != 1 || history.Tasks[0].ID != "task-200" || len(history.Surfaces) != 1 || history.Surfaces[0].ID != "sf-200" {
		t.Fatalf("历史页应能读到 task-200 与 sf-200: %+v", history)
	}
}

type commitFailStore struct {
	store.Store
	err        error
	beforeFail func()
}

func (s commitFailStore) CommitTasks(func(store.TaskTx) error) (store.TaskCommitResult, error) {
	if s.beforeFail != nil {
		s.beforeFail()
	}
	return store.TaskCommitResult{}, s.err
}

func TestImportOverwriteSurfaceConflictDetectedBeforePruning(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	botB, wsB, base := seedTestBotAndThread(t, dst, root, "bot-b", "B")
	if err := os.WriteFile(filepath.Join(wsB, "old.txt"), []byte("B-OLD"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-b-task", BotID: botB.ID, BotName: botB.Name, Prompt: "old-b", ThreadID: botB.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	botX, _, _ := seedTestBotAndThread(t, dst, root, "bot-x", "X")
	for i := 1; i <= 200; i++ {
		ts := protocol.NewTimestamp(base.Add(time.Duration(1000+i) * time.Second))
		sf := protocol.BotSurface{
			ID: fmt.Sprintf("x-card-%03d", i), BotID: botX.ID, ThreadID: botX.ID,
			Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusDismissed,
			CreatedAt: ts, UpdatedAt: ts,
		}
		if err := dst.UpsertSurface(sf); err != nil {
			t.Fatalf("写入 bot X 卡片 %d 失败: %v", i, err)
		}
	}
	ts := protocol.NewTimestamp(base.Add(time.Hour))
	surfacesJSON, err := json.Marshal([]protocol.BotSurface{
		{ID: "b-new-active", BotID: botB.ID, ThreadID: botB.ID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: ts, UpdatedAt: ts},
		{ID: "x-card-001", BotID: botB.ID, ThreadID: botB.ID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusDismissed, CreatedAt: ts, UpdatedAt: ts},
	})
	if err != nil {
		t.Fatal(err)
	}
	manifest := Manifest{FormatVersion: FormatVersion, BotID: botB.ID, BotName: botB.Name, Counts: ManifestCounts{Surfaces: 2}}
	data := buildRawTestArchive(t, manifest, archiveTestBot(botB.ID, botB.Name), map[string][]byte{
		memoriesEntryName: []byte("[]"), tasksEntryName: []byte("[]"), surfacesEntryName: surfacesJSON, schedulesEntryName: []byte("[]"),
	})
	_, err = Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if !errors.Is(err, store.ErrPreconditionFailed) {
		t.Fatalf("第二张同 ID 卡片应在裁剪前触发归属冲突，实际: %v", err)
	}
	xCount := 0
	hasOldest := false
	for _, sf := range dst.LoadSurfaces() {
		if sf.ID == "b-new-active" {
			t.Fatalf("冲突失败后不应写入新卡片")
		}
		if sf.BotID == botX.ID {
			xCount++
			if sf.ID == "x-card-001" {
				hasOldest = true
			}
		}
	}
	if xCount != 200 || !hasOldest {
		t.Fatalf("bot X 应保留全部 200 张卡片，实际 count=%d hasOldest=%v", xCount, hasOldest)
	}
	if rec, ok, err := taskByIDForTest(dst, "old-b-task"); err != nil || !ok || rec.ID != "old-b-task" {
		t.Fatalf("bot B 旧任务应回滚完好: ok=%v task=%+v err=%v", ok, rec, err)
	}
	if data, err := os.ReadFile(filepath.Join(wsB, "old.txt")); err != nil || string(data) != "B-OLD" {
		t.Fatalf("bot B 旧工作区应回滚完好: err=%v data=%q", err, string(data))
	}
}

func TestImportRoundtrip201CompletedTasksWithDismissedCardsKeepsArchivedCard(t *testing.T) {
	srcRoot := t.TempDir()
	src := mustOpenTestStore(t, srcRoot)
	if err := src.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, _, base := seedTestBotAndThread(t, src, srcRoot, "bot-rt", "RoundTrip")
	if _, err := src.CommitTasks(func(tx store.TaskTx) error {
		for i := 1; i <= 201; i++ {
			ts := protocol.NewTimestamp(base.Add(time.Duration(i) * time.Second))
			taskID := fmt.Sprintf("rt-task-%03d", i)
			if _, err := tx.PutTask(protocol.DispatchTask{
				ID: taskID, BotID: bot.ID, BotName: bot.Name, Prompt: fmt.Sprintf("task-%03d", i),
				ThreadID: bot.ID, CreatedAt: ts, Status: protocol.TaskStatusCompleted,
			}); err != nil {
				return err
			}
			if err := tx.PutSurface(protocol.BotSurface{
				ID: fmt.Sprintf("rt-sf-%03d", i), BotID: bot.ID, ThreadID: bot.ID, TaskID: strPtr(taskID),
				Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusDismissed,
				CreatedAt: ts, UpdatedAt: ts,
			}, nil); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{Store: src, GeneratedContentStore: src.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bot.ID, &buf, ExportOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if manifest.Counts.Tasks != 201 || manifest.Counts.Surfaces != 201 {
		t.Fatalf("源导出计数异常: tasks=%d surfaces=%d", manifest.Counts.Tasks, manifest.Counts.Surfaces)
	}
	dstRoot := t.TempDir()
	dst := mustOpenTestStore(t, dstRoot)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	if _, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}}); err != nil {
		t.Fatal(err)
	}
	activeTasks, _, err := dst.LoadTasksWithSeq()
	if err != nil || len(activeTasks) != 200 {
		t.Fatalf("应保留 200 个活跃任务: len=%d err=%v", len(activeTasks), err)
	}
	archivedTasks, archivedSurfaces, err := dst.LoadArchivedTasksForThread(bot.ID)
	if err != nil || len(archivedTasks) != 1 || len(archivedSurfaces) != 1 {
		t.Fatalf("应保留 1 个归档任务与 1 张归档卡: tasks=%d surfaces=%d err=%v", len(archivedTasks), len(archivedSurfaces), err)
	}
	if archivedSurfaces[0].TaskID == nil || *archivedSurfaces[0].TaskID != archivedTasks[0].ID {
		t.Fatalf("归档卡应绑定归档任务: surface=%+v task=%s", archivedSurfaces[0], archivedTasks[0].ID)
	}
	activeSurfaces := dst.LoadSurfaces()
	if len(activeSurfaces) != 200 {
		t.Fatalf("应保留 200 张未归档卡，实际 %d", len(activeSurfaces))
	}
}

func TestImportOverwriteDefaultThreadOwnershipConflictRollsBack(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 24, 9, 0, 0, 0, time.UTC)
	wsB := filepath.Join(root, "bots", "bot-b")
	if err := os.MkdirAll(wsB, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wsB, "old.txt"), []byte("B-OLD"), 0o644); err != nil {
		t.Fatal(err)
	}
	botB := protocol.Bot{ID: "bot-b", Name: "OldB", AgentID: "pi", WorkspacePath: wsB, MemoryNamespace: "bot-bot-b", CreatedAt: protocol.NewTimestamp(base)}
	botC := protocol.Bot{ID: "bot-c", Name: "C", AgentID: "pi", WorkspacePath: filepath.Join(root, "bots", "bot-c"), MemoryNamespace: "bot-bot-c", CreatedAt: protocol.NewTimestamp(base)}
	if err := dst.UpsertBot(botB); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertBot(botC); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertThread(protocol.Thread{
		ID: "bot-b", BotID: botC.ID, Title: "C-owned", Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		CreatedAt: protocol.NewTimestamp(base), UpdatedAt: protocol.NewTimestamp(base), LastActiveAt: protocol.NewTimestamp(base),
	}); err != nil {
		t.Fatal(err)
	}
	manifest := Manifest{FormatVersion: FormatVersion, BotID: botB.ID, BotName: "NewB"}
	data := buildRawTestArchive(t, manifest, archiveTestBot(botB.ID, "NewB"), map[string][]byte{
		memoriesEntryName: []byte("[]"), tasksEntryName: []byte("[]"), surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
	})
	_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if !errors.Is(err, store.ErrPreconditionFailed) {
		t.Fatalf("默认话题被其他 Bot 占用时应报错回滚，实际: %v", err)
	}
	owner := ""
	for _, th := range dst.LoadThreads() {
		if th.ID == "bot-b" {
			owner = th.BotID
		}
	}
	if owner != botC.ID {
		t.Fatalf("默认话题归属应保持 bot-c，实际 %q", owner)
	}
	if bots := dst.LoadBots(); len(bots) != 2 || botNameByID(bots, "bot-b") != "OldB" {
		t.Fatalf("旧 Bot 配置应回滚完好: %+v", bots)
	}
	if data, err := os.ReadFile(filepath.Join(wsB, "old.txt")); err != nil || string(data) != "B-OLD" {
		t.Fatalf("旧工作区应回滚完好: err=%v data=%q", err, string(data))
	}
}

func botNameByID(bots []protocol.Bot, id string) string {
	for _, b := range bots {
		if b.ID == id {
			return b.Name
		}
	}
	return ""
}

func TestImportRejectsDeclaredAvatarMissingFromArchive(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.MkdirAll(dst.AvatarsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	oldAvatarPath := filepath.Join(dst.AvatarsDir(), "bot-old.png")
	if err := os.WriteFile(oldAvatarPath, []byte("OLD-AVATAR"), 0o644); err != nil {
		t.Fatal(err)
	}
	bot.Avatar = &oldAvatarPath
	if err := dst.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	archiveBot := archiveTestBot(bot.ID, "NewName")
	archiveBot.Avatar = strPtr(avatarPlaceholderPrefix + "missing.png")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName: []byte("[]"),
		tasksEntryName:    []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
	})
	_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if !errors.Is(err, ErrInvalidArchive) {
		t.Fatalf("声明头像缺失应返回 ErrInvalidArchive，实际: %v", err)
	}
	if tasks := dst.LoadTasks(); len(tasks) != 1 || tasks[0].ID != "old-task" {
		t.Fatalf("旧任务应完好: %+v", tasks)
	}
	if bots := dst.LoadBots(); len(bots) != 1 || bots[0].Name != "OldName" || bots[0].Avatar == nil || *bots[0].Avatar != oldAvatarPath {
		t.Fatalf("旧 Bot 与头像配置应完好: %+v", bots)
	}
	if data, err := os.ReadFile(oldAvatarPath); err != nil || string(data) != "OLD-AVATAR" {
		t.Fatalf("旧头像文件应完好: err=%v data=%q", err, string(data))
	}
	if data, err := os.ReadFile(filepath.Join(ws, "old.txt")); err != nil || string(data) != "OLD-FILE" {
		t.Fatalf("旧工作区应完好: err=%v data=%q", err, string(data))
	}
}

func TestImportWorkspaceSwitchConcurrentRecreatePreservesNewFile(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	archiveBot := archiveTestBot(bot.ID, "NewName")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1, WorkspaceFiles: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName: []byte("[]"),
		tasksEntryName:    []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
		workspaceDirPrefix + "new.txt": []byte("NEW-FILE"),
	})
	origHook := importBeforeFileSwitchHook
	t.Cleanup(func() { importBeforeFileSwitchHook = origHook })
	var hookErr error
	importBeforeFileSwitchHook = func() {
		if err := os.MkdirAll(ws, 0o755); err != nil {
			hookErr = err
			return
		}
		hookErr = os.WriteFile(filepath.Join(ws, "concurrent.txt"), []byte("CONCURRENT"), 0o644)
	}
	_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if hookErr != nil {
		t.Fatalf("并发注入失败: %v", hookErr)
	}
	if err == nil {
		t.Fatal("工作区目标被并发重建时切换应失败")
	}
	if data, readErr := os.ReadFile(filepath.Join(ws, "concurrent.txt")); readErr != nil || string(data) != "CONCURRENT" {
		t.Fatalf("并发新建文件不应被删除: err=%v data=%q", readErr, string(data))
	}
	if tasks := dst.LoadTasks(); len(tasks) != 1 || tasks[0].ID != "old-task" {
		t.Fatalf("SQL 应保持旧 Bot 状态: %+v", tasks)
	}
	if bots := dst.LoadBots(); len(bots) != 1 || bots[0].Name != "OldName" {
		t.Fatalf("旧 Bot 配置应完好: %+v", bots)
	}
}

func TestImportSQLCommitFailureRollsBackWorkspaceAndAvatar(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.MkdirAll(dst.AvatarsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	oldAvatarPath := filepath.Join(dst.AvatarsDir(), "bot-old.png")
	if err := os.WriteFile(oldAvatarPath, []byte("OLD-AVATAR"), 0o644); err != nil {
		t.Fatal(err)
	}
	bot.Avatar = &oldAvatarPath
	if err := dst.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	archiveBot := archiveTestBot(bot.ID, "NewName")
	archiveBot.Avatar = strPtr(avatarPlaceholderPrefix + "new.jpg")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1, WorkspaceFiles: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName: []byte("[]"),
		tasksEntryName:    []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
		workspaceDirPrefix + "new.txt": []byte("NEW-FILE"),
		avatarDirPrefix + "new.jpg":    []byte("NEW-AVATAR"),
	})
	commitErr := errors.New("injected sql commit failure")
	wrapped := commitFailStore{Store: dst, err: commitErr}
	_, err := Import(context.Background(), Dependencies{Store: wrapped, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if !errors.Is(err, commitErr) {
		t.Fatalf("应返回 SQL 提交失败错误，实际: %v", err)
	}
	if data, readErr := os.ReadFile(filepath.Join(ws, "old.txt")); readErr != nil || string(data) != "OLD-FILE" {
		t.Fatalf("旧工作区应恢复: err=%v data=%q", readErr, string(data))
	}
	if _, statErr := os.Stat(filepath.Join(ws, "new.txt")); !os.IsNotExist(statErr) {
		t.Fatalf("本次切换的新工作区应被清理: err=%v", statErr)
	}
	if data, readErr := os.ReadFile(oldAvatarPath); readErr != nil || string(data) != "OLD-AVATAR" {
		t.Fatalf("旧头像应恢复: err=%v data=%q", readErr, string(data))
	}
	if _, statErr := os.Stat(filepath.Join(dst.AvatarsDir(), "bot-old.jpg")); !os.IsNotExist(statErr) {
		t.Fatalf("本次切换的新头像应被清理: err=%v", statErr)
	}
	if tasks := dst.LoadTasks(); len(tasks) != 1 || tasks[0].ID != "old-task" {
		t.Fatalf("SQL 应保持旧任务: %+v", tasks)
	}
	if bots := dst.LoadBots(); len(bots) != 1 || bots[0].Name != "OldName" {
		t.Fatalf("旧 Bot 配置应完好: %+v", bots)
	}
}

func TestImportAvatarSwitchFailureRollsBackWorkspaceAndSkipsSQL(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.MkdirAll(dst.AvatarsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	oldAvatarPath := filepath.Join(dst.AvatarsDir(), "bot-old.png")
	if err := os.WriteFile(oldAvatarPath, []byte("OLD-AVATAR"), 0o644); err != nil {
		t.Fatal(err)
	}
	bot.Avatar = &oldAvatarPath
	if err := dst.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	archiveBot := archiveTestBot(bot.ID, "NewName")
	archiveBot.Avatar = strPtr(avatarPlaceholderPrefix + "new.jpg")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1, WorkspaceFiles: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName: []byte("[]"),
		tasksEntryName:    []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
		workspaceDirPrefix + "new.txt": []byte("NEW-FILE"),
		avatarDirPrefix + "new.jpg":    []byte("NEW-AVATAR"),
	})
	origHook := importBeforeFileSwitchHook
	t.Cleanup(func() { importBeforeFileSwitchHook = origHook })
	concurrentAvatarDir := filepath.Join(dst.AvatarsDir(), "bot-old.jpg")
	var hookErr error
	importBeforeFileSwitchHook = func() {
		if err := os.MkdirAll(concurrentAvatarDir, 0o755); err != nil {
			hookErr = err
			return
		}
		hookErr = os.WriteFile(filepath.Join(concurrentAvatarDir, "marker.txt"), []byte("CONCURRENT"), 0o644)
	}
	_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if hookErr != nil {
		t.Fatalf("并发注入失败: %v", hookErr)
	}
	if err == nil {
		t.Fatal("头像目标路径不可切换时应失败")
	}
	if data, readErr := os.ReadFile(filepath.Join(ws, "old.txt")); readErr != nil || string(data) != "OLD-FILE" {
		t.Fatalf("旧工作区应恢复: err=%v data=%q", readErr, string(data))
	}
	if _, statErr := os.Stat(filepath.Join(ws, "new.txt")); !os.IsNotExist(statErr) {
		t.Fatalf("新工作区应被清理: err=%v", statErr)
	}
	if data, readErr := os.ReadFile(oldAvatarPath); readErr != nil || string(data) != "OLD-AVATAR" {
		t.Fatalf("旧头像应恢复: err=%v data=%q", readErr, string(data))
	}
	if data, readErr := os.ReadFile(filepath.Join(concurrentAvatarDir, "marker.txt")); readErr != nil || string(data) != "CONCURRENT" {
		t.Fatalf("并发新建头像目录不应被删除: err=%v data=%q", readErr, string(data))
	}
	if tasks := dst.LoadTasks(); len(tasks) != 1 || tasks[0].ID != "old-task" {
		t.Fatalf("SQL 未提交应保持旧任务: %+v", tasks)
	}
	if bots := dst.LoadBots(); len(bots) != 1 || bots[0].Name != "OldName" {
		t.Fatalf("旧 Bot 配置应完好: %+v", bots)
	}
}

func TestImportSQLCommitFailurePreservesConcurrentWriteInSwitchedWorkspace(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	archiveBot := archiveTestBot(bot.ID, "NewName")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1, WorkspaceFiles: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName: []byte("[]"),
		tasksEntryName:    []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
		workspaceDirPrefix + "new.txt": []byte("NEW-FILE"),
	})
	commitErr := errors.New("injected sql commit failure")
	var writeErr error
	wrapped := commitFailStore{
		Store: dst,
		err:   commitErr,
		beforeFail: func() {
			writeErr = os.WriteFile(filepath.Join(ws, "concurrent.txt"), []byte("CONCURRENT-WRITE"), 0o644)
		},
	}
	_, err := Import(context.Background(), Dependencies{Store: wrapped, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if writeErr != nil {
		t.Fatalf("注入并发写入失败: %v", writeErr)
	}
	if !errors.Is(err, commitErr) {
		t.Fatalf("应返回 SQL 提交失败错误，实际: %v", err)
	}
	if data, readErr := os.ReadFile(filepath.Join(ws, "old.txt")); readErr != nil || string(data) != "OLD-FILE" {
		t.Fatalf("旧工作区应恢复: err=%v data=%q", readErr, string(data))
	}
	matches, globErr := filepath.Glob(ws + ".failed-*")
	if globErr != nil || len(matches) != 1 {
		t.Fatalf("失败切换目录应保留为独立路径: matches=%v err=%v", matches, globErr)
	}
	if !strings.Contains(err.Error(), matches[0]) {
		t.Fatalf("错误应包含保留路径 %s，实际: %v", matches[0], err)
	}
	if data, readErr := os.ReadFile(filepath.Join(matches[0], "concurrent.txt")); readErr != nil || string(data) != "CONCURRENT-WRITE" {
		t.Fatalf("并发写入文件应在保留路径中可找回: err=%v data=%q", readErr, string(data))
	}
}

func TestImportSwitchWorkspaceMissingStageRestoresBackup(t *testing.T) {
	root := t.TempDir()
	dst := mustOpenTestStore(t, root)
	if err := dst.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot, ws, base := seedTestBotAndThread(t, dst, root, "bot-old", "OldName")
	if err := os.WriteFile(filepath.Join(ws, "old.txt"), []byte("OLD-FILE"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := dst.UpsertTask(protocol.DispatchTask{ID: "old-task", BotID: bot.ID, BotName: bot.Name, Prompt: "old", ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(base), Status: protocol.TaskStatusCompleted}); err != nil {
		t.Fatal(err)
	}
	archiveBot := archiveTestBot(bot.ID, "NewName")
	manifest := Manifest{FormatVersion: FormatVersion, BotID: bot.ID, BotName: "NewName", Counts: ManifestCounts{Tasks: 1, WorkspaceFiles: 1}}
	data := buildRawTestArchive(t, manifest, archiveBot, map[string][]byte{
		memoriesEntryName: []byte("[]"),
		tasksEntryName:    []byte(`[{"id":"new-task","botId":"bot-old","botName":"NewName","prompt":"new","threadId":"bot-old","createdAt":"2026-12-24T09:00:00Z","status":"completed"}]`),
		surfacesEntryName: []byte("[]"), schedulesEntryName: []byte("[]"),
		workspaceDirPrefix + "new.txt": []byte("NEW-FILE"),
	})
	origHook := importBeforeFileSwitchHook
	t.Cleanup(func() { importBeforeFileSwitchHook = origHook })
	removedStage := 0
	importBeforeFileSwitchHook = func() {
		entries, _ := filepath.Glob(filepath.Join(filepath.Dir(ws), ".lulubot-import-ws-*"))
		for _, p := range entries {
			if !strings.HasSuffix(p, ".old") {
				if err := os.RemoveAll(p); err == nil {
					removedStage++
				}
			}
		}
	}
	_, err := Import(context.Background(), Dependencies{Store: dst, GeneratedContentStore: dst.GeneratedContentStore(), Memory: &fakeMemoryBackend{}},
		bytes.NewReader(data), ImportOptions{Mode: ImportModeOverwrite, InstalledAgentIDs: []string{"pi"}})
	if removedStage != 1 {
		t.Fatalf("应精确移除 1 个暂存目录，实际 %d", removedStage)
	}
	if err == nil {
		t.Fatal("暂存目录缺失时切换应失败")
	}
	if data, readErr := os.ReadFile(filepath.Join(ws, "old.txt")); readErr != nil || string(data) != "OLD-FILE" {
		t.Fatalf("切换失败后旧工作区应从 .old 恢复: err=%v data=%q", readErr, string(data))
	}
	if olds, _ := filepath.Glob(filepath.Join(filepath.Dir(ws), "*.old")); len(olds) != 0 {
		t.Fatalf("不应遗留未恢复的 .old 目录: %v", olds)
	}
}
