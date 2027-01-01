package engine

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// setupDeletableProject 构造一个含项目会话、项目角色 Bot、任务、定时任务与看板的项目，并返回无关会话用于对照。
func setupDeletableProject(t *testing.T, status string) (e *Engine, st *store.SQLStore, project protocol.Project, lead, role protocol.Bot, projThread, plainThread protocol.Thread) {
	t.Helper()
	e, st = newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	externalDir := t.TempDir()
	project = protocol.Project{ID: "prj-del", Name: "del", LeadBotID: lead.ID, Status: status, Dir: &externalDir}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	role, err = e.createBotRecordSpec(botCreateSpec{Name: "项目角色", AgentID: lead.AgentID, ProjectID: &project.ID})
	if err != nil {
		t.Fatal(err)
	}
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		projThread, err = e.createThreadRecordLocked(lead, "项目会话", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		if err == nil {
			plainThread, err = e.createThreadRecordLocked(lead, "普通会话", protocol.ThreadKindUser, nil, nil, nil, nil)
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{ID: "task-proj", Status: protocol.TaskStatusCompleted, ThreadID: projThread.ID, BotID: lead.ID}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{ID: "task-plain", Status: protocol.TaskStatusCompleted, ThreadID: plainThread.ID, BotID: lead.ID}); err != nil {
		t.Fatal(err)
	}
	cron := "* * * * *"
	sched := protocol.BotSchedule{ID: "sch-proj", BotID: lead.ID, ProjectID: &project.ID, ThreadID: projThread.ID, Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &cron}}
	if err := st.CreateSchedule(sched); err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.UpsertBoardState(project.ID, func(s *store.BoardState) bool { s.CoordinatorBotID = lead.ID; return true }); err != nil {
		t.Fatal(err)
	}
	return
}

func TestDeleteProjectRemovesEverything(t *testing.T) {
	for _, status := range []string{protocol.ProjectStatusArchived, protocol.ProjectStatusActive} {
		t.Run(status, func(t *testing.T) { testDeleteProjectRemovesEverything(t, status) })
	}
}

func testDeleteProjectRemovesEverything(t *testing.T, status string) {
	e, st, project, lead, role, projThread, plainThread := setupDeletableProject(t, status)
	externalFile := filepath.Join(*project.Dir, "keep.txt")
	if err := os.WriteFile(externalFile, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := e.deleteProject(deleteProjectParams{ProjectID: project.ID}); err != nil {
		t.Fatalf("删除项目失败: %v", err)
	}
	if projects, _ := st.LoadProjects(); len(projects) != 0 {
		t.Fatalf("项目行应被删除: %+v", projects)
	}
	for _, th := range st.LoadThreads() {
		if th.ID == projThread.ID || th.BotID == role.ID {
			t.Fatalf("项目会话与角色 Bot 会话应被删除: %+v", th)
		}
	}
	for _, b := range st.LoadBots() {
		if b.ID == role.ID {
			t.Fatalf("项目角色 Bot 应被删除")
		}
	}
	for _, tk := range st.LoadTasks() {
		if tk.ID == "task-proj" {
			t.Fatalf("项目会话任务应被删除")
		}
	}
	for _, sc := range st.LoadSchedules() {
		if sc.ID == "sch-proj" {
			t.Fatalf("项目定时任务应被删除")
		}
	}
	if st.BoardExists(project.ID) {
		t.Fatalf("项目看板应被删除")
	}
	// 托管目录与会话运行目录由后台协程异步删除，轮询等待
	waitGone := func(path string) {
		t.Helper()
		for i := 0; i < 200; i++ {
			if _, err := os.Stat(path); os.IsNotExist(err) {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("目录应被删除: %s", path)
	}
	waitGone(st.ProjectDir(project.ID))
	waitGone(projThread.RunDir)
	if _, err := os.Stat(externalFile); err != nil {
		t.Fatalf("项目绑定的外部目录不应被触碰: %v", err)
	}
	// 非项目数据不受影响
	foundThread, foundTask, foundLead := false, false, false
	for _, th := range st.LoadThreads() {
		foundThread = foundThread || th.ID == plainThread.ID
	}
	for _, tk := range st.LoadTasks() {
		foundTask = foundTask || tk.ID == "task-plain"
	}
	for _, b := range st.LoadBots() {
		foundLead = foundLead || b.ID == lead.ID
	}
	if !foundThread || !foundTask || !foundLead {
		t.Fatalf("非项目数据应保留: thread=%v task=%v lead=%v", foundThread, foundTask, foundLead)
	}
	e.doSync(func() {
		if len(e.projects) != 0 {
			t.Fatalf("内存项目应被清理: %+v", e.projects)
		}
		for _, th := range e.threads {
			if th.ID == projThread.ID {
				t.Fatalf("内存会话应被清理")
			}
		}
		for _, tk := range e.tasks {
			if tk.ID == "task-proj" {
				t.Fatalf("内存任务应被清理")
			}
		}
	})
}

func TestDeleteProjectUnknownProjectFails(t *testing.T) {
	e, _ := newAuditEngine(t)
	if err := e.deleteProject(deleteProjectParams{ProjectID: "prj-none"}); err == nil {
		t.Fatalf("不存在的项目应报错")
	}
}

func TestDeleteProjectRetryConvergesAfterFailure(t *testing.T) {
	e, st, project, _, _, projThread, _ := setupDeletableProject(t, protocol.ProjectStatusActive)
	failed := false
	st.SetTxOpHook(func(op string) error {
		if op == "delete_project" && !failed {
			failed = true
			return fmt.Errorf("注入失败")
		}
		return nil
	})
	t.Cleanup(func() { st.SetTxOpHook(nil) })
	if err := e.deleteProject(deleteProjectParams{ProjectID: project.ID}); err == nil {
		t.Fatalf("首次删除应因注入失败返回错误")
	}
	if projects, _ := st.LoadProjects(); len(projects) != 1 {
		t.Fatalf("事务失败后项目行应保留作为重试入口: %+v", projects)
	}
	if err := e.deleteProject(deleteProjectParams{ProjectID: project.ID}); err != nil {
		t.Fatalf("重试应收敛: %v", err)
	}
	if projects, _ := st.LoadProjects(); len(projects) != 0 {
		t.Fatalf("重试后项目应被删除: %+v", projects)
	}
	for _, th := range st.LoadThreads() {
		if th.ID == projThread.ID {
			t.Fatalf("重试后项目会话应被删除")
		}
	}
}

func TestRemoveManagedDirOnlyRemovesDirectChildren(t *testing.T) {
	root := t.TempDir()
	child := filepath.Join(root, "child")
	nested := filepath.Join(child, "nested")
	outside := t.TempDir()
	link := filepath.Join(root, "link")
	for _, dir := range []string{nested} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(outside, link); err != nil {
		t.Fatal(err)
	}
	removeManagedDir(root, "")
	removeManagedDir(root, nested)
	removeManagedDir(root, outside)
	removeManagedDir(root, link)
	for _, path := range []string{root, nested, outside, link} {
		if _, err := os.Lstat(path); err != nil {
			t.Fatalf("不应删除 %s: %v", path, err)
		}
	}
	removeManagedDir(root, child)
	if _, err := os.Stat(child); !os.IsNotExist(err) {
		t.Fatalf("根目录的直接子目录应被删除: %v", err)
	}
}
