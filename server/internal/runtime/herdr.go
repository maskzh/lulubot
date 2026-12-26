package runtime

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// HerdrCore 运行时标签与超时常量。
const (
	// DefaultCoreSessionName 默认数据目录使用的 herdr 会话空间名。
	DefaultCoreSessionName = "lulubot"
	// BundledHCRelativePath macOS .app 包内内置 herdr-core 的相对路径。
	BundledHCRelativePath = "Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"
	// TerminalLabel LuluBot 托管终端统一携带的标签，便于事件过滤。
	TerminalLabel = "lulubot=1"
	// BuildLabelKey 终端标签中记录 LuluBot 构建标识的键名。
	BuildLabelKey = "lulubot_build"
	// SubagentKindLabel 编码子代理终端的分类标签。
	SubagentKindLabel = "lulubot_kind=subagent"
	// ParentLabelKey 编码子代理终端记录父会话终端名的标签键。
	ParentLabelKey = "lulubot_parent"
	// AgentLabelKey 编码子代理终端记录外部 Agent ID 的标签键。
	AgentLabelKey = "lulubot_agent"
	// ControlCommandTimeout 普通 herdr 控制命令的默认超时时间。
	ControlCommandTimeout = 15 * time.Second
	// ServerCheckTimeout 探活运行中 herdr-core 版本的超时时间。
	ServerCheckTimeout = 5 * time.Second
	// UsageQueryTimeout 查询外部 Agent 用量的默认超时时间。
	UsageQueryTimeout = 10 * time.Second
	// DefaultTailLines 读取终端尾部输出的默认行数。
	DefaultTailLines = 80
	// defaultSessionReadyWait 启动后等待 Agent 就绪的最长时长。
	defaultSessionReadyWait = 10 * time.Second
	// defaultSessionReadyPoll 等待就绪或重试时的轮询间隔。
	defaultSessionReadyPoll = 300 * time.Millisecond
	// defaultUnreportedStartupWait 不上报 OSC 7501 状态的程序（如 Codex）的最小启动等待时长。
	defaultUnreportedStartupWait = 4 * time.Second
	// defaultTrustPromptMaxAttempts 自动代为确认目录信任提示的最大尝试次数。
	defaultTrustPromptMaxAttempts = 3
	// defaultTrustPromptSettleDelay 信任提示出现后等待其可接收按键的时长。
	defaultTrustPromptSettleDelay = 1200 * time.Millisecond
	// defaultStartingRetryTimeout 终端仍在启动时投递的最长重试时长。
	defaultStartingRetryTimeout = 30 * time.Second
	// defaultInitialDeliveryAttempts 初始任务投递（首发+补发）的最大尝试次数。
	defaultInitialDeliveryAttempts = 3
	// defaultStableSamplesRequired 屏幕连续稳定采样达到此次数后触发补发。
	defaultStableSamplesRequired = 10
	// defaultDeliverySamples 每轮初始任务接收确认的最大采样次数。
	defaultDeliverySamples = 34
	// defaultDeliverySampleInterval 两次接收确认采样之间的时间间隔。
	defaultDeliverySampleInterval = 300 * time.Millisecond
	// waitExtraTimeoutPadding wait 子命令在服务端超时基础上额外预留的进程超时缓冲。
	waitExtraTimeoutPadding = 15 * time.Second
	// maxSubagentTerminalNameLen herdr 终端名的最大字符长度限制。
	maxSubagentTerminalNameLen = 32
	// subagentRandomSuffixBytes 默认子代理终端名随机后缀字节数（生成 6 位十六进制，降低同名碰撞概率）。
	subagentRandomSuffixBytes = 3
	// eventScannerMaxBytes 读取 hc events 单行 JSON 的最大缓冲区大小（4 MiB）。
	eventScannerMaxBytes = 4 << 20
	// eventChannelBuffer 事件流通道默认缓冲长度。
	eventChannelBuffer = 64
	// sessionHashBytes 自定义 LULUBOT_HOME 派生 HC_SESSION 后缀的哈希字节数。
	sessionHashBytes = 4
	// terminalStateLive herdr 终端记录中存活状态的 state 值。
	terminalStateLive = "live"
	// terminalStateFinished herdr 终端记录中已结束状态的 state 值。
	terminalStateFinished = "finished"
	// TerminalStateLive 导出给引擎对账使用的存活终端状态值。
	TerminalStateLive = terminalStateLive
)

// SendReceipt herdr-core `send` 回执。
type SendReceipt struct {
	Turn   *int
	Status string
}

// Timings 允许单测缩短等待/轮询时长而不影响生产默认值。
type Timings struct {
	SessionReadyWait       time.Duration
	SessionReadyPoll       time.Duration
	UnreportedStartupWait  time.Duration
	TrustPromptSettleDelay time.Duration
	StartingRetryTimeout   time.Duration
	DeliverySampleInterval time.Duration
	StableSamplesRequired  int
	DeliverySamples        int
	InitialDeliveryAttempt int
	SendNowQueueSettle     time.Duration
	SendNowIdlePoll        time.Duration
	SendNowIdleTimeout     time.Duration
}

func defaultTimings() Timings {
	return Timings{
		SessionReadyWait:       defaultSessionReadyWait,
		SessionReadyPoll:       defaultSessionReadyPoll,
		UnreportedStartupWait:  defaultUnreportedStartupWait,
		TrustPromptSettleDelay: defaultTrustPromptSettleDelay,
		StartingRetryTimeout:   defaultStartingRetryTimeout,
		DeliverySampleInterval: defaultDeliverySampleInterval,
		StableSamplesRequired:  defaultStableSamplesRequired,
		DeliverySamples:        defaultDeliverySamples,
		InitialDeliveryAttempt: defaultInitialDeliveryAttempts,
		SendNowQueueSettle:     SendNowQueueSettleDelay,
		SendNowIdlePoll:        SendNowIdlePollInterval,
		SendNowIdleTimeout:     SendNowIdleTimeout,
	}
}

