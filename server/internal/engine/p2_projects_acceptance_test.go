package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func adapterMemoryLocation(root string) memory.Location {
	return memory.DefaultLocation(root)
}

func p2SnapshotTree(t *testing.T, root string) map[string]string {
	t.Helper()
	out := map[string]string{}
	err := filepath.Walk(root, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		if info.IsDir() {
			out[rel+"/"] = "dir"
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		out[rel] = info.Mode().String() + "\n" + string(data)
		return nil
	})
	if err != nil {
		t.Fatalf("snapshot tree %s 失败: %v", root, err)
	}
	return out
}

func createProjectRPC(t *testing.T, c *unixRPCClient, name string, dir *string, leadID string) protocol.Project {
	t.Helper()
	params := map[string]any{"name": name, "leadBotId": leadID}
	if dir != nil {
		params["dir"] = *dir
	}
	r := c.call(protocol.MethodCreateProject, params)
	if r.Kind != protocol.ReplyKindProject || r.Project == nil {
		t.Fatalf("createProject 失败: %+v", r)
	}
	return r.Project.Project
}

func inviteProjectRPC(t *testing.T, c *unixRPCClient, projectID, botID string) protocol.Project {
	t.Helper()
	r := c.call(protocol.MethodInviteProjectMember, map[string]any{"projectId": projectID, "botId": botID})
	if r.Kind != protocol.ReplyKindProject || r.Project == nil {
		t.Fatalf("inviteProjectMember 失败: %+v", r)
	}
	return r.Project.Project
}

func createProjectThread(t *testing.T, c *unixRPCClient, botID, title string, projectID *string, targetDir *string) protocol.Thread {
	t.Helper()
	params := map[string]any{"botId": botID, "title": title}
	if projectID != nil {
		params["projectId"] = *projectID
	}
	if targetDir != nil {
		params["targetDir"] = *targetDir
	}
	r := c.call(protocol.MethodCreateThread, params)
	if r.Kind != protocol.ReplyKindThread || r.Thread == nil {
		t.Fatalf("createThread 失败: %+v", r)
	}
	return *r.Thread
}

func mcpCallJSON(c *unixRPCClient, botID, tool string, args map[string]any) protocol.EngineReply {
	c.t.Helper()
	raw, _ := json.Marshal(args)
	return c.call(protocol.MethodMCPCall, map[string]any{"botId": botID, "tool": tool, "arguments": string(raw)})
}

func startThreadTask(t *testing.T, h *testHarness, c *unixRPCClient, threadID, prompt string) protocol.DispatchTask {
	t.Helper()
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadID, "prompt": prompt, "displayPrompt": prompt}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("投递话题 %s 失败: %+v", threadID, r)
	}
	waitUntil(t, 2*time.Second, "话题收到消息 "+threadID, func() bool { return len(threadMessages(h, h.runner, threadID)) >= 1 })
	task, ok := runningTaskOnThread(h, threadID)
	if !ok {
		t.Fatalf("话题 %s 应有运行中任务", threadID)
	}
	return task
}

func mcpCallInThread(t *testing.T, h *testHarness, c *unixRPCClient, botID, threadID, tool string, args map[string]any) protocol.EngineReply {
	t.Helper()
	th := loadThread(t, h, threadID)
	if th.Run == nil || th.Run.TerminalName == "" {
		startThreadTask(t, h, c, threadID, "开始协作")
		th = loadThread(t, h, threadID)
	}
	if th.Run == nil || th.Run.TerminalName == "" {
		t.Fatalf("话题 %s 缺少运行终端，无法模拟 MCP 调用", threadID)
	}
	raw, _ := json.Marshal(args)
	return c.call(protocol.MethodMCPCall, map[string]any{
		"botId":      botID,
		"sessionKey": th.Run.TerminalName,
		"tool":       tool,
		"arguments":  string(raw),
	})
}

func loadProjectsFatal(t *testing.T, h *testHarness) []protocol.Project {
	t.Helper()
	projects, err := h.store.LoadProjects()
	if err != nil {
		t.Fatalf("加载项目列表失败: %v", err)
	}
	return projects
}

func findProjectInStore(t *testing.T, h *testHarness, id string) protocol.Project {
	t.Helper()
	for _, p := range loadProjectsFatal(t, h) {
		if p.ID == id {
			return p
		}
	}
	t.Fatalf("未找到项目 %s", id)
	return protocol.Project{}
}

func boardState(t *testing.T, h *testHarness, projectID string) (state struct {
	LastSeq         int
	ReadSeqByThread map[string]int
	WakeCountByTurn map[string]int
	CircuitBroken   map[string]bool
	Cards           map[string]protocol.BoardCard
}) {
	t.Helper()
	st, err := h.store.LoadBoardState(projectID)
	if err != nil {
		t.Fatalf("加载看板状态失败: %v", err)
	}
	state.LastSeq = st.LastSeq
	state.ReadSeqByThread = st.ReadSeqByThread
	state.WakeCountByTurn = st.WakeCountByTurn
	state.CircuitBroken = st.CircuitBrokenByTurn
	state.Cards = st.Cards
	return state
}

