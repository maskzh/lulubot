package adapter

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 登录 Shell 与命令探测常量。
const (
	// defaultShellFallback 无法从账户或环境变量解析登录 shell 时的回退路径。
	defaultShellFallback = "/bin/zsh"
	// ProbeTimeout 探测命令时等待登录 shell 加载配置文件的默认超时时间。
	ProbeTimeout = 10 * time.Second
	// loginShellCancelWaitDelay 取消登录 shell 子进程组后等待管道关闭的宽限时间。
	loginShellCancelWaitDelay = 200 * time.Millisecond
	// envBinaryPath env 命令绝对路径（用于识别并转换环境变量前缀）。
	envBinaryPath = "/usr/bin/env"
)

// LoginShell 封装用户登录 shell 的命令包装、PATH 搜索与命令可用性缓存。
type LoginShell struct {
	shellPath string
	extraEnv  map[string]string
	probeFn   func(ctx context.Context, name string) bool

	mu    sync.RWMutex
	cache map[string]bool
}

// NewLoginShell 创建登录 shell 助手；shellPath 为空时自动探测当前用户登录 shell。
func NewLoginShell(shellPath string, extraEnv map[string]string) *LoginShell {
	if strings.TrimSpace(shellPath) == "" {
		shellPath = DefaultShellPath()
	}
	return &LoginShell{
		shellPath: shellPath,
		extraEnv:  extraEnv,
		cache:     make(map[string]bool),
	}
}

// NewLoginShellWithProbe 创建注入自定义探测函数的登录 shell 助手（供测试隔离真实 shell）。
func NewLoginShellWithProbe(shellPath string, probe func(ctx context.Context, name string) bool) *LoginShell {
	ls := NewLoginShell(shellPath, nil)
	ls.probeFn = probe
	return ls
}

// Path 返回当前使用的登录 shell 路径。
func (s *LoginShell) Path() string {
	return s.shellPath
}

// DefaultShellPath 按账户记录 > $SHELL > /bin/zsh 顺序返回用户登录 shell 路径。
func DefaultShellPath() string {
	if sh := lookupPasswdShell(os.Getuid()); sh != "" {
		return sh
	}
	if sh := strings.TrimSpace(os.Getenv("SHELL")); sh != "" {
		return sh
	}
	return defaultShellFallback
}

func lookupPasswdShell(uid int) string {
	f, err := os.Open("/etc/passwd")
	if err != nil {
		return ""
	}
	defer f.Close()
	uidStr := strconv.Itoa(uid)
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, ":")
		if len(fields) >= 7 && fields[2] == uidStr {
			if sh := strings.TrimSpace(fields[6]); sh != "" {
				return sh
			}
		}
	}
	return ""
}

// SearchPaths 返回补充常见开发者目录并去重后的 PATH 列表。
func SearchPaths() []string {
	home, _ := os.UserHomeDir()
	var dirs []string
	if home != "" {
		dirs = append(dirs,
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".local", "share", "mise", "shims"),
		)
	}
	dirs = append(dirs, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin")
	if envPath := os.Getenv("PATH"); envPath != "" {
		dirs = append(dirs, filepath.SplitList(envPath)...)
	}
	seen := make(map[string]struct{}, len(dirs))
	out := make([]string, 0, len(dirs))
	for _, d := range dirs {
		if d == "" {
			continue
		}
		if _, ok := seen[d]; ok {
			continue
		}
		seen[d] = struct{}{}
		out = append(out, d)
	}
	return out
}

// FindExecutable 在显式路径、候选路径与标准搜索路径中查找可执行文件。
func FindExecutable(nameOrPath string, candidates ...string) string {
	expanded := expandTilde(nameOrPath)
	if strings.Contains(expanded, "/") {
		if isExecutableFile(expanded) {
			return expanded
		}
		return ""
	}
	for _, p := range candidates {
		if isExecutableFile(p) {
			return p
		}
	}
	if expanded == "" {
		return ""
	}
	for _, dir := range SearchPaths() {
		full := filepath.Join(dir, expanded)
		if isExecutableFile(full) {
			return full
		}
	}
	return ""
}

