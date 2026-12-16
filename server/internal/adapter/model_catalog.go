package adapter

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// probeModelsTimeout 单次外部 CLI 模型列表探测超时。
const probeModelsTimeout = 8 * time.Second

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

// ProbeAgentModels 探测单个外部 Agent 的可选模型列表（优先本地配置，其次轻量 CLI 查询）。
func ProbeAgentModels(ctx context.Context, agent protocol.ExternalAgent, userHomeDir string) []protocol.AgentModelOption {
	if userHomeDir == "" {
		userHomeDir, _ = os.UserHomeDir()
	}
	switch agent.Integration {
	case protocol.IntegrationClaudeCode:
		return probeClaudeModels(userHomeDir)
	case protocol.IntegrationCodex:
		return probeCodexModels(userHomeDir)
	case protocol.IntegrationAgy:
		return probeAgyModels(ctx, agent)
	case protocol.IntegrationPi:
		return probePiModels(ctx, agent, userHomeDir)
	default:
		return nil
	}
}

func probeClaudeModels(userHomeDir string) []protocol.AgentModelOption {
	if userHomeDir != "" {
		if data, err := os.ReadFile(filepath.Join(userHomeDir, ".claude", "settings.json")); err == nil {
			if models := ParseClaudeSettingsModels(data); len(models) > 0 {
				return models
			}
		}
	}
	return []protocol.AgentModelOption{
		{ID: "opus", Label: "Opus"},
		{ID: "sonnet", Label: "Sonnet"},
		{ID: "haiku", Label: "Haiku"},
	}
}

// ParseClaudeSettingsModels 从 ~/.claude/settings.json 提取 modelPicker.options 与默认 model。
func ParseClaudeSettingsModels(data []byte) []protocol.AgentModelOption {
	var raw struct {
		Model       string `json:"model"`
		ModelPicker struct {
			Options []struct {
				Model string `json:"model"`
				Label string `json:"label"`
			} `json:"options"`
		} `json:"modelPicker"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil
	}
	var out []protocol.AgentModelOption
	seen := make(map[string]struct{})
	add := func(id, label string) {
		id = strings.TrimSpace(id)
		if id == "" {
			return
		}
		if _, ok := seen[id]; ok {
			return
		}
		seen[id] = struct{}{}
		out = append(out, protocol.AgentModelOption{ID: id, Label: strings.TrimSpace(label)})
	}
	for _, opt := range raw.ModelPicker.Options {
		add(opt.Model, opt.Label)
	}
	if len(out) == 0 && strings.TrimSpace(raw.Model) != "" {
		add(raw.Model, "")
	}
	return out
}

var (
	// codexModelLineRe 匹配 config.toml 顶层 model = "..." 配置行。
	codexModelLineRe = regexp.MustCompile(`(?m)^\s*model\s*=\s*"([^"]+)"`)
	// codexCatalogLineRe 匹配 config.toml 顶层 model_catalog_json = "..." 配置行。
	codexCatalogLineRe = regexp.MustCompile(`(?m)^\s*model_catalog_json\s*=\s*"([^"]+)"`)
)

func probeCodexModels(userHomeDir string) []protocol.AgentModelOption {
	if userHomeDir == "" {
		return nil
	}
	codexDir := filepath.Join(userHomeDir, ".codex")
	var configuredModel, catalogPath string
	if raw, err := os.ReadFile(filepath.Join(codexDir, "config.toml")); err == nil {
		text := string(raw)
		if m := codexModelLineRe.FindStringSubmatch(text); len(m) == 2 {
			configuredModel = strings.TrimSpace(m[1])
		}
		if m := codexCatalogLineRe.FindStringSubmatch(text); len(m) == 2 {
			catalogPath = strings.TrimSpace(m[1])
		}
	}
	candidates := []string{}
	if catalogPath != "" {
		candidates = append(candidates, catalogPath)
	}
	candidates = append(candidates, filepath.Join(codexDir, "models_cache.json"))

	var out []protocol.AgentModelOption
	for _, path := range candidates {
		if data, err := os.ReadFile(path); err == nil {
			if parsed := ParseCodexCatalogModels(data); len(parsed) > 0 {
				out = parsed
				break
			}
		}
	}
	if configuredModel != "" {
		found := false
		for _, item := range out {
			if item.ID == configuredModel {
				found = true
				break
			}
		}
		if !found {
			out = append([]protocol.AgentModelOption{{ID: configuredModel}}, out...)
		}
	}
	return out
}

