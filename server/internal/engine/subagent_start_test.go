package engine

import (
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestResolveSubagentModelAndEffortAndReply(t *testing.T) {
	parentModel := "gpt-6.3-astra"
	parentEffort := "high"
	caller := protocol.Bot{
		ID:      "bot-parent",
		Name:    "Lumi",
		AgentID: "codex",
		Model:   &parentModel,
		Effort:  &parentEffort,
	}

	codex := protocol.BuiltinAgents()[1]
	claude := protocol.BuiltinAgents()[0]
	agy := protocol.BuiltinAgents()[2]

	// 1. 同 Agent 且未显式传参：继承父 Bot 的 model 与 effort
	model, effort := resolveSubagentModelAndEffort(caller, codex, mcp.SubagentStartParams{})
	if model != "gpt-6.3-astra" || effort != "high" {
		t.Fatalf("同 Agent 应继承父配置，got model=%q effort=%q", model, effort)
	}
	reply := formatSubagentStartReply("sub-1", codex, model, effort, "/tmp/repo")
	if !strings.Contains(reply, "- model: gpt-6.3-astra") || !strings.Contains(reply, "- effort: high") {
		t.Fatalf("返回摘要应回显 model 与 effort，实际：\n%s", reply)
	}

	// 2. 同 Agent 显式覆盖 model 与 effort
	explicitModel := "gpt-5.4"
	explicitEffort := "low"
	model, effort = resolveSubagentModelAndEffort(caller, codex, mcp.SubagentStartParams{
		Model:  &explicitModel,
		Effort: &explicitEffort,
	})
	if model != "gpt-5.4" || effort != "low" {
		t.Fatalf("显式参数应覆盖父配置，got model=%q effort=%q", model, effort)
	}

	// 3. 跨 Agent 且未显式传参：不误继承父 Bot 的 model/effort
	model, effort = resolveSubagentModelAndEffort(caller, claude, mcp.SubagentStartParams{})
	if model != "" || effort != "" {
		t.Fatalf("跨 Agent 不应继承父配置，got model=%q effort=%q", model, effort)
	}
	reply = formatSubagentStartReply("sub-2", claude, model, effort, "/tmp/repo")
	if !strings.Contains(reply, "- model: 默认") || !strings.Contains(reply, "- effort: 默认") {
		t.Fatalf("未指定时摘要应显示默认，实际：\n%s", reply)
	}

	// 4. AGY 目标即使传入 effort 也忽略，且摘要标明由模型决定
	agyModel := "gemini-4-neon-high"
	model, effort = resolveSubagentModelAndEffort(caller, agy, mcp.SubagentStartParams{
		Model:  &agyModel,
		Effort: &explicitEffort,
	})
	if model != "gemini-4-neon-high" || effort != "" {
		t.Fatalf("AGY 应忽略 effort，got model=%q effort=%q", model, effort)
	}
	reply = formatSubagentStartReply("sub-3", agy, model, effort, "/tmp/repo")
	if !strings.Contains(reply, "- model: gemini-4-neon-high") || !strings.Contains(reply, "- effort: 无（由模型决定）") {
		t.Fatalf("AGY 摘要应回显模型并标注 effort 由模型决定，实际：\n%s", reply)
	}

	// 5. subagent_models 格式化：Codex 展示 effort 档位与模型列表，AGY 标明模型自带等级
	codexModelsText := formatSubagentModelsReply(codex, []protocol.AgentModelOption{
		{ID: "gpt-6.3-astra", Label: "GPT-6.3 Astra"},
	})
	if !strings.Contains(codexModelsText, "支持 effort: none, minimal, low, medium, high, xhigh, max") ||
		!strings.Contains(codexModelsText, "- gpt-6.3-astra (GPT-6.3 Astra)") {
		t.Fatalf("Codex subagent_models 输出不符合预期：\n%s", codexModelsText)
	}
	agyModelsText := formatSubagentModelsReply(agy, []protocol.AgentModelOption{
		{ID: "gemini-4-neon-high", Label: "Gemini 4 Neon (High)"},
	})
	if !strings.Contains(agyModelsText, "支持 effort: 无（模型 ID 已自带等级）") ||
		!strings.Contains(agyModelsText, "- gemini-4-neon-high (Gemini 4 Neon (High))") {
		t.Fatalf("AGY subagent_models 输出不符合预期：\n%s", agyModelsText)
	}
}
