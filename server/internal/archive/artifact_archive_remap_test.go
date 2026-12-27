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

func TestArchiveImportRemapsArtifactReferencesAndLandsMatchingFiles(t *testing.T) {
	srcRoot := filepath.Join(t.TempDir(), "src")
	srcStore := mustOpenTestStore(t, srcRoot)
	if err := srcStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	ws := filepath.Join(srcRoot, "bots", "bot-map")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: "bot-map", Name: "Map", AgentID: "pi", WorkspacePath: ws,
		MemoryNamespace: "bot-map",
		CreatedAt:       protocol.NewTimestamp(time.Date(2026, 12, 18, 8, 0, 0, 0, time.UTC)),
	}
	if err := srcStore.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	html := "<h1>map</h1>"
	if _, err := srcStore.ArtifactStore().PublishArtifact(store.ArtifactPublishParams{
		ID: "doc-1", Title: "文档", HTML: &html,
		BotID: &bot.ID, BotName: &bot.Name,
		Files: map[string][]byte{"pic.bin": {1, 2, 3, 4}},
	}); err != nil {
		t.Fatal(err)
	}
	now := protocol.NewTimestamp(time.Date(2026, 12, 18, 9, 0, 0, 0, time.UTC))
	task := protocol.DispatchTask{
		ID: "task-map", BotID: bot.ID, BotName: bot.Name, Prompt: "生成", ThreadID: bot.ID,
		Status: protocol.TaskStatusCompleted, CreatedAt: now,
		Reply: &protocol.TaskReply{
			Text:      "结果 [网页](artifact://doc-1) 与 artifact://doc-1/v1/pic.bin",
			CreatedAt: now,
		},
		PostReplies: []protocol.TaskReply{{
			Text:      "补充 artifact://doc-1/v1/index.html",
			CreatedAt: now,
		}},
		FollowUps: []protocol.TaskFollowUp{},
		Steps:     []protocol.TaskStep{},
	}
	if err := srcStore.UpsertThread(importedDefaultThread(bot, time.Date(2026, 12, 18, 8, 0, 0, 0, time.UTC))); err != nil {
		t.Fatal(err)
	}
	if err := srcStore.UpsertTask(task); err != nil {
		t.Fatal(err)
	}
	title := "标题 artifact://doc-1"
	imReply := "飞书回复 artifact://doc-1/v1/pic.bin"
	taskID := task.ID
	surface := protocol.BotSurface{
		ID: "surf-map", BotID: bot.ID, ThreadID: bot.ID, TaskID: &taskID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		Title: &title, IMReplyText: &imReply,
		Data: map[string]protocol.A2UIValue{
			"nested": protocol.A2UIObject(map[string]protocol.A2UIValue{
				"link": protocol.A2UIString("artifact://doc-1/v1/pic.bin"),
			}),
			"list": protocol.A2UIArray(
				protocol.A2UIString("artifact://doc-1"),
				protocol.A2UIString("plain"),
			),
		},
		Components: []map[string]protocol.A2UIValue{{
			"id":        protocol.A2UIString("img"),
			"component": protocol.A2UIString("Image"),
			"url":       protocol.A2UIString("artifact://doc-1"),
		}},
		CreatedAt: now, UpdatedAt: now,
	}
	if err := srcStore.UpsertSurface(surface); err != nil {
		t.Fatal(err)
	}

	var buf bytes.Buffer
	if _, err := Export(context.Background(), Dependencies{
		Store: srcStore, ArtifactStore: srcStore.ArtifactStore(),
	}, bot.ID, &buf, ExportOptions{IncludeArtifacts: true}); err != nil {
		t.Fatalf("导出失败: %v", err)
	}

	dstRoot := filepath.Join(t.TempDir(), "dst")
	dstStore := mustOpenTestStore(t, dstRoot)
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{
		{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
	}); err != nil {
		t.Fatal(err)
	}
	// 目标服已有其他 Bot 的同 ID 制品，导入时必须冲突分配新 ID 并重映射引用
	otherBot := "bot-other"
	otherHTML := "<h1>other</h1>"
	if _, err := dstStore.ArtifactStore().PublishArtifact(store.ArtifactPublishParams{
		ID: "doc-1", Title: "其他", HTML: &otherHTML, BotID: &otherBot,
	}); err != nil {
		t.Fatal(err)
	}

	res, err := Import(context.Background(), Dependencies{
		Store: dstStore, ArtifactStore: dstStore.ArtifactStore(),
	}, bytes.NewReader(buf.Bytes()), ImportOptions{
		Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"},
	})
	if err != nil {
		t.Fatalf("导入失败: %v", err)
	}
	if res.ArtifactIDMapping["doc-1"] != "doc-1-2" {
		t.Fatalf("冲突制品应映射为 doc-1-2，实际 %+v", res.ArtifactIDMapping)
	}
	if _, err := dstStore.ArtifactStore().LoadMeta("doc-1-2"); err != nil {
		t.Fatalf("重映射后的制品未落盘: %v", err)
	}
	meta, err := dstStore.ArtifactStore().LoadMeta("doc-1")
	if err != nil || meta.BotID == nil || *meta.BotID != otherBot {
		t.Fatalf("原有其他 Bot 的同 ID 制品不应被覆盖: meta=%+v err=%v", meta, err)
	}
	if data, err := os.ReadFile(mustResolveArtifactFile(t, dstStore.ArtifactStore(), "doc-1-2", "pic.bin")); err != nil || bytes.Equal(data, []byte{1, 2, 3, 4}) == false {
		t.Fatalf("重映射后的制品子文件内容不符: data=%v err=%v", data, err)
	}

	assertMappedState := func(botID, mappedID string, checkTaskIDs bool) {
		t.Helper()
		var foundTask *protocol.DispatchTask
		for _, item := range dstStore.LoadTasks() {
			if item.BotID != botID {
				continue
			}
			if !checkTaskIDs || item.ID == "task-map" {
				cp := item
				foundTask = &cp
				break
			}
		}
		if foundTask == nil {
			t.Fatalf("未找到导入任务 (bot=%s)", botID)
		}
		wantReply := "结果 [网页](artifact://" + mappedID + ") 与 artifact://" + mappedID + "/v1/pic.bin"
		if foundTask.Reply == nil || foundTask.Reply.Text != wantReply {
			t.Fatalf("任务回复引用未重映射：want %q got %+v", wantReply, foundTask.Reply)
		}
		if len(foundTask.PostReplies) != 1 || foundTask.PostReplies[0].Text != "补充 artifact://"+mappedID+"/v1/index.html" {
			t.Fatalf("任务追加回复引用未重映射：%+v", foundTask.PostReplies)
		}

		var foundSurface *protocol.BotSurface
		for _, item := range dstStore.LoadSurfaces() {
			if item.BotID != botID {
				continue
			}
			if !checkTaskIDs || item.ID == "surf-map" {
				cp := item
				foundSurface = &cp
				break
			}
		}
		if foundSurface == nil {
			t.Fatalf("未找到导入卡片 (bot=%s)", botID)
		}
		if foundSurface.Title == nil || *foundSurface.Title != "标题 artifact://"+mappedID {
			t.Fatalf("卡片标题引用未重映射：%v", foundSurface.Title)
		}
		if foundSurface.IMReplyText == nil || *foundSurface.IMReplyText != "飞书回复 artifact://"+mappedID+"/v1/pic.bin" {
			t.Fatalf("卡片 IM 回复引用未重映射：%v", foundSurface.IMReplyText)
		}
		nested := foundSurface.Data["nested"].Object["link"]
		if nested.Kind != protocol.A2UIKindString || nested.Str != "artifact://"+mappedID+"/v1/pic.bin" {
			t.Fatalf("卡片 Data 嵌套引用未重映射：%+v", nested)
		}
		list := foundSurface.Data["list"].Array
		if len(list) != 2 || list[0].Str != "artifact://"+mappedID || list[1].Str != "plain" {
			t.Fatalf("卡片 Data 数组引用未重映射：%+v", list)
		}
		imgURL := foundSurface.Components[0]["url"]
		if imgURL.Kind != protocol.A2UIKindString || imgURL.Str != "artifact://"+mappedID {
			t.Fatalf("卡片组件引用未重映射：%+v", imgURL)
		}
	}
	assertMappedState(bot.ID, "doc-1-2", true)

	// clone 模式：目标已存在 doc-1 与 doc-1-2，应分配 doc-1-3 并按同一映射重映射与落盘
	cloneRes, err := Import(context.Background(), Dependencies{
		Store: dstStore, ArtifactStore: dstStore.ArtifactStore(),
	}, bytes.NewReader(buf.Bytes()), ImportOptions{
		Mode: ImportModeClone, InstalledAgentIDs: []string{"pi"},
	})
	if err != nil {
		t.Fatalf("Clone 导入失败: %v", err)
	}
	if cloneRes.ArtifactIDMapping["doc-1"] != "doc-1-3" {
		t.Fatalf("Clone 制品应映射为 doc-1-3，实际 %+v", cloneRes.ArtifactIDMapping)
	}
	if _, err := dstStore.ArtifactStore().LoadMeta("doc-1-3"); err != nil {
		t.Fatalf("Clone 重映射制品未落盘: %v", err)
	}
	if data, err := os.ReadFile(mustResolveArtifactFile(t, dstStore.ArtifactStore(), "doc-1-3", "pic.bin")); err != nil || len(data) != 4 {
		t.Fatalf("Clone 重映射制品子文件异常: data=%v err=%v", data, err)
	}
	assertMappedState(cloneRes.Bot.ID, "doc-1-3", false)
}