func TestP2ProjectArchiveStopsOnlyProjectThreads(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "MemberLong")

	extDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(extDir, "AGENTS.md"), []byte("外部项目约定-不得被复制"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(extDir, "CONTEXT.md"), []byte("外部项目上下文-不得被复制"), 0o644); err != nil {
		t.Fatal(err)
	}
	worktree := filepath.Join(extDir, "dirty-worktree")
	if err := os.MkdirAll(worktree, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(worktree, "dirty.txt"), []byte("未提交改动\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	project := createProjectRPC(t, c, "归档边界项目", &extDir, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	t1 := createProjectThread(t, c, member.ID, "项目内1", &project.ID, &extDir)
	t2 := createProjectThread(t, c, member.ID, "项目内2", &project.ID, &extDir)
	priv := createProjectThread(t, c, member.ID, "私聊话题", nil, nil)

	for _, th := range []protocol.Thread{t1, t2, priv} {
		if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": th.ID, "prompt": "任务-" + th.Title, "displayPrompt": "任务-" + th.Title}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("发送到话题 %s 失败: %+v", th.ID, r)
		}
	}
	for _, th := range []protocol.Thread{t1, t2, priv} {
		waitUntil(t, 2*time.Second, "话题收到首条消息 "+th.Title, func() bool { return len(threadMessages(h, h.runner, th.ID)) >= 1 })
		if thAfter := loadThread(t, h, th.ID); thAfter.Run != nil {
			h.runner.mu.Lock()
			h.runner.liveStatus[thAfter.Run.TerminalName] = protocol.BotStateWorking
			h.runner.mu.Unlock()
		}
	}
	beforeTree := p2SnapshotTree(t, extDir)

	// 项目层指令只注入元数据与路径引用，绝不复制外部目录文件内容
	instr, err := os.ReadFile(filepath.Join(loadThread(t, h, t1.ID).RunDir, "AGENTS.md"))
	if err != nil {
		t.Fatalf("读取项目话题 AGENTS.md 失败: %v", err)
	}
	if !strings.Contains(string(instr), project.Name) || !strings.Contains(string(instr), filepath.Join(extDir, "AGENTS.md")) {
		t.Fatalf("项目话题 AGENTS.md 应包含项目元数据与 AGENTS.md 引用:\n%s", string(instr))
	}
	if strings.Contains(string(instr), "外部项目约定-不得被复制") || strings.Contains(string(instr), "外部项目上下文-不得被复制") {
		t.Fatalf("项目层指令绝不能复制外部目录文件内容:\n%s", string(instr))
	}

	// 预检只返回阻塞项，不改状态、不停终端
	pre := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": project.ID, "confirm": false})
	if pre.Kind != protocol.ReplyKindProject || pre.Project == nil || !pre.Project.NeedsConfirm || pre.Project.Archived {
		t.Fatalf("归档预检返回不符合预期: %+v", pre)
	}
	if len(pre.Project.Blockers) < 2 {
		t.Fatalf("归档预检应返回项目内运行话题阻塞项: %+v", pre.Project.Blockers)
	}
	if findProjectInStore(t, h, project.ID).Status != protocol.ProjectStatusActive {
		t.Fatalf("预检不应改变项目状态")
	}
	if _, running := runningTaskOnThread(h, priv.ID); !running {
		t.Fatalf("预检不应影响任何运行任务")
	}

	// 确认归档：只停项目内两条话题，私聊话题不受影响，外部目录完全不变
	res := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": project.ID, "confirm": true})
	if res.Kind != protocol.ReplyKindProject || res.Project == nil || !res.Project.Archived {
		t.Fatalf("确认归档失败: %+v", res)
	}
	if got := findProjectInStore(t, h, project.ID).Status; got != protocol.ProjectStatusArchived {
		t.Fatalf("项目应归档，实际状态 %s", got)
	}
	for _, th := range []protocol.Thread{t1, t2} {
		after := loadThread(t, h, th.ID)
		if !after.IsOpen() {
			t.Fatalf("项目话题 %s 归档后应保留开放只读可查: %+v", th.ID, after)
		}
		if after.Run != nil {
			t.Fatalf("项目话题 %s 归档后 Run 应清空: %+v", th.ID, after.Run)
		}
	}
	privAfter := loadThread(t, h, priv.ID)
	if privAfter.Run == nil {
		t.Fatalf("项目外私聊话题运行不应被归档停止")
	}
	h.runner.mu.Lock()
	killed := append([]string(nil), h.runner.killedTerms...)
	h.runner.mu.Unlock()
	for _, th := range []protocol.Thread{t1, t2} {
		term := protocol.ThreadTerminalName(th.ID, 1)
		found := false
		for _, k := range killed {
			if k == term {
				found = true
			}
		}
		if !found {
			t.Fatalf("项目话题终端 %s 应被停止，killed=%v", term, killed)
		}
	}
	privTerm := protocol.ThreadTerminalName(priv.ID, 1)
	for _, k := range killed {
		if k == privTerm {
			t.Fatalf("私聊话题终端 %s 不应被停止", privTerm)
		}
	}
	afterTree := p2SnapshotTree(t, extDir)
	if !reflect.DeepEqual(beforeTree, afterTree) {
		t.Fatalf("外部目录归档前后必须完全一致\nbefore=%v\nafter=%v", beforeTree, afterTree)
	}
	filesEntries, err := os.ReadDir(h.store.ProjectFilesDir(project.ID))
	if err != nil {
		t.Fatalf("读取 files 目录失败: %v", err)
	}
	if len(filesEntries) != 0 {
		t.Fatalf("projects/<id>/files/ 不应包含任何状态或进度文件: %v", filesEntries)
	}
	for _, th := range []protocol.Thread{t1, t2, t1} {
		if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": th.ID, "prompt": "归档后不应投递", "displayPrompt": "归档后不应投递"}); r.Error == nil {
			t.Fatalf("归档后项目话题 %s 应拒绝新消息", th.ID)
		}
	}
	if r := c.call(protocol.MethodCreateThread, map[string]any{"botId": member.ID, "title": "归档后新建", "projectId": project.ID}); r.Error == nil {
		t.Fatalf("归档后项目话题应拒绝新建")
	}
	if got := loadThread(t, h, priv.ID); got.Run == nil || !got.IsOpen() {
		t.Fatalf("长期 Bot 私聊话题不受归档影响: %+v", got)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	if snap.Snapshot == nil {
		t.Fatalf("snapshot 失败")
	}
	if got := snap.Snapshot.Snapshot.ProjectBoards[project.ID]; len(got.Cards) != 0 {
		t.Fatalf("项目看板摘要应存在且无卡片: %+v", got)
	}
}

