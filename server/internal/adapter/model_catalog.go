package adapter

import (
	"bufio"
	"context"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// probeModelsTimeout 单次外部 CLI 模型列表探测超时（AGY 冷启动并拉取云端列表常规耗时 5–16s，留足并发余量）。
const probeModelsTimeout = 45 * time.Second

// ModelCommandRunner 执行外部 CLI 探测命令的函数签名（通常由 loginShell.Run 注入以继承用户 PATH 与代理环境）。
type ModelCommandRunner func(ctx context.Context, argv []string, timeout time.Duration) (string, error)

// agyMultiSpaceRe 匹配 TTY 对齐输出中两格及以上空白分隔符。
var agyMultiSpaceRe = regexp.MustCompile(`\s{2,}`)

// derefTrimmed 读取可选字符串并去除首尾空白。
func derefTrimmed(s *string) string {
	if s == nil {
		return ""
	}
	return strings.TrimSpace(*s)
}

// ModelAndThinkingArguments 按各外部 Agent 的 CLI 规范拼接模型与思考等级参数（新建与恢复会话共用）。
func ModelAndThinkingArguments(integration protocol.AgentIntegration, model string, thinkingLevel string) []string {
	var args []string
	if m := strings.TrimSpace(model); m != "" {
		args = append(args, "--model", m)
	}
	if t := strings.TrimSpace(thinkingLevel); t != "" {
		switch integration {
		case protocol.IntegrationClaudeCode, protocol.IntegrationAgy:
			args = append(args, "--effort", t)
		case protocol.IntegrationCodex:
			args = append(args, "-c", "model_reasoning_effort="+t)
		case protocol.IntegrationPi:
			args = append(args, "--thinking", t)
		}
	}
	return args
}

// SupportsModelProbe 判断该接入类型是否支持通过官方 CLI 子命令探测模型列表。
func SupportsModelProbe(integration protocol.AgentIntegration) bool {
	return integration == protocol.IntegrationAgy || integration == protocol.IntegrationPi
}

// ProbeAgentModels 仅通过官方 CLI 子命令探测可选模型列表（AGY / Pi）；不读取 Claude / Codex 私有配置文件。
func ProbeAgentModels(ctx context.Context, agent protocol.ExternalAgent, run ModelCommandRunner) []protocol.AgentModelOption {
	switch agent.Integration {
	case protocol.IntegrationAgy:
		return probeAgyModels(ctx, agent, run)
	case protocol.IntegrationPi:
		return probePiModels(ctx, agent, run)
	default:
		return nil
	}
}

func probeAgyModels(ctx context.Context, agent protocol.ExternalAgent, run ModelCommandRunner) []protocol.AgentModelOption {
	exe := agent.ExecutableName()
	if exe == "" {
		exe = "agy"
	}
	out, err := runModelProbeCommand(ctx, []string{exe, "models"}, run)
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

func probePiModels(ctx context.Context, agent protocol.ExternalAgent, run ModelCommandRunner) []protocol.AgentModelOption {
	exe := agent.ExecutableName()
	if exe == "" {
		exe = "pi"
	}
	out, err := runModelProbeCommand(ctx, []string{exe, "--list-models"}, run)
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

func runModelProbeCommand(ctx context.Context, argv []string, run ModelCommandRunner) (string, error) {
	if len(argv) == 0 {
		return "", nil
	}
	if run != nil {
		return run(ctx, argv, probeModelsTimeout)
	}
	exe := argv[0]
	if resolved, err := exec.LookPath(exe); err == nil {
		exe = resolved
	} else if found := FindExecutable(exe); found != "" {
		exe = found
	}
	tctx, cancel := context.WithTimeout(ctx, probeModelsTimeout)
	defer cancel()
	out, err := exec.CommandContext(tctx, exe, argv[1:]...).Output()
	return string(out), err
}
