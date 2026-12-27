package im

import (
	"context"
	"os"
	"path/filepath"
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
