package runtime

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
)

// 命令执行错误类型常量。
const (
	// ErrKindBinaryNotFound 可执行文件缺失错误分类。
	ErrKindBinaryNotFound = "binary_not_found"
	// ErrKindCommandFailed 命令返回非零退出码错误分类。
	ErrKindCommandFailed = "command_failed"
	// ErrKindTimedOut 命令执行超时错误分类。
	ErrKindTimedOut = "timed_out"
	// ErrKindSessionBlocked 目标终端处于阻塞等待确认态错误分类。
	ErrKindSessionBlocked = "session_blocked"
	// ErrKindInitialDeliveryUnconfirmed 无法确认刚启动终端已收到首条任务错误分类。
	ErrKindInitialDeliveryUnconfirmed = "initial_delivery_unconfirmed"
)

// ExecutionError 运行时命令执行错误（等价 Swift RuntimeExecutionError）。
type ExecutionError struct {
	Kind     string
	Command  string
	ExitCode int
	Detail   string
	Timeout  time.Duration
}

// Error 返回面向用户与日志的可读错误说明。
func (e *ExecutionError) Error() string {
	switch e.Kind {
	case ErrKindBinaryNotFound:
		return fmt.Sprintf("未找到 `%s`，请安装或加入 PATH", e.Detail)
	case ErrKindCommandFailed:
		if errObj := parseHerdrErrorObject(e.Detail); errObj != nil {
			if errObj["kind"] == "finished" {
				return "Agent 已退出，请重试"
			}
			if msg, ok := errObj["message"].(string); ok && msg != "" {
				return fmt.Sprintf("herdr%s 失败：%s", extractHerdrSubcommand(e.Command), msg)
			}
		}
		return fmt.Sprintf("herdr%s 失败：%s", extractHerdrSubcommand(e.Command), strings.TrimSpace(e.Detail))
	case ErrKindTimedOut:
		return fmt.Sprintf("命令 `%s` 超过 %d 秒未完成，已终止", e.Command, int(e.Timeout.Seconds()))
	case ErrKindSessionBlocked:
		return fmt.Sprintf("Bot「%s」正在等待你处理，请在对话中回应或打开终端", e.Detail)
	case ErrKindInitialDeliveryUnconfirmed:
		return fmt.Sprintf("无法确认子代理「%s」已收到初始任务，请用 subagent_read 检查该终端", e.Detail)
	default:
		return e.Detail
	}
}

func parseHerdrErrorObject(detail string) map[string]any {
	var root map[string]any
	if err := json.Unmarshal([]byte(detail), &root); err != nil {
		return nil
	}
	obj, _ := root["error"].(map[string]any)
	return obj
}

func extractHerdrSubcommand(cmd string) string {
	idx := strings.Index(cmd, "herdr-core ")
	if idx < 0 {
		return ""
	}
	rest := strings.TrimSpace(cmd[idx+len("herdr-core "):])
	fields := strings.Fields(rest)
	if len(fields) == 0 {
		return ""
	}
	return " " + fields[0]
}

// CommandSpec 描述单次子进程调用参数。
type CommandSpec struct {
	Executable string
	Args       []string
	CWD        string
	Timeout    time.Duration
	ExtraEnv   map[string]string
}

// StreamProcess 表示一个持续输出 stdout 的流式子进程句柄（如 `hc events`）。
type StreamProcess interface {
	Stdout() io.ReadCloser
	Wait() error
	Kill() error
}

// Runner 抽象子进程执行器（默认使用 os/exec，单测可注入假实现或脚本）。
type Runner interface {
	Run(ctx context.Context, spec CommandSpec) (string, error)
	StartStream(ctx context.Context, spec CommandSpec) (StreamProcess, error)
}

// ExecRunner 基于标准库 os/exec 的真实命令执行器。
type ExecRunner struct{}

// Run 同步执行子进程并读取 stdout/stderr（支持上下文取消与超时终止）。
func (ExecRunner) Run(ctx context.Context, spec CommandSpec) (string, error) {
	runCtx := ctx
	var cancel context.CancelFunc
	if spec.Timeout > 0 {
		runCtx, cancel = context.WithTimeout(ctx, spec.Timeout)
		defer cancel()
	}

	cmd := exec.CommandContext(runCtx, spec.Executable, spec.Args...)
	if spec.CWD != "" {
		cmd.Dir = spec.CWD
	}
	cmd.Env = buildProcessEnv(spec.ExtraEnv)

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	cmdLine := strings.Join(append([]string{spec.Executable}, spec.Args...), " ")
	if err != nil {
		if spec.Timeout > 0 && errors.Is(runCtx.Err(), context.DeadlineExceeded) {
			return "", &ExecutionError{
				Kind:    ErrKindTimedOut,
				Command: cmdLine,
				Timeout: spec.Timeout,
			}
		}
		exitCode := -1
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			exitCode = exitErr.ExitCode()
		}
		detail := stderr.String()
		if detail == "" {
			detail = stdout.String()
		}
		if detail == "" {
			detail = err.Error()
		}
		return "", &ExecutionError{
			Kind:     ErrKindCommandFailed,
			Command:  cmdLine,
			ExitCode: exitCode,
			Detail:   detail,
		}
	}
	return stdout.String(), nil
}

