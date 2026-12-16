package adapter

import (
	"slices"
	"testing"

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

func TestModelCatalogParsers(t *testing.T) {
	claudeJSON := []byte(`{
		"model": "sonnet",
		"modelPicker": {
			"options": [
				{"model": "auto/deepseek-flash[1m]", "label": "DeepSeek Flash"},
				{"model": "auto/deepseek-flash[1m]", "label": "dup"},
				{"model": "tw/codex/gpt-6.3-astra", "label": "GPT-6.3 Astra"}
			]
		}
	}`)
	claude := ParseClaudeSettingsModels(claudeJSON)
	if len(claude) != 2 || claude[0].ID != "auto/deepseek-flash[1m]" || claude[1].Label != "GPT-6.3 Astra" {
		t.Fatalf("Claude 解析不符: %+v", claude)
	}

	codexJSON := []byte(`{
		"models": [
			{"slug": "gpt-6.3-astra", "display_name": "GPT-6.3 Astra"},
			{"slug": "hidden-model", "display_name": "Hidden", "visibility": "hide"}
		]
	}`)
	codex := ParseCodexCatalogModels(codexJSON)
	if len(codex) != 1 || codex[0].ID != "gpt-6.3-astra" {
		t.Fatalf("Codex 解析不符: %+v", codex)
	}

	agyOut := "Fetching available models...\ngemini-4-neon-high\tGemini 4 Neon (High)\nclaude-opus-5-5-high\tClaude Opus 5.5 (High)\n"
	agy := ParseAgyModelsOutput(agyOut)
	if len(agy) != 2 || agy[0].ID != "gemini-4-neon-high" || agy[0].Label != "Gemini 4 Neon (High)" {
		t.Fatalf("AGY 解析不符: %+v", agy)
	}

	piOut := "provider         model                    context  max-out  thinking  images\n" +
		"google-ai-ultra  gemini-4-neon            1.0M     65.5K    yes       yes\n" +
		"magpie           deepseek/deepseek-v4-pro 1M       393.2K   yes       yes\n"
	pi := ParsePiListModelsOutput(piOut)
	if len(pi) != 2 || pi[0].ID != "google-ai-ultra/gemini-4-neon" || pi[1].ID != "magpie/deepseek/deepseek-v4-pro" {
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
