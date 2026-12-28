package engine

import (
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestADRStep1ReplyCloseLockedRejectsArchivedProjectAndNonDispatch 覆盖 RPC 路径无法触达的 close 条件。
func TestADRStep1ReplyCloseLockedRejectsArchivedProjectAndNonDispatch(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	created, err := e.createProject(createProjectParams{Name: "内部关闭项目", LeadBotID: &lead.ID})
	if err != nil {
		t.Fatal(err)
	}
	projectID := created.Project.ID
	var dispatchThread, userThread protocol.Thread
	e.doSync(func() {
		dispatchThread, err = e.createThreadRecordLocked(lead, "派单话题", protocol.ThreadKindDispatch, nil, nil, &projectID, &lead.ID)
		if err != nil {
			t.Errorf("创建派单话题失败: %v", err)
			return
		}
		userThread, err = e.createThreadRecordLocked(lead, "用户话题", protocol.ThreadKindUser, nil, nil, &projectID, nil)
		if err != nil {
			t.Errorf("创建用户话题失败: %v", err)
		}
	})
	if dispatchThread.ID == "" || userThread.ID == "" {
		t.Fatal("测试话题创建失败")
	}
	fromBot := lead.ID
	dispatchTask := protocol.DispatchTask{
		ID: "task-dispatch-close", BotID: lead.ID, BotName: lead.Name, ThreadID: dispatchThread.ID,
		FromBotID: &fromBot, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusCompleted,
	}
	userTask := protocol.DispatchTask{
		ID: "task-user-close", BotID: lead.ID, BotName: lead.Name, ThreadID: userThread.ID,
		FromBotID: &fromBot, CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusCompleted,
	}
	caller := mcp.Caller{Bot: lead, ThreadID: dispatchThread.ID}

	// 条件 3：项目已归档时忽略 close
	if err := e.projectSync(func() error {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			t.Fatalf("项目不存在")
		}
		project.Status = protocol.ProjectStatusArchived
		return e.saveProjectLocked(project)
	}); err != nil {
		t.Fatal(err)
	}
	var archivedMsg string
	e.doSync(func() { archivedMsg = e.closeDispatchThreadAfterReplyLocked(caller, dispatchTask, true) })
	if !strings.Contains(archivedMsg, "已忽略 close") || !strings.Contains(archivedMsg, "归档") {
		t.Fatalf("归档项目应忽略 close: %q", archivedMsg)
	}
	if got := loadThreadByID(t, st, dispatchThread.ID); !got.IsOpen() {
		t.Fatalf("归档项目派单话题不应被关闭: %+v", got)
	}

	// 恢复活跃，非派单话题即使任务来自 Bot 也不能被关闭
	if err := e.projectSync(func() error {
		project, ok := e.findProjectLocked(projectID)
		if !ok {
			t.Fatalf("项目不存在")
		}
		project.Status = protocol.ProjectStatusActive
		return e.saveProjectLocked(project)
	}); err != nil {
		t.Fatal(err)
	}
	var nonDispatchMsg string
	e.doSync(func() { nonDispatchMsg = e.closeDispatchThreadAfterReplyLocked(caller, userTask, true) })
	if !strings.Contains(nonDispatchMsg, "已忽略 close") || !strings.Contains(nonDispatchMsg, "派单会话") {
		t.Fatalf("非派单话题应忽略 close: %q", nonDispatchMsg)
	}
	if got := loadThreadByID(t, st, userThread.ID); !got.IsOpen() {
		t.Fatalf("非派单话题不应被关闭: %+v", got)
	}
}
