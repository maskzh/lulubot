package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestExportImportCoversAllArtifactKinds(t *testing.T) {
	srcRoot := filepath.Join(t.TempDir(), "src")
	srcStore := mustOpenTestStore(t, srcRoot)
	if err := srcStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	ws := filepath.Join(srcRoot, "bots", "bot-content")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: "bot-content", Name: "Content", AgentID: "pi", WorkspacePath: ws,
		MemoryNamespace: "bot-content",
		CreatedAt:       protocol.NewTimestamp(time.Date(2026, 12, 18, 8, 0, 0, 0, time.UTC)),
	}
	if err := srcStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	cs := srcStore.ArtifactStore()
	html := "<h1>web</h1>"
	if _, err := cs.PublishArtifact(store.ArtifactPublishParams{ID: "web-1", Title: "网页", HTML: &html, BotID: &bot.ID, BotName: &bot.Name}); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ kind, ext, mime string }{
		{protocol.ArtifactKindImage, ".png", "image/png"},
		{protocol.ArtifactKindVideo, ".mp4", "video/mp4"},
		{"custom-doc", ".bin", "application/octet-stream"},
	} {
		if _, err := cs.CreateSingleFile(tc.kind, store.ArtifactMediaParams{
			Data: []byte(tc.kind + "-data"), Extension: tc.ext, MimeType: tc.mime, Title: tc.kind,
			BotID: &bot.ID, BotName: &bot.Name,
		}); err != nil {
			t.Fatal(err)
		}
	}
	otherID := "bot-other"
	if _, err := cs.CreateSingleFile(protocol.ArtifactKindImage, store.ArtifactMediaParams{Data: []byte("other"), Extension: ".png", Title: "other", BotID: &otherID}); err != nil {
		t.Fatal(err)
	}

	var buf bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{Store: srcStore, ArtifactStore: cs}, bot.ID, &buf, ExportOptions{IncludeArtifacts: true})
	if err != nil {
		t.Fatalf("导出失败: %v", err)
	}
	if manifest.Counts.Artifacts != 4 {
		t.Fatalf("导出应统计该 Bot 全部类型制品 4 条，实际 %+v", manifest.Counts)
	}

	dstRoot := filepath.Join(t.TempDir(), "dst")
	dstStore := mustOpenTestStore(t, dstRoot)
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	res, err := Import(context.Background(), Dependencies{Store: dstStore, ArtifactStore: dstStore.ArtifactStore()}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err != nil {
		t.Fatalf("导入失败: %v", err)
	}
	if res.Counts.Artifacts != 4 {
		t.Fatalf("导入应恢复 4 条制品，实际 %+v", res.Counts)
	}
	items := dstStore.ArtifactStore().List(res.Bot.ID)
	if len(items) != 4 {
		t.Fatalf("目标库应有 4 条制品: %+v", items)
	}
	kinds := map[string]bool{}
	for _, item := range items {
		kinds[item.Kind] = true
	}
	for _, kind := range []string{protocol.ArtifactKindWeb, protocol.ArtifactKindImage, protocol.ArtifactKindVideo, "custom-doc"} {
		if !kinds[kind] {
			t.Fatalf("导入后缺少 kind=%s: %+v", kind, items)
		}
	}
	// 原其他 Bot 内容不应被带入
	if items := dstStore.ArtifactStore().List(otherID); len(items) != 0 {
		t.Fatalf("不应导出其他 Bot 的制品: %+v", items)
	}
}

func TestImportRejectsLegacyV1Archive(t *testing.T) {
	// v1 旧归档包必须显式拒绝导入，绝不静默丢弃制品
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	writeEntry := func(name string, data []byte) {
		t.Helper()
		if err := tw.WriteHeader(&tar.Header{Name: name, Mode: 0o644, Size: int64(len(data)), ModTime: time.Now()}); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	bot := protocol.Bot{
		ID: "legacy-bot", Name: "Legacy", AgentID: "pi", WorkspacePath: "/tmp/legacy-bot",
		MemoryNamespace: "bot-legacy",
		CreatedAt:       protocol.NewTimestamp(time.Date(2026, 12, 1, 8, 0, 0, 0, time.UTC)),
	}
	manifestJSON, _ := json.Marshal(map[string]any{
		"formatVersion": 1, "exportedAt": "2026-12-01T08:00:00Z", "botId": bot.ID, "botName": bot.Name,
		"includeSecrets": false,
		"counts":         map[string]any{"memories": 0, "tasks": 0, "surfaces": 0, "schedules": 0, "workspaceFiles": 0},
	})
	botJSON, _ := json.Marshal(bot)
	writeEntry("manifest.json", manifestJSON)
	writeEntry("bot.json", botJSON)
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzw.Close(); err != nil {
		t.Fatal(err)
	}

	dstStore := mustOpenTestStore(t, filepath.Join(t.TempDir(), "dst"))
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	_, err := Import(context.Background(), Dependencies{Store: dstStore, ArtifactStore: dstStore.ArtifactStore()}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err == nil || !errors.Is(err, ErrInvalidArchive) || !strings.Contains(err.Error(), "v1") {
		t.Fatalf("v1 旧归档应显式拒绝导入: %v", err)
	}
	if len(dstStore.LoadBots()) != 0 {
		t.Fatal("拒绝导入后不应写入任何 Bot")
	}
}
