package engine

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// newLeadFixture 带临时默认项目根目录的引擎与一个普通长期 Bot（非负责人）。
func newLeadFixture(t *testing.T) (*Engine, *store.SQLStore, protocol.Bot) {
	t.Helper()
	e, st := newAuditEngine(t)
	withDefaultProjectRoot(t, filepath.Join(t.TempDir(), "LuluBot"))
	createProjectTestLead(t, e)
	other, err := e.createBotRecord("普通Bot", nil, "claude-code", nil, "other-bot")
	if err != nil {
		t.Fatalf("创建普通 Bot 失败: %v", err)
	}
	e.doSync(func() { e.reloadLocked(true) })
	return e, st, other
}

// leadResidue 各类持久化实体的数量与目录清单，用于断言失败路径零残留。
type leadResidue struct {
	bots, threads, projects int
	botDirs, projectDirs    []string
}

func snapshotLeadResidue(t *testing.T, e *Engine, st *store.SQLStore) leadResidue {
	t.Helper()
	projects, err := st.LoadProjects()
	if err != nil {
		t.Fatalf("加载项目失败: %v", err)
	}
	names := func(dir string) []string {
		entries, _ := os.ReadDir(dir)
		out := make([]string, 0, len(entries))
		for _, en := range entries {
			out = append(out, en.Name())
		}
		return out
	}
	return leadResidue{
		bots:        len(st.LoadBots()),
		threads:     len(st.LoadThreads()),
		projects:    len(projects),
		botDirs:     names(filepath.Join(e.store.RootDir(), "bots")),
		projectDirs: names(st.ProjectsDir()),
	}
}

// assertNoLeadResidue 断言实体数量与目录清单回到 before；补偿删除的目录清理是异步的，故轮询等待。
func assertNoLeadResidue(t *testing.T, e *Engine, st *store.SQLStore, before leadResidue) {
	t.Helper()
	var after leadResidue
	for deadline := time.Now().Add(3 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		after = snapshotLeadResidue(t, e, st)
		if after.bots == before.bots && after.threads == before.threads && after.projects == before.projects &&
			slices.Equal(after.botDirs, before.botDirs) && slices.Equal(after.projectDirs, before.projectDirs) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("失败路径残留了数据：before=%+v after=%+v", before, after)
		}
	}
}

func storedBotByName(t *testing.T, st *store.SQLStore, name string) protocol.Bot {
	t.Helper()
	for _, b := range st.LoadBots() {
		if b.Name == name {
			return b
		}
	}
	t.Fatalf("未找到 Bot「%s」", name)
	return protocol.Bot{}
}

func TestCreateProjectNewLead(t *testing.T) {
	e, st, other := newLeadFixture(t)
	cursor := e.eventLog.Cursor()

	res, err := e.createProject(createProjectParams{Name: "新负责人项目", NewLead: &newLeadParams{Name: "项目负责人", AgentID: "codex"}})
	if err != nil {
		t.Fatalf("新建项目与负责人失败: %v", err)
	}
	lead := storedBotByName(t, st, "项目负责人")
	project := res.Project
	if project.LeadBotID != lead.ID || lead.ProjectID == nil || *lead.ProjectID != project.ID || lead.IsLead {
		t.Fatalf("负责人与项目引用不符：project=%+v lead=%+v", project, lead)
	}
	if lead.AgentID != "codex" || lead.Model != nil || lead.Effort != nil {
		t.Fatalf("负责人应只带所选 Agent：%+v", lead)
	}
	if persona, _ := adapter.ReadCustomInstructions(lead); strings.TrimSpace(persona) != "" {
		t.Fatalf("负责人不应有自定义人设：%q", persona)
	}

	var inMemory bool
	e.doSync(func() {
		_, botOK := e.findBotLocked(lead.ID)
		_, projOK := e.findProjectLocked(project.ID)
		inMemory = botOK && projOK && e.isProjectLeadBotLocked(lead.ID)
	})
	if !inMemory {
		t.Fatal("内存镜像应同时包含新 Bot 与项目，且新 Bot 是项目负责人")
	}

	var def *protocol.Thread
	for _, th := range st.LoadThreads() {
		if th.ID == lead.ID {
			th := th
			def = &th
		}
	}
	if def == nil || def.Kind != protocol.ThreadKindDefault || ptrValue(def.ProjectID) != project.ID || ptrValue(def.TargetDir) != ptrValue(project.Dir) {
		t.Fatalf("默认会话应绑定项目与项目目录：%+v", def)
	}

	// 事件顺序：Bot → 项目 → 默认会话，项目到达时负责人已在客户端镜像里
	frames, ok := e.eventLog.EventsAfter(cursor)
	if !ok {
		t.Fatal("读取事件失败")
	}
	order := map[string]int{}
	for i, raw := range frames {
		for _, name := range []string{protocol.EventBots, protocol.EventProjects, protocol.EventThreads} {
			if _, seen := order[name]; !seen && strings.Contains(string(raw), `"event":"`+name+`"`) {
				order[name] = i
			}
		}
	}
	if len(order) != 3 || !(order[protocol.EventBots] < order[protocol.EventProjects] && order[protocol.EventProjects] < order[protocol.EventThreads]) {
		t.Fatalf("广播顺序应为 bots → projects → threads，实际 %v", order)
	}

	// 新负责人能创建项目角色，普通 Bot（非负责人）不能
	backend := &engineMCPBackend{eng: e}
	roleParams := mcp.CreateBotParams{Name: "项目角色", AgentID: "claude-code", ProjectID: &project.ID}
	if _, err := backend.CreateBot(context.Background(), mcp.Caller{Bot: lead, ThreadID: lead.ID}, roleParams); err != nil {
		t.Fatalf("项目负责人应能创建项目角色: %v", err)
	}
	roleParams.Name = "越权角色"
	if _, err := backend.CreateBot(context.Background(), mcp.Caller{Bot: other, ThreadID: other.ID}, roleParams); err == nil || !strings.Contains(err.Error(), "只有该项目 lead") {
		t.Fatalf("非项目负责人应被拒绝: %v", err)
	}

	// 项目归档后负责人停服
	if _, err := e.archiveProject(archiveProjectParams{ProjectID: project.ID, Confirm: true}); err != nil {
		t.Fatalf("归档项目失败: %v", err)
	}
	var svcErr error
	e.doSync(func() {
		th, _ := e.defaultThreadForBotLocked(lead.ID)
		svcErr = e.threadServiceErrLocked(th)
	})
	if svcErr == nil || !strings.Contains(svcErr.Error(), "已停服") {
		t.Fatalf("项目归档后负责人应停服: %v", svcErr)
	}
}