// ParseCodexCatalogModels 从 Codex model_catalog_json / models_cache.json 提取可用模型列表。
func ParseCodexCatalogModels(data []byte) []protocol.AgentModelOption {
	var raw struct {
		Models []struct {
			Slug        string `json:"slug"`
			DisplayName string `json:"display_name"`
			Visibility  string `json:"visibility"`
		} `json:"models"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil
	}
	out := make([]protocol.AgentModelOption, 0, len(raw.Models))
	seen := make(map[string]struct{}, len(raw.Models))
	for _, m := range raw.Models {
		if strings.EqualFold(strings.TrimSpace(m.Visibility), "hide") {
			continue
		}
		id := strings.TrimSpace(m.Slug)
		if id == "" {
			continue
		}
		if _, ok := seen[id]; ok {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, protocol.AgentModelOption{ID: id, Label: strings.TrimSpace(m.DisplayName)})
	}
	return out
}

func probeAgyModels(ctx context.Context, agent protocol.ExternalAgent) []protocol.AgentModelOption {
	exe := resolveAgentExecutable(agent, "agy")
	if exe == "" {
		return nil
	}
	tctx, cancel := context.WithTimeout(ctx, probeModelsTimeout)
	defer cancel()
	out, err := exec.CommandContext(tctx, exe, "models").Output()
	if err != nil {
		return nil
	}
	return ParseAgyModelsOutput(string(out))
}

// ParseAgyModelsOutput 解析 `agy models` 输出（每行 `id\t显示名`）。
func ParseAgyModelsOutput(output string) []protocol.AgentModelOption {
	var out []protocol.AgentModelOption
	seen := make(map[string]struct{})
	scanner := bufio.NewScanner(strings.NewReader(output))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || !strings.Contains(line, "\t") {
			continue
		}
		parts := strings.SplitN(line, "\t", 2)
		id := strings.TrimSpace(parts[0])
		label := strings.TrimSpace(parts[1])
		if id == "" {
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

func probePiModels(ctx context.Context, agent protocol.ExternalAgent, userHomeDir string) []protocol.AgentModelOption {
	if exe := resolveAgentExecutable(agent, "pi"); exe != "" {
		tctx, cancel := context.WithTimeout(ctx, probeModelsTimeout)
		defer cancel()
		if out, err := exec.CommandContext(tctx, exe, "--list-models").Output(); err == nil {
			if parsed := ParsePiListModelsOutput(string(out)); len(parsed) > 0 {
				return parsed
			}
		}
	}
	if userHomeDir != "" {
		if data, err := os.ReadFile(filepath.Join(userHomeDir, ".pi", "agent", "settings.json")); err == nil {
			var raw struct {
				DefaultProvider string `json:"defaultProvider"`
				DefaultModel    string `json:"defaultModel"`
			}
			if json.Unmarshal(data, &raw) == nil && strings.TrimSpace(raw.DefaultModel) != "" {
				id := strings.TrimSpace(raw.DefaultModel)
				if p := strings.TrimSpace(raw.DefaultProvider); p != "" && !strings.HasPrefix(id, p+"/") {
					id = p + "/" + id
				}
				return []protocol.AgentModelOption{{ID: id}}
			}
		}
	}
	return nil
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

func resolveAgentExecutable(agent protocol.ExternalAgent, fallback string) string {
	name := agent.ExecutableName()
	if name == "" {
		name = fallback
	}
	if path, err := exec.LookPath(name); err == nil {
		return path
	}
	return FindExecutable(name)
}
