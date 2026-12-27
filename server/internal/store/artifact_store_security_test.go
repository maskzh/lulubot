package store

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestIsSafeRelativePathStrictSegments(t *testing.T) {
	for _, bad := range []string{
		"", ".", "..", "a//b", "a/./b", "a/../b", "a/b/", "/abs", "../x", "a\\b", "a\x00b", "C:foo", "C:/foo", "c:\\foo",
	} {
		if IsSafeRelativePath(bad) {
			t.Fatalf("非法相对路径 %q 不应通过", bad)
		}
	}
	for _, good := range []string{"index.html", "assets/app.js", "a.b/c_d.png", "中文/图片.png"} {
		if !IsSafeRelativePath(good) {
			t.Fatalf("合法相对路径 %q 应通过", good)
		}
	}
}

func TestArtifactStoreRejectsSymlinkEscapeOnCreate(t *testing.T) {
	outside := t.TempDir()
	victim := filepath.Join(outside, "victim.txt")
	if err := os.WriteFile(victim, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}

	// 1. 版本目录内的子目录是软链：写盘必须拒绝且不能写到软链目标之外
	root1 := t.TempDir()
	art1 := NewArtifactStore(root1)
	versionDir := filepath.Join(art1.Dir(), "web-link", "v1")
	if err := os.MkdirAll(versionDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(versionDir, "sub")); err != nil {
		t.Fatal(err)
	}
	html := "<h1>evil</h1>"
	_, err := art1.PublishArtifact(ArtifactPublishParams{
		ID: "web-link", Title: "evil", HTML: &html, Files: map[string][]byte{"sub/evil.txt": []byte("pwn")},
	})
	if !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链子目录应返回 ErrInvalidArtifactPath，实际 %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(outside, "evil.txt")); !os.IsNotExist(statErr) {
		t.Fatalf("越界文件不应写入软链目标: %v", statErr)
	}

	// 2. 目标文件本身是软链：拒绝覆盖目标
	root2 := t.TempDir()
	art2 := NewArtifactStore(root2)
	versionDir2 := filepath.Join(art2.Dir(), "web-file", "v1")
	if err := os.MkdirAll(versionDir2, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, filepath.Join(versionDir2, "index.html")); err != nil {
		t.Fatal(err)
	}
	_, err = art2.PublishArtifact(ArtifactPublishParams{ID: "web-file", Title: "evil", HTML: &html})
	if !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链目标文件应返回 ErrInvalidArtifactPath，实际 %v", err)
	}
	if data, readErr := os.ReadFile(victim); readErr != nil || string(data) != "keep" {
		t.Fatalf("软链目标不应被覆盖: data=%q err=%v", data, readErr)
	}

	// 3. 制品 ID 目录本身是软链：拒绝创建、读取、解析与删除，且不触碰软链目标
	outsideID := filepath.Join(outside, "escape-id")
	if err := os.MkdirAll(filepath.Join(outsideID, "v1"), 0o755); err != nil {
		t.Fatal(err)
	}
	meta := protocol.ArtifactMeta{
		ID: "escape-id", Kind: protocol.ArtifactKindWeb, Title: "escape", CurrentVersion: 1,
		Versions:  []protocol.ArtifactVersion{{Version: 1, EntryFile: "index.html", FileCount: 1, TotalBytes: 2}},
		CreatedAt: protocol.NowTimestamp(), UpdatedAt: protocol.NowTimestamp(),
	}
	metaBytes, err := json.Marshal(meta)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outsideID, ArtifactMetaFileName), metaBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outsideID, "v1", "index.html"), []byte("hi"), 0o644); err != nil {
		t.Fatal(err)
	}
	root3 := t.TempDir()
	art3 := NewArtifactStore(root3)
	if err := os.MkdirAll(art3.Dir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideID, filepath.Join(art3.Dir(), "escape-id")); err != nil {
		t.Fatal(err)
	}
	if _, err := art3.LoadMeta("escape-id"); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链 ID 目录的 LoadMeta 应拒绝，实际 %v", err)
	}
	if _, _, err := art3.ResolveFile("escape-id", nil, "index.html"); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链 ID 目录的 ResolveFile 应拒绝，实际 %v", err)
	}
	if _, err := art3.ResolveArtifactURI("artifact://escape-id/v1/index.html"); err == nil {
		t.Fatal("软链 ID 目录的 ResolveArtifactURI 应拒绝")
	}
	if _, err := art3.ListFiles("escape-id", nil); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链 ID 目录的 ListFiles 应拒绝，实际 %v", err)
	}
	if err := art3.Delete("escape-id"); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链 ID 目录的 Delete 应拒绝，实际 %v", err)
	}
	if data, err := os.ReadFile(filepath.Join(outsideID, "v1", "index.html")); err != nil || string(data) != "hi" {
		t.Fatalf("软链目标不应被删除或修改: data=%q err=%v", data, err)
	}
	_, err = art3.PublishArtifact(ArtifactPublishParams{ID: "escape-id", Title: "evil", HTML: &html})
	if !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("向软链 ID 目录发布应拒绝，实际 %v", err)
	}
}