// HerdrOptions 构造 HerdrRuntime 的可选配置项。
type HerdrOptions struct {
	Runner             Runner
	BundledHCPath      string
	ExecutablePath     string
	HCCandidatePaths   []string
	SessionName        string
	LoginShell         *adapter.LoginShell
	Timings            *Timings
	OnAutoConfirmEnded func(terminalName string)
}

// HerdrRuntime 基于 herdr-core（hc）的 Agent 终端运行时。
type HerdrRuntime struct {
	runner             Runner
	bundledHCPath      string
	executablePath     string
	hcCandidatePaths   []string
	sessionName        string
	loginShell         *adapter.LoginShell
	timings            Timings
	onAutoConfirmEnded func(terminalName string)

	mu                      sync.Mutex
	autoConfirmingTerminals map[string]struct{}
}

// CoreSessionName 根据环境变量推导 HC_SESSION：默认 lulubot，设了 LULUBOT_HOME 时隔离为 lulubot-<sha256前4字节>。
func CoreSessionName(env map[string]string) string {
	home := strings.TrimSpace(env[store.HomeEnvName])
	if home == "" {
		return DefaultCoreSessionName
	}
	sum := sha256.Sum256([]byte(home))
	return DefaultCoreSessionName + "-" + hex.EncodeToString(sum[:sessionHashBytes])
}

// NewHerdrRuntime 创建 HerdrRuntime 实例。
func NewHerdrRuntime(opts HerdrOptions) *HerdrRuntime {
	r := opts.Runner
	if r == nil {
		r = ExecRunner{}
	}
	sessionName := strings.TrimSpace(opts.SessionName)
	if sessionName == "" {
		sessionName = CoreSessionName(map[string]string{
			store.HomeEnvName: os.Getenv(store.HomeEnvName),
		})
	}
	timings := defaultTimings()
	if opts.Timings != nil {
		t := *opts.Timings
		if t.SessionReadyWait > 0 {
			timings.SessionReadyWait = t.SessionReadyWait
		}
		if t.SessionReadyPoll > 0 {
			timings.SessionReadyPoll = t.SessionReadyPoll
		}
		if t.UnreportedStartupWait > 0 {
			timings.UnreportedStartupWait = t.UnreportedStartupWait
		}
		if t.TrustPromptSettleDelay > 0 {
			timings.TrustPromptSettleDelay = t.TrustPromptSettleDelay
		}
		if t.StartingRetryTimeout > 0 {
			timings.StartingRetryTimeout = t.StartingRetryTimeout
		}
		if t.DeliverySampleInterval > 0 {
			timings.DeliverySampleInterval = t.DeliverySampleInterval
		}
		if t.StableSamplesRequired > 0 {
			timings.StableSamplesRequired = t.StableSamplesRequired
		}
		if t.DeliverySamples > 0 {
			timings.DeliverySamples = t.DeliverySamples
		}
		if t.InitialDeliveryAttempt > 0 {
			timings.InitialDeliveryAttempt = t.InitialDeliveryAttempt
		}
		if t.SendNowQueueSettle > 0 {
			timings.SendNowQueueSettle = t.SendNowQueueSettle
		}
		if t.SendNowIdlePoll > 0 {
			timings.SendNowIdlePoll = t.SendNowIdlePoll
		}
		if t.SendNowIdleTimeout > 0 {
			timings.SendNowIdleTimeout = t.SendNowIdleTimeout
		}
	}
	return &HerdrRuntime{
		runner:                  r,
		bundledHCPath:           opts.BundledHCPath,
		executablePath:          opts.ExecutablePath,
		hcCandidatePaths:        opts.HCCandidatePaths,
		sessionName:             sessionName,
		loginShell:              opts.LoginShell,
		timings:                 timings,
		onAutoConfirmEnded:      opts.OnAutoConfirmEnded,
		autoConfirmingTerminals: make(map[string]struct{}),
	}
}

// SessionName 返回当前运行时使用的 HC_SESSION 空间名。
func (h *HerdrRuntime) SessionName() string {
	return h.sessionName
}

// SetOnAutoConfirmEnded 注册目录信任自动确认结束回调（供引擎立刻复查终端是否仍阻塞）。
func (h *HerdrRuntime) SetOnAutoConfirmEnded(fn func(terminalName string)) {
	h.mu.Lock()
	h.onAutoConfirmEnded = fn
	h.mu.Unlock()
}

// ResolveHCBinary 按显式内置路径 → .app Helpers → 同目录 → 候选路径 → PATH 顺序定位 hc / herdr-core。
func (h *HerdrRuntime) ResolveHCBinary() string {
	if h.bundledHCPath != "" && isExecutable(h.bundledHCPath) {
		return h.bundledHCPath
	}
	exe := h.executablePath
	if exe == "" {
		exe, _ = os.Executable()
	}
	if exe != "" {
		cleanExe := filepath.Clean(exe)
		if appRoot := findAppRoot(cleanExe); appRoot != "" {
			bundled := filepath.Join(appRoot, BundledHCRelativePath)
			if isExecutable(bundled) {
				return bundled
			}
		}
		exeDir := filepath.Dir(cleanExe)
		for _, name := range []string{"herdr-core", "hc"} {
			sib := filepath.Join(exeDir, name)
			if isExecutable(sib) {
				return sib
			}
		}
	}
	if h.hcCandidatePaths != nil {
		for _, p := range h.hcCandidatePaths {
			if isExecutable(p) {
				return p
			}
		}
		return ""
	}
	if p := adapter.FindExecutable("hc"); p != "" {
		return p
	}
	return adapter.FindExecutable("herdr-core")
}

