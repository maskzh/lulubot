//go:build !windows

package util

import (
	"os"
	"path/filepath"

	"github.com/google/renameio/v2"
)

// 文件写入默认目录权限常量。
const (
	// defaultDirPerm 创建缺失父目录时使用的默认目录权限。
	defaultDirPerm os.FileMode = 0o755
)

// WriteFileAtomic 通过 renameio 原子写入目标文件（同目录临时文件 + 静态权限 + fsync + rename），避免半写入损坏。
// 若目标父目录已存在则保留其原有权限；不存在时按 0755 自动创建。
func WriteFileAtomic(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), defaultDirPerm); err != nil {
		return err
	}
	return renameio.WriteFile(path, data, perm, renameio.WithStaticPermissions(perm))
}
