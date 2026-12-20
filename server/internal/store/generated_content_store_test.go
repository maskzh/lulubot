package store

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestGeneratedContentStoreMediaCreationAndOpenKind(t *testing.T) {
	cs := NewGeneratedContentStore(t.TempDir())
	botID := "bot-media"
	botName := "Media Bot"
	botIDPtr, botNamePtr := botID, botName
	desc := "完整提示词"
	width, height, duration := 640, 480, 3200
	source := &protocol.GeneratedContentSource{Type: "magpie", Tool: "generate_image", Prompt: desc, Model: "img-model"}

	img1, err := cs.CreateSingleFile(protocol.GeneratedContentKindImage, GeneratedContentMediaParams{
		Data:        []byte("pngbytes"),
		Extension:   ".png",
		MimeType:    "image/png",
		Title:       "猫",
		Description: &desc,
		BotID:       &botIDPtr,
		BotName:     &botNamePtr,
		Source:      source,
		Width:       &width,
		Height:      &height,
	})
	if err != nil {
		t.Fatalf("创建图片失败: %v", err)
	}
	imgIDPattern := regexp.MustCompile(`^img-\d{8}-\d{6}-[0-9a-f]{6}$`)
	if !imgIDPattern.MatchString(img1.ID) || img1.Kind != protocol.GeneratedContentKindImage || img1.CurrentVersion != 1 {
		t.Fatalf("图片内容元数据不符: %+v", img1)
	}
	v := img1.Versions[0]
	if v.EntryFile != "content.png" || v.MimeType == nil || *v.MimeType != "image/png" ||
		v.Width == nil || *v.Width != width || v.Height == nil || *v.Height != height ||
		v.FileCount != 1 || v.TotalBytes != len("pngbytes") {
		t.Fatalf("图片版本元数据不符: %+v", v)
	}
	if img1.Source == nil || img1.Source.Model != "img-model" {
		t.Fatalf("来源信息未保存: %+v", img1.Source)
	}

	// 图片每次生成都是新内容（固定 v1，不复用已有 ID）
	img2, err := cs.CreateSingleFile(protocol.GeneratedContentKindImage, GeneratedContentMediaParams{Data: []byte("pngbytes2"), Extension: "png", Title: "猫2"})
	if err != nil || img2.ID == img1.ID || img2.CurrentVersion != 1 {
		t.Fatalf("第二次生图应为新内容: img1=%s img2=%+v err=%v", img1.ID, img2, err)
	}

	vid, err := cs.CreateSingleFile(protocol.GeneratedContentKindVideo, GeneratedContentMediaParams{
		Data: []byte("mp4bytes"), Extension: ".mp4", MimeType: "video/mp4", Title: "视频", DurationMs: &duration,
	})
	if err != nil {
		t.Fatalf("创建视频失败: %v", err)
	}
	if !strings.HasPrefix(vid.ID, "vid-") || vid.Kind != protocol.GeneratedContentKindVideo || vid.Versions[0].DurationMs == nil || *vid.Versions[0].DurationMs != duration {
		t.Fatalf("视频内容元数据不符: %+v", vid)
	}

	// 扩展类型：kind 为开放字符串，未知非空安全标识可直接创建并保留
	ext, err := cs.CreateSingleFile("model-3d", GeneratedContentMediaParams{Data: []byte("glb"), Extension: "glb", Title: "模型"})
	if err != nil {
		t.Fatalf("创建扩展类型内容失败: %v", err)
	}
	if ext.Kind != "model-3d" || ext.CurrentVersion != 1 || ext.Versions[0].EntryFile != "content.glb" {
		t.Fatalf("扩展类型内容元数据不符: %+v", ext)
	}
	if _, err := cs.CreateSingleFile("Bad Kind", GeneratedContentMediaParams{Data: []byte("x")}); !errors.Is(err, ErrInvalidGeneratedContentKind) {
		t.Fatalf("非法 kind 应返回 ErrInvalidGeneratedContentKind, got %v", err)
	}

	// 列表按 updatedAt 倒序且覆盖所有 kind
	items := cs.List("")
	if len(items) != 4 {
		t.Fatalf("应有 4 条生成内容（覆盖未知 kind）: %+v", items)
	}
	// 按 botId 删除覆盖三类及扩展类型
	meta := cs.List(botID)
	if len(meta) != 1 || meta[0].ID != img1.ID {
		t.Fatalf("按 Bot 过滤结果不符: %+v", meta)
	}
	if deleted := cs.DeleteByBot(botID); deleted != 1 {
		t.Fatalf("DeleteByBot 应删除 1 条, got %d", deleted)
	}
	if len(cs.List(botID)) != 0 {
		t.Fatal("DeleteByBot 后该 Bot 内容应清空")
	}
	// 未知 kind 列表与删除不受影响
	if _, err := cs.LoadMeta(ext.ID); err != nil {
		t.Fatalf("未知 kind 内容不应因类型校验无法读取: %v", err)
	}
	if err := cs.Delete(ext.ID); err != nil {
		t.Fatalf("删除未知 kind 内容失败: %v", err)
	}
}