// IsAvailable 返回当前是否已定位到可用的 hc 二进制。
func (h *HerdrRuntime) IsAvailable() bool {
	return h.ResolveHCBinary() != ""
}

// IsAutoConfirming 判断指定终端是否正在由运行时自动确认目录信任提示。
func (h *HerdrRuntime) IsAutoConfirming(terminalName string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	_, ok := h.autoConfirmingTerminals[terminalName]
	return ok
}

// EnsureServerCurrent 启动前核对运行中 herdr-core 版本，版本不一致或构建不匹配时执行平滑重启。
func (h *HerdrRuntime) EnsureServerCurrent(ctx context.Context, socketPath string) string {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return ServerActionNone
	}
	resolvedSocket := socketPath
	if resolvedSocket == "" {
		resolvedSocket = ServerSocketPath(h.sessionName, map[string]string{
			"XDG_STATE_HOME": os.Getenv("XDG_STATE_HOME"),
		}, "")
	}
	if _, err := os.Stat(resolvedSocket); err != nil {
		return ServerActionNone
	}

	env := map[string]string{"HC_SESSION": h.sessionName}
	var runningVersion, bundledVersion string
	out, statusErr := h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"server", "status", "--json"},
		Timeout:    ServerCheckTimeout,
		ExtraEnv:   env,
	})
	if statusErr == nil {
		runningVersion = ParseServerStatusVersion([]byte(out))
		if verOut, err := h.runner.Run(ctx, CommandSpec{
			Executable: hc,
			Args:       []string{"--version"},
			Timeout:    ServerCheckTimeout,
			ExtraEnv:   env,
		}); err == nil {
			bundledVersion = ParseCLIVersion(verOut)
		}
	}

	action := DecideServerVersionAction(runningVersion, bundledVersion, statusErr)
	if action == ServerActionRestart {
		_, _ = h.runner.Run(ctx, CommandSpec{
			Executable: hc,
			Args:       []string{"server", "restart"},
			Timeout:    ControlCommandTimeout,
			ExtraEnv:   env,
		})
	}
	return action
}

// StartTerminal 启动全新终端并等待就绪（调用方负责执行意图持久化与旧终端清理）。
func (h *HerdrRuntime) StartTerminal(ctx context.Context, terminalName, cwd string, command []string, trustPrompt *adapter.StartupTrustPrompt, buildID string) error {
	if len(command) == 0 {
		return &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "agent"}
	}
	if err := h.removeTerminalRecord(ctx, terminalName); err != nil {
		return err
	}
	args := []string{
		"run", "--bg", "--name", terminalName, "--cwd", cwd, "--no-parent",
		"--label", TerminalLabel,
	}
	if buildID != "" {
		args = append(args, "--label", BuildLabelKey+"="+buildID)
	}
	args = append(args, "--")
	args = append(args, command...)
	if _, err := h.runHC(ctx, args, cwd, true); err != nil {
		return err
	}
	h.waitUntilReady(ctx, terminalName, trustPrompt)
	return nil
}

// EnsureSession 确保指定话题终端运行；版本过期且空闲时自动重启，返回本次是否新启或重启了会话。
func (h *HerdrRuntime) EnsureSession(ctx context.Context, terminalName, cwd string, command []string, trustPrompt *adapter.StartupTrustPrompt, buildID string) (bool, error) {
	status := h.QueryTerminalStatus(ctx, terminalName)
	if status.State != protocol.BotStateOffline {
		if buildID == "" || status.State != protocol.BotStateIdle || (status.BuildID != nil && *status.BuildID == buildID) {
			return false, nil
		}
		if err := h.StopTerminal(ctx, terminalName); err != nil {
			return false, err
		}
	} else if err := h.removeTerminalRecord(ctx, terminalName); err != nil {
		return false, err
	}
	if len(command) == 0 {
		return false, &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "agent"}
	}

	args := []string{
		"run", "--bg", "--name", terminalName, "--cwd", cwd, "--no-parent",
		"--label", TerminalLabel,
	}
	if buildID != "" {
		args = append(args, "--label", BuildLabelKey+"="+buildID)
	}
	args = append(args, "--")
	args = append(args, command...)

	if _, err := h.runHC(ctx, args, cwd, true); err != nil {
		return false, err
	}
	h.waitUntilReady(ctx, terminalName, trustPrompt)
	return true, nil
}

// MakeSubagentTerminalName 生成合法的 herdr 子代理终端名（1-32 位，仅含 a-z 0-9 - _）。
func MakeSubagentTerminalName(label, randomSuffix string) string {
	rawSuffix := strings.ToLower(randomSuffix)
	if rawSuffix == "" {
		buf := make([]byte, subagentRandomSuffixBytes)
		_, _ = rand.Read(buf)
		rawSuffix = hex.EncodeToString(buf)
	}
	safeSuffix := filterASCIISlug(rawSuffix, false)
	if safeSuffix == "" {
		safeSuffix = "0001"
	}
	if len(safeSuffix) > 6 {
		safeSuffix = safeSuffix[:6]
	}

	rawSlug := strings.ToLower(strings.TrimSpace(label))
	rawSlug = strings.ReplaceAll(rawSlug, ".", "-")
	cleanSlug := strings.Trim(filterASCIISlug(rawSlug, true), "-_")
	if cleanSlug == "" {
		cleanSlug = "task"
	}

	prefix := "sub-"
	maxSlugLen := max(1, maxSubagentTerminalNameLen-len(prefix)-1-len(safeSuffix))
	if len(cleanSlug) > maxSlugLen {
		cleanSlug = strings.Trim(cleanSlug[:maxSlugLen], "-_")
	}
	if cleanSlug == "" {
		cleanSlug = "task"
	}
	return fmt.Sprintf("%s%s-%s", prefix, cleanSlug, safeSuffix)
}

