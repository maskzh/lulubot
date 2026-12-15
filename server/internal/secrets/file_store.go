package secrets

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// 文件密钥存储权限常量。
const (
	// secretDirMode 密钥文件父目录权限（仅当前用户可读写进入）。
	secretDirMode os.FileMode = 0o700
	// secretFileMode 密钥文件权限（仅当前用户可读写）。
	secretFileMode os.FileMode = 0o600
)

// FileSecretStore 基于 0600 JSON 文件的持久化密钥存储（供非 macOS 平台与测试使用）。
type FileSecretStore struct {
	mu   sync.Mutex
	path string
}

// NewFileSecretStore 构造以指定文件路径落盘的密钥存储。
func NewFileSecretStore(path string) *FileSecretStore {
	return &FileSecretStore{path: path}
}

// StoredValue 从密钥文件中读取指定名称的值；文件或条目不存在时返回 ("", false, nil)。
func (f *FileSecretStore) StoredValue(name string) (string, bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()

	values, err := f.readMapLocked()
	if err != nil {
		return "", false, err
	}
	v, ok := values[name]
	return v, ok, nil
}

// StoreValue 写入或删除密钥文件中的条目，并通过临时文件原子替换且强制保持 0600 权限。
func (f *FileSecretStore) StoreValue(name string, value *string) error {
	f.mu.Lock()
	defer f.mu.Unlock()

	values, err := f.readMapLocked()
	if err != nil {
		return err
	}
	if value == nil || strings.TrimSpace(*value) == "" {
		delete(values, name)
	} else {
		values[name] = strings.TrimSpace(*value)
	}
	return f.writeMapLocked(values)
}

func (f *FileSecretStore) readMapLocked() (map[string]string, error) {
	data, err := os.ReadFile(f.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return map[string]string{}, nil
		}
		return nil, fmt.Errorf("读取密钥文件失败：%w", err)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return map[string]string{}, nil
	}
	var values map[string]string
	if err := json.Unmarshal(data, &values); err != nil {
		return nil, fmt.Errorf("解析密钥文件失败：%w", err)
	}
	if values == nil {
		values = map[string]string{}
	}
	return values, nil
}

func (f *FileSecretStore) writeMapLocked(values map[string]string) error {
	dir := filepath.Dir(f.path)
	if err := os.MkdirAll(dir, secretDirMode); err != nil {
		return fmt.Errorf("创建密钥目录失败：%w", err)
	}
	data, err := json.MarshalIndent(values, "", "  ")
	if err != nil {
		return fmt.Errorf("序列化密钥数据失败：%w", err)
	}
	data = append(data, '\n')

	tmp, err := os.CreateTemp(dir, ".secrets-*.tmp")
	if err != nil {
		return fmt.Errorf("创建临时密钥文件失败：%w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(secretFileMode); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("设置密钥文件权限失败：%w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("写入临时密钥文件失败：%w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("关闭临时密钥文件失败：%w", err)
	}
	if err := os.Rename(tmpPath, f.path); err != nil {
		return fmt.Errorf("替换密钥文件失败：%w", err)
	}
	cleanup = false
	return nil
}
