package archive

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestProjectSchedulesExcludedFromExportAndRejectedOnImport(t *testing.T) {
	srcStore, srcMem, srcBot := setupSourceServer(t)
	projectID := "prj-archive-1"
	if err := srcStore.UpsertSchedule(protocol.BotSchedule{
		ID:          "sched-project-1",
		BotID:       srcBot.ID,
		ProjectID:   &projectID,
		Name:        "项目定时任务",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")},
		Prompt:      "项目汇报",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(time.Now().UTC()),
	}); err != nil {
		t.Fatalf("写入项目定时任务失败: %v", err)
	}

	var buf bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{
		Store: srcStore, ArtifactStore: srcStore.ArtifactStore(), Memory: srcMem,
	}, srcBot.ID, &buf, ExportOptions{IncludeArtifacts: true})
	if err != nil {
		t.Fatalf("Export 失败: %v", err)
	}
	if manifest.Counts.Schedules != 1 {
		t.Fatalf("导出不应计入项目定时任务，counts.schedules=%d", manifest.Counts.Schedules)
	}
	entries := readTarEntries(t, buf.Bytes())
	var exported []protocol.BotSchedule
	if err := json.Unmarshal(entries[schedulesEntryName], &exported); err != nil {
		t.Fatalf("解析导出 schedules.json 失败: %v", err)
	}
	if len(exported) != 1 || exported[0].ID != "sched-1" {
		t.Fatalf("导出应仅包含 Bot 级定时任务，实际: %+v", exported)
	}

	// 手工构造包含项目定时任务的归档包，导入必须明确拒绝
	_, _, badBot := setupSourceServer(t)
	badArchive := buildLegacyBotArchive(t, badBot, nil, nil, []protocol.BotSchedule{{
		ID:          "sched-bad-project",
		BotID:       badBot.ID,
		ProjectID:   &projectID,
		Name:        "项目任务",
		Kind:        protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")},
		Prompt:      "执行",
		SessionMode: protocol.ScheduleSessionIsolated,
		Enabled:     true,
		CreatedAt:   protocol.NewTimestamp(time.Now().UTC()),
	}})
	dstRoot := filepath.Join(t.TempDir(), "dst-home")
	dstStore := mustOpenTestStore(t, dstRoot)
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{
		{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
	}); err != nil {
		t.Fatalf("SaveAgents 失败: %v", err)
	}
	_, err = Import(context.Background(), Dependencies{
		Store: dstStore, ArtifactStore: dstStore.ArtifactStore(), Memory: &fakeMemoryBackend{},
	}, bytes.NewReader(badArchive), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err == nil || !errors.Is(err, ErrInvalidArchive) || !strings.Contains(err.Error(), "项目定时任务") {
		t.Fatalf("导入包含项目定时任务的归档应被拒绝，实际 err=%v", err)
	}
}
