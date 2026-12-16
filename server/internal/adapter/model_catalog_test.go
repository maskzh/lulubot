package adapter

import (
	"context"
	"slices"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestModelAndThinkingArgumentsAllFourAgents(t *testing.T) {
	cases := []struct {
		name        string
		integration protocol.AgentIntegration
		model       string
		thinking    string
		want        []string
	}{
		{
			name:        "Claude Code 模型与思考等级",
			integration: protocol.IntegrationClaudeCode,
			model:       "opus",
			thinking:    "high",
			want:        []string{"--model", "opus", "--effort", "high"},
		},
		{
			name:        "Codex 模型与思考等级",
			integration: protocol.IntegrationCodex,
			model:       "gpt-6.3-astra",
			thinking:    "xhigh",
			want:        []string{"--model", "gpt-6.3-astra", "-c", "model_reasoning_effort=xhigh"},
		},
		{
			name:        "AGY 模型与思考等级",
			integration: protocol.IntegrationAgy,
			model:       "gemini-4-neon-high",
			thinking:    "medium",
			want:        []string{"--model", "gemini-4-neon-high", "--effort", "medium"},
		},
		{
			name:        "Pi 模型与思考等级",
			integration: protocol.IntegrationPi,
			model:       "magpie/deepseek/deepseek-v4-pro",
			thinking:    "off",
			want:        []string{"--model", "magpie/deepseek/deepseek-v4-pro", "--thinking", "off"},
		},
		{
			name:        "均为空时不追加参数",
			integration: protocol.IntegrationCodex,
			model:       "   ",
			thinking:    "",
			want:        nil,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := ModelAndThinkingArguments(tc.integration, tc.model, tc.thinking)
			if !slices.Equal(got, tc.want) {
				t.Fatalf("got=%v want=%v", got, tc.want)
			}
		})
	}
}

func TestLaunchCommandIncludesModelAndThinkingOnFreshAndResume(t *testing.T) {
	model := "claude-opus-5-5"
	thinking := "xhigh"
	for _, hasConv := range []bool{false, true} {
		bot := protocol.Bot{
			ID:               "bot-1",
			Name:             "Lumi",
			AgentID:          "codex",
			WorkspacePath:    "/tmp/ws",
			HerdrSessionName: "bot-lumi",
			HasConversation:  hasConv,
			Model:            &model,
			ThinkingLevel:    &thinking,
		}
		agent := protocol.ExternalAgent{
			ID:            "codex",
			Name:          "Codex",
			Command:       []string{"codex", "--dangerously-bypass-hook-trust"},
			ResumeCommand: []string{"codex", "resume", "--last", "--dangerously-bypass-hook-trust"},
			Integration:   protocol.IntegrationCodex,
		}
		cmd := LaunchCommand(bot, agent, Helpers{}, LaunchOptions{})
		if !containsPair(cmd, "--model", model) {
			t.Fatalf("hasConv=%v 缺少 --model: %v", hasConv, cmd)
		}
		if !containsPair(cmd, "-c", "model_reasoning_effort="+thinking) {
			t.Fatalf("hasConv=%v 缺少 model_reasoning_effort: %v", hasConv, cmd)
		}
	}
}

func TestProbeAgentModelsOnlyUsesOfficialCLIs(t *testing.T) {
	called := 0
	stub := func(_ context.Context, argv []string, _ time.Duration) (string, error) {
		called++
		if slices.Equal(argv, []string{"agy", "models"}) {
			return "\r⠋ Fetching available models...\rgemini-4-neon-high   Gemini 4 Neon (High)\nclaude-opus-5-5-high\tClaude Opus 5.5 (High)\n", nil
		}
		if slices.Equal(argv, []string{"pi", "--list-models"}) {
			return "provider  model  context  max-out  thinking  images\nmagpie    deepseek/deepseek-v4-pro  1M  393K  yes  yes\n", nil
		}
		return "", nil
	}

	// Claude Code 与 Codex 不读取本机私有配置，返回空（客户端走输入框）
	if got := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "claude-code", Command: []string{"claude"}, Integration: protocol.IntegrationClaudeCode}, stub); got != nil {
		t.Fatalf("Claude Code 不应探测本地配置，got=%+v", got)
	}
	if got := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "codex", Command: []string{"codex"}, Integration: protocol.IntegrationCodex}, stub); got != nil {
		t.Fatalf("Codex 不应探测本地配置，got=%+v", got)
	}
	if called != 0 {
		t.Fatalf("Claude/Codex 不应调用外部命令，called=%d", called)
	}

	// AGY 与 Pi 经注入的 runner（loginShell）探测
	agy := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "agy", Command: []string{"agy"}, Integration: protocol.IntegrationAgy}, stub)
	if len(agy) != 2 || agy[0].ID != "gemini-4-neon-high" || agy[0].Label != "Gemini 4 Neon (High)" || agy[1].ID != "claude-opus-5-5-high" {
		t.Fatalf("AGY 解析不符: %+v", agy)
	}

	pi := ProbeAgentModels(context.Background(), protocol.ExternalAgent{ID: "pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}, stub)
	if len(pi) != 1 || pi[0].ID != "magpie/deepseek/deepseek-v4-pro" {
		t.Fatalf("Pi 解析不符: %+v", pi)
	}
}

func containsPair(argv []string, k, v string) bool {
	for i := 0; i+1 < len(argv); i++ {
		if argv[i] == k && argv[i+1] == v {
			return true
		}
	}
	return false
}