// StartStream 启动流式子进程并返回 stdout 管道与生命周期句柄。
func (ExecRunner) StartStream(ctx context.Context, spec CommandSpec) (StreamProcess, error) {
	cmd := exec.CommandContext(ctx, spec.Executable, spec.Args...)
	if spec.CWD != "" {
		cmd.Dir = spec.CWD
	}
	cmd.Env = buildProcessEnv(spec.ExtraEnv)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	cmd.Stderr = io.Discard
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return &execStreamProcess{cmd: cmd, stdout: stdout}, nil
}

type execStreamProcess struct {
	cmd    *exec.Cmd
	stdout io.ReadCloser
}

func (p *execStreamProcess) Stdout() io.ReadCloser { return p.stdout }
func (p *execStreamProcess) Wait() error           { return p.cmd.Wait() }
func (p *execStreamProcess) Kill() error {
	if p.cmd.Process == nil {
		return nil
	}
	return p.cmd.Process.Kill()
}

// strippedProcessEnvExactKeys 需要从子进程环境中剥离的宿主 Agent / Herdr / Bot 会话环境变量精确名称。
var strippedProcessEnvExactKeys = map[string]struct{}{
	// Claude Code 标记当前进程运行在 Claude Code 内
	"CLAUDECODE": {},
	// Herdr 会话名
	"HC_SESSION": {},
	// Herdr 作用域
	"HC_SCOPE": {},
	// Herdr 终端标识
	"HC_TERMINAL_ID": {},
	// Herdr 终端 socket 路径
	"HC_TERMINAL_SOCKET": {},
	// Herdr 运行时类型
	"HC_RUNTIME": {},
	// Herdr 责任进程 PID
	"_HC_RESPONSIBLE_PID": {},
	// LuluBot Bot 会话 ID（只用于 MCP / 钩子）
	"LULUBOT_BOT_ID": {},
	// LuluBot Bot 会话密钥（只用于 MCP / 钩子）
	"LULUBOT_SESSION_KEY": {},
}

// strippedProcessEnvPrefixes 需要从子进程环境中剥离的宿主 Agent 环境变量前缀。
var strippedProcessEnvPrefixes = []string{
	// Antigravity 宿主注入的变量前缀
	"ANTIGRAVITY_",
	// Claude Code 宿主注入的变量前缀
	"CLAUDE_CODE_",
	// Codex 宿主注入的变量前缀
	"CODEX_",
}

// shouldStripProcessEnvKey 判断环境变量名是否属于宿主 CLI / Agent 注入的污染变量。
func shouldStripProcessEnvKey(key string) bool {
	if _, ok := strippedProcessEnvExactKeys[key]; ok {
		return true
	}
	for _, prefix := range strippedProcessEnvPrefixes {
		if strings.HasPrefix(key, prefix) {
			return true
		}
	}
	return false
}

// SanitizeServerProcessEnv 从当前 server 进程环境中移除宿主注入的污染变量。
func SanitizeServerProcessEnv() {
	for _, entry := range os.Environ() {
		key, _, ok := strings.Cut(entry, "=")
		if ok && shouldStripProcessEnvKey(key) {
			_ = os.Unsetenv(key)
		}
	}
}

func buildProcessEnv(extra map[string]string) []string {
	merged := map[string]string{
		"PATH": strings.Join(adapter.SearchPaths(), string(os.PathListSeparator)),
	}
	for k, v := range extra {
		merged[k] = v
	}
	base := os.Environ()
	out := make([]string, 0, len(base)+len(merged))
	for _, entry := range base {
		k, _, ok := strings.Cut(entry, "=")
		if ok {
			if _, overridden := merged[k]; overridden {
				continue
			}
			if shouldStripProcessEnvKey(k) {
				continue
			}
		}
		out = append(out, entry)
	}
	for k, v := range merged {
		out = append(out, k+"="+v)
	}
	return out
}
