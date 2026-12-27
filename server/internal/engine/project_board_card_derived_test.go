package engine_test

import (
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestProjectBoardPostCardRejectedAndNoteWritten(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "卡片停用项目", nil, lead.ID)
	leadThread := createProjectThread(t, c, lead.ID, "lead 话题", &project.ID, nil)
	startThreadTask(t, h, c, leadThread.ID, "开工")

	r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "  初始说明  ",
		"card": map[string]any{"id": "c-1", "rev": 1, "title": "事项", "status": protocol.BoardCardTodo, "ownerBotId": lead.ID},
	})
	if r.Error == nil || r.Error.Message != "卡片已停用，事项请用话题承载" {
		t.Fatalf("带 card 的 board_post 应直接拒绝: %+v", r)
	}
	entries, err := h.store.LoadBoardEntries(project.ID)
	if err != nil {
		t.Fatalf("读取看板日志失败: %v", err)
	}
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindCard || entry.Card != nil {
			t.Fatalf("被拒绝的 card 调用不应落盘: %+v", entry)
		}
	}
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{"text": "  普通说明  "}); r.Error != nil {
		t.Fatalf("写普通说明失败: %+v", r)
	}
	entries, _ = h.store.LoadBoardEntries(project.ID)
	found := false
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindNote && entry.Text == "普通说明" {
			found = true
		}
	}
	if !found {
		t.Fatalf("普通说明应按 note 写入日志: %+v", entries)
	}
}