func filterASCIISlug(s string, allowSep bool) string {
	var b strings.Builder
	for _, r := range s {
		if r < unicode.MaxASCII && ((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')) {
			b.WriteRune(r)
		} else if allowSep && (r == '-' || r == '_') {
			b.WriteRune(r)
		} else if allowSep && (r == ' ' || r == '/') {
			b.WriteByte('-')
		}
	}
	return b.String()
}

// SubagentRunNotAttemptedError 表示启动子代理在真正执行 run 之前失败，可确认本次未创建终端。
type SubagentRunNotAttemptedError struct {
	Err error
}

func (e *SubagentRunNotAttemptedError) Error() string { return e.Err.Error() }

func (e *SubagentRunNotAttemptedError) Unwrap() error { return e.Err }

// IsSubagentRunNotAttempted 判断错误是否发生在执行 run 之前（本次启动未创建终端）。
func IsSubagentRunNotAttempted(err error) bool {
	var target *SubagentRunNotAttemptedError
	return errors.As(err, &target)
}

// StartSubagent 在目标代码目录启动编码子代理并等待就绪（父会话不存在时退化为 --no-parent）。
func (h *HerdrRuntime) StartSubagent(ctx context.Context, name, cwd, parentSessionName, agentID string, command []string, trustPrompt *adapter.StartupTrustPrompt) error {
	if len(command) == 0 {
		return &SubagentRunNotAttemptedError{Err: &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "agent"}}
	}
	if status := h.QueryTerminalStatus(ctx, name); status.State != protocol.BotStateOffline {
		return &SubagentRunNotAttemptedError{Err: fmt.Errorf("终端名 %s 仍被活跃终端占用", name)}
	}
	if err := h.removeTerminalRecord(ctx, name); err != nil {
		return &SubagentRunNotAttemptedError{Err: fmt.Errorf("启动前清理旧终端记录失败：%w", err)}
	}
	labels := []string{
		"--label", TerminalLabel,
		"--label", SubagentKindLabel,
		"--label", ParentLabelKey + "=" + parentSessionName,
		"--label", AgentLabelKey + "=" + agentID,
	}
	argsWithParent := append([]string{
		"run", "--bg", "--name", name, "--cwd", cwd,
		"--parent", parentSessionName, "--no-notify",
	}, labels...)
	argsWithParent = append(argsWithParent, "--")
	argsWithParent = append(argsWithParent, command...)

	if _, err := h.runHC(ctx, argsWithParent, cwd, true); err != nil {
		fallbackArgs := append([]string{
			"run", "--bg", "--name", name, "--cwd", cwd, "--no-parent",
		}, labels...)
		fallbackArgs = append(fallbackArgs, "--")
		fallbackArgs = append(fallbackArgs, command...)
		if _, fallbackErr := h.runHC(ctx, fallbackArgs, cwd, true); fallbackErr != nil {
			return fallbackErr
		}
	}
	h.waitUntilReady(ctx, name, trustPrompt)
	return nil
}

// Dispatch 向指定话题终端投递消息，返回消息送入时的 turn 与状态回执。
func (h *HerdrRuntime) Dispatch(ctx context.Context, terminalName, cwd, displayName, message string) (SendReceipt, error) {
	out, err := h.runHCWhenSettled(ctx, []string{"send", terminalName, message}, cwd)
	if err != nil {
		if IsBlockedError(err) {
			return SendReceipt{}, &ExecutionError{Kind: ErrKindSessionBlocked, Detail: displayName}
		}
		return SendReceipt{}, err
	}
	return parseSendReceipt(out), nil
}

// DispatchToTerminal 向指定终端投递消息（force=true 时即使阻塞也强制写入）。
func (h *HerdrRuntime) DispatchToTerminal(ctx context.Context, name, message, cwd string, force bool) error {
	if force {
		_, err := h.runHC(ctx, []string{"send", "--force", name, message}, cwd, true)
		return err
	}
	_, err := h.runHCWhenSettled(ctx, []string{"send", name, message}, cwd)
	return err
}

