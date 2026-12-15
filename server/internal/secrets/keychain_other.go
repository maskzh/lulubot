//go:build !darwin

package secrets

import "path/filepath"

// DefaultStore 返回当前平台默认的持久化密钥存储（非 macOS 平台落盘为 0600 权限文件）。
func DefaultStore(dataDir string) Store {
	return NewFileSecretStore(filepath.Join(dataDir, DefaultSecretsFileName))
}
