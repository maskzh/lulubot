package engine_test

import (
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestProjectBoardCardDerivedFieldsCannotBeForged(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "派生字段项目", nil, lead.ID)
	leadThread := createProjectThread(t, c, lead.ID, "lead 话题", &project.ID, nil)

	// 创建卡片时伪造 note / updatedAt 应被忽略，由日志条目派生
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "  初始说明  ",
		"card": map[string]any{
			"id": "c-1", "rev": 1, "title": "事项", "status": protocol.BoardCardTodo,
			"ownerBotId": lead.ID, "note": "伪造说明", "updatedAt": "1999-01-01T00:00:00.000Z",
		},
	}); r.Error != nil {
		t.Fatalf("lead 建卡失败: %+v", r)
	}
	card := boardState(t, h, project.ID).Cards["c-1"]
	if card.Note != "初始说明" {
		t.Fatalf("卡片 note 应由日志文本派生: %q", card.Note)
	}
	if card.UpdatedAt == "" || card.UpdatedAt == "1999-01-01T00:00:00.000Z" {
		t.Fatalf("卡片 updatedAt 应派生而非伪造: %q", card.UpdatedAt)
	}
	firstUpdated, err := protocol.ParseTimestamp(card.UpdatedAt)
	if err != nil {
		t.Fatalf("updatedAt 应为合法 RFC3339: %q err=%v", card.UpdatedAt, err)
	}
	entries, err := h.store.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatalf("读取看板日志失败: %v", err)
	}
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindCard && entry.Card != nil && entry.Card.ID == "c-1" {
			if entry.Card.Note != "" || entry.Card.UpdatedAt != "" {
				t.Fatalf("写入日志的卡片不应携带派生字段: %+v", entry.Card)
			}
		}
	}

	// 普通说明不覆盖卡片
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "普通说明",
	}); r.Error != nil {
		t.Fatalf("写普通说明失败: %+v", r)
	}
	card = boardState(t, h, project.ID).Cards["c-1"]
	if card.Note != "初始说明" || card.UpdatedAt != firstUpdated.Format(protocol.WireTimeLayout) {
		t.Fatalf("普通 note 不应覆盖卡片: note=%q updatedAt=%q", card.Note, card.UpdatedAt)
	}

	// 更新卡片时伪造字段同样被忽略，派生字段随新条目更新
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "  第二次说明  ",
		"card": map[string]any{
			"id": "c-1", "rev": 2, "status": protocol.BoardCardDoing,
			"note": "伪造更新说明", "updatedAt": "1998-01-01T00:00:00.000Z",
		},
	}); r.Error != nil {
		t.Fatalf("lead 更新卡片失败: %+v", r)
	}
	card = boardState(t, h, project.ID).Cards["c-1"]
	if card.Note != "第二次说明" {
		t.Fatalf("更新后 note 应由新日志文本派生: %q", card.Note)
	}
	secondUpdated, err := protocol.ParseTimestamp(card.UpdatedAt)
	if err != nil {
		t.Fatalf("更新后 updatedAt 应为合法 RFC3339: %q err=%v", card.UpdatedAt, err)
	}
	if secondUpdated.Time.Before(firstUpdated.Time) || card.UpdatedAt == "1998-01-01T00:00:00.000Z" {
		t.Fatalf("更新后 updatedAt 应推进且不采用伪造值: first=%s second=%s", firstUpdated, card.UpdatedAt)
	}
}