// DispatchInitialTask 向刚启动终端投递首条任务并采样确认已接收（无接收证据时有限补发）。
func (h *HerdrRuntime) DispatchInitialTask(ctx context.Context, name, message, cwd, displayName string) (*int, error) {
	initialStatus := h.QueryTerminalStatus(ctx, name)
	initialScreen, readOK := h.readTerminalOutputChecked(ctx, name, 0)
	needle := stripWhitespace(message)
	canMatchEcho := needle != "" && readOK && !strings.Contains(stripWhitespace(initialScreen), needle)

	for attempt := 0; attempt < h.timings.InitialDeliveryAttempt; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		receiptStr, err := h.runHCWhenSettled(ctx, []string{"send", name, message}, cwd)
		if err != nil {
			if IsBlockedError(err) {
				target := displayName
				if target == "" {
					target = name
				}
				return nil, &ExecutionError{Kind: ErrKindSessionBlocked, Detail: target}
			}
			return nil, err
		}
		receipt := parseSendReceipt(receiptStr)
		baseline := receipt.Turn
		if baseline == nil {
			baseline = initialStatus.Turn
		}

		var prevScreen string
		hasPrev := false
		stableSamples := 0
		for sample := 0; sample < h.timings.DeliverySamples; sample++ {
			if !sleepCtx(ctx, h.timings.DeliverySampleInterval) {
				return nil, ctx.Err()
			}
			status := h.QueryTerminalStatus(ctx, name)
			if (status.State == protocol.BotStateWorking || status.State == protocol.BotStateBlocked) && status.State != initialStatus.State {
				return receipt.Turn, nil
			}
			if baseline != nil && status.Turn != nil && *status.Turn > *baseline {
				return receipt.Turn, nil
			}
			if (status.State != protocol.BotStateIdle && status.State != protocol.BotStateRunning) || status.ErrorMessage != nil {
				return nil, &ExecutionError{Kind: ErrKindInitialDeliveryUnconfirmed, Detail: name}
			}
			screen := h.ReadTerminalOutput(ctx, name, 0)
			if canMatchEcho && screen != "" && strings.Contains(stripWhitespace(screen), needle) {
				return receipt.Turn, nil
			}
			hasContent := strings.TrimSpace(screen) != ""
			if hasContent && hasPrev && screen == prevScreen {
				stableSamples++
			} else {
				stableSamples = 0
			}
			prevScreen = screen
			hasPrev = true
			if stableSamples >= h.timings.StableSamplesRequired {
				break
			}
		}
	}
	return nil, &ExecutionError{Kind: ErrKindInitialDeliveryUnconfirmed, Detail: name}
}

// SendNow 在插话入队后按 Agent 的补键策略催促立即处理（补键失败静默忽略）。
func (h *HerdrRuntime) SendNow(ctx context.Context, terminalName, cwd string, integration protocol.AgentIntegration) {
	plan := PlanSendNow(integration)
	for _, step := range plan.Steps {
		switch step.Kind {
		case SendNowStepWaitForQueue:
			if !sleepCtx(ctx, h.timings.SendNowQueueSettle) {
				return
			}
		case SendNowStepPress:
			_ = h.PressKeys(ctx, terminalName, cwd, step.Keys)
		case SendNowStepWaitUntilIdle:
			h.waitUntilIdle(ctx, terminalName)
		}
	}
}

func (h *HerdrRuntime) waitUntilIdle(ctx context.Context, terminalName string) {
	deadline := time.Now().Add(h.timings.SendNowIdleTimeout)
	for time.Now().Before(deadline) {
		if h.QueryTerminalStatus(ctx, terminalName).State != protocol.BotStateWorking {
			return
		}
		if !sleepCtx(ctx, h.timings.SendNowIdlePoll) {
			return
		}
	}
}

// Answer 向处于阻塞状态的终端强制发送回复文本。
func (h *HerdrRuntime) Answer(ctx context.Context, terminalName, cwd, text string) error {
	_, err := h.runHC(ctx, []string{"send", "--force", terminalName, text}, cwd, true)
	return err
}

// PressKeys 向终端发送按键序列（如 enter / esc / ctrl+enter）。
func (h *HerdrRuntime) PressKeys(ctx context.Context, terminalName, cwd string, keys []string) error {
	args := append([]string{"keys", terminalName}, keys...)
	_, err := h.runHC(ctx, args, cwd, true)
	return err
}

// InterruptTerminal 向运行中终端发送中断键（不杀掉会话，便于继续对话）。
func (h *HerdrRuntime) InterruptTerminal(ctx context.Context, name string, timeoutSeconds int) error {
	if timeoutSeconds <= 0 {
		timeoutSeconds = 3
	}
	_, err := h.runHC(ctx, []string{"interrupt", "--timeout", strconv.Itoa(timeoutSeconds), name}, "", true)
	return err
}

// StopTerminal 结束并移除指定终端；kill / rm 失败时以严谨校验的 hc ls 复核，无法确认终端消失则返回错误供调用方重试。
func (h *HerdrRuntime) StopTerminal(ctx context.Context, name string) error {
	if _, err := h.runHC(ctx, []string{"kill", name}, "", true); err != nil {
		states, lsErr := h.listTerminalStates(ctx)
		if lsErr != nil {
			return fmt.Errorf("结束终端 %s 失败：%w（复核终端状态失败：%v）", name, err, lsErr)
		}
		stopped, checkErr := terminalStoppedFromStates(states, name)
		if checkErr != nil {
			return fmt.Errorf("结束终端 %s 失败：%w（复核终端状态失败：%v）", name, err, checkErr)
		}
		if !stopped {
			return fmt.Errorf("结束终端 %s 失败：%w（复核确认终端仍存活）", name, err)
		}
	}
	if err := h.removeTerminalRecord(ctx, name); err != nil {
		return fmt.Errorf("移除终端 %s 失败：%w", name, err)
	}
	return nil
}

// removeTerminalRecord 移除终端记录；rm 失败时以 hc ls 复核，记录仍存在或无法复核则返回错误。
func (h *HerdrRuntime) removeTerminalRecord(ctx context.Context, name string) error {
	if _, err := h.runHC(ctx, []string{"rm", name}, "", true); err != nil {
		states, lsErr := h.listTerminalStates(ctx)
		if lsErr != nil {
			return fmt.Errorf("%w（复核终端记录失败：%v）", err, lsErr)
		}
		if _, exists := states[name]; exists {
			return fmt.Errorf("%w（复核确认终端记录仍存在）", err)
		}
	}
	return nil
}

