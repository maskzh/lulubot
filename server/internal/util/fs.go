package util

import (
	"os"
	"path/filepath"
)

// 文件写入默认目录权限常量。
const (
	// defaultDirPerm 创建缺失父目录时使用的默认目录权限。
	defaultDirPerm os.FileMode = 0o755
)

// WriteFileAtomic 通过同目录临时文件 + 权限设置 + 原子重命名写入目标文件，避免半写入损坏。
// 若目标父目录已存在则保留其原有权限；不存在时按 0755 自动创建。
func WriteFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, defaultDirPerm); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	// 先设置目标权限再写入数据，确保敏感文件（如 0600 密钥/令牌）全程不放宽权限。
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
