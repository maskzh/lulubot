package adapter

import (
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestGuard_InstructionsTerminology 守卫托管指令与项目上下文不再出现旧术语「话题」（落盘目录 topics/ 除外）。
func TestGuard_InstructionsTerminology(t *testing.T) {
	bot := protocol.Bot{
		ID:              "bot-guard",
		Name:            "Guard",
		MemoryNamespace: "bot-guard",
		IsLead:          true,
	}
	rendered := RenderInstructions(DefaultInstructionsTemplate, bot, "/shared")
	if strings.Contains(rendered, "话题") {
		t.Fatalf("托管指令不应包含旧术语「话题」:\n%s", rendered)
	}
	for _, want := range []string{
		"首次回复主会话以外的新会话时",
		"IM 消息的回复会自动回到原聊天",
		"也可能是另一件事",
		"**历史会话**",
		"topics/",
	} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("托管指令缺少预期文案 %q:\n%s", want, rendered)
		}
	}

	projectRendered := RenderProjectInstructions(ProjectContext{
		ID:        "prj-guard",
		Name:      "守卫项目",
		LeadName:  "Guard",
		BoardPath: "/tmp/board.jsonl",
	})
	if strings.Contains(projectRendered, "话题") {
		t.Fatalf("项目上下文不应包含旧术语「话题」:\n%s", projectRendered)
	}
	for _, want := range []string{"开放会话", "派单会话", "用户会话", "新建会话"} {
		if !strings.Contains(projectRendered, want) {
			t.Fatalf("项目上下文缺少预期文案 %q:\n%s", want, projectRendered)
		}
	}
}