func TestP2ProjectRoleTemplateAndArchiveReadOnly(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	template := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	summary := "模板角色简介"
	model := "gpt-template"
	effort := "high"
	imConfig := protocol.IMChannelConfig{ID: "im-1", Kind: "feishu"}
	template.Summary = &summary
	template.Model = &model
	template.Effort = &effort
	template.IMChannels = []protocol.IMChannelConfig{imConfig}
	if r := c.call(protocol.MethodUpdateBot, map[string]any{"bot": template}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("更新模板 Bot 失败: %+v", r)
	}
	if err := adapter.WriteCustomInstructions("模板人设：严谨的评审者", template); err != nil {
		t.Fatalf("写入模板自定义人设失败: %v", err)
	}
	project := createProjectRPC(t, c, "模板项目", nil, template.ID)
	leadProjectThread := createProjectThread(t, c, template.ID, "lead-项目话题", &project.ID, nil)
	startThreadTask(t, h, c, leadProjectThread.ID, "lead 项目开工")

	// 通过 MCP bot_create(project, template_bot) 创建项目角色
	r := mcpCallJSON(c, template.ID, "bot_create", map[string]any{
		"name":         "ProjectRole",
		"project":      project.ID,
		"template_bot": template.Name,
	})
	if r.Kind != protocol.ReplyKindText || r.Text == nil || !strings.Contains(*r.Text, "ProjectRole") {
		t.Fatalf("项目角色创建失败: %+v", r)
	}
	var role protocol.Bot
	for _, b := range h.store.LoadBots() {
		if b.Name == "ProjectRole" {
			role = b
		}
	}
	if role.ID == "" {
		t.Fatalf("未找到创建的项目角色")
	}
	if role.ProjectID == nil || *role.ProjectID != project.ID {
		t.Fatalf("项目角色应绑定 ProjectID: %+v", role)
	}
	if role.IsLead || len(role.IMChannels) != 0 || role.MemoryNamespace == template.MemoryNamespace {
		t.Fatalf("模板创建不应复制 Lead/IM/记忆: %+v", role)
	}
	if role.Model == nil || *role.Model != model || role.Effort == nil || *role.Effort != effort {
		t.Fatalf("模板创建应复制默认引擎配置快照: %+v", role)
	}
	instrData, err := os.ReadFile(filepath.Join(role.WorkspacePath, "AGENTS.md"))
	if err != nil {
		t.Fatalf("读取项目角色 AGENTS.md 失败: %v", err)
	}
	if !strings.Contains(string(instrData), "模板人设：严谨的评审者") || !strings.Contains(string(instrData), project.Name) {
		t.Fatalf("项目角色应复制模板人设并注入项目层引用:\n%s", string(instrData))
	}
	// 多命名空间记忆召回：项目角色召回项目空间与自身空间
	fakeMem := filepath.Join(h.root, "fake-ai-memory")
	if err := os.WriteFile(fakeMem, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	memLoc := adapterMemoryLocation(h.root)
	if err := adapter.WriteMemoryBootScript([]string{role.MemoryNamespace, project.MemoryNamespace()}, fakeMem, memLoc, role.WorkspacePath); err != nil {
		t.Fatalf("写入记忆召回脚本失败: %v", err)
	}
	bootScript, err := os.ReadFile(adapter.MemoryBootScriptPath(role.WorkspacePath))
	if err != nil {
		t.Fatalf("读取记忆召回脚本失败: %v", err)
	}
	if !strings.Contains(string(bootScript), project.MemoryNamespace()) || !strings.Contains(string(bootScript), role.MemoryNamespace) {
		t.Fatalf("项目角色记忆召回应包含项目命名空间 %s 与自身空间 %s:\n%s", project.MemoryNamespace(), role.MemoryNamespace, string(bootScript))
	}

	// 直接聊天
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": role.ID, "prompt": "项目角色直接开工", "displayPrompt": "项目角色直接开工"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("项目角色直接聊天投递失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "项目角色收到消息", func() bool { return len(threadMessages(h, h.runner, role.ID)) >= 1 })
	roleTask, ok := runningTaskOnThread(h, role.ID)
	if !ok {
		t.Fatalf("项目角色默认话题应有运行中任务")
	}
	reply := mcpCallJSON(c, role.ID, "reply", map[string]any{"task_id": roleTask.ID, "text": "直接聊天完成"})
	if reply.Kind != protocol.ReplyKindText {
		t.Fatalf("项目角色 reply 失败: %+v", reply)
	}

	// 派卡：lead 建卡指定项目角色，项目角色更新卡片
	createCard := mcpCallInThread(t, h, c, template.ID, leadProjectThread.ID, "board_post", map[string]any{
		"text": "派卡",
		"card": map[string]any{"id": "c-role", "title": "项目角色任务", "status": "todo", "ownerBotId": role.ID},
	})
	if createCard.Kind != protocol.ReplyKindText {
		t.Fatalf("lead 派卡失败: %+v", createCard)
	}
	updateCard := mcpCallInThread(t, h, c, role.ID, role.ID, "board_post", map[string]any{
		"text": "开始处理",
		"card": map[string]any{"id": "c-role", "rev": 2, "status": "doing"},
	})
	if updateCard.Kind != protocol.ReplyKindText {
		t.Fatalf("项目角色更新卡片失败: %+v", updateCard)
	}

	// 项目角色非默认话题目录归档时回收
	extraThread := createProjectThread(t, c, role.ID, "角色额外话题", nil, nil)
	if err := os.MkdirAll(extraThread.RunDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(extraThread.RunDir, "marker.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}

	archive := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": project.ID, "confirm": true})
	if archive.Kind != protocol.ReplyKindProject || archive.Project == nil || !archive.Project.Archived {
		t.Fatalf("归档项目失败: %+v", archive)
	}
	// 停服撤权但保留只读 Bot 记录
	if _, ok := func() (protocol.Bot, bool) {
		for _, b := range h.store.LoadBots() {
			if b.ID == role.ID {
				return b, true
			}
		}
		return protocol.Bot{}, false
	}(); !ok {
		t.Fatalf("归档后应保留项目角色 Bot 记录用于署名")
	}
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": role.ID, "prompt": "归档后投递", "displayPrompt": "归档后投递"}); r.Error == nil {
		t.Fatalf("归档后项目角色应禁止投递")
	}
	if !loadThread(t, h, extraThread.ID).IsOpen() {
		t.Fatalf("归档后项目角色历史话题应保留只读可查")
	}
	if r := c.call(protocol.MethodCreateThread, map[string]any{"botId": role.ID, "title": "归档后角色新建", "projectId": project.ID}); r.Error == nil {
		t.Fatalf("归档后项目角色应禁止新建话题")
	}
	if r := mcpCallJSON(c, role.ID, "board_post", map[string]any{"text": "已归档不应能写"}); r.Error == nil {
		t.Fatalf("归档后项目角色应撤销 MCP 权限")
	}
	if _, err := os.Stat(extraThread.RunDir); err != nil {
		t.Fatalf("归档绝不应递归删除项目角色话题 RunDir（需保留历史）: %v", err)
	}
	if _, err := os.Stat(role.WorkspacePath); err != nil {
		t.Fatalf("项目角色 Bot 家目录应保留: %v", err)
	}
	entries, _ := h.store.LoadBoardEntries(project.ID)
	foundRoleSignature := false
	for _, entry := range entries {
		if entry.FromName == "ProjectRole" {
			foundRoleSignature = true
		}
	}
	if !foundRoleSignature {
		t.Fatalf("历史看板条目应保留项目角色署名")
	}
}

func TestP2StarTopology(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "MemberA")
	memberB := createNamedBot(t, h, c, lead, "MemberB")
	project := createProjectRPC(t, c, "星型项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)
	threadLead := createProjectThread(t, c, lead.ID, "lead-话题", &project.ID, nil)
	threadA := createProjectThread(t, c, memberA.ID, "A-话题", &project.ID, nil)
	threadB := createProjectThread(t, c, memberB.ID, "B-话题", &project.ID, nil)

	for _, th := range []protocol.Thread{threadLead, threadA, threadB} {
		if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": th.ID, "prompt": "开工", "displayPrompt": "开工"}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("投递话题 %s 失败: %+v", th.ID, r)
		}
		waitUntil(t, 2*time.Second, "话题收到消息 "+th.Title, func() bool { return len(threadMessages(h, h.runner, th.ID)) >= 1 })
	}
	taskA, _ := runningTaskOnThread(h, threadA.ID)
	taskB, _ := runningTaskOnThread(h, threadB.ID)
	taskLead, _ := runningTaskOnThread(h, threadLead.ID)

	// 成员之间直派被拒并提示请经 lead
	deny := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "越级直派", "task_id": taskA.ID,
	})
	if deny.Error == nil || !strings.Contains(deny.Error.Message, "请经 lead") {
		t.Fatalf("成员间直接派单应被拒绝并提示请经 lead: %+v", deny)
	}
	// lead -> 成员畅通
	okLeadToA := mcpCallInThread(t, h, c, lead.ID, threadLead.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "lead 派单给 A", "task_id": taskLead.ID,
	})
	if okLeadToA.Error != nil {
		t.Fatalf("lead 到成员应允许: %+v", okLeadToA)
	}
	// 成员 -> lead 畅通
	okAToLead := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": lead.Name, "message": "成员回报 lead", "task_id": taskA.ID,
	})
	if okAToLead.Error != nil {
		t.Fatalf("成员到 lead 应允许: %+v", okAToLead)
	}
	// 成员间 @ 名字仅作文本不触发唤醒：A 回复 @MemberB 交棒，B 不应额外收到新任务
	beforeBMessages := len(threadMessages(h, h.runner, threadB.ID))
	replyA := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "reply", map[string]any{"task_id": taskA.ID, "text": "@MemberB 仅作文本不唤醒"})
	if replyA.Error != nil {
		t.Fatalf("A reply 失败: %+v", replyA)
	}
	time.Sleep(200 * time.Millisecond)
	waitUntil(t, 2*time.Second, "A 的派单任务送达 B", func() bool {
		// 只应收到上面显式 memberA -> lead / lead -> memberA 的派单，不应因 @MemberB 收到消息到 B 话题
		return len(threadMessages(h, h.runner, threadB.ID)) == beforeBMessages
	})
	// B 不应有来自 A @交棒 的排队任务
	for _, tk := range h.store.LoadTasks() {
		if tk.ThreadID == threadB.ID && strings.Contains(tk.Prompt, "仅作文本不唤醒") {
			t.Fatalf("正文 @名字 不应触发唤醒: %+v", tk)
		}
	}
	_ = taskB
}

