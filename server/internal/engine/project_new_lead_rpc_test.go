package engine_test

import (
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestCreateProjectRPCNewLead(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	dir := t.TempDir()

	// newLead 与 leadBotId 同传：InvalidParams，项目与 Bot 都不创建
	botsBefore := len(h.store.LoadBots())
	r := c.call(protocol.MethodCreateProject, map[string]any{
		"name": "冲突项目", "dir": dir, "leadBotId": lead.ID,
		"newLead": map[string]any{"name": "冲突负责人", "agentId": "claude-code"},
	})
	if r.Error == nil || r.Error.Code != protocol.ErrCodeInvalidParams {
		t.Fatalf("newLead 与 leadBotId 同传应返回 InvalidParams: %+v", r)
	}
	if len(loadProjectsFatal(t, h)) != 0 || len(h.store.LoadBots()) != botsBefore {
		t.Fatal("冲突请求不应创建项目或 Bot")
	}

	// 只传 newLead：经 RPC 建出项目与项目负责人
	r = c.call(protocol.MethodCreateProject, map[string]any{
		"name": "RPC 负责人项目", "dir": dir,
		"newLead": map[string]any{"name": "RPC 负责人", "agentId": "claude-code"},
	})
	if r.Kind != protocol.ReplyKindProject || r.Project == nil {
		t.Fatalf("newLead 新建项目失败: %+v", r)
	}
	project := r.Project.Project
	var newLead protocol.Bot
	for _, b := range h.store.LoadBots() {
		if b.Name == "RPC 负责人" {
			newLead = b
		}
	}
	if project.LeadBotID != newLead.ID || newLead.ProjectID == nil || *newLead.ProjectID != project.ID {
		t.Fatalf("负责人与项目引用不符：project=%+v lead=%+v", project, newLead)
	}
}
