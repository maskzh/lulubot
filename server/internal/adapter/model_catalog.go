package adapter

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 外部 CLI 模型列表探测常量。
const (
	// probeModelsTimeout 单次外部 CLI 模型列表探测超时（AGY 冷启动并拉取云端列表常规耗时 5–16s，留足并发余量）。
	probeModelsTimeout = 45 * time.Second
	// codexProbeClientName Codex app-server 握手上报的客户端名称。
	codexProbeClientName = "lulubot"
	// codexProbeClientVersion Codex app-server 握手上报的客户端版本。
	codexProbeClientVersion = "1.0.0"
	// codexModelListMaxPages Codex model/list 分页拉取的最大页数上限（防止异常游标死循环）。
	codexModelListMaxPages = 20
	// claudeProbeInitRequestID Claude Code stream-json 初始化控制请求的标识。
	claudeProbeInitRequestID = "lulubot-init"
	// codexInitRequestID Codex app-server 初始化 JSON-RPC 请求标识。
	codexInitRequestID = 1
	// codexModelListFirstRequestID Codex app-server 首页 model/list 请求标识起点。
	codexModelListFirstRequestID = 2
)

// ModelCommandRunner 执行一次性外部 CLI 探测命令的函数签名（通常由 loginShell.Run 注入以继承用户 PATH 与代理环境）。
type ModelCommandRunner func(ctx context.Context, argv []string, timeout time.Duration) (string, error)

// ModelStdioRunner 以流式 stdin/stdout 启动外部 CLI 并由回调完成握手交互的函数签名（通常由 loginShell.RunStdio 注入）。
type ModelStdioRunner func(ctx context.Context, argv []string, timeout time.Duration, interact func(stdin io.Writer, stdout io.Reader) error) error

// ModelProbeRunners 外部 CLI 模型探测执行器集合（Run 用于一次性子命令，RunStdio 用于流式握手协议）。
type ModelProbeRunners struct {
	Run      ModelCommandRunner
	RunStdio ModelStdioRunner
}

// agyMultiSpaceRe 匹配 TTY 对齐输出中两格及以上空白分隔符。
var agyMultiSpaceRe = regexp.MustCompile(`\s{2,}`)

// derefTrimmed 读取可选字符串并去除首尾空白。
func derefTrimmed(s *string) string {
	if s == nil {
		return ""
	}
	return strings.TrimSpace(*s)
}

// SupportedEfforts 返回该外部 Agent 支持的独立思考等级（effort）档位列表（与客户端保持一致；AGY 返回 nil）。
func SupportedEfforts(integration protocol.AgentIntegration) []string {
	switch integration {
	case protocol.IntegrationClaudeCode:
		return []string{"low", "medium", "high", "xhigh", "max"}
	case protocol.IntegrationCodex:
		return []string{"none", "minimal", "low", "medium", "high", "xhigh", "max"}
	case protocol.IntegrationPi:
		return []string{"off", "minimal", "low", "medium", "high", "xhigh", "max"}
	default:
		return nil
	}
}

// SupportsEffort 判断该外部 Agent 是否支持独立的思考/推理等级（effort）参数（AGY 模型 ID 已自带等级，不单独传参）。
func SupportsEffort(integration protocol.AgentIntegration) bool {
	return len(SupportedEfforts(integration)) > 0
}

// ModelAndEffortArguments 按各外部 Agent 的 CLI 规范拼接模型与思考等级（effort）参数（主会话与子代理共用）。
func ModelAndEffortArguments(integration protocol.AgentIntegration, model string, effort string) []string {
	var args []string
	if m := strings.TrimSpace(model); m != "" {
		args = append(args, "--model", m)
	}
	if e := strings.TrimSpace(effort); e != "" && SupportsEffort(integration) {
		switch integration {
		case protocol.IntegrationClaudeCode:
			args = append(args, "--effort", e)
		case protocol.IntegrationCodex:
			args = append(args, "-c", "model_reasoning_effort="+e)
		case protocol.IntegrationPi:
			args = append(args, "--thinking", e)
		}
	}
	return args
}

// SupportsModelProbe 判断该接入类型是否支持通过官方 CLI 命令或协议探测模型列表。
func SupportsModelProbe(integration protocol.AgentIntegration) bool {
	switch integration {
	case protocol.IntegrationClaudeCode, protocol.IntegrationCodex, protocol.IntegrationAgy, protocol.IntegrationPi:
		return true
	default:
		return false
	}
}