func mustResolveArtifactFile(t *testing.T, artifacts *store.ArtifactStore, id, file string) string {
	t.Helper()
	path, _, err := artifacts.ResolveFile(id, nil, file)
	if err != nil {
		t.Fatalf("解析制品 %s/%s 失败: %v", id, file, err)
	}
	return path
}

func TestArchiveImportRejectsUnknownDisabledToolGroups(t *testing.T) {
	for _, bad := range []string{"magpieImage", "magpieVideo", "future_group"} {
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
		bot := map[string]any{
			"id": "bot-bad-tools", "name": "BadTools", "agentId": "pi",
			"workspacePath": "/tmp/bot-bad-tools", "memoryNamespace": "bot-bad-tools",
			"createdAt": "2026-12-01T08:00:00Z", "disabledToolGroups": []string{bad},
		}
		manifest := map[string]any{
			"formatVersion": FormatVersion, "exportedAt": "2026-12-01T08:00:00Z",
			"botId": "bot-bad-tools", "botName": "BadTools", "includeSecrets": false,
			"counts": map[string]any{"memories": 0, "tasks": 0, "surfaces": 0, "schedules": 0, "artifacts": 0, "workspaceFiles": 0},
		}
		manifestJSON, _ := json.Marshal(manifest)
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
		if err := dstStore.SaveAgents([]protocol.ExternalAgent{
			{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
		}); err != nil {
			t.Fatal(err)
		}
		_, err := Import(context.Background(), Dependencies{
			Store: dstStore, ArtifactStore: dstStore.ArtifactStore(),
		}, bytes.NewReader(buf.Bytes()), ImportOptions{
			Mode: ImportModeRestore, InstalledAgentIDs: []string{"pi"},
		})
		if !errors.Is(err, ErrInvalidArchive) || !strings.Contains(err.Error(), "未知工具组") {
			t.Fatalf("未知或旧名工具组 %q 归档应在解码阶段 fail-closed，实际 %v", bad, err)
		}
		if len(dstStore.LoadBots()) != 0 {
			t.Fatalf("拒绝导入后不应写入 Bot (%s)", bad)
		}
	}
}
