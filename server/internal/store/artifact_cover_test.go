package store

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func testJPEG(marker byte) []byte {
	return []byte{0xFF, 0xD8, 0xFF, 0xE0, marker, 0xFF, 0xD9}
}

func publishCoverTestWeb(t *testing.T, cs *ArtifactStore, id string) protocol.ArtifactMeta {
	t.Helper()
	html := "<h1>" + id + "</h1>"
	meta, err := cs.PublishArtifact(ArtifactPublishParams{ID: id, Title: id, HTML: &html})
	if err != nil {
		t.Fatalf("发布网页失败: %v", err)
	}
	return meta
}

func TestArtifactStoreSaveCoverPersistsMetaWithoutTouchingUpdatedAt(t *testing.T) {
	cs := NewArtifactStore(t.TempDir())
	meta := publishCoverTestWeb(t, cs, "calc")
	originalUpdatedAt := meta.UpdatedAt
	originalCreatedAt := meta.CreatedAt
	coverData := testJPEG(0x01)

	saved, err := cs.SaveCover(meta.ID, 1, coverData)
	if err != nil || !saved {
		t.Fatalf("首次保存封面应成功: saved=%v err=%v", saved, err)
	}
	coverPath, err := cs.ResolveCover(meta.ID, 1)
	if err != nil {
		t.Fatalf("解析封面失败: %v", err)
	}
	disk, err := os.ReadFile(coverPath)
	if err != nil || !bytes.Equal(disk, coverData) {
		t.Fatalf("封面落盘内容不符: data=%v err=%v", disk, err)
	}

	loaded, err := cs.LoadMeta(meta.ID)
	if err != nil {
		t.Fatalf("读取 meta 失败: %v", err)
	}
	if len(loaded.Versions) != 1 || !loaded.Versions[0].HasCover {
		t.Fatalf("meta 应标记 hasCover: %+v", loaded.Versions)
	}
	if !loaded.UpdatedAt.Time.Truncate(time.Second).Equal(originalUpdatedAt.Time.Truncate(time.Second)) || !loaded.CreatedAt.Time.Truncate(time.Second).Equal(originalCreatedAt.Time.Truncate(time.Second)) {
		t.Fatalf("保存封面不应修改时间戳: updatedAt=%v createdAt=%v", loaded.UpdatedAt, loaded.CreatedAt)
	}
	if loaded.Versions[0].FileCount != meta.Versions[0].FileCount || loaded.Versions[0].TotalBytes != meta.Versions[0].TotalBytes {
		t.Fatalf("封面不应污染版本文件统计: %+v", loaded.Versions[0])
	}
	files, err := cs.ListFiles(meta.ID, nil)
	if err != nil {
		t.Fatalf("列举文件失败: %v", err)
	}
	if len(files) != 1 || files[0] != ArtifactEntryFileName {
		t.Fatalf("ListFiles 不应包含封面: %+v", files)
	}

	// 先写先赢：二次上传不同内容不覆盖、不改写 meta，返回 (false, nil)
	second := testJPEG(0x02)
	saved, err = cs.SaveCover(meta.ID, 1, second)
	if err != nil || saved {
		t.Fatalf("重复保存封面应幂等跳过: saved=%v err=%v", saved, err)
	}
	disk, _ = os.ReadFile(coverPath)
	if !bytes.Equal(disk, coverData) {
		t.Fatal("重复保存不应覆盖已有封面")
	}
	loadedAgain, _ := cs.LoadMeta(meta.ID)
	if !loadedAgain.UpdatedAt.Time.Truncate(time.Second).Equal(originalUpdatedAt.Time.Truncate(time.Second)) {
		t.Fatalf("重复保存不应改写 meta.UpdatedAt: %v", loadedAgain.UpdatedAt)
	}
}

