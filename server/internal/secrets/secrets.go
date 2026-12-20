package secrets

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 密钥管理相关常量。
const (
	// DeepSeekAPIKey 语音识别（DeepSeek 提供商）API Key 的密钥名与环境变量名。
	DeepSeekAPIKey = "DEEPSEEK_API_KEY"
	// MagpieAPIKey Magpie 语音转文字提供商的可选 API Key 密钥名与环境变量名。
	MagpieAPIKey = "MAGPIE_API_KEY"
	// BarkPushURL Bark 推送地址的密钥名与环境变量名。
	BarkPushURL = "BARK_PUSH_URL"
	// BarkEncryptionKey Bark AES-CBC 加密密钥的密钥名与环境变量名。
	BarkEncryptionKey = "BARK_ENCRYPTION_KEY"
	// SourceEnv 密钥来源：环境变量。
	SourceEnv = "env"
	// SourceKeychain 密钥来源：持久化密钥存储（macOS 钥匙串或非 macOS 密钥文件）。
	SourceKeychain = "keychain"
	// KeychainService macOS 登录钥匙串中保存敏感凭据的 service 标识。
	KeychainService = "com.maskzh.LuluBot.secrets"
	// DefaultSecretsFileName 非 macOS 平台落盘保存密钥的默认文件名。
	DefaultSecretsFileName = "secrets.json"
	// DefaultSecretsDirName 密钥文件所在的低频配置子目录名（config/secrets.json）。
	DefaultSecretsDirName = "config"
)

// 密钥操作哨兵错误（均不包含任何密钥明文）。
var (
	// ErrUnsupportedName 密钥名不在允许的白名单中。
	ErrUnsupportedName = errors.New("不支持的密钥名")
	// ErrStorageUnavailable 当前平台不支持持久化密钥存储。
	ErrStorageUnavailable = errors.New("当前平台不支持保存密钥，请改用环境变量")
)

// UnsupportedNameError 表示请求读写的密钥名不在白名单内。
type UnsupportedNameError struct {
	Name string
}

// Error 返回不含敏感信息的错误说明。
func (e *UnsupportedNameError) Error() string {
	return fmt.Sprintf("不支持的密钥名：%s", e.Name)
}

// Unwrap 支持使用 errors.Is 判断 ErrUnsupportedName。
func (e *UnsupportedNameError) Unwrap() error {
	return ErrUnsupportedName
}

// IsAllowed 判断密钥名是否位于允许读写的白名单内。
func IsAllowed(name string) bool {
	return name == DeepSeekAPIKey || name == MagpieAPIKey || name == BarkPushURL || name == BarkEncryptionKey
}

// Store 按名称存取敏感值的持久化存储接口（环境变量覆盖由 Secrets 统一处理）。
type Store interface {
	// StoredValue 读取存储中的原始值（不含环境变量覆盖）；未配置时返回 ("", false, nil)。
	StoredValue(name string) (string, bool, error)
	// StoreValue 写入或清除存储值（value 为 nil 或空白串时清除）。
	StoreValue(name string, value *string) error
}

// Secrets 密钥统一读取与写入门面：环境变量优先于持久化存储，对外状态永不泄露明文。
type Secrets struct {
	store     Store
	lookupEnv func(string) (string, bool)
}

// New 使用指定存储与环境变量快照构造 Secrets（env 为 nil 时视为空环境变量表，便于隔离测试）。
func New(store Store, env map[string]string) *Secrets {
	copied := make(map[string]string, len(env))
	for k, v := range env {
		copied[k] = v
	}
	return &Secrets{
		store: store,
		lookupEnv: func(key string) (string, bool) {
			v, ok := copied[key]
			return v, ok
		},
	}
}

// NewLive 使用指定存储与进程实时环境变量构造 Secrets。
func NewLive(store Store) *Secrets {
	return &Secrets{
		store:     store,
		lookupEnv: os.LookupEnv,
	}
}

// Value 返回有效密钥值：环境变量优先，其次持久化存储；未配置或不在白名单中时返回 ("", false)。
func (s *Secrets) Value(name string) (string, bool) {
	if s == nil || !IsAllowed(name) {
		return "", false
	}
	if s.lookupEnv != nil {
		if raw, ok := s.lookupEnv(name); ok {
			if trimmed := strings.TrimSpace(raw); trimmed != "" {
				return trimmed, true
			}
		}
	}
	if s.store == nil {
		return "", false
	}
	raw, ok, err := s.store.StoredValue(name)
	if err != nil || !ok {
		return "", false
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", false
	}
	return trimmed, true
}

// Status 返回密钥的配置状态与来源，永不返回明文。
func (s *Secrets) Status(name string) protocol.SecretStatus {
	if s == nil || !IsAllowed(name) {
		return protocol.SecretStatus{IsConfigured: false}
	}
	if s.lookupEnv != nil {
		if raw, ok := s.lookupEnv(name); ok && strings.TrimSpace(raw) != "" {
			src := SourceEnv
			return protocol.SecretStatus{IsConfigured: true, Source: &src}
		}
	}
	if s.store == nil {
		return protocol.SecretStatus{IsConfigured: false}
	}
	raw, ok, err := s.store.StoredValue(name)
	if err != nil || !ok || strings.TrimSpace(raw) == "" {
		return protocol.SecretStatus{IsConfigured: false}
	}
	src := SourceKeychain
	return protocol.SecretStatus{IsConfigured: true, Source: &src}
}

// Set 写入或清除持久化存储中的密钥值（自动裁剪首尾空白，nil 或空串表示清除）；不影响环境变量。
func (s *Secrets) Set(name string, value *string) error {
	if !IsAllowed(name) {
		return &UnsupportedNameError{Name: name}
	}
	if s == nil || s.store == nil {
		return ErrStorageUnavailable
	}
	if value == nil {
		return s.store.StoreValue(name, nil)
	}
	trimmed := strings.TrimSpace(*value)
	if trimmed == "" {
		return s.store.StoreValue(name, nil)
	}
	return s.store.StoreValue(name, &trimmed)
}

// MemoryStore 线程安全的内存密钥存储（供单元测试使用，不接触系统钥匙串或磁盘）。
type MemoryStore struct {
	mu     sync.RWMutex
	values map[string]string
}

// NewMemoryStore 构造内存密钥存储。
func NewMemoryStore(initial map[string]string) *MemoryStore {
	vals := make(map[string]string, len(initial))
	for k, v := range initial {
		if trimmed := strings.TrimSpace(v); trimmed != "" {
			vals[k] = trimmed
		}
	}
	return &MemoryStore{values: vals}
}

// StoredValue 从内存存储中读取指定名称的密钥值。
func (m *MemoryStore) StoredValue(name string) (string, bool, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	v, ok := m.values[name]
	return v, ok, nil
}

// StoreValue 写入或清除内存存储中的密钥值。
func (m *MemoryStore) StoreValue(name string, value *string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if value == nil {
		delete(m.values, name)
		return nil
	}
	trimmed := strings.TrimSpace(*value)
	if trimmed == "" {
		delete(m.values, name)
		return nil
	}
	m.values[name] = trimmed
	return nil
}