// ProbeAgentModels 通过各外部 Agent 的官方 CLI 子命令或流式握手协议探测可选模型列表（不直接读取私有配置文件）。
func ProbeAgentModels(ctx context.Context, agent protocol.ExternalAgent, runners ModelProbeRunners) []protocol.AgentModelOption {
	switch agent.Integration {
	case protocol.IntegrationClaudeCode:
		return probeClaudeModels(ctx, agent, runners)
	case protocol.IntegrationCodex:
		return probeCodexModels(ctx, agent, runners)
	case protocol.IntegrationAgy:
		return probeAgyModels(ctx, agent, runners)
	case protocol.IntegrationPi:
		return probePiModels(ctx, agent, runners)
	default:
		return nil
	}
}

func probeAgyModels(ctx context.Context, agent protocol.ExternalAgent, runners ModelProbeRunners) []protocol.AgentModelOption {
	exe := agent.ExecutableName()
	if exe == "" {
		exe = "agy"
	}
	out, err := runModelProbeCommand(ctx, []string{exe, "models"}, runners)
	if err != nil {
		return nil
	}
	return ParseAgyModelsOutput(out)
}

// ParseAgyModelsOutput 解析 `agy models` 输出（兼容非 TTY 制表符与 TTY 多空格对齐两种格式）。
func ParseAgyModelsOutput(output string) []protocol.AgentModelOption {
	var out []protocol.AgentModelOption
	seen := make(map[string]struct{})
	scanner := bufio.NewScanner(strings.NewReader(output))
	for scanner.Scan() {
		raw := scanner.Text()
		// 清除可能的 spinner 覆盖前缀（\r）
		if idx := strings.LastIndex(raw, "\r"); idx >= 0 {
			raw = raw[idx+1:]
		}
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "Error:") || strings.HasPrefix(line, "Fetching ") {
			continue
		}
		var id, label string
		if strings.Contains(line, "\t") {
			parts := strings.SplitN(line, "\t", 2)
			id = strings.TrimSpace(parts[0])
			label = strings.TrimSpace(parts[1])
		} else if loc := agyMultiSpaceRe.FindStringIndex(line); loc != nil {
			id = strings.TrimSpace(line[:loc[0]])
			label = strings.TrimSpace(line[loc[1]:])
		} else {
			continue
		}
		if id == "" || strings.ContainsAny(id, " \t") {
			continue
		}
		if _, ok := seen[id]; ok {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, protocol.AgentModelOption{ID: id, Label: label})
	}
	return out
}

func probePiModels(ctx context.Context, agent protocol.ExternalAgent, runners ModelProbeRunners) []protocol.AgentModelOption {
	exe := agent.ExecutableName()
	if exe == "" {
		exe = "pi"
	}
	out, err := runModelProbeCommand(ctx, []string{exe, "--list-models"}, runners)
	if err != nil {
		return nil
	}
	return ParsePiListModelsOutput(out)
}

// ParsePiListModelsOutput 解析 `pi --list-models` 表格输出，组合为 `provider/model`。
func ParsePiListModelsOutput(output string) []protocol.AgentModelOption {
	var out []protocol.AgentModelOption
	seen := make(map[string]struct{})
	scanner := bufio.NewScanner(strings.NewReader(output))
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 2 {
			continue
		}
		provider := strings.TrimSpace(fields[0])
		model := strings.TrimSpace(fields[1])
		if strings.EqualFold(provider, "provider") && strings.EqualFold(model, "model") {
			continue
		}
		if provider == "" || model == "" {
			continue
		}
		id := provider + "/" + model
		if _, ok := seen[id]; ok {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, protocol.AgentModelOption{ID: id, Label: model + " · " + provider})
	}
	return out
}

type claudeModelEntry struct {
	Value       string `json:"value"`
	DisplayName string `json:"displayName"`
}

func probeClaudeModels(ctx context.Context, agent protocol.ExternalAgent, runners ModelProbeRunners) []protocol.AgentModelOption {
	exe := agent.ExecutableName()
	if exe == "" {
		exe = "claude"
	}
	argv := []string{
		exe,
		"--print",
		"--verbose",
		"--no-session-persistence",
		"--input-format", "stream-json",
		"--output-format", "stream-json",
	}
	var models []protocol.AgentModelOption
	err := runModelProbeStdio(ctx, argv, runners, func(stdin io.Writer, stdout io.Reader) error {
		initReq := map[string]any{
			"type":       "control_request",
			"request_id": claudeProbeInitRequestID,
			"request": map[string]any{
				"subtype": "initialize",
			},
		}
		if err := writeJSONLine(stdin, initReq); err != nil {
			return err
		}
		reader := bufio.NewReader(stdout)
		for {
			line, err := readTrimmedLine(reader)
			if len(line) > 0 && line[0] == '{' {
				var env struct {
					Type     string          `json:"type"`
					Response json.RawMessage `json:"response"`
				}
				if json.Unmarshal(line, &env) == nil && env.Type == "control_response" {
					var resp struct {
						Subtype   string `json:"subtype"`
						RequestID string `json:"request_id"`
						Error     string `json:"error"`
						Response  struct {
							Models []claudeModelEntry `json:"models"`
						} `json:"response"`
					}
					if json.Unmarshal(env.Response, &resp) == nil {
						if resp.RequestID == "" || resp.RequestID == claudeProbeInitRequestID {
							if resp.Subtype != "success" {
								return fmt.Errorf("claude initialize failed: %s", resp.Error)
							}
							models = parseClaudeModelEntries(resp.Response.Models)
							return nil
						}
					}
				}
			}
			if err != nil {
				return err
			}
		}
	})
	if err != nil {
		return nil
	}
	return models
}