func TestArtifactStoreRejectsSymlinkVersionAndFileOnRead(t *testing.T) {
	outside := t.TempDir()
	outsideVersion := filepath.Join(outside, "outside-version")
	if err := os.MkdirAll(outsideVersion, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outsideVersion, "content.png"), []byte("outside"), 0o644); err != nil {
		t.Fatal(err)
	}

	// 版本目录软链：拒绝 ResolveFile / ListFiles
	art := NewArtifactStore(t.TempDir())
	meta, err := art.CreateSingleFile(protocol.ArtifactKindImage, ArtifactMediaParams{Data: []byte("inside"), Extension: ".png", Title: "图"})
	if err != nil {
		t.Fatal(err)
	}
	v1Dir := filepath.Join(art.Dir(), meta.ID, "v1")
	if err := os.RemoveAll(v1Dir); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideVersion, v1Dir); err != nil {
		t.Fatal(err)
	}
	if _, _, err := art.ResolveFile(meta.ID, nil, ""); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链版本目录 ResolveFile 应拒绝，实际 %v", err)
	}
	if _, err := art.ListFiles(meta.ID, nil); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链版本目录 ListFiles 应拒绝，实际 %v", err)
	}

	// 目标文件软链（在真实版本目录内）：拒绝 ResolveFile，ListFiles 不得列出软链文件
	art2 := NewArtifactStore(t.TempDir())
	meta2, err := art2.CreateSingleFile(protocol.ArtifactKindImage, ArtifactMediaParams{Data: []byte("inside"), Extension: ".png", Title: "图"})
	if err != nil {
		t.Fatal(err)
	}
	filePath := filepath.Join(art2.Dir(), meta2.ID, "v1", "content.png")
	if err := os.Remove(filePath); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(outsideVersion, "content.png"), filePath); err != nil {
		t.Fatal(err)
	}
	if _, _, err := art2.ResolveFile(meta2.ID, nil, ""); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链目标文件 ResolveFile 应拒绝，实际 %v", err)
	}
	files, err := art2.ListFiles(meta2.ID, nil)
	if err != nil {
		t.Fatalf("ListFiles 应跳过软链文件而非报错: %v", err)
	}
	if len(files) != 0 {
		t.Fatalf("ListFiles 不应列出软链文件: %v", files)
	}
}

func TestOpenRejectsSymlinkOrNonDirectoryArtifactDirs(t *testing.T) {
	targetDir := t.TempDir()
	cases := []struct {
		name  string
		setup func(root string) error
		want  string
	}{
		{
			name: "artifacts 目录为软链",
			setup: func(root string) error {
				return os.Symlink(targetDir, filepath.Join(root, ArtifactsDirName))
			},
			want: "符号链接",
		},
		{
			name: "artifacts 目录为悬空软链",
			setup: func(root string) error {
				return os.Symlink(filepath.Join(root, "does-not-exist"), filepath.Join(root, ArtifactsDirName))
			},
			want: "符号链接",
		},
		{
			name: "artifacts 为普通文件",
			setup: func(root string) error {
				return os.WriteFile(filepath.Join(root, ArtifactsDirName), []byte("not a dir"), 0o644)
			},
			want: "不是目录",
		},
		{
			name: "generated-content 目录为软链",
			setup: func(root string) error {
				return os.Symlink(targetDir, filepath.Join(root, legacyArtifactDirName))
			},
			want: "符号链接",
		},
		{
			name: "generated-content 目录为悬空软链",
			setup: func(root string) error {
				return os.Symlink(filepath.Join(root, "does-not-exist"), filepath.Join(root, legacyArtifactDirName))
			},
			want: "符号链接",
		},
		{
			name: "generated-content 为普通文件",
			setup: func(root string) error {
				return os.WriteFile(filepath.Join(root, legacyArtifactDirName), []byte("not a dir"), 0o644)
			},
			want: "不是目录",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			if err := tc.setup(root); err != nil {
				t.Fatal(err)
			}
			_, err := Open(root)
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("应拒绝启动并包含 %q，实际 %v", tc.want, err)
			}
			if _, statErr := os.Stat(filepath.Join(root, "state", SQLiteDBFileName)); !os.IsNotExist(statErr) {
				t.Fatalf("拒绝启动时不得创建数据库: %v", statErr)
			}
		})
	}
}
