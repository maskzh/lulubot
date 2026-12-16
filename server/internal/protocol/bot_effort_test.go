package protocol

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestBotEffortJSONAndLegacyThinkingLevelCompat(t *testing.T) {
	effort := "high"
	bot := Bot{
		ID:      "bot-1",
		Name:    "Lumi",
		AgentID: "codex",
		Effort:  &effort,
	}
	raw, err := json.Marshal(bot)
	if err != nil {
		t.Fatalf("Marshal 失败: %v", err)
	}
	if !strings.Contains(string(raw), `"effort":"high"`) || strings.Contains(string(raw), `"thinkingLevel"`) {
		t.Fatalf("序列化应使用 effort 字段而非 thinkingLevel: %s", string(raw))
	}

	// 兼容旧版 thinkingLevel 字段
	legacyJSON := `{"id":"bot-1","name":"Lumi","agentId":"codex","thinkingLevel":"xhigh"}`
	var decoded Bot
	if err := json.Unmarshal([]byte(legacyJSON), &decoded); err != nil {
		t.Fatalf("Unmarshal 旧 JSON 失败: %v", err)
	}
	if decoded.Effort == nil || *decoded.Effort != "xhigh" {
		t.Fatalf("应兼容解码 thinkingLevel 到 Effort，实际：%v", decoded.Effort)
	}
}
