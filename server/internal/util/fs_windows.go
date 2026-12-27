//go:build windows

package util

import (
	"os"
	"path/filepath"

	"github.com/google/renameio/v2/maybe"
)

// 文件写入默认目录权限常量。
const (
	// defaultDirPerm 创建缺失父目录时使用的默认目录权限。
	defaultDirPerm os.FileMode = 0o755
)

// WriteFileAtomic 在 Windows 平台使用 renameio/maybe 写入目标文件。
func WriteFileAtomic(path string, data []byte, perm os.FileMode) error {
	return writeFileAtomicDurable(path, data, perm)
}

// writeFileAtomicDurable 在 Windows 平台通过 renameio/maybe 执行持久化写入，供生产路径与单测共用。
func writeFileAtomicDurable(path string, data []byte, perm os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), defaultDirPerm); err != nil {
		return err
	}
	return maybe.WriteFile(path, data, perm)
}