func TestGeneratedContentStoreMigrateLegacyArtifactsAndMagpie(t *testing.T) {
	root := t.TempDir()
	cs := NewGeneratedContentStore(root)

	// 1. 旧 artifacts/<id>/ 与缺 kind 的 meta
	legacyDir := filepath.Join(root, "artifacts", "old-page")
	for _, ver := range []string{"v1", "v2"} {
		dir := filepath.Join(legacyDir, ver)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "index.html"), []byte("<h1>"+ver+"</h1>"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Date(2026, 12, 1, 8, 30, 0, 0, time.UTC)
	legacyMeta := map[string]any{
		"id": "old-page", "title": "旧网页", "description": "保留说明",
		"currentVersion": 2,
		"versions": []map[string]any{
			{"version": 1, "createdAt": now.Format(time.RFC3339), "entryFile": "index.html", "fileCount": 1, "totalBytes": 10},
			{"version": 2, "createdAt": now.Add(time.Minute).Format(time.RFC3339), "entryFile": "index.html", "fileCount": 1, "totalBytes": 10},
		},
		"createdAt": now.Format(time.RFC3339), "updatedAt": now.Add(time.Minute).Format(time.RFC3339),
	}
	rawMeta, _ := json.Marshal(legacyMeta)
	if err := os.WriteFile(filepath.Join(legacyDir, GeneratedContentMetaFileName), rawMeta, 0o644); err != nil {
		t.Fatal(err)
	}

	// 2. 旧 Bot 工作区 magpie/ 下的图片与视频（保留原文件）
	ws := filepath.Join(root, "bots", "bot-lumi")
	magpieDir := filepath.Join(ws, "magpie")
	if err := os.MkdirAll(magpieDir, 0o755); err != nil {
		t.Fatal(err)
	}
	imgSrc := filepath.Join(magpieDir, "image-20261201-090000.000.png")
	vidSrc := filepath.Join(magpieDir, "video-20261201-091500.000.mp4")
	if err := os.WriteFile(imgSrc, []byte("legacy-png"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(vidSrc, []byte("legacy-mp4"), 0o644); err != nil {
		t.Fatal(err)
	}
	imgTime := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	vidTime := time.Date(2026, 12, 1, 9, 15, 0, 0, time.UTC)
	_ = os.Chtimes(imgSrc, imgTime, imgTime)
	_ = os.Chtimes(vidSrc, vidTime, vidTime)
	// 其他命名文件不应导入
	if err := os.WriteFile(filepath.Join(magpieDir, "media-other.png"), []byte("skip"), 0o644); err != nil {
		t.Fatal(err)
	}

	bot := protocol.Bot{ID: "bot-1", Name: "Lumi", WorkspacePath: ws}
	if err := cs.MigrateGeneratedContents([]protocol.Bot{bot}); err != nil {
		t.Fatalf("迁移失败: %v", err)
	}

	// 旧网页已迁到 generated-content/，补齐 kind:"web"，保留其他字段与 v1/v2
	if fileExists(legacyDir) {
		t.Fatal("迁移后旧 artifacts/<id>/ 目录不应保留")
	}
	migrated, err := cs.LoadMeta("old-page")
	if err != nil {
		t.Fatalf("迁移后读取网页失败: %v", err)
	}
	if migrated.Kind != protocol.GeneratedContentKindWeb || migrated.Title != "旧网页" || migrated.Description == nil || *migrated.Description != "保留说明" ||
		migrated.CurrentVersion != 2 || len(migrated.Versions) != 2 {
		t.Fatalf("迁移后网页元数据不符: %+v", migrated)
	}
	if data, err := os.ReadFile(filepath.Join(cs.Dir(), "old-page", "v1", "index.html")); err != nil || string(data) != "<h1>v1</h1>" {
		t.Fatalf("旧版本目录未完整迁移: err=%v data=%q", err, string(data))
	}

	// magpie 媒体导入为 image/video 内容，反查 Bot，原文件保留且为硬链接
	items := cs.List("")
	var importedImg, importedVid *protocol.GeneratedContentMeta
	for i := range items {
		switch items[i].Kind {
		case protocol.GeneratedContentKindImage:
			importedImg = &items[i]
		case protocol.GeneratedContentKindVideo:
			importedVid = &items[i]
		}
	}
	if importedImg == nil || importedVid == nil {
		t.Fatalf("应导入图片与视频各 1 条: %+v", items)
	}
	if !strings.HasPrefix(importedImg.ID, "img-") || !strings.HasPrefix(importedVid.ID, "vid-") {
		t.Fatalf("导入内容 ID 前缀不符: img=%s vid=%s", importedImg.ID, importedVid.ID)
	}
	if importedImg.Title != "图片 · "+imgTime.Local().Format("01-02 15:04") || importedVid.Title != "视频 · "+vidTime.Local().Format("01-02 15:04") {
		t.Fatalf("导入标题应取文件 mtime 默认文案: img=%q vid=%q", importedImg.Title, importedVid.Title)
	}
	if importedImg.BotID == nil || *importedImg.BotID != bot.ID || importedImg.BotName == nil || *importedImg.BotName != bot.Name {
		t.Fatalf("导入内容应按工作目录反查 Bot: %+v", importedImg)
	}
	if !importedImg.CreatedAt.Time.Equal(imgTime) {
		t.Fatalf("导入内容 createdAt 应取文件 mtime: got=%v want=%v", importedImg.CreatedAt.Time, imgTime)
	}
	imgDst := filepath.Join(cs.Dir(), importedImg.ID, "v1", importedImg.Versions[0].EntryFile)
	if data, err := os.ReadFile(imgDst); err != nil || string(data) != "legacy-png" {
		t.Fatalf("导入图片内容不符: err=%v data=%q", err, string(data))
	}
	srcInfo, err1 := os.Stat(imgSrc)
	dstInfo, err2 := os.Stat(imgDst)
	if err1 != nil || err2 != nil {
		t.Fatalf("原文件与导入文件都应存在: err1=%v err2=%v", err1, err2)
	}
	if !os.SameFile(srcInfo, dstInfo) {
		t.Fatalf("同盘导入应使用硬链接保留原文件")
	}
	if importedImg.Versions[0].MimeType == nil || *importedImg.Versions[0].MimeType != "image/png" {
		t.Fatalf("导入图片 MIME 不符: %+v", importedImg.Versions[0])
	}

	// 幂等：再次迁移不重复导入
	if err := cs.MigrateGeneratedContents([]protocol.Bot{bot}); err != nil {
		t.Fatalf("二次迁移失败: %v", err)
	}
	if got := len(cs.List("")); got != 3 {
		t.Fatalf("二次迁移不应重复导入，期望 3 条实际 %d 条", got)
	}
}

func TestGeneratedContentStoreDeleteByBotCoversAllKinds(t *testing.T) {
	cs := NewGeneratedContentStore(t.TempDir())
	for _, kind := range []string{protocol.GeneratedContentKindImage, protocol.GeneratedContentKindVideo, "custom"} {
		botID := "bot-a"
		if _, err := cs.CreateSingleFile(kind, GeneratedContentMediaParams{Data: []byte("x"), Extension: ".bin", Title: kind, BotID: &botID}); err != nil {
			t.Fatalf("创建 %s 失败: %v", kind, err)
		}
	}
	otherBot := "bot-b"
	if _, err := cs.CreateSingleFile(protocol.GeneratedContentKindImage, GeneratedContentMediaParams{Data: []byte("y"), Extension: ".png", Title: "other", BotID: &otherBot}); err != nil {
		t.Fatalf("创建其他 Bot 内容失败: %v", err)
	}
	if deleted := cs.DeleteByBot("bot-a"); deleted != 3 {
		t.Fatalf("应删除 bot-a 三类内容共 3 条, got %d", deleted)
	}
	if items := cs.List(""); len(items) != 1 || items[0].BotID == nil || *items[0].BotID != otherBot {
		t.Fatalf("不应误删其他 Bot 内容: %+v", items)
	}
}