func parseClaudeModelEntries(entries []claudeModelEntry) []protocol.AgentModelOption {
	var out []protocol.AgentModelOption
	seen := make(map[string]struct{}, len(entries))
	for _, entry := range entries {
		id := strings.TrimSpace(entry.Value)
		// 跳过 default：客户端选择器首项已内置「默认」选项（不传 --model）
		if id == "" || strings.EqualFold(id, "default") {
			continue
		}
		if _, ok := seen[id]; ok {
			continue
		}
		seen[id] = struct{}{}
		label := strings.TrimSpace(entry.DisplayName)
		if label == "" {
			label = id
		}
		out = append(out, protocol.AgentModelOption{ID: id, Label: label})
	}
	return disambiguateModelLabels(out)
}

// withCodexAppServer 完成握手后，在同一进程内查询模型或账户配额。
func withCodexAppServer(ctx context.Context, exe string, runners ModelProbeRunners, query func(io.Writer, *bufio.Reader) error) error {
	return runModelProbeStdio(ctx, []string{exe, "app-server"}, runners, func(stdin io.Writer, stdout io.Reader) error {
		reader := bufio.NewReader(stdout)
		initReq := map[string]any{
			"jsonrpc": "2.0",
			"id":      codexInitRequestID,
			"method":  "initialize",
			"params": map[string]any{
				"clientInfo": map[string]any{
					"name":    codexProbeClientName,
					"version": codexProbeClientVersion,
				},
			},
		}
		if err := writeJSONLine(stdin, initReq); err != nil {
			return err
		}
		if _, err := readJSONRPCResponse(reader, codexInitRequestID); err != nil {
			return err
		}
		initializedNote := map[string]any{
			"jsonrpc": "2.0",
			"method":  "initialized",
			"params":  map[string]any{},
		}
		if err := writeJSONLine(stdin, initializedNote); err != nil {
			return err
		}

		return query(stdin, reader)
	})
}

// ReadCodexRateLimits 从当前登录账户读取限额，沿用模型探测的登录环境。
func ReadCodexRateLimits(ctx context.Context, exe string, run ModelStdioRunner) (json.RawMessage, error) {
	// 配额请求紧随初始化请求发送。
	const requestID = codexInitRequestID + 1
	var result json.RawMessage
	err := withCodexAppServer(ctx, exe, ModelProbeRunners{RunStdio: run}, func(stdin io.Writer, reader *bufio.Reader) error {
		if err := writeJSONLine(stdin, map[string]any{"jsonrpc": "2.0", "id": requestID, "method": "account/rateLimits/read", "params": map[string]any{}}); err != nil {
			return err
		}
		var err error
		result, err = readJSONRPCResponse(reader, requestID)
		return err
	})
	return result, err
}

type codexModelEntry struct {
	ID          string `json:"id"`
	Model       string `json:"model"`
	DisplayName string `json:"displayName"`
	Hidden      bool   `json:"hidden"`
}