// Wrap 将 `[/usr/bin/env [-u 名]... [名=值]...] 命令 参数...` 转换为 `[shell, -ilc, 脚本]`。
// 命令名在不包含 `=` 且字符安全时不加引号，以确保 .zshrc 中的 alias 可以展开。
func Wrap(command []string, shell string) []string {
	if strings.TrimSpace(shell) == "" {
		shell = DefaultShellPath()
	}
	rest := command
	var unsets []string
	var exports []string
	if len(rest) > 0 && rest[0] == envBinaryPath {
		rest = rest[1:]
		for len(rest) > 0 {
			tok := rest[0]
			if tok == "-u" && len(rest) > 1 {
				unsets = append(unsets, rest[1])
				rest = rest[2:]
				continue
			}
			if eq := strings.IndexByte(tok, '='); eq > 0 {
				exports = append(exports, tok[:eq]+"="+Quote(tok[eq+1:], false))
				rest = rest[1:]
				continue
			}
			break
		}
	}
	var parts []string
	if len(unsets) > 0 {
		parts = append(parts, "unset "+strings.Join(unsets, " "))
	}
	if len(exports) > 0 {
		parts = append(parts, "export "+strings.Join(exports, " "))
	}
	if len(rest) > 0 {
		words := make([]string, 0, len(rest))
		name := rest[0]
		words = append(words, Quote(name, strings.Contains(name, "=")))
		for _, arg := range rest[1:] {
			words = append(words, Quote(arg, false))
		}
		parts = append(parts, strings.Join(words, " "))
	}
	return []string{shell, "-ilc", strings.Join(parts, "; ")}
}

// ProbeArguments 返回用于探测与一次性查询的 shell 参数（+m 关闭作业控制，防止 SIGTTIN 挂起）。
func ProbeArguments(script string) []string {
	return []string{"+m", "-ilc", script}
}

// Quote 对 shell 参数进行单引号转义；force 为 false 且全部为安全字符时原样返回（保留 ~ 展开）。
func Quote(value string, force bool) string {
	if !force && value != "" && isShellSafe(value) {
		return value
	}
	return "'" + strings.ReplaceAll(value, "'", `'\''`) + "'"
}