func TestP2WakeBudgetResetAndReplay(t *testing.T) {
	h := newBoardTestHarness(t, 10, 2)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "BudgetMember")
	project := createProjectRPC(t, c, "预算项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)
	threadLead := createProjectThread(t, c, lead.ID, "lead-budget", &project.ID, nil)
	threadMember := createProjectThread(t, c, member.ID, "member-budget", &project.ID, nil)
	_ = threadMember
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadLead.ID, "prompt": "开始协作", "displayPrompt": "开始协作"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("发送 lead 任务失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "lead 收到首条消息", func() bool { return len(threadMessages(h, h.runner, threadLead.ID)) >= 1 })
	leadTask, ok := runningTaskOnThread(h, threadLead.ID)
	if !ok || leadTask.TurnID == "" {
		t.Fatalf("lead 任务应带 TurnID: %+v", leadTask)
	}
	firstTurn := leadTask.TurnID

	driveMemberTask := func(seq int) protocol.DispatchTask {
		before := len(botMessages(h, h.runner, member.ID))
		r := mcpCallInThread(t, h, c, lead.ID, threadLead.ID, "bot_message_send", map[string]any{
			"bot": member.Name, "message": "成员干活", "task_id": leadTask.ID,
		})
		if r.Error != nil {
			t.Fatalf("lead 派单失败: %+v", r)
		}
		// 等成员收到新的派单
		waitUntil(t, 2*time.Second, "成员收到派单", func() bool { return len(botMessages(h, h.runner, member.ID)) > before })
		var pending protocol.DispatchTask
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == member.ID && protocol.IsPendingTaskStatus(tk.Status) && tk.FromBotID != nil && *tk.FromBotID == lead.ID {
				if pending.ID == "" || tk.CreatedAt.After(pending.CreatedAt.Time) {
					pending = tk
				}
			}
		}
		if pending.ID == "" {
			t.Fatalf("未找到第 %d 个成员任务", seq)
		}
		if pending.TurnID != leadTask.TurnID {
			t.Fatalf("派单应继承同一 turnId: got=%s want=%s", pending.TurnID, leadTask.TurnID)
		}
		return pending
	}
	replyMember := func(task protocol.DispatchTask) protocol.EngineReply {
		return mcpCallInThread(t, h, c, member.ID, task.ThreadID, "reply", map[string]any{"task_id": task.ID, "text": "完成"})
	}

	// 第 1 次唤醒
	task1 := driveMemberTask(1)
	if r := replyMember(task1); r.Error != nil {
		t.Fatalf("成员第 1 次 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "第 1 次唤醒计数", func() bool {
		return boardState(t, h, project.ID).WakeCountByTurn[firstTurn] == 1
	})
	// 删除 board-state.json 后仅靠 board.jsonl 重放：预算不重置、已读水位不丢失、幂等不重复唤醒
	statePath := filepath.Join(h.store.ProjectDir(project.ID), "board-state.json")
	if err := os.Remove(statePath); err != nil {
		t.Fatalf("删除 board-state.json 失败: %v", err)
	}
	entriesBefore, _ := h.store.LoadBoardEntries(project.ID)
	var wakeEntry store.BoardEntry
	for _, entry := range entriesBefore {
		if entry.Kind == store.BoardEntryKindWake {
			wakeEntry = entry
			break
		}
	}
	if wakeEntry.DedupKey == "" {
		t.Fatalf("应有 wake 日志条目")
	}
	rebuilt := boardState(t, h, project.ID)
	if rebuilt.WakeCountByTurn[firstTurn] != 1 {
		t.Fatalf("重放后唤醒预算应保留为 1: %+v", rebuilt.WakeCountByTurn)
	}
	if rebuilt.LastSeq != entriesBefore[len(entriesBefore)-1].Seq {
		t.Fatalf("重放后 lastSeq 应一致: %d vs %d", rebuilt.LastSeq, entriesBefore[len(entriesBefore)-1].Seq)
	}
	dup, inserted, err := h.store.AppendBoardEntry(project.ID, wakeEntry)
	if err != nil || inserted || dup.Seq != wakeEntry.Seq {
		t.Fatalf("重复 wake 去重键应幂等不新增: inserted=%v dup=%+v err=%v", inserted, dup, err)
	}
	if got := boardState(t, h, project.ID).WakeCountByTurn[firstTurn]; got != 1 {
		t.Fatalf("重复 wake 不应重复扣次: %d", got)
	}

	// 第 2 次唤醒（同一 turnId 预算应累计到 2，而不是因删除状态重置为 1）
	task2 := driveMemberTask(2)
	if r := replyMember(task2); r.Error != nil {
		t.Fatalf("成员第 2 次 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "第 2 次唤醒计数", func() bool {
		return boardState(t, h, project.ID).WakeCountByTurn[firstTurn] == 2
	})
	// 第 3 次自动唤醒超限熔断
	task3 := driveMemberTask(3)
	if r := replyMember(task3); r.Error != nil {
		t.Fatalf("成员第 3 次 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "超限熔断", func() bool {
		return boardState(t, h, project.ID).CircuitBroken[firstTurn]
	})
	st := boardState(t, h, project.ID)
	if st.WakeCountByTurn[firstTurn] != 2 {
		t.Fatalf("超限后不应继续扣次: %+v", st.WakeCountByTurn)
	}
	foundSystem := false
	sysCount := 0
	entries, _ := h.store.LoadBoardEntries(project.ID)
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && strings.HasPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix) {
			sysCount++
			foundSystem = true
		}
	}
	if !foundSystem || sysCount != 1 {
		t.Fatalf("熔断应写入唯一 system 条目: count=%d", sysCount)
	}
	// 删除 state 后熔断状态仍保留且不再唤醒
	if err := os.Remove(statePath); err != nil {
		t.Fatalf("再次删除 board-state.json 失败: %v", err)
	}
	if !boardState(t, h, project.ID).CircuitBroken[firstTurn] {
		t.Fatalf("重放后应保持熔断状态")
	}

	// 用户再次发言生成新 turnId，自动重置唤醒预算
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadLead.ID, "prompt": "新一轮", "displayPrompt": "新一轮"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("用户新发言失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "lead 任务更新为新 turnId", func() bool {
		tk, ok := runningTaskOnThread(h, threadLead.ID)
		return ok && tk.TurnID != "" && tk.TurnID != firstTurn
	})
	leadTask, _ = runningTaskOnThread(h, threadLead.ID)
	newTurn := leadTask.TurnID
	task4 := driveMemberTask(4)
	if r := replyMember(task4); r.Error != nil {
		t.Fatalf("新回合成员 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "新 turnId 唤醒预算重新计数", func() bool {
		return boardState(t, h, project.ID).WakeCountByTurn[newTurn] == 1
	})
	if boardState(t, h, project.ID).CircuitBroken[newTurn] {
		t.Fatalf("新用户回合不应继承旧回合熔断")
	}
}