// RemoveTerminalRecord 仅移除终端记录（不结束运行中进程），rm 失败时以严谨 ls 复核记录是否仍存在。
func (h *HerdrRuntime) RemoveTerminalRecord(ctx context.Context, name string) error {
	return h.removeTerminalRecord(ctx, name)
}

// terminalStoppedFromStates 根据严谨校验后的终端状态映射判断指定终端是否已不在运行。
func terminalStoppedFromStates(states map[string]string, name string) (bool, error) {
	state, exists := states[name]
	if !exists || state == terminalStateFinished {
		return true, nil
	}
	if state == terminalStateLive {
		return false, nil
	}
	return false, fmt.Errorf("终端 %s 状态无法识别：%q", name, state)
}

// listTerminalStates 通过 `hc ls --all --json` 查询当前会话空间内的终端状态（终端名 → state），响应不完整时返回错误。
func (h *HerdrRuntime) listTerminalStates(ctx context.Context) (map[string]string, error) {
	out, err := h.runHC(ctx, []string{"ls", "--all", "--json"}, "", true)
	if err != nil {
		return nil, err
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal([]byte(out), &raw); err != nil {
		return nil, fmt.Errorf("解析 hc ls 响应失败：%w", err)
	}
	if raw == nil {
		return nil, fmt.Errorf("hc ls 响应为空")
	}
	terminalsRaw, ok := raw["terminals"]
	if !ok {
		return nil, fmt.Errorf("hc ls 响应缺少 terminals 字段")
	}
	trimmed := bytes.TrimSpace(terminalsRaw)
	if bytes.Equal(trimmed, []byte("null")) {
		return nil, fmt.Errorf("hc ls 响应 terminals 为 null")
	}
	var terminals []map[string]any
	if err := json.Unmarshal(trimmed, &terminals); err != nil || terminals == nil {
		return nil, fmt.Errorf("hc ls 响应 terminals 字段不合法")
	}
	states := make(map[string]string, len(terminals))
	for _, rec := range terminals {
		name, _ := rec["name"].(string)
		if strings.TrimSpace(name) == "" {
			name, _ = rec["address"].(string)
		}
		name = strings.TrimSpace(name)
		if name == "" {
			return nil, fmt.Errorf("hc ls 响应中存在缺少终端名的记录")
		}
		state, _ := rec["state"].(string)
		state = strings.TrimSpace(state)
		if state != terminalStateLive && state != terminalStateFinished {
			return nil, fmt.Errorf("hc ls 响应中终端 %s 的状态无法识别：%q", name, state)
		}
		states[name] = state
	}
	return states, nil
}

// StopServer 停止当前会话空间对应的 herdr-core 守护进程（不触发版本不匹配重启）。
func (h *HerdrRuntime) StopServer(ctx context.Context) {
	_, _ = h.runHC(ctx, []string{"server", "stop"}, "", false)
}

// WaitTerminal 阻塞等待指定终端完成本轮 / 阻塞 / 退出 / 超时，返回 herdr wait 原始 JSON。
func (h *HerdrRuntime) WaitTerminal(ctx context.Context, name string, timeoutSeconds int) (string, error) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return "", &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "hc"}
	}
	if timeoutSeconds <= 0 {
		timeoutSeconds = 180
	}
	return h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"wait", name, "--timeout", strconv.Itoa(timeoutSeconds), "--json"},
		Timeout:    time.Duration(timeoutSeconds)*time.Second + waitExtraTimeoutPadding,
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
}

// WaitChildren 阻塞等待父会话下的编码子代理（mode: "any" | "all"）。
func (h *HerdrRuntime) WaitChildren(ctx context.Context, parentSessionName, mode string, timeoutSeconds int) (string, error) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return "", &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "hc"}
	}
	if mode != "all" {
		mode = "any"
	}
	if timeoutSeconds <= 0 {
		timeoutSeconds = 180
	}
	return h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"wait", "--children", mode, "--timeout", strconv.Itoa(timeoutSeconds), "--json", parentSessionName},
		Timeout:    time.Duration(timeoutSeconds)*time.Second + waitExtraTimeoutPadding,
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
}

// ReadTerminalOutput 读取终端最近 lines 行输出（lines=0 表示读取当前可见屏幕）。
func (h *HerdrRuntime) ReadTerminalOutput(ctx context.Context, name string, lines int) string {
	out, _ := h.readTerminalOutputChecked(ctx, name, lines)
	return out
}

func (h *HerdrRuntime) readTerminalOutputChecked(ctx context.Context, name string, lines int) (string, bool) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return "", false
	}
	if lines < 0 {
		lines = 0
	}
	out, err := h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"read", name, "--lines", strconv.Itoa(lines)},
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
	if err != nil {
		return "", false
	}
	return out, true
}

// QueryTerminalStatus 查询单个终端的运行态快照。
func (h *HerdrRuntime) QueryTerminalStatus(ctx context.Context, name string) protocol.BotRuntimeStatus {
	st, err := h.QueryTerminalStatusChecked(ctx, name)
	if err != nil {
		return protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
	}
	return st
}

// QueryTerminalStatusChecked 查询指定终端运行态；hc 不可用、执行失败或响应无法解析时返回错误，供对账与恢复确认区分“查询失败”与“已退出”。
func (h *HerdrRuntime) QueryTerminalStatusChecked(ctx context.Context, name string) (protocol.BotRuntimeStatus, error) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return protocol.BotRuntimeStatus{State: protocol.BotStateOffline}, &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "hc"}
	}
	out, err := h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"get", name, "--json"},
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
	if err != nil {
		if isHerdrNotFoundError(err) {
			return protocol.BotRuntimeStatus{State: protocol.BotStateOffline}, nil
		}
		return protocol.BotRuntimeStatus{State: protocol.BotStateOffline}, err
	}
	var record map[string]any
	if err := json.Unmarshal([]byte(out), &record); err != nil || record == nil {
		return protocol.BotRuntimeStatus{State: protocol.BotStateOffline}, fmt.Errorf("解析终端 %s 状态失败：%w", name, err)
	}
	return parseTerminalStatus(record), nil
}

