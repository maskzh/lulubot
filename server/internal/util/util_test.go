package util

import (
	"os"
	"path/filepath"
	"regexp"
	"testing"
)

func TestWriteFileAtomic(t *testing.T) {
	assertWriteFileAtomic(t, WriteFileAtomic)
}

// TestWriteFileAtomicDurable 覆盖真实 renameio 持久写入路径（含 fsync）。
func TestWriteFileAtomicDurable(t *testing.T) {
	assertWriteFileAtomic(t, writeFileAtomicDurable)
}

// assertWriteFileAtomic 校验原子写入的内容、权限与无临时文件残留。
func assertWriteFileAtomic(t *testing.T, writeFn func(string, []byte, os.FileMode) error) {
	t.Helper()
	dir := t.TempDir()
	target := filepath.Join(dir, "nested", "secret.txt")
	if err := writeFn(target, []byte("hello"), 0o600); err != nil {
		t.Fatalf("WriteFileAtomic 写入失败: %v", err)
	}
	data, err := os.ReadFile(target)
	if err != nil {
		t.Fatalf("读取目标文件失败: %v", err)
	}
	if string(data) != "hello" {
		t.Fatalf("内容不符: got %q, want %q", string(data), "hello")
	}
	info, err := os.Stat(target)
	if err != nil {
		t.Fatalf("Stat 失败: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("文件权限不符: got %o, want 600", perm)
	}
	// 覆盖写入并检查目录无残留临时文件
	if err := writeFn(target, []byte("updated"), 0o644); err != nil {
		t.Fatalf("覆盖写入失败: %v", err)
	}
	data, _ = os.ReadFile(target)
	if string(data) != "updated" {
		t.Fatalf("覆盖内容不符: got %q", string(data))
	}
	entries, err := os.ReadDir(filepath.Dir(target))
	if err != nil {
		t.Fatalf("读取目录失败: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != "secret.txt" {
		t.Fatalf("存在残留临时文件: %v", entries)
	}
}

func TestNewUUIDAndRandomHex(t *testing.T) {
	uuidRe := regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)
	u1 := NewUUID()
	u2 := NewUUID()
	if !uuidRe.MatchString(u1) || !uuidRe.MatchString(u2) {
		t.Fatalf("UUID 格式非法: %q / %q", u1, u2)
	}
	if u1 == u2 {
		t.Fatalf("两次生成的 UUID 不应相同: %q", u1)
	}
	hexRe := regexp.MustCompile(`^[0-9a-f]{32}$`)
	h := RandomHex(16)
	if !hexRe.MatchString(h) {
		t.Fatalf("RandomHex(16) 格式非法: %q", h)
	}
	if got := RandomHex(0); got != "" {
		t.Fatalf("RandomHex(0) 应为空字符串: got %q", got)
	}
}