func TestCreateProjectNewLeadRejectsInvalidInputWithoutResidue(t *testing.T) {
	e, st, other := newLeadFixture(t)
	before := snapshotLeadResidue(t, e, st)
	cases := []struct {
		label string
		lead  newLeadParams
		want  string
	}{
		{"名字为空", newLeadParams{Name: "  ", AgentID: "claude-code"}, "名字不能为空"},
		{"与现有 Bot 重名", newLeadParams{Name: other.Name, AgentID: "claude-code"}, "已存在同名 Bot"},
		{"缺 agent", newLeadParams{Name: "缺参负责人"}, "缺少参数 agent"},
		{"Agent 不存在", newLeadParams{Name: "坏 Agent 负责人", AgentID: "no-such-agent"}, "未找到外部 Agent"},
	}
	for _, tc := range cases {
		lead := tc.lead
		_, err := e.createProject(createProjectParams{Name: "应失败项目", NewLead: &lead})
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Fatalf("%s：期望错误含「%s」，实际 %v", tc.label, tc.want, err)
		}
		assertNoLeadResidue(t, e, st, before)
	}
	bad := "/nonexistent-lulubot-dir/project"
	if _, err := e.createProject(createProjectParams{Name: "坏目录项目", Dir: &bad, NewLead: &newLeadParams{Name: "坏目录负责人", AgentID: "claude-code"}}); err == nil {
		t.Fatal("项目目录非法应失败")
	}
	assertNoLeadResidue(t, e, st, before)
}

func TestCreateProjectNewLeadCompensatesOnProjectFailure(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root 不受目录只读限制")
	}
	e, st, _ := newLeadFixture(t)
	before := snapshotLeadResidue(t, e, st)

	// 项目托管目录不可写：事务前失败，Bot、工作目录、默认会话、项目都不应出现
	projectsDir := st.ProjectsDir()
	if err := os.Chmod(projectsDir, 0o555); err != nil {
		t.Fatalf("设置只读失败: %v", err)
	}
	_, err := e.createProject(createProjectParams{Name: "项目失败", NewLead: &newLeadParams{Name: "补偿负责人", AgentID: "claude-code"}})
	_ = os.Chmod(projectsDir, 0o755)
	if err == nil {
		t.Fatal("项目托管目录只读时应失败")
	}
	assertNoLeadResidue(t, e, st, before)

	// 工作区准备失败：事务已提交，需整项目补偿删除
	botsDir := filepath.Join(e.store.RootDir(), "bots")
	if err := os.Chmod(botsDir, 0o555); err != nil {
		t.Fatalf("设置只读失败: %v", err)
	}
	_, err = e.createProject(createProjectParams{Name: "工作区失败", NewLead: &newLeadParams{Name: "补偿负责人二", AgentID: "claude-code"}})
	_ = os.Chmod(botsDir, 0o755)
	if err == nil {
		t.Fatal("Bot 工作区不可写时应失败")
	}
	assertNoLeadResidue(t, e, st, before)
	e.doSync(func() {
		for _, b := range e.bots {
			if strings.HasPrefix(b.Name, "补偿负责人") {
				t.Errorf("内存镜像残留 Bot: %+v", b)
			}
		}
		for _, p := range e.projects {
			if strings.HasPrefix(p.Name, "工作区失败") {
				t.Errorf("内存镜像残留项目: %+v", p)
			}
		}
	})
}

func TestCreateProjectWithoutNewLeadKeepsDefaultLead(t *testing.T) {
	e, st, _ := newLeadFixture(t)
	before := len(st.LoadBots())
	res, err := e.createProject(createProjectParams{Name: "默认负责人项目"})
	if err != nil {
		t.Fatalf("创建失败: %v", err)
	}
	var globalLead string
	for _, b := range st.LoadBots() {
		if b.IsLead {
			globalLead = b.ID
		}
	}
	if res.Project.LeadBotID != globalLead || len(st.LoadBots()) != before {
		t.Fatalf("不传 newLead 应沿用全局 Lead 且不新建 Bot：%+v", res.Project)
	}
}