// isHerdrNotFoundError 判断终端查询错误是否为 herdr-core 明确报告的 not_found（退出码 3 或 kind=not_found）。
func isHerdrNotFoundError(err error) bool {
	if err == nil {
		return false
	}
	var execErr *ExecutionError
	if errors.As(err, &execErr) && execErr.Kind == ErrKindCommandFailed {
		if execErr.ExitCode == 3 {
			return true
		}
		if obj := parseHerdrErrorObject(execErr.Detail); obj != nil && obj["kind"] == "not_found" {
			return true
		}
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "not_found") || strings.Contains(lower, "terminal not found")
}

// GetSubagentInfo 查询单个编码子代理的完整终端快照。
func (h *HerdrRuntime) GetSubagentInfo(ctx context.Context, name string) *protocol.SubagentTerminalInfo {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return nil
	}
	out, err := h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"get", name, "--json"},
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
	if err != nil {
		return nil
	}
	return ParseSubagentRecord([]byte(out), "")
}

// QueryTerminalStatuses 并发查询给定终端名的运行态，返回按终端名索引的映射。
func (h *HerdrRuntime) QueryTerminalStatuses(ctx context.Context, terminalNames []string) map[string]protocol.BotRuntimeStatus {
	res := make(map[string]protocol.BotRuntimeStatus, len(terminalNames))
	if len(terminalNames) == 0 {
		return res
	}
	var mu sync.Mutex
	var wg sync.WaitGroup
	for _, name := range terminalNames {
		if strings.TrimSpace(name) == "" {
			continue
		}
		wg.Add(1)
		go func(terminalName string) {
			defer wg.Done()
			st := h.QueryTerminalStatus(ctx, terminalName)
			mu.Lock()
			res[terminalName] = st
			mu.Unlock()
		}(name)
	}
	wg.Wait()
	return res
}

// ListTerminalStates 返回当前会话空间全部终端的状态映射（终端名 → state），用于启动对账。
func (h *HerdrRuntime) ListTerminalStates(ctx context.Context) (map[string]string, error) {
	return h.listTerminalStates(ctx)
}

// ListSubagents 列出指定父会话（为空时列全部）下的编码子代理终端快照；查询失败时返回空切片。
func (h *HerdrRuntime) ListSubagents(ctx context.Context, parentSessionName string, includeFinished bool) []protocol.SubagentTerminalInfo {
	list, _ := h.ListSubagentsChecked(ctx, parentSessionName, includeFinished)
	if list == nil {
		return []protocol.SubagentTerminalInfo{}
	}
	return list
}

// ListSubagentsChecked 列出指定父会话（为空时列全部）下的编码子代理终端快照，并区分查询失败与确认无子代理。
func (h *HerdrRuntime) ListSubagentsChecked(ctx context.Context, parentSessionName string, includeFinished bool) ([]protocol.SubagentTerminalInfo, error) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return nil, &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "hc"}
	}
	args := []string{"ls"}
	if includeFinished {
		args = append(args, "--all")
	}
	args = append(args, "--json", "--label", SubagentKindLabel)
	if parentSessionName != "" {
		args = append(args, "--label", ParentLabelKey+"="+parentSessionName)
	}
	out, err := h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       args,
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
	if err != nil {
		return nil, err
	}
	list, err := ParseSubagentListChecked([]byte(out), parentSessionName)
	if err != nil {
		return nil, err
	}
	return list, nil
}

// FetchAgyUsage 执行 `<executable> usage --json` 并解析为 BotUsage 快照。
func (h *HerdrRuntime) FetchAgyUsage(ctx context.Context, executable, modelName string) *protocol.BotUsage {
	exe := strings.TrimSpace(executable)
	if exe == "" {
		return nil
	}
	var out string
	var err error
	if h.loginShell != nil {
		out, err = h.loginShell.Run(ctx, []string{exe, "usage", "--json"}, UsageQueryTimeout)
	} else if resolved := adapter.FindExecutable(exe); resolved != "" {
		out, err = h.runner.Run(ctx, CommandSpec{
			Executable: resolved,
			Args:       []string{"usage", "--json"},
			Timeout:    UsageQueryTimeout,
		})
	} else {
		wrapped := adapter.Wrap([]string{exe, "usage", "--json"}, "")
		out, err = h.runner.Run(ctx, CommandSpec{
			Executable: wrapped[0],
			Args:       adapter.ProbeArguments(wrapped[2]),
			Timeout:    UsageQueryTimeout,
		})
	}
	if err != nil {
		return nil
	}
	return ParseAgyUsage([]byte(out), modelName)
}