func TestP2BoardCardValidationAndSnapshot(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	ownerA := createNamedBot(t, h, c, lead, "OwnerA")
	ownerB := createNamedBot(t, h, c, lead, "OwnerB")
	project := createProjectRPC(t, c, "看板校验项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, ownerA.ID)
	inviteProjectRPC(t, c, project.ID, ownerB.ID)

	leadThread := createProjectThread(t, c, lead.ID, "lead 项目话题", &project.ID, nil)
	roleThread := createProjectThread(t, c, ownerA.ID, "A 项目话题", &project.ID, nil)
	ownerBThread := createProjectThread(t, c, ownerB.ID, "B 项目话题", &project.ID, nil)
	for _, th := range []protocol.Thread{leadThread, roleThread, ownerBThread} {
		startThreadTask(t, h, c, th.ID, "开工-"+th.Title)
	}
	// 非 lead 建新卡被拒
	if r := mcpCallInThread(t, h, c, ownerA.ID, roleThread.ID, "board_post", map[string]any{
		"text": "成员建卡",
		"card": map[string]any{"id": "c-deny", "title": "不应创建", "status": "todo", "ownerBotId": ownerA.ID},
	}); r.Error == nil {
		t.Fatalf("非 lead 建新卡应被拒绝")
	}
	if _, exists := boardState(t, h, project.ID).Cards["c-deny"]; exists {
		t.Fatalf("被拒绝的新卡不应进入投影")
	}
	// lead 建新卡 rev=1
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "建卡",
		"card": map[string]any{"id": "c-1", "rev": 1, "title": "实现登录", "status": "todo", "ownerBotId": ownerA.ID},
	}); r.Error != nil {
		t.Fatalf("lead 建卡失败: %+v", r)
	}
	// 当前负责人更新 rev=2
	if r := mcpCallInThread(t, h, c, ownerA.ID, roleThread.ID, "board_post", map[string]any{
		"text": "开始",
		"card": map[string]any{"id": "c-1", "rev": 2, "status": "doing"},
	}); r.Error != nil {
		t.Fatalf("负责人更新卡片失败: %+v", r)
	}
	// lead 改派给 ownerB（rev=3）
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "改派",
		"card": map[string]any{"id": "c-1", "rev": 3, "ownerBotId": ownerB.ID},
	}); r.Error != nil {
		t.Fatalf("lead 改派失败: %+v", r)
	}
	// 旧负责人迟到更新被拒绝，以 note 形式保留历史
	stale := mcpCallInThread(t, h, c, ownerA.ID, roleThread.ID, "board_post", map[string]any{
		"text": "旧负责人迟到更新",
		"card": map[string]any{"id": "c-1", "rev": 4, "status": "done", "result": "越权完成"},
	})
	if stale.Error == nil || !strings.Contains(stale.Error.Message, "旧负责人") {
		t.Fatalf("旧负责人迟到更新应被拒绝: %+v", stale)
	}
	card := boardState(t, h, project.ID).Cards["c-1"]
	if card.Rev != 3 || card.OwnerBotID != ownerB.ID || card.Status != protocol.BoardCardDoing {
		t.Fatalf("旧负责人更新不应改变卡片: %+v", card)
	}
	entries, _ := h.store.LoadBoardEntries(project.ID)
	foundRejectNote := false
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindNote && strings.Contains(entry.Text, "旧负责人迟到更新") {
			foundRejectNote = true
		}
	}
	if !foundRejectNote {
		t.Fatalf("旧负责人迟到更新应以 note 保留历史: %+v", entries)
	}
	// 版本冲突被拒绝
	conflict := mcpCallInThread(t, h, c, ownerB.ID, ownerBThread.ID, "board_post", map[string]any{
		"text": "版本冲突",
		"card": map[string]any{"id": "c-1", "rev": 3, "status": "blocked"},
	})
	if conflict.Error == nil || !strings.Contains(conflict.Error.Message, "版本冲突") {
		t.Fatalf("版本冲突应被拒绝: %+v", conflict)
	}
	// 新负责人正确更新 rev=4
	if r := mcpCallInThread(t, h, c, ownerB.ID, ownerBThread.ID, "board_post", map[string]any{
		"text": "完成",
		"card": map[string]any{"id": "c-1", "rev": 4, "status": "done", "result": "已完成登录"},
	}); r.Error != nil {
		t.Fatalf("新负责人更新失败: %+v", r)
	}
	// lead 再建一张未完成卡用于快照裁剪与已读重放
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "建卡2",
		"card": map[string]any{"id": "c-2", "title": "写文档", "status": "todo", "ownerBotId": ownerA.ID},
	}); r.Error != nil {
		t.Fatalf("lead 建卡2失败: %+v", r)
	}
	leadSnap := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_snapshot", map[string]any{})
	if leadSnap.Error != nil || leadSnap.Text == nil || !strings.Contains(*leadSnap.Text, "- c-2 [") || strings.Contains(*leadSnap.Text, "- c-1 [") {
		text := ""
		if leadSnap.Text != nil {
			text = *leadSnap.Text
		}
		t.Fatalf("lead 快照应包含未完成卡且排除已完成卡: err=%+v text=%q cards=%+v", leadSnap.Error, text, boardState(t, h, project.ID).Cards)
	}
	memberSnap := mcpCallInThread(t, h, c, ownerA.ID, roleThread.ID, "board_snapshot", map[string]any{})
	if memberSnap.Error != nil || memberSnap.Text == nil || !strings.Contains(*memberSnap.Text, "- c-2 [") || strings.Contains(*memberSnap.Text, "- c-1 [") {
		t.Fatalf("成员快照只应包含自己的卡: %+v", memberSnap)
	}
	stateBeforeDelete := boardState(t, h, project.ID)
	if err := os.Remove(filepath.Join(h.store.ProjectDir(project.ID), "board-state.json")); err != nil {
		t.Fatal(err)
	}
	stateAfter := boardState(t, h, project.ID)
	if !reflect.DeepEqual(stateBeforeDelete.Cards, stateAfter.Cards) {
		t.Fatalf("重放后卡片投影应一致")
	}
	if !reflect.DeepEqual(stateBeforeDelete.ReadSeqByThread, stateAfter.ReadSeqByThread) || len(stateAfter.ReadSeqByThread) == 0 {
		t.Fatalf("重放后已读水位应一致: before=%v after=%v", stateBeforeDelete.ReadSeqByThread, stateAfter.ReadSeqByThread)
	}
}

