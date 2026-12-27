package im

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestResolveLocalImagePathSupportsArtifactURI(t *testing.T) {
	home := t.TempDir()
	t.Setenv(store.HomeEnvName, home)
	artifactStore := store.NewArtifactStore(home)
	meta, err := artifactStore.CreateSingleFile(protocol.ArtifactKindImage, store.ArtifactMediaParams{
		Data: []byte("pngbytes"), Extension: ".png", MimeType: "image/png", Title: "图",
	})
	if err != nil {
		t.Fatalf("创建图片制品失败: %v", err)
	}
	want := filepath.Join(artifactStore.Dir(), meta.ID, "v1", "content.png")
	if resolved, err := filepath.EvalSymlinks(want); err == nil {
		want = resolved
	}
	for _, raw := range []string{
		"artifact://" + meta.ID,
		"artifact://" + meta.ID + "/v1",
		"artifact://" + meta.ID + "/v1/content.png",
	} {
		got, ok := ResolveLocalImagePath(raw)
		if !ok || got != want {
			t.Fatalf("解析 %s 应得到 %s，实际 ok=%v path=%q", raw, want, ok, got)
		}
	}
	if _, ok := ResolveLocalImagePath("artifact://Bad ID"); ok {
		t.Fatal("非法制品引用不应解析成功")
	}
}

func TestResolveMarkdownImagesUploadsArtifactURI(t *testing.T) {
	home := t.TempDir()
	t.Setenv(store.HomeEnvName, home)
	artifactStore := store.NewArtifactStore(home)
	meta, err := artifactStore.CreateSingleFile(protocol.ArtifactKindImage, store.ArtifactMediaParams{
		Data: []byte("pngbytes"), Extension: ".png", MimeType: "image/png", Title: "图",
	})
	if err != nil {
		t.Fatalf("创建图片制品失败: %v", err)
	}
	markdown := "![图](artifact://" + meta.ID + ")"
	var uploadedPath string
	out := ResolveMarkdownImages(context.Background(), markdown, func(_ context.Context, localPath string) (string, error) {
		uploadedPath = localPath
		if _, err := os.Stat(localPath); err != nil {
			return "", err
		}
		return "img_test_key", nil
	})
	if out != "![图](img_test_key)" {
		t.Fatalf("Markdown 制品图片应替换为 image_key，实际 %q", out)
	}
	expectedPath := filepath.Join(artifactStore.Dir(), meta.ID, "v1", "content.png")
	if resolved, err := filepath.EvalSymlinks(expectedPath); err == nil {
		expectedPath = resolved
	}
	if uploadedPath != expectedPath {
		t.Fatalf("上传路径应为制品库文件，实际 %q", uploadedPath)
	}
}

func TestResolveSurfaceImageKeysUploadsArtifactURI(t *testing.T) {
	home := t.TempDir()
	t.Setenv(store.HomeEnvName, home)
	artifactStore := store.NewArtifactStore(home)
	meta, err := artifactStore.CreateSingleFile(protocol.ArtifactKindImage, store.ArtifactMediaParams{
		Data: []byte("pngbytes"), Extension: ".png", MimeType: "image/png", Title: "图",
	})
	if err != nil {
		t.Fatalf("创建图片制品失败: %v", err)
	}
	rawURL := "artifact://" + meta.ID
	surface := protocol.BotSurface{
		ID: "surface-a2ui-image", BotID: "bot-1", ThreadID: "bot-1",
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		Data: map[string]protocol.A2UIValue{
			"cover": protocol.A2UIString(rawURL),
		},
		Components: []map[string]protocol.A2UIValue{
			{"id": protocol.A2UIString("root"), "component": protocol.A2UIString("Column"), "children": protocol.A2UIArray(protocol.A2UIString("img"))},
			{
				"id":        protocol.A2UIString("img"),
				"component": protocol.A2UIString("Image"),
				"url":       protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/cover")}),
			},
		},
	}
	urls := ExtractSurfaceImageURLs(surface)
	if len(urls) != 1 || urls[0] != rawURL {
		t.Fatalf("A2UI Image 应解析出制品引用，实际 %v", urls)
	}
	var uploadedPath string
	keys := ResolveSurfaceImageKeys(context.Background(), surface, func(_ context.Context, localPath string) (string, error) {
		uploadedPath = localPath
		if _, err := os.Stat(localPath); err != nil {
			return "", err
		}
		return "img_a2ui_artifact_key", nil
	})
	if keys[rawURL] != "img_a2ui_artifact_key" {
		t.Fatalf("A2UI Image 制品引用应解析并上传，实际 keys=%v", keys)
	}
	expectedPath := filepath.Join(artifactStore.Dir(), meta.ID, "v1", "content.png")
	if resolved, err := filepath.EvalSymlinks(expectedPath); err == nil {
		expectedPath = resolved
	}
	if uploadedPath != expectedPath {
		t.Fatalf("上传路径应为制品库文件，实际 %q", uploadedPath)
	}
	cardJSON, err := TranslateA2UIToJSON(surface, keys)
	if err != nil {
		t.Fatalf("转译 A2UI 卡片失败: %v", err)
	}
	var card map[string]any
	if err := json.Unmarshal([]byte(cardJSON), &card); err != nil {
		t.Fatalf("卡片 JSON 解析失败: %v", err)
	}
	if !strings.Contains(cardJSON, "img_a2ui_artifact_key") {
		t.Fatalf("卡片应使用上传后的 image_key: %s", cardJSON)
	}
}
