package engine

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func runProjectCallWithHandoff(t *testing.T, e *Engine, projectID, nextLeadID string, call func() error) error {
	t.Helper()
	gateEntered := make(chan struct{})
	release := make(chan struct{})
	e.cmdCh <- func() {
		close(gateEntered)
		<-release
	}
	select {
	case <-gateEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("等待主循环闸门超时")
	}
	done := make(chan error, 1)
	go func() { done <- call() }()
	deadline := time.Now().Add(2 * time.Second)
	for len(e.cmdCh) == 0 {
		if time.Now().After(deadline) {
			close(release)
			t.Fatal("等待项目解析入队超时")
		}
		time.Sleep(time.Millisecond)
	}
	// 排在项目解析之后、写入闭包之前完成 Lead 交接
	e.cmdCh <- func() {
		p, ok := e.findProjectLocked(projectID)
		if !ok {
			return
		}
		p.LeadBotID = nextLeadID
		_ = e.saveProjectLocked(p)
	}
	close(release)
	select {
	case err := <-done:
		return err
	case <-time.After(3 * time.Second):
		t.Fatal("等待项目调用完成超时")
		return nil
	}
}

func TestProjectMCPAuthRejectsOldLeadAfterHandoff(t *testing.T) {
	e, _ := newAuditEngine(t)
	oldLead, err := e.createBotRecord("旧Lead", nil, "claude-code", nil, "old-lead")
	if err != nil {
		t.Fatalf("创建旧 Lead 失败: %v", err)
	}
	nextLead, err := e.createBotRecord("新Lead", nil, "claude-code", nil, "next-lead")
	if err != nil {
		t.Fatalf("创建新 Lead 失败: %v", err)
	}
	if !e.doSync(func() { e.reloadLocked(true) }) {
		t.Fatal("刷新 Bot 状态失败")
	}
	oldLead, _ = e.findBotByIDForTest(t, oldLead.ID)
	nextLead, _ = e.findBotByIDForTest(t, nextLead.ID)
	backend := &engineMCPBackend{eng: e}
	oldCaller := mcp.Caller{Bot: oldLead, ThreadID: oldLead.ID}
	ctx := context.Background()

	// 1. 交接后旧 Lead 改名被拒，新 Lead 可正常改名
	created, err := e.createProject(createProjectParams{Name: "交接改名项目", LeadBotID: &oldLead.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	if _, err := e.inviteProjectMember(projectMemberParams{ProjectID: created.Project.ID, BotID: nextLead.ID}); err != nil {
		t.Fatalf("邀请新 Lead 失败: %v", err)
	}
	newName := "旧Lead篡改"
	updateErr := runProjectCallWithHandoff(t, e, created.Project.ID, nextLead.ID, func() error {
		_, err := backend.UpdateProject(ctx, oldCaller, mcp.ProjectUpdateParams{Project: created.Project.ID, Name: &newName})
		return err
	})
	if updateErr == nil || !strings.Contains(updateErr.Error(), "只有全局 Lead 或项目的活跃 Lead") {
		t.Fatalf("交接后旧 Lead 改名应被拒绝: %v", updateErr)
	}
	got := projectFromEngine(t, e, created.Project.ID)
	if got.LeadBotID != nextLead.ID || got.Name != "交接改名项目" {
		t.Fatalf("旧 Lead 改名不应落盘: %+v", got)
	}
	nextCaller := mcp.Caller{Bot: nextLead, ThreadID: nextLead.ID}
	fixedName := "新Lead改名"
	if _, err := backend.UpdateProject(ctx, nextCaller, mcp.ProjectUpdateParams{Project: created.Project.ID, Name: &fixedName}); err != nil {
		t.Fatalf("新 Lead 应可更新项目: %v", err)
	}
	if got := projectFromEngine(t, e, created.Project.ID); got.Name != fixedName {
		t.Fatalf("新 Lead 改名未生效: %+v", got)
	}

	// 2. 交接后旧 Lead 归档被拒，项目保持 active
	archiveProject, err := e.createProject(createProjectParams{Name: "交接归档项目", LeadBotID: &oldLead.ID})
	if err != nil {
		t.Fatalf("创建归档测试项目失败: %v", err)
	}
	if _, err := e.inviteProjectMember(projectMemberParams{ProjectID: archiveProject.Project.ID, BotID: nextLead.ID}); err != nil {
		t.Fatalf("邀请新 Lead 失败: %v", err)
	}
	archiveErr := runProjectCallWithHandoff(t, e, archiveProject.Project.ID, nextLead.ID, func() error {
		_, err := backend.ArchiveProject(ctx, oldCaller, mcp.ProjectArchiveParams{Project: archiveProject.Project.ID, Confirm: true})
		return err
	})
	if archiveErr == nil || !strings.Contains(archiveErr.Error(), "只有全局 Lead 或项目的活跃 Lead") {
		t.Fatalf("交接后旧 Lead 归档应被拒绝: %v", archiveErr)
	}
	got = projectFromEngine(t, e, archiveProject.Project.ID)
	if got.LeadBotID != nextLead.ID || got.Status != protocol.ProjectStatusActive {
		t.Fatalf("旧 Lead 归档不应落盘: %+v", got)
	}
}

func (e *Engine) findBotByIDForTest(t *testing.T, id string) (protocol.Bot, bool) {
	t.Helper()
	var (
		bot protocol.Bot
		ok  bool
	)
	e.doSync(func() { bot, ok = e.findBotLocked(id) })
	if !ok {
		t.Fatalf("未找到 Bot %s", id)
	}
	return bot, ok
}

func projectFromEngine(t *testing.T, e *Engine, projectID string) protocol.Project {
	t.Helper()
	var (
		p  protocol.Project
		ok bool
	)
	e.doSync(func() { p, ok = e.findProjectLocked(projectID) })
	if !ok {
		t.Fatalf("未找到项目 %s", projectID)
	}
	return p
}

func TestProjectMCPCreateBotLockedLeadCheckNoDeadlock(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建全局 Lead 失败: %v", err)
	}
	projectLead, err := e.createBotRecord("项目Lead", nil, "claude-code", nil, "proj-lead")
	if err != nil {
		t.Fatalf("创建项目 Lead 失败: %v", err)
	}
	if !e.doSync(func() { e.reloadLocked(true) }) {
		t.Fatal("刷新 Bot 状态失败")
	}
	projectLead, _ = e.findBotByIDForTest(t, projectLead.ID)
	created, err := e.createProject(createProjectParams{Name: "Lead 死锁回归项目", LeadBotID: &projectLead.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	backend := &engineMCPBackend{eng: e}
	ctx := context.Background()
	leadCaller := mcp.Caller{Bot: lead, ThreadID: lead.ID}
	projectLeadCaller := mcp.Caller{Bot: projectLead, ThreadID: projectLead.ID}
	callWithTimeout := func(label string, fn func() (string, error)) (string, error) {
		t.Helper()
		type result struct {
			text string
			err  error
		}
		ch := make(chan result, 1)
		go func() {
			text, err := fn()
			ch <- result{text: text, err: err}
		}()
		select {
		case r := <-ch:
			return r.text, r.err
		case <-time.After(2 * time.Second):
			t.Fatalf("%s 超时（疑似主循环死锁）", label)
			return "", nil
		}
	}

	text, err := callWithTimeout("全局 Lead bot_create", func() (string, error) {
		return backend.CreateBot(ctx, leadCaller, mcp.CreateBotParams{Name: "普通新Bot", AgentID: "claude-code"})
	})
	if err != nil || !strings.Contains(text, "已创建「普通新Bot」") {
		t.Fatalf("全局 Lead 创建普通 Bot 失败: text=%q err=%v", text, err)
	}
	_, err = callWithTimeout("项目 Lead bot_create", func() (string, error) {
		return backend.CreateBot(ctx, projectLeadCaller, mcp.CreateBotParams{Name: "不应创建", AgentID: "claude-code"})
	})
	if err == nil || !strings.Contains(err.Error(), "只有 lead Bot 可以管理其他 Bot") {
		t.Fatalf("项目 Lead 调用 bot_create（无 project）应被拒绝: %v", err)
	}
	text, err = callWithTimeout("项目列表", func() (string, error) {
		return backend.ListProjects(ctx, leadCaller)
	})
	if err != nil || !strings.Contains(text, created.Project.ID) {
		t.Fatalf("操作后引擎应仍可立即响应: text=%q err=%v", text, err)
	}
	for _, bot := range st.LoadBots() {
		if bot.Name == "不应创建" {
			t.Fatalf("项目 Lead 不应成功创建 Bot: %+v", bot)
		}
	}
}