func TestP2RootTaskSingleBoardEngine(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	worker := createNamedBot(t, h, c, lead, "RootWorker")

	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "请联合处理根任务", "displayPrompt": "请联合处理根任务"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("发送根任务失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "lead 收到根任务", func() bool { return len(threadMessages(h, h.runner, lead.ID)) >= 1 })
	rootTask, ok := runningTaskOnThread(h, lead.ID)
	if !ok {
		t.Fatalf("未找到根任务")
	}
	send := mcpCallJSON(c, lead.ID, "bot_message_send", map[string]any{
		"bot": worker.Name, "message": "非项目话题首次跨 Bot 协作", "task_id": rootTask.ID,
	})
	if send.Error != nil {
		t.Fatalf("跨 Bot 派单失败: %+v", send)
	}
	// 非项目协作只写按根任务的看板，不再创建任何假隐式项目记录
	if projects := loadProjectsFatal(t, h); len(projects) != 0 {
		t.Fatalf("非项目协作不应创建项目记录: %+v", projects)
	}
	if !h.store.BoardExists(rootTask.ID) {
		t.Fatalf("根任务看板应落盘 bots/shared/<rootTaskId>/board.jsonl")
	}
	if _, err := os.Stat(h.store.BoardFilePath(rootTask.ID)); err != nil {
		t.Fatalf("根任务看板文件不存在: %v", err)
	}
	entries, err := h.store.LoadBoardEntries(rootTask.ID)
	if err != nil {
		t.Fatalf("读取根任务看板失败: %v", err)
	}
	kinds := map[string]bool{}
	for _, e := range entries {
		kinds[e.Kind] = true
	}
	if !kinds[store.BoardEntryKindRoot] || !kinds[store.BoardEntryKindDispatch] {
		t.Fatalf("根任务看板应含 root 与 dispatch 条目: %+v", entries)
	}
	snap := c.call(protocol.MethodSnapshot, nil)
	if snap.Snapshot == nil || len(snap.Snapshot.Snapshot.Projects) != 0 {
		t.Fatalf("客户端快照不应出现隐式项目: %+v", snap.Snapshot)
	}
	// 根任务完成并转发回复后，看板仍为同一引擎记录，不存在第二块看板或自动归档项目
	if r := mcpCallJSON(c, lead.ID, "reply", map[string]any{"task_id": rootTask.ID, "text": "已派发"}); r.Error != nil {
		t.Fatalf("根任务 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "worker 收到派单", func() bool { return len(botMessages(h, h.runner, worker.ID)) >= 1 })
	var childTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == worker.ID && protocol.IsPendingTaskStatus(tk.Status) {
			childTask = tk
			break
		}
	}
	if childTask.ID == "" {
		t.Fatalf("未找到 worker 派单任务")
	}
	if r := mcpCallJSON(c, worker.ID, "reply", map[string]any{"task_id": childTask.ID, "text": "worker 完成"}); r.Error != nil {
		t.Fatalf("worker reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "worker 回复写板", func() bool {
		list, err := h.store.LoadBoardEntries(rootTask.ID)
		if err != nil {
			return false
		}
		for _, e := range list {
			if e.Kind == store.BoardEntryKindReply && e.Text == "worker 完成" {
				return true
			}
		}
		return false
	})
	// 文件目录红线：显式项目 files/ 仍为空
	project := createProjectRPC(t, c, "空文件目录项目", nil, lead.ID)
	filesEntries, err := os.ReadDir(h.store.ProjectFilesDir(project.ID))
	if err != nil {
		t.Fatalf("读取项目 files 目录失败: %v", err)
	}
	if len(filesEntries) != 0 {
		t.Fatalf("projects/<id>/files/ 不应包含任何状态或进度文件: %v", filesEntries)
	}
}