func TestArtifactStoreSaveCoverValidatesInput(t *testing.T) {
	cs := NewArtifactStore(t.TempDir())
	meta := publishCoverTestWeb(t, cs, "calc")
	image, err := cs.CreateSingleFile(protocol.ArtifactKindImage, ArtifactMediaParams{Data: []byte("png"), Extension: ".png", Title: "图"})
	if err != nil {
		t.Fatalf("创建图片失败: %v", err)
	}

	if _, err := cs.SaveCover("Bad ID", 1, testJPEG(1)); !errors.Is(err, ErrInvalidArtifactID) {
		t.Fatalf("非法 ID 应拒绝: %v", err)
	}
	if _, err := cs.SaveCover(meta.ID, 0, testJPEG(1)); !errors.Is(err, ErrInvalidArtifactCover) {
		t.Fatalf("version <= 0 应拒绝: %v", err)
	}
	if _, err := cs.SaveCover(meta.ID, 1, nil); !errors.Is(err, ErrInvalidArtifactCover) {
		t.Fatalf("空封面应拒绝: %v", err)
	}
	if _, err := cs.SaveCover(meta.ID, 1, bytes.Repeat([]byte{0xFF}, ArtifactMaxCoverBytes+1)); !errors.Is(err, ErrArtifactLimitExceeded) {
		t.Fatalf("超大封面应拒绝: %v", err)
	}
	if _, err := cs.SaveCover(meta.ID, 1, []byte("PNG")); !errors.Is(err, ErrInvalidArtifactCover) {
		t.Fatalf("非 JPEG 魔数应拒绝: %v", err)
	}
	if _, err := cs.SaveCover("missing", 1, testJPEG(1)); !errors.Is(err, ErrArtifactNotFound) {
		t.Fatalf("不存在的制品应返回 ErrArtifactNotFound: %v", err)
	}
	if _, err := cs.SaveCover(meta.ID, 2, testJPEG(1)); !errors.Is(err, ErrArtifactVersionNotFound) {
		t.Fatalf("不存在的版本应返回 ErrArtifactVersionNotFound: %v", err)
	}
	if _, err := cs.SaveCover(image.ID, 1, testJPEG(1)); !errors.Is(err, ErrInvalidArtifactKind) {
		t.Fatalf("非网页制品应拒绝封面: %v", err)
	}
	if _, err := cs.ResolveCover(meta.ID, 1); !errors.Is(err, ErrArtifactNotFound) {
		t.Fatalf("未保存封面时 ResolveCover 应返回 ErrArtifactNotFound: %v", err)
	}
	if _, err := cs.ResolveCover(meta.ID, 0); !errors.Is(err, ErrInvalidArtifactCover) {
		t.Fatalf("ResolveCover version <= 0 应拒绝: %v", err)
	}
}

func TestArtifactStoreCoverRejectsSymlinkEscapeAndDeleteCleansUp(t *testing.T) {
	cs := NewArtifactStore(t.TempDir())
	meta := publishCoverTestWeb(t, cs, "calc")

	// covers 目录是软链：保存与解析都应拒绝且不写入软链目标
	outside := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(cs.Dir(), meta.ID, artifactCoversDirName)); err != nil {
		t.Fatal(err)
	}
	if _, err := cs.SaveCover(meta.ID, 1, testJPEG(1)); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链 covers 目录应拒绝写入: %v", err)
	}
	if entries, _ := os.ReadDir(outside); len(entries) != 0 {
		t.Fatalf("不应写入软链目标: %v", entries)
	}
	if _, err := cs.ResolveCover(meta.ID, 1); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链 covers 目录应拒绝解析: %v", err)
	}

	// 正常保存后 Delete 连带清理封面
	cs2 := NewArtifactStore(t.TempDir())
	meta2 := publishCoverTestWeb(t, cs2, "calc")
	if saved, err := cs2.SaveCover(meta2.ID, 1, testJPEG(3)); err != nil || !saved {
		t.Fatalf("保存封面失败: saved=%v err=%v", saved, err)
	}
	coverPath, err := cs2.ResolveCover(meta2.ID, 1)
	if err != nil {
		t.Fatalf("解析封面失败: %v", err)
	}
	if err := cs2.Delete(meta2.ID); err != nil {
		t.Fatalf("删除制品失败: %v", err)
	}
	if _, err := os.Stat(coverPath); !os.IsNotExist(err) {
		t.Fatalf("删除制品应连带清理封面: %v", err)
	}
}
