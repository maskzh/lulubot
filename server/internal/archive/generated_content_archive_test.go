package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestExportImportCoversAllGeneratedContentKinds(t *testing.T) {
	srcRoot := filepath.Join(t.TempDir(), "src")
	srcStore := store.NewFileStore(srcRoot)
	if err := srcStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	ws := filepath.Join(srcRoot, "bots", "bot-content")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: "bot-content", Name: "Content", AgentID: "pi", WorkspacePath: ws,
		HerdrSessionName: "bot-content", MemoryNamespace: "bot-content",
		CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 18, 8, 0, 0, 0, time.UTC)),
	}
	if err := srcStore.SaveBots([]protocol.Bot{bot}); err != nil {
		t.Fatal(err)
	}
	cs := srcStore.GeneratedContentStore()
	html := "<h1>web</h1>"
	if _, err := cs.PublishGeneratedContent(store.GeneratedContentPublishParams{ID: "web-1", Title: "网页", HTML: &html, BotID: &bot.ID, BotName: &bot.Name}); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ kind, ext, mime string }{
		{protocol.GeneratedContentKindImage, ".png", "image/png"},
		{protocol.GeneratedContentKindVideo, ".mp4", "video/mp4"},
		{"custom-doc", ".bin", "application/octet-stream"},
	} {
		if _, err := cs.CreateSingleFile(tc.kind, store.GeneratedContentMediaParams{
			Data: []byte(tc.kind + "-data"), Extension: tc.ext, MimeType: tc.mime, Title: tc.kind,
			BotID: &bot.ID, BotName: &bot.Name,
		}); err != nil {
			t.Fatal(err)
		}
	}
	otherID := "bot-other"
	if _, err := cs.CreateSingleFile(protocol.GeneratedContentKindImage, store.GeneratedContentMediaParams{Data: []byte("other"), Extension: ".png", Title: "other", BotID: &otherID}); err != nil {
		t.Fatal(err)
	}

	var buf bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{Store: srcStore, GeneratedContentStore: cs}, bot.ID, &buf, ExportOptions{IncludeGeneratedContents: true})
	if err != nil {
		t.Fatalf("导出失败: %v", err)
	}
	if manifest.Counts.GeneratedContents != 4 {
		t.Fatalf("导出应统计该 Bot 全部类型生成内容 4 条，实际 %+v", manifest.Counts)
	}

	dstRoot := filepath.Join(t.TempDir(), "dst")
	dstStore := store.NewFileStore(dstRoot)
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	res, err := Import(context.Background(), Dependencies{Store: dstStore, GeneratedContentStore: dstStore.GeneratedContentStore()}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err != nil {
		t.Fatalf("导入失败: %v", err)
	}
	if res.Counts.GeneratedContents != 4 {
		t.Fatalf("导入应恢复 4 条生成内容，实际 %+v", res.Counts)
	}
	items := dstStore.GeneratedContentStore().List(res.Bot.ID)
	if len(items) != 4 {
		t.Fatalf("目标库应有 4 条生成内容: %+v", items)
	}
	kinds := map[string]bool{}
	for _, item := range items {
		kinds[item.Kind] = true
	}
	for _, kind := range []string{protocol.GeneratedContentKindWeb, protocol.GeneratedContentKindImage, protocol.GeneratedContentKindVideo, "custom-doc"} {
		if !kinds[kind] {
			t.Fatalf("导入后缺少 kind=%s: %+v", kind, items)
		}
	}
	// 原其他 Bot 内容不应被带入
	if items := dstStore.GeneratedContentStore().List(otherID); len(items) != 0 {
		t.Fatalf("不应导出其他 Bot 的生成内容: %+v", items)
	}
}

func TestImportLegacyArchiveArtifactsDir(t *testing.T) {
	// 旧版归档：manifest 使用 includeArtifacts/counts.artifacts，内容目录为 artifacts/，meta 缺少 kind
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
		HerdrSessionName: "bot-legacy", MemoryNamespace: "bot-legacy",
		CreatedAt: protocol.NewTimestamp(time.Date(2026, 12, 1, 8, 0, 0, 0, time.UTC)),
	}
	manifestJSON, _ := json.Marshal(map[string]any{
		"formatVersion": 1, "exportedAt": "2026-12-01T08:00:00Z", "botId": bot.ID, "botName": bot.Name,
		"includeArtifacts": true, "includeSecrets": false,
		"counts": map[string]any{"memories": 0, "tasks": 0, "surfaces": 0, "schedules": 0, "artifacts": 1, "workspaceFiles": 0},
	})
	botJSON, _ := json.Marshal(bot)
	metaJSON, _ := json.Marshal(map[string]any{
		"id": "legacy-web", "title": "旧网页", "currentVersion": 1,
		"versions":  []map[string]any{{"version": 1, "createdAt": "2026-12-01T08:00:00Z", "entryFile": "index.html", "fileCount": 1, "totalBytes": 11}},
		"createdAt": "2026-12-01T08:00:00Z", "updatedAt": "2026-12-01T08:00:00Z",
	})
	writeEntry("manifest.json", manifestJSON)
	writeEntry("bot.json", botJSON)
	writeEntry("memories.json", []byte("[]"))
	writeEntry("tasks.json", []byte("[]"))
	writeEntry("surfaces.json", []byte("[]"))
	writeEntry("schedules.json", []byte("[]"))
	writeEntry("artifacts/legacy-web/meta.json", metaJSON)
	writeEntry("artifacts/legacy-web/v1/index.html", []byte("<h1>legacy</h1>"))
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzw.Close(); err != nil {
		t.Fatal(err)
	}

	dstStore := store.NewFileStore(filepath.Join(t.TempDir(), "dst"))
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	res, err := Import(context.Background(), Dependencies{Store: dstStore, GeneratedContentStore: dstStore.GeneratedContentStore()}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"}})
	if err != nil {
		t.Fatalf("旧归档导入失败: %v", err)
	}
	if res.Counts.GeneratedContents != 1 {
		t.Fatalf("旧归档导入应兼容计数 1: %+v", res.Counts)
	}
	meta, err := dstStore.GeneratedContentStore().LoadMeta("legacy-web")
	if err != nil || meta.Kind != protocol.GeneratedContentKindWeb {
		t.Fatalf("旧归档网页应迁移为 kind=web: meta=%+v err=%v", meta, err)
	}
	if data, err := os.ReadFile(filepath.Join(dstStore.GeneratedContentStore().Dir(), "legacy-web", "v1", "index.html")); err != nil || string(data) != "<h1>legacy</h1>" {
		t.Fatalf("旧归档网页文件未恢复: err=%v data=%q", err, string(data))
	}
}
