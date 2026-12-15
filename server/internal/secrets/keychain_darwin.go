//go:build darwin

package secrets

import (
	"bytes"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

// macOS /usr/bin/security 工具调用常量。
const (
	// securityBinaryPath macOS 系统钥匙串命令行工具绝对路径。
	securityBinaryPath = "/usr/bin/security"
	// securityExitItemNotFound security 工具表示钥匙串项不存在的退出码（errSecItemNotFound）。
	securityExitItemNotFound = 44
)

// commandRunner 执行系统命令的函数签名（供单元测试替换，避免触碰真实钥匙串）。
type commandRunner func(args ...string) (stdout []byte, stderr []byte, exitCode int, err error)

// KeychainStore macOS 登录钥匙串存储实现，通过 /usr/bin/security 读写通用密码项（纯 Go CGO_ENABLED=0 零依赖）。
type KeychainStore struct {
	service string
	run     commandRunner
}

// NewKeychainStore 构造使用默认 service（com.maskzh.LuluBot.secrets）的 macOS 钥匙串存储。
func NewKeychainStore() *KeychainStore {
	return &KeychainStore{
		service: KeychainService,
		run:     defaultSecurityRunner,
	}
}

// DefaultStore 返回当前平台默认的持久化密钥存储（macOS 使用系统登录钥匙串）。
func DefaultStore(_ string) Store {
	return NewKeychainStore()
}

// StoredValue 从 macOS 钥匙串读取指定 account 的密码值；不存在时返回 ("", false, nil)。
func (k *KeychainStore) StoredValue(name string) (string, bool, error) {
	stdout, stderr, exitCode, err := k.run("find-generic-password", "-s", k.service, "-a", name, "-w")
	if err != nil {
		if isNotFoundExit(exitCode, stderr) {
			return "", false, nil
		}
		return "", false, fmt.Errorf("钥匙串读取失败（exit=%d）", exitCode)
	}
	val := strings.TrimRight(string(stdout), "\r\n")
	return val, true, nil
}

// StoreValue 向 macOS 钥匙串写入或删除指定 account 的密码值（不记录或返回密钥明文）。
func (k *KeychainStore) StoreValue(name string, value *string) error {
	trimmed := ""
	if value != nil {
		trimmed = strings.TrimSpace(*value)
	}
	if trimmed == "" {
		_, stderr, exitCode, err := k.run("delete-generic-password", "-s", k.service, "-a", name)
		if err != nil && !isNotFoundExit(exitCode, stderr) {
			return fmt.Errorf("钥匙串删除失败（exit=%d）", exitCode)
		}
		return nil
	}
	_, _, exitCode, err := k.run("add-generic-password", "-U", "-s", k.service, "-a", name, "-w", trimmed)
	if err != nil {
		return fmt.Errorf("钥匙串写入失败（exit=%d）", exitCode)
	}
	return nil
}

func isNotFoundExit(exitCode int, stderr []byte) bool {
	if exitCode == securityExitItemNotFound {
		return true
	}
	lower := strings.ToLower(string(stderr))
	return strings.Contains(lower, "could not be found")
}

func defaultSecurityRunner(args ...string) ([]byte, []byte, int, error) {
	cmd := exec.Command(securityBinaryPath, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err == nil {
		return stdout.Bytes(), stderr.Bytes(), 0, nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		return stdout.Bytes(), stderr.Bytes(), exitErr.ExitCode(), err
	}
	return stdout.Bytes(), stderr.Bytes(), -1, err
}
