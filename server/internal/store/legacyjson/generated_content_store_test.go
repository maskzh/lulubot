package legacyjson

import (
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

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

func TestGeneratedContentStoreSkipsMetaWithoutKind(t *testing.T) {
	cs := NewGeneratedContentStore(t.TempDir())
	dir := filepath.Join(cs.Dir(), "no-kind")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, GeneratedContentMetaFileName), []byte(`{"id":"no-kind","title":"缺类型","currentVersion":1,"versions":[]}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := cs.LoadMeta("no-kind"); !errors.Is(err, ErrInvalidGeneratedContentKind) {
		t.Fatalf("缺少 kind 的 meta 应按无效内容处理, got %v", err)
	}
	if items := cs.List(""); len(items) != 0 {
		t.Fatalf("缺少 kind 的内容应在列表中被跳过: %+v", items)
	}
}
