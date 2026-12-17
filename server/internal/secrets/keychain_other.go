//go:build !darwin

package secrets

import "path/filepath"

// DefaultSecretsFilePath 返回数据目录下密钥文件默认路径（config/secrets.json）。
func DefaultSecretsFilePath(rootDir string) string {
	return filepath.Join(rootDir, DefaultSecretsDirName, DefaultSecretsFileName)
}

// DefaultStore 返回当前平台默认的持久化密钥存储（非 macOS 平台落盘为 0600 权限文件）。
func DefaultStore(dataDir string) Store {
	return NewFileSecretStore(DefaultSecretsFilePath(dataDir))
}
