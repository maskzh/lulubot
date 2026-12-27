//go:build !windows

package util

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/google/renameio/v2"
)

// 文件写入默认目录权限常量。
const (
	// defaultDirPerm 创建缺失父目录时使用的默认目录权限。
	defaultDirPerm os.FileMode = 0o755
	// atomicTempPattern 测试快速路径在同目录创建临时文件的文件名模式。
	atomicTempPattern = ".lulubot-atomic-*"
)

// WriteFileAtomic 通过 renameio 原子写入目标文件（同目录临时文件 + 静态权限 + fsync + rename），避免半写入损坏。
// 若目标父目录已存在则保留其原有权限；不存在时按 0755 自动创建。
// 仅在 go test 编译的测试二进制（testing.Testing）中跳过昂贵的 fsync，改用同目录临时文件 + 静态权限 + 原子 rename；
// 生产运行时始终走 writeFileAtomicDurable 的真实持久写入路径。
func WriteFileAtomic(path string, data []byte, perm os.FileMode) error {
	if testing.Testing() {
		return writeFileAtomicFast(path, data, perm)
	}
	return writeFileAtomicDurable(path, data, perm)
}

// writeFileAtomicDurable 通过 renameio 执行完整持久化原子写入（含 fsync），生产路径与测试显式校验共用。
func writeFileAtomicDurable(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), defaultDirPerm); err != nil {
		return err
	}
	return renameio.WriteFile(path, data, perm, renameio.WithStaticPermissions(perm))
}

// writeFileAtomicFast 以同目录临时文件 + 静态权限 + Close + 原子 rename 写入，保留原子替换与权限语义但跳过 fsync。
func writeFileAtomicFast(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, defaultDirPerm); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, atomicTempPattern)
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}