// FollowEvents 启动 `hc events --json --label lulubot=1` 并通过通道持续推送解析后的事件，ctx 取消或进程结束时关闭通道。
func (h *HerdrRuntime) FollowEvents(ctx context.Context) (<-chan HerdrEvent, error) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return nil, &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "hc"}
	}
	proc, err := h.runner.StartStream(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"events", "--json", "--label", TerminalLabel},
		ExtraEnv:   map[string]string{"HC_SESSION": h.sessionName},
	})
	if err != nil {
		return nil, err
	}

	ch := make(chan HerdrEvent, eventChannelBuffer)
	go func() {
		defer close(ch)
		defer func() {
			// 扫描因超长行或管道异常提前退出时主动终止子进程，防止 proc.Wait 永久阻塞重连循环。
			_ = proc.Kill()
			_ = proc.Wait()
		}()

		doneWatch := make(chan struct{})
		go func() {
			select {
			case <-ctx.Done():
				_ = proc.Kill()
			case <-doneWatch:
			}
		}()
		defer close(doneWatch)

		scanner := bufio.NewScanner(proc.Stdout())
		scanner.Buffer(make([]byte, 0, 64*1024), eventScannerMaxBytes)
		for scanner.Scan() {
			line := strings.TrimSpace(scanner.Text())
			if line == "" {
				continue
			}
			ev := ParseEventLine(line)
			select {
			case ch <- ev:
			case <-ctx.Done():
				return
			}
		}
	}()
	return ch, nil
}

// AttachArguments 返回不经 shell 直接执行 attach 的 argv（供 Rex 等直接执行 argv 的终端使用）。
func (h *HerdrRuntime) AttachArguments(terminalName string) []string {
	hc := h.ResolveHCBinary()
	if hc == "" {
		hc = "hc"
	}
	return []string{"/usr/bin/env", "HC_SESSION=" + h.sessionName, hc, "attach", terminalName}
}

func (h *HerdrRuntime) waitUntilReady(ctx context.Context, terminalName string, trustPrompt *adapter.StartupTrustPrompt) {
	if trustPrompt != nil {
		h.mu.Lock()
		h.autoConfirmingTerminals[terminalName] = struct{}{}
		h.mu.Unlock()
		defer func() {
			h.mu.Lock()
			delete(h.autoConfirmingTerminals, terminalName)
			cb := h.onAutoConfirmEnded
			h.mu.Unlock()
			if cb != nil {
				cb(terminalName)
			}
		}()
	}

	deadline := time.Now().Add(h.timings.SessionReadyWait)
	trustAttempts := 0
	var unreportedSince time.Time

	for time.Now().Before(deadline) {
		if ctx.Err() != nil {
			return
		}
		status := h.QueryTerminalStatus(ctx, terminalName)
		if status.State != protocol.BotStateRunning {
			unreportedSince = time.Time{}
		}
		switch status.State {
		case protocol.BotStateBlocked:
			if trustPrompt == nil || trustAttempts >= defaultTrustPromptMaxAttempts || status.Blocked == nil || status.Blocked.Message == nil {
				return
			}
			if !strings.Contains(strings.ToLower(*status.Blocked.Message), strings.ToLower(trustPrompt.Message)) {
				return
			}
			trustAttempts++
			if !sleepCtx(ctx, h.timings.TrustPromptSettleDelay) {
				return
			}
			args := append([]string{"keys", terminalName}, trustPrompt.Keys...)
			_, _ = h.runHCWhenSettled(ctx, args, "")
		case protocol.BotStateIdle, protocol.BotStateOffline:
			return
		case protocol.BotStateRunning:
			if unreportedSince.IsZero() {
				unreportedSince = time.Now()
			}
			if time.Since(unreportedSince) >= h.timings.UnreportedStartupWait {
				screen := h.ReadTerminalOutput(ctx, terminalName, 0)
				if strings.TrimSpace(screen) != "" {
					return
				}
			}
			if !sleepCtx(ctx, h.timings.SessionReadyPoll) {
				return
			}
		case protocol.BotStateWorking:
			if !sleepCtx(ctx, h.timings.SessionReadyPoll) {
				return
			}
		}
	}
}

func (h *HerdrRuntime) runHCWhenSettled(ctx context.Context, args []string, cwd string) (string, error) {
	deadline := time.Now().Add(h.timings.StartingRetryTimeout)
	for {
		out, err := h.runHC(ctx, args, cwd, true)
		if err == nil {
			return out, nil
		}
		if !IsStillStartingError(err) || !time.Now().Before(deadline) {
			return "", err
		}
		if !sleepCtx(ctx, h.timings.SessionReadyPoll) {
			return "", ctx.Err()
		}
	}
}

func (h *HerdrRuntime) runHC(ctx context.Context, args []string, cwd string, allowServerRestartRetry bool) (string, error) {
	hc := h.ResolveHCBinary()
	if hc == "" {
		return "", &ExecutionError{Kind: ErrKindBinaryNotFound, Detail: "hc"}
	}
	env := map[string]string{"HC_SESSION": h.sessionName}
	out, err := h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       args,
		CWD:        cwd,
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   env,
	})
	if err == nil || !allowServerRestartRetry || !IsBuildMismatchError(err) {
		return out, err
	}
	_, _ = h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       []string{"server", "restart"},
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   env,
	})
	return h.runner.Run(ctx, CommandSpec{
		Executable: hc,
		Args:       args,
		CWD:        cwd,
		Timeout:    ControlCommandTimeout,
		ExtraEnv:   env,
	})
}

func parseSendReceipt(output string) SendReceipt {
	var obj map[string]any
	if err := json.Unmarshal([]byte(output), &obj); err != nil {
		return SendReceipt{}
	}
	status, _ := obj["status"].(string)
	return SendReceipt{
		Turn:   parseIntPtr(obj["turn"]),
		Status: status,
	}
}

func stripWhitespace(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if !unicode.IsSpace(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		return ctx.Err() == nil
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

func findAppRoot(path string) string {
	cur := path
	for {
		if strings.HasSuffix(cur, ".app") {
			return cur
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return ""
		}
		cur = parent
	}
}

func isExecutable(path string) bool {
	if path == "" {
		return false
	}
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return false
	}
	return info.Mode()&0o111 != 0
}