func isShellSafe(value string) bool {
	for i := 0; i < len(value); i++ {
		c := value[i]
		ok := (c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			strings.IndexByte("_@%+=:,./~-", c) >= 0
		if !ok {
			return false
		}
	}
	return true
}

// IsCachedAvailable 仅查询已缓存的登录 shell 探测结果，不派生子进程（供引擎主循环无阻塞调用）。
func (s *LoginShell) IsCachedAvailable(name string) (bool, bool) {
	if s == nil || name == "" {
		return false, false
	}
	s.mu.RLock()
	val, ok := s.cache[name]
	s.mu.RUnlock()
	return val, ok
}

// IsAvailable 判断命令在登录 shell 中是否可用（优先读缓存，支持 alias 与函数）。
func (s *LoginShell) IsAvailable(ctx context.Context, name string) bool {
	if name == "" {
		return false
	}
	s.mu.RLock()
	val, ok := s.cache[name]
	s.mu.RUnlock()
	if ok {
		return val
	}
	return s.Recheck(ctx, name)
}

// Recheck 绕过缓存重新探测命令可用性并更新缓存。
func (s *LoginShell) Recheck(ctx context.Context, name string) bool {
	if name == "" {
		return false
	}
	var exists bool
	if s.probeFn != nil {
		exists = s.probeFn(ctx, name)
	} else {
		exists = s.commandExists(ctx, name)
	}
	s.mu.Lock()
	s.cache[name] = exists
	s.mu.Unlock()
	return exists
}

// Refresh 批量重新探测多个命令名并刷新缓存。
func (s *LoginShell) Refresh(ctx context.Context, names []string) {
	seen := make(map[string]struct{}, len(names))
	for _, name := range names {
		if name == "" {
			continue
		}
		if _, ok := seen[name]; ok {
			continue
		}
		seen[name] = struct{}{}
		s.Recheck(ctx, name)
	}
}

// DetectInstalledAgents 探测并返回当前宿主机已安装的外部 Agent ID 列表（保持原顺序）。
func (s *LoginShell) DetectInstalledAgents(ctx context.Context, agents []protocol.ExternalAgent) []string {
	out := make([]string, 0, len(agents))
	for _, agent := range agents {
		exe := agent.ExecutableName()
		if exe == "" {
			continue
		}
		if FindExecutable(exe) != "" || s.IsAvailable(ctx, exe) {
			out = append(out, agent.ID)
		}
	}
	return out
}

// Run 在登录 shell 中以非交互作业控制模式执行一次性命令并返回 stdout。
func (s *LoginShell) Run(ctx context.Context, command []string, timeout time.Duration) (string, error) {
	wrapped := Wrap(command, s.shellPath)
	return s.runCommand(ctx, wrapped[0], ProbeArguments(wrapped[2]), timeout)
}

// RunStdio 在登录 shell 中以流式 stdin/stdout 启动命令，交由回调完成握手交互后立即终止子进程组。
func (s *LoginShell) RunStdio(
	ctx context.Context,
	command []string,
	timeout time.Duration,
	interact func(stdin io.Writer, stdout io.Reader) error,
) error {
	if interact == nil {
		return nil
	}
	if timeout <= 0 {
		timeout = ProbeTimeout
	}
	wrapped := Wrap(command, s.shellPath)
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cmd := exec.CommandContext(runCtx, wrapped[0], ProbeArguments(wrapped[2])...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	cmd.WaitDelay = loginShellCancelWaitDelay
	cmd.Env = s.commandEnv()

	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdinPipe.Close()
		return err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr

	if err := cmd.Start(); err != nil {
		return err
	}

	interactErr := interact(stdinPipe, stdoutPipe)
	timedOut := errors.Is(runCtx.Err(), context.DeadlineExceeded)
	_ = stdinPipe.Close()
	cancel()
	waitErr := cmd.Wait()

	if interactErr == nil {
		return nil
	}
	if timedOut {
		return fmt.Errorf("命令执行超时（%v）", timeout)
	}
	if detail := strings.TrimSpace(stderr.String()); detail != "" {
		return fmt.Errorf("%w: %s", interactErr, detail)
	}
	if waitErr != nil && !errors.Is(interactErr, io.EOF) {
		return interactErr
	}
	return interactErr
}

func (s *LoginShell) commandEnv() []string {
	env := mergeEnv(os.Environ(), map[string]string{
		"PATH": strings.Join(SearchPaths(), string(os.PathListSeparator)),
	})
	if len(s.extraEnv) > 0 {
		env = mergeEnv(env, s.extraEnv)
	}
	return env
}

func (s *LoginShell) commandExists(ctx context.Context, name string) bool {
	script := fmt.Sprintf("command -v %s >/dev/null 2>&1 && echo found", Quote(name, true))
	out, err := s.runCommand(ctx, s.shellPath, ProbeArguments(script), ProbeTimeout)
	if err != nil {
		return false
	}
	for _, line := range strings.Split(out, "\n") {
		if strings.TrimSpace(line) == "found" {
			return true
		}
	}
	return false
}

func (s *LoginShell) runCommand(ctx context.Context, exe string, args []string, timeout time.Duration) (string, error) {
	if timeout <= 0 {
		timeout = ProbeTimeout
	}
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cmd := exec.CommandContext(runCtx, exe, args...)
	// 独立进程组 + 取消时终止整组，避免登录 shell 被取消后子进程（如 agy）继续占用管道阻塞停机
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	cmd.WaitDelay = loginShellCancelWaitDelay
	cmd.Env = s.commandEnv()

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if errors.Is(runCtx.Err(), context.DeadlineExceeded) {
			return "", fmt.Errorf("命令执行超时（%v）", timeout)
		}
		detail := strings.TrimSpace(stderr.String())
		if detail == "" {
			detail = strings.TrimSpace(stdout.String())
		}
		if detail == "" {
			detail = err.Error()
		}
		return "", fmt.Errorf("%s", detail)
	}
	return stdout.String(), nil
}

func expandTilde(path string) string {
	if path == "~" {
		if home, err := os.UserHomeDir(); err == nil {
			return home
		}
	} else if strings.HasPrefix(path, "~/") {
		if home, err := os.UserHomeDir(); err == nil {
			return filepath.Join(home, path[2:])
		}
	}
	return path
}

func isExecutableFile(path string) bool {
	if path == "" {
		return false
	}
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	return info.Mode()&0o111 != 0
}

func mergeEnv(base []string, extra map[string]string) []string {
	out := make([]string, 0, len(base)+len(extra))
	for _, item := range base {
		k, _, ok := strings.Cut(item, "=")
		if ok {
			if _, overridden := extra[k]; overridden {
				continue
			}
		}
		out = append(out, item)
	}
	for k, v := range extra {
		out = append(out, k+"="+v)
	}
	return out
}