func probeCodexModels(ctx context.Context, agent protocol.ExternalAgent, runners ModelProbeRunners) []protocol.AgentModelOption {
	exe := agent.ExecutableName()
	if exe == "" {
		exe = "codex"
	}
	var out []protocol.AgentModelOption
	seen := make(map[string]struct{})
	err := withCodexAppServer(ctx, exe, runners, func(stdin io.Writer, reader *bufio.Reader) error {
		cursor := ""
		for page := 0; page < codexModelListMaxPages; page++ {
			reqID := codexModelListFirstRequestID + page
			params := map[string]any{}
			if cursor != "" {
				params["cursor"] = cursor
			}
			listReq := map[string]any{
				"jsonrpc": "2.0",
				"id":      reqID,
				"method":  "model/list",
				"params":  params,
			}
			if err := writeJSONLine(stdin, listReq); err != nil {
				return err
			}
			rawResult, err := readJSONRPCResponse(reader, reqID)
			if err != nil {
				return err
			}
			var pageResp struct {
				Data       []codexModelEntry `json:"data"`
				NextCursor string            `json:"nextCursor"`
			}
			if err := json.Unmarshal(rawResult, &pageResp); err != nil {
				return err
			}
			for _, entry := range pageResp.Data {
				if entry.Hidden {
					continue
				}
				id := strings.TrimSpace(entry.Model)
				if id == "" {
					id = strings.TrimSpace(entry.ID)
				}
				if id == "" {
					continue
				}
				if _, ok := seen[id]; ok {
					continue
				}
				seen[id] = struct{}{}
				label := strings.TrimSpace(entry.DisplayName)
				if label == "" {
					label = id
				}
				out = append(out, protocol.AgentModelOption{ID: id, Label: label})
			}
			nextCursor := strings.TrimSpace(pageResp.NextCursor)
			if nextCursor == "" || nextCursor == cursor {
				break
			}
			cursor = nextCursor
		}
		return nil
	})
	if err != nil {
		return nil
	}
	return disambiguateModelLabels(out)
}

// disambiguateModelLabels 当多个模型展示名完全相同时（如多个别名映射到同一自定义模型），附带模型 ID 区分。
func disambiguateModelLabels(options []protocol.AgentModelOption) []protocol.AgentModelOption {
	if len(options) <= 1 {
		return options
	}
	counts := make(map[string]int, len(options))
	for _, opt := range options {
		counts[opt.Label]++
	}
	for i := range options {
		if counts[options[i].Label] > 1 && options[i].Label != options[i].ID {
			options[i].Label = options[i].ID + " (" + options[i].Label + ")"
		}
	}
	return options
}

func writeJSONLine(w io.Writer, payload any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	_, err = w.Write(raw)
	return err
}

// readTrimmedLine 使用 bufio.Reader 读取整行并去除首尾空白（不受 bufio.Scanner 64KB 令牌上限限制）。
func readTrimmedLine(reader *bufio.Reader) ([]byte, error) {
	line, err := reader.ReadBytes('\n')
	return bytes.TrimSpace(line), err
}

func readJSONRPCResponse(reader *bufio.Reader, wantID int) (json.RawMessage, error) {
	for {
		line, err := readTrimmedLine(reader)
		if len(line) > 0 && line[0] == '{' {
			var env struct {
				ID     *int            `json:"id"`
				Result json.RawMessage `json:"result"`
				Error  json.RawMessage `json:"error"`
			}
			if json.Unmarshal(line, &env) == nil && env.ID != nil && *env.ID == wantID {
				if len(env.Error) > 0 && string(bytes.TrimSpace(env.Error)) != "null" {
					return nil, fmt.Errorf("json-rpc error: %s", string(env.Error))
				}
				return env.Result, nil
			}
		}
		if err != nil {
			return nil, err
		}
	}
}

func runModelProbeCommand(ctx context.Context, argv []string, runners ModelProbeRunners) (string, error) {
	if len(argv) == 0 {
		return "", nil
	}
	if runners.Run != nil {
		return runners.Run(ctx, argv, probeModelsTimeout)
	}
	if runners.RunStdio != nil {
		return "", errors.New("未注入一次性命令探测执行器")
	}
	exe := resolveProbeExecutable(argv[0])
	tctx, cancel := context.WithTimeout(ctx, probeModelsTimeout)
	defer cancel()
	out, err := exec.CommandContext(tctx, exe, argv[1:]...).Output()
	return string(out), err
}

func runModelProbeStdio(
	ctx context.Context,
	argv []string,
	runners ModelProbeRunners,
	interact func(stdin io.Writer, stdout io.Reader) error,
) error {
	if len(argv) == 0 || interact == nil {
		return nil
	}
	if runners.RunStdio != nil {
		return runners.RunStdio(ctx, argv, probeModelsTimeout, interact)
	}
	if runners.Run != nil {
		return errors.New("未注入流式探测执行器")
	}
	exe := resolveProbeExecutable(argv[0])
	tctx, cancel := context.WithTimeout(ctx, probeModelsTimeout)
	defer cancel()
	cmd := exec.CommandContext(tctx, exe, argv[1:]...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	cmd.WaitDelay = loginShellCancelWaitDelay

	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdinPipe.Close()
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	interactErr := interact(stdinPipe, stdoutPipe)
	_ = stdinPipe.Close()
	cancel()
	_ = cmd.Wait()
	return interactErr
}

func resolveProbeExecutable(name string) string {
	if resolved, err := exec.LookPath(name); err == nil {
		return resolved
	}
	if found := FindExecutable(name); found != "" {
		return found
	}
	return name
}
