package engine_test

import (
	"encoding/json"
	"fmt"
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
	LastSeq             int
	ReadSeqByThread     map[string]int
	WakeCountByTurn     map[string]int
	DispatchCountByTurn map[string]int
	CircuitBroken       map[string]bool
}) {
	t.Helper()
	st, err := h.store.LoadBoardState(projectID)
	if err != nil {
		t.Fatalf("加载看板状态失败: %v", err)
	}
	state.LastSeq = st.LastSeq
	state.ReadSeqByThread = st.ReadSeqByThread
	state.WakeCountByTurn = st.WakeCountByTurn
	state.DispatchCountByTurn = st.DispatchCountByTurn
	state.CircuitBroken = st.CircuitBrokenByTurn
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
	for _, want := range []string{
		"board_post 的 note 只记协作要点，长期结论写进项目记忆（namespace=\"project\"），事项进度一律从会话派生；冷启动注入 <board_snapshot> 态势快照、后续增量走 <board> 事件流，board_snapshot 可查看项目开放会话与未读；不要手改",
		"派单会话完成回传后默认自动关闭（仅需保持开放时传 reply(close=false)）；同一事项多轮协作复用原 threadId（已关闭的派单会话会自动重开）；用户会话由用户自己关闭。",
		"建议用户在项目主页新建会话；不要擅自转到别的会话回复。",
	} {
		if !strings.Contains(string(instr), want) {
			t.Fatalf("项目层托管指令缺少 %q:\n%s", want, string(instr))
		}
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
	if len(snap.Snapshot.Snapshot.Projects) == 0 {
		t.Fatalf("快照应包含项目列表")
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

	// 看板只写协作说明（卡片已停用）
	createNote := mcpCallInThread(t, h, c, template.ID, leadProjectThread.ID, "board_post", map[string]any{
		"text": "派单：项目角色任务",
	})
	if createNote.Kind != protocol.ReplyKindText {
		t.Fatalf("lead 写看板说明失败: %+v", createNote)
	}
	updateNote := mcpCallInThread(t, h, c, role.ID, role.ID, "board_post", map[string]any{
		"text": "开始处理",
	})
	if updateNote.Kind != protocol.ReplyKindText {
		t.Fatalf("项目角色写看板说明失败: %+v", updateNote)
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

func TestP2SingleHopDispatch(t *testing.T) {
	h := newBoardTestHarness(t, 10, 12)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "MemberA")
	memberB := createNamedBot(t, h, c, lead, "MemberB")
	memberC := createNamedBot(t, h, c, lead, "MemberC")
	project := createProjectRPC(t, c, "单跳直派项目", nil, lead.ID)
	for _, id := range []string{memberA.ID, memberB.ID, memberC.ID} {
		inviteProjectRPC(t, c, project.ID, id)
	}
	threadLead := createProjectThread(t, c, lead.ID, "lead-话题", &project.ID, nil)
	threadA := createProjectThread(t, c, memberA.ID, "A-话题", &project.ID, nil)
	threadC := createProjectThread(t, c, memberC.ID, "C-话题", &project.ID, nil)

	taskLead := startThreadTask(t, h, c, threadLead.ID, "lead 开工")
	taskA := startThreadTask(t, h, c, threadA.ID, "A 开工")
	if taskA.FromBotID != nil {
		t.Fatalf("A 的任务应由用户直接发起: %+v", taskA)
	}

	// 场景 1：成员 A 在用户直接发起的任务中直派成员 B 成功
	sendAB := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "A 单跳直派给 B", "task_id": taskA.ID,
	})
	taskABID, threadAB := parseBotSendReply(t, sendAB)
	waitUntil(t, 2*time.Second, "B 收到 A 的派单并运行", func() bool {
		tk, ok := runningTaskOnThread(h, threadAB)
		return ok && tk.ID == taskABID
	})
	// B 回复后正常唤醒 A；正文 @名字 仍是文本，不触发唤醒
	beforeC := len(threadMessages(h, h.runner, threadC.ID))
	replyB := mcpCallInThread(t, h, c, memberB.ID, threadAB, "reply", map[string]any{
		"task_id": taskABID, "text": "B 完成，@MemberC 仅作文本不唤醒",
	})
	if replyB.Error != nil {
		t.Fatalf("B reply 失败: %+v", replyB)
	}
	waitUntil(t, 2*time.Second, "B 回复唤醒 A", func() bool {
		return boardState(t, h, project.ID).WakeCountByTurn[taskA.TurnID] == 1
	})
	entries, _ := h.store.LoadBoardEntries(project.ID)
	wokeA := false
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindWake && entry.TargetBotID == memberA.ID && entry.TurnID == taskA.TurnID {
			wokeA = true
		}
	}
	if !wokeA {
		t.Fatalf("B 回复应写入唤醒 A 的 wake 条目")
	}
	if len(threadMessages(h, h.runner, threadC.ID)) != beforeC {
		t.Fatalf("@MemberC 仅作文本不应唤醒 C: %v", threadMessages(h, h.runner, threadC.ID))
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == memberC.ID && strings.Contains(tk.Prompt, "仅作文本不唤醒") {
			t.Fatalf("正文 @名字 不应为 C 创建任务: %+v", tk)
		}
	}

	// Lead 权限不变：lead -> 成员、成员 -> lead、成员 -> 自己均畅通
	if r := mcpCallInThread(t, h, c, lead.ID, threadLead.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "lead 派单给 A", "task_id": taskLead.ID,
	}); r.Error != nil {
		t.Fatalf("lead 到成员应允许: %+v", r)
	}
	if r := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": lead.Name, "message": "成员回报 lead", "task_id": taskA.ID,
	}); r.Error != nil {
		t.Fatalf("成员到 lead 应允许: %+v", r)
	}
	if r := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": memberA.Name, "message": "给自己开并行话题", "task_id": taskA.ID, "thread": "new",
	}); r.Error != nil {
		t.Fatalf("成员派单给自己应允许: %+v", r)
	}
}

func TestP2RelayDeniedNames(t *testing.T) {
	h := newBoardTestHarness(t, 10, 12)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "RelayA")
	memberB := createNamedBot(t, h, c, lead, "RelayB")
	memberC := createNamedBot(t, h, c, lead, "RelayC")
	project := createProjectRPC(t, c, "二次转派项目", nil, lead.ID)
	for _, id := range []string{memberA.ID, memberB.ID, memberC.ID} {
		inviteProjectRPC(t, c, project.ID, id)
	}
	threadLead := createProjectThread(t, c, lead.ID, "lead-转派", &project.ID, nil)
	threadA := createProjectThread(t, c, memberA.ID, "A-转派", &project.ID, nil)
	taskLead := startThreadTask(t, h, c, threadLead.ID, "lead 开工")
	taskA := startThreadTask(t, h, c, threadA.ID, "A 开工")

	wantUpstreamA := fmt.Sprintf("当前派单任务不能直接转派给其他成员，请回传给「%s」或联系项目负责人「%s」", memberA.Name, lead.Name)
	wantLead := fmt.Sprintf("当前派单任务不能直接转派给其他成员，请回传给项目负责人「%s」", lead.Name)

	// 场景 2a：A 派单给 B，B 在 A 派来的派单任务中二次转派 C 被拒，点名上游 A 与负责人
	sendAB := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "A 派单给 B", "task_id": taskA.ID,
	})
	taskABID, threadAB := parseBotSendReply(t, sendAB)
	waitUntil(t, 2*time.Second, "B 收到 A 的派单", func() bool {
		tk, ok := runningTaskOnThread(h, threadAB)
		return ok && tk.ID == taskABID
	})
	for _, tc := range []struct {
		name string
		args map[string]any
	}{
		{"显式 task_id", map[string]any{"bot": memberC.Name, "message": "B 二次转派", "task_id": taskABID}},
		{"省略 task_id", map[string]any{"bot": memberC.Name, "message": "B 二次转派"}},
		{"伪造 task_id", map[string]any{"bot": memberC.Name, "message": "B 二次转派", "task_id": "task-forged"}},
	} {
		r := mcpCallInThread(t, h, c, memberB.ID, threadAB, "bot_message_send", tc.args)
		if r.Error == nil || r.Error.Message != wantUpstreamA {
			t.Fatalf("%s: B 二次转派应被拒并点名上游 A 与负责人，期望 %q，实际 %+v", tc.name, wantUpstreamA, r)
		}
	}

	// 场景 2b：Lead 派来的派单任务中 B 转派 C 被拒，点名项目负责人
	sendLeadB := mcpCallInThread(t, h, c, lead.ID, threadLead.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "lead 派单给 B", "task_id": taskLead.ID,
	})
	taskLBID, threadLB := parseBotSendReply(t, sendLeadB)
	waitUntil(t, 2*time.Second, "B 收到 lead 的派单", func() bool {
		tk, ok := runningTaskOnThread(h, threadLB)
		return ok && tk.ID == taskLBID
	})
	for _, tc := range []struct {
		name string
		args map[string]any
	}{
		{"显式 task_id", map[string]any{"bot": memberC.Name, "message": "B 转派 lead 的派单", "task_id": taskLBID}},
		{"伪造 task_id", map[string]any{"bot": memberC.Name, "message": "B 转派 lead 的派单", "task_id": "task-forged"}},
	} {
		r := mcpCallInThread(t, h, c, memberB.ID, threadLB, "bot_message_send", tc.args)
		if r.Error == nil || r.Error.Message != wantLead {
			t.Fatalf("%s: B 转派 lead 的派单应被拒并点名负责人，期望 %q，实际 %+v", tc.name, wantLead, r)
		}
	}
}

func TestP2DispatchBudget(t *testing.T) {
	const maxWakes = 2
	h := newBoardTestHarness(t, 10, maxWakes)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "FanoutA")
	memberB := createNamedBot(t, h, c, lead, "FanoutB")
	project := createProjectRPC(t, c, "扇出预算项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, memberA.ID)
	inviteProjectRPC(t, c, project.ID, memberB.ID)
	threadLead := createProjectThread(t, c, lead.ID, "lead-预算", &project.ID, nil)
	_ = threadLead
	threadA := createProjectThread(t, c, memberA.ID, "A-预算", &project.ID, nil)
	taskA := startThreadTask(t, h, c, threadA.ID, "A 开始扇出")
	turnID := taskA.TurnID
	if turnID == "" {
		t.Fatalf("用户任务应带 TurnID: %+v", taskA)
	}

	// 场景 3：无任何回复（WakeCountByTurn == 0），同回合连续派单 maxBoardWakes 次成功
	for i := 1; i <= maxWakes; i++ {
		r := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
			"bot": memberB.Name, "message": fmt.Sprintf("扇出派单 %d", i), "task_id": taskA.ID,
		})
		if r.Error != nil {
			t.Fatalf("第 %d 次同回合派单应成功: %+v", i, r)
		}
	}
	st := boardState(t, h, project.ID)
	if st.DispatchCountByTurn[turnID] != maxWakes {
		t.Fatalf("同回合派单计数应为 %d: %+v", maxWakes, st.DispatchCountByTurn)
	}
	if st.WakeCountByTurn[turnID] != 0 {
		t.Fatalf("无回复时唤醒预算应保持 0: %+v", st.WakeCountByTurn)
	}

	// 第 maxBoardWakes+1 次当场被拒并触发熔断
	wantReason := fmt.Sprintf("协作派单次数已达上限（%d），已停止继续派单给「%s」，请 lead 收口处理。", maxWakes, memberB.Name)
	denied := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "扇出派单 超限", "task_id": taskA.ID,
	})
	if denied.Error == nil || denied.Error.Message != wantReason {
		t.Fatalf("超限派单应被拒并返回原因 %q，实际 %+v", wantReason, denied)
	}
	st = boardState(t, h, project.ID)
	if !st.CircuitBroken[turnID] {
		t.Fatalf("超限应置 CircuitBrokenByTurn[%s]=true", turnID)
	}
	if st.DispatchCountByTurn[turnID] != maxWakes {
		t.Fatalf("被拒派单不得计入预算: %+v", st.DispatchCountByTurn)
	}
	entries, _ := h.store.LoadBoardEntries(project.ID)
	sysCount := 0
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && strings.HasPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix) {
			sysCount++
			if entry.Text != wantReason {
				t.Fatalf("熔断系统条目应写明原因: %+v", entry)
			}
		}
		if entry.Kind == store.BoardEntryKindDispatch && strings.Contains(entry.Text, "超限") {
			t.Fatalf("被拒派单不得写入看板: %+v", entry)
		}
	}
	if sysCount != 1 {
		t.Fatalf("熔断应写入唯一 system 条目: count=%d", sysCount)
	}
	notified := false
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ThreadID == threadLead.ID && tk.Prompt == wantReason {
			notified = true
		}
		if tk.BotID == memberB.ID && strings.Contains(tk.Prompt, "超限") {
			t.Fatalf("被拒派单不得创建任务: %+v", tk)
		}
	}
	if !notified {
		t.Fatalf("熔断应通知 Lead 并生成通知任务")
	}
	foundSurface := false
	for _, sf := range h.store.LoadSurfaces() {
		if sf.BotID == lead.ID && sf.Mode == protocol.SurfaceModeBlocking && sf.Status == protocol.SurfaceStatusActive &&
			sf.Title != nil && *sf.Title == "项目协作已熔断" && sf.Data["reason"].Str == wantReason {
			foundSurface = true
		}
	}
	if !foundSurface {
		t.Fatalf("熔断应生成阻塞卡片")
	}

	// 用户新发言重置 turnId 后恢复可派单
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadA.ID, "prompt": "新回合", "displayPrompt": "新回合"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("用户新发言失败: %+v", r)
	}
	var newTask protocol.DispatchTask
	waitUntil(t, 2*time.Second, "A 任务切到新 turnId", func() bool {
		tk, ok := runningTaskOnThread(h, threadA.ID)
		if !ok || tk.TurnID == "" || tk.TurnID == turnID {
			return false
		}
		newTask = tk
		return true
	})
	if boardState(t, h, project.ID).CircuitBroken[newTask.TurnID] {
		t.Fatalf("新用户回合不应继承旧回合熔断")
	}
	if r := mcpCallInThread(t, h, c, memberA.ID, threadA.ID, "bot_message_send", map[string]any{
		"bot": memberB.Name, "message": "新回合派单", "task_id": newTask.ID,
	}); r.Error != nil {
		t.Fatalf("新回合应恢复可派单: %+v", r)
	}
	if got := boardState(t, h, project.ID).DispatchCountByTurn[newTask.TurnID]; got != 1 {
		t.Fatalf("新回合派单计数应为 1: %d", got)
	}
}

func TestP2WakeBudgetResetAndReplay(t *testing.T) {
	const maxWakes = 2
	h := newBoardTestHarness(t, 10, maxWakes)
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

	dispatchMember := func(seq int) (protocol.EngineReply, protocol.DispatchTask) {
		before := len(botMessages(h, h.runner, member.ID))
		r := mcpCallInThread(t, h, c, lead.ID, threadLead.ID, "bot_message_send", map[string]any{
			"bot": member.Name, "message": fmt.Sprintf("成员干活 %d", seq), "task_id": leadTask.ID,
		})
		if r.Error != nil {
			return r, protocol.DispatchTask{}
		}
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
		return r, pending
	}
	replyMember := func(task protocol.DispatchTask) protocol.EngineReply {
		return mcpCallInThread(t, h, c, member.ID, task.ThreadID, "reply", map[string]any{"task_id": task.ID, "text": "完成"})
	}

	// 第 1 次派单 + 回传唤醒
	r1, task1 := dispatchMember(1)
	if r1.Error != nil {
		t.Fatalf("lead 第 1 次派单失败: %+v", r1)
	}
	if got := boardState(t, h, project.ID).DispatchCountByTurn[firstTurn]; got != 1 {
		t.Fatalf("第 1 次派单计数应为 1: %d", got)
	}
	if r := replyMember(task1); r.Error != nil {
		t.Fatalf("成员第 1 次 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "第 1 次唤醒计数", func() bool {
		return boardState(t, h, project.ID).WakeCountByTurn[firstTurn] == 1
	})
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
	dup, inserted, err := h.store.AppendBoardEntry(project.ID, wakeEntry)
	if err != nil || inserted || dup.Seq != wakeEntry.Seq {
		t.Fatalf("重复 wake 去重键应幂等不新增: inserted=%v dup=%+v err=%v", inserted, dup, err)
	}
	if got := boardState(t, h, project.ID).WakeCountByTurn[firstTurn]; got != 1 {
		t.Fatalf("重复 wake 不应重复扣次: %d", got)
	}

	// 第 2 次派单 + 回传唤醒：同一 turnId 两项预算均累计到 2
	r2, task2 := dispatchMember(2)
	if r2.Error != nil {
		t.Fatalf("lead 第 2 次派单失败: %+v", r2)
	}
	if r := replyMember(task2); r.Error != nil {
		t.Fatalf("成员第 2 次 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "第 2 次唤醒计数", func() bool {
		return boardState(t, h, project.ID).WakeCountByTurn[firstTurn] == 2
	})

	// 第 3 次派单：同回合派单预算超限，当场拒绝并熔断
	wantDispatchReason := fmt.Sprintf("协作派单次数已达上限（%d），已停止继续派单给「%s」，请 lead 收口处理。", maxWakes, member.Name)
	r3, _ := dispatchMember(3)
	if r3.Error == nil || r3.Error.Message != wantDispatchReason {
		t.Fatalf("第 3 次派单应被预算门禁拒绝并返回原因 %q，实际 %+v", wantDispatchReason, r3)
	}
	waitUntil(t, 2*time.Second, "派单超限熔断", func() bool {
		return boardState(t, h, project.ID).CircuitBroken[firstTurn]
	})
	st := boardState(t, h, project.ID)
	if st.WakeCountByTurn[firstTurn] != 2 || st.DispatchCountByTurn[firstTurn] != 2 {
		t.Fatalf("超限后预算计数不应继续增加: wakes=%+v dispatches=%+v", st.WakeCountByTurn, st.DispatchCountByTurn)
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

	// 用户再次发言生成新 turnId，重置派单与唤醒预算
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadLead.ID, "prompt": "新一轮", "displayPrompt": "新一轮"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("用户新发言失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "lead 任务更新为新 turnId", func() bool {
		tk, ok := runningTaskOnThread(h, threadLead.ID)
		return ok && tk.TurnID != "" && tk.TurnID != firstTurn
	})
	leadTask, _ = runningTaskOnThread(h, threadLead.ID)
	newTurn := leadTask.TurnID
	if boardState(t, h, project.ID).CircuitBroken[newTurn] {
		t.Fatalf("新用户回合不应继承旧回合熔断")
	}
	r4, task4 := dispatchMember(4)
	if r4.Error != nil {
		t.Fatalf("新回合派单应恢复: %+v", r4)
	}
	if r := replyMember(task4); r.Error != nil {
		t.Fatalf("新回合成员 reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "新 turnId 预算重新计数", func() bool {
		bs := boardState(t, h, project.ID)
		return bs.DispatchCountByTurn[newTurn] == 1 && bs.WakeCountByTurn[newTurn] == 1
	})
	if boardState(t, h, project.ID).CircuitBroken[newTurn] {
		t.Fatalf("新用户回合不应熔断")
	}

	// 回传唤醒超限熔断：派单预算还剩 1 次，补足唤醒预算后回传触发唤醒熔断
	r5, task5 := dispatchMember(5)
	if r5.Error != nil {
		t.Fatalf("新回合第 2 次派单应成功: %+v", r5)
	}
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Kind: store.BoardEntryKindWake, TurnID: newTurn, TargetBotID: lead.ID,
		FromBotID: member.ID, FromName: member.Name, Text: "预算补足", DedupKey: "wake:budget-seed:" + newTurn,
	}); err != nil {
		t.Fatalf("补充唤醒预算条目失败: %v", err)
	}
	if got := boardState(t, h, project.ID).WakeCountByTurn[newTurn]; got != maxWakes {
		t.Fatalf("唤醒预算应达到上限 %d: %d", maxWakes, got)
	}
	if r := replyMember(task5); r.Error != nil {
		t.Fatalf("超限回传 reply 应照常成功: %+v", r)
	}
	waitUntil(t, 2*time.Second, "回传唤醒超限熔断", func() bool {
		return boardState(t, h, project.ID).CircuitBroken[newTurn]
	})
	st = boardState(t, h, project.ID)
	if st.WakeCountByTurn[newTurn] != maxWakes {
		t.Fatalf("唤醒超限后不应继续扣次: %+v", st.WakeCountByTurn)
	}
	entries, _ = h.store.LoadBoardEntries(project.ID)
	foundWakeReason := false
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindSystem && entry.TurnID == newTurn && strings.Contains(entry.Text, "协作自动唤醒次数已达上限") {
			foundWakeReason = true
		}
	}
	if !foundWakeReason {
		t.Fatalf("回传唤醒超限应写入自动唤醒达上限的系统条目")
	}

	// 再次新用户发言仍能重置熔断
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": threadLead.ID, "prompt": "再新一轮", "displayPrompt": "再新一轮"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("用户再次新发言失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "lead 任务再次切到新 turnId", func() bool {
		tk, ok := runningTaskOnThread(h, threadLead.ID)
		return ok && tk.TurnID != "" && tk.TurnID != newTurn
	})
	leadTask, _ = runningTaskOnThread(h, threadLead.ID)
	latestTurn := leadTask.TurnID
	if boardState(t, h, project.ID).CircuitBroken[latestTurn] {
		t.Fatalf("再次新回合不应继承熔断")
	}
	if r6, _ := dispatchMember(6); r6.Error != nil {
		t.Fatalf("再次新回合应恢复可派单: %+v", r6)
	}
}

func TestP2BoardPostCardRejectedAndSnapshotReplay(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	ownerA := createNamedBot(t, h, c, lead, "OwnerA")
	project := createProjectRPC(t, c, "看板校验项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, ownerA.ID)

	leadThread := createProjectThread(t, c, lead.ID, "lead 项目话题", &project.ID, nil)
	roleThread := createProjectThread(t, c, ownerA.ID, "A 项目话题", &project.ID, nil)
	for _, th := range []protocol.Thread{leadThread, roleThread} {
		startThreadTask(t, h, c, th.ID, "开工-"+th.Title)
	}
	// 仍带 card 调用直接拒绝且不落盘
	for _, tc := range []struct {
		bot    string
		thread string
	}{
		{lead.ID, leadThread.ID}, {ownerA.ID, roleThread.ID},
	} {
		r := mcpCallInThread(t, h, c, tc.bot, tc.thread, "board_post", map[string]any{
			"text": "建卡", "card": map[string]any{"id": "c-deny", "title": "不应创建", "status": "todo"},
		})
		if r.Error == nil || !strings.Contains(r.Error.Message, "卡片已停用，事项请用会话承载") {
			t.Fatalf("带 card 调用应被拒绝: %+v", r)
		}
	}
	entries, _ := h.store.LoadBoardEntries(project.ID)
	for _, entry := range entries {
		if entry.Kind == store.BoardEntryKindCard {
			t.Fatalf("被拒绝的 card 调用不应落盘: %+v", entry)
		}
	}
	// 普通说明写入 note 并按调用者裁剪展示
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{"text": "协作说明"}); r.Error != nil {
		t.Fatalf("board_post 写说明失败: %+v", r)
	}
	leadSnap := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_snapshot", map[string]any{})
	if leadSnap.Error != nil || leadSnap.Text == nil || !strings.Contains(*leadSnap.Text, "lead 项目话题") || !strings.Contains(*leadSnap.Text, "A 项目话题") {
		t.Fatalf("lead 快照应包含项目开放话题: %+v", leadSnap)
	}
	memberSnap := mcpCallInThread(t, h, c, ownerA.ID, roleThread.ID, "board_snapshot", map[string]any{})
	if memberSnap.Error != nil || memberSnap.Text == nil || !strings.Contains(*memberSnap.Text, "A 项目话题") || strings.Contains(*memberSnap.Text, "lead 项目话题") {
		t.Fatalf("成员快照只应包含自己的开放话题: %+v", memberSnap)
	}
	state := boardState(t, h, project.ID)
	if len(state.ReadSeqByThread) == 0 {
		t.Fatalf("看板已读水位应保留: %+v", state.ReadSeqByThread)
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

func TestProjectThreadLaunch(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	for _, agent := range protocol.BuiltinAgents() {
		t.Run(string(agent.Integration), func(t *testing.T) {
			bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": agent}).Bot)
			dir := t.TempDir()
			for _, file := range []string{"AGENTS.md", "CONTEXT.md"} {
				if err := os.WriteFile(filepath.Join(dir, file), []byte("外部约定"), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			before := p2SnapshotTree(t, dir)
			p := createProjectRPC(t, c, "测试项目", &dir, bot.ID)
			th := createProjectThread(t, c, bot.ID, "测试会话", &p.ID, nil)
			if th.TargetDir == nil || *th.TargetDir != *p.Dir {
				t.Fatalf("未绑定项目目录: %+v", th)
			}
			startThreadTask(t, h, c, th.ID, "开始")
			th = loadThread(t, h, th.ID)
			run := findRunCallForTerminal(h.runner, th.Run.TerminalName)
			if agent.Integration == protocol.IntegrationClaudeCode {
				for _, arg := range []string{"--cwd " + *p.Dir + " ", "--append-system-prompt-file", "--mcp-config", "--settings"} {
					if !strings.Contains(run, arg) {
						t.Errorf("缺少 %q: %s", arg, run)
					}
				}
				if th.LaunchMode != protocol.ThreadLaunchModeDirect {
					t.Error("Claude 应直接启动")
				}
				config, err := os.ReadFile(filepath.Join(th.RunDir, ".mcp.json"))
				if err != nil || !strings.Contains(string(config), "\"lulubot\"") {
					t.Errorf("托管目录缺少 Lulu Bot MCP 配置: %v", err)
				}
			} else {
				target, err := os.Readlink(filepath.Join(th.RunDir, "target"))
				if err != nil || target != *p.Dir || th.LaunchMode != protocol.ThreadLaunchModeHosted || !strings.Contains(run, "--cwd "+th.RunDir+" ") {
					t.Fatalf("托管启动不符: %s %v", run, err)
				}
			}
			data, err := os.ReadFile(filepath.Join(th.RunDir, "AGENTS.md"))
			if err != nil {
				t.Fatal(err)
			}
			for _, want := range []string{bot.Name, p.ID, filepath.Join(*p.Dir, "AGENTS.md"), filepath.Join(*p.Dir, "CONTEXT.md")} {
				if !strings.Contains(string(data), want) {
					t.Errorf("合成指令缺少 %q", want)
				}
			}
			if after := p2SnapshotTree(t, dir); !reflect.DeepEqual(before, after) {
				t.Fatalf("项目目录被写入: %v", after)
			}
		})
	}
}

func TestProjectThreadPinnedAndDispatch(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "派单成员")
	first, next := t.TempDir(), t.TempDir()
	p := createProjectRPC(t, c, "派单项目", &first, lead.ID)
	inviteProjectRPC(t, c, p.ID, member.ID)
	if r := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "projectId": p.ID, "targetDir": next}); r.Error == nil {
		t.Error("应拒绝冲突目录")
	}
	a := createProjectThread(t, c, lead.ID, "先启动", &p.ID, &first)
	b := createProjectThread(t, c, member.ID, "后启动", &p.ID, &first)
	task := startThreadTask(t, h, c, a.ID, "先启动")
	startThreadTask(t, h, c, b.ID, "后启动")
	if strings.Contains(threadMessages(h, h.runner, b.ID)[0], "共用同一目标目录") {
		t.Error("项目默认目录不应提示冲突")
	}
	if r := c.call(protocol.MethodUpdateProject, map[string]any{"projectId": p.ID, "dir": " "}); r.Error == nil {
		t.Error("不应允许清空目录")
	}
	r := c.call(protocol.MethodUpdateProject, map[string]any{"projectId": p.ID, "dir": next})
	if r.Project == nil {
		t.Fatalf("修改目录失败: %+v", r)
	}
	_, id := parseBotSendReply(t, mcpCallInThread(t, h, c, lead.ID, a.ID, "bot_message_send", map[string]any{"bot": member.Name, "task_id": task.ID, "message": "新派单"}))
	if th := loadThread(t, h, id); th.TargetDir == nil || *th.TargetDir != *r.Project.Project.Dir {
		t.Errorf("派单未用目标项目当前目录: %+v", th)
	}
	waitUntil(t, 2*time.Second, "派单启动", func() bool { return len(threadMessages(h, h.runner, id)) > 0 })
	dispatched := loadThread(t, h, id)
	if run := findRunCallForTerminal(h.runner, dispatched.Run.TerminalName); !strings.Contains(run, "--cwd "+*r.Project.Project.Dir+" ") {
		t.Fatalf("派单启动目录不符: %s", run)
	}
	if th := loadThread(t, h, a.ID); th.TargetDir == nil || *th.TargetDir != *p.Dir {
		t.Error("旧会话目录被改写")
	}
	plain := createProjectThread(t, c, lead.ID, "非项目", nil, &first)
	_, privateID := parseBotSendReply(t, mcpCallInThread(t, h, c, lead.ID, plain.ID, "bot_message_send", map[string]any{"bot": member.Name, "message": "非项目派单"}))
	if th := loadThread(t, h, privateID); th.TargetDir == nil || *th.TargetDir != *plain.TargetDir {
		t.Error("非项目派单未继承发起方目录")
	}
}

func TestProjectLegacyStateOnStartup(t *testing.T) {
	root := newShortRoot(t, "lulu-docs-")
	h, stop := startHarnessOnRoot(t, root, newMockHerdrRunner(), true, 0)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	makeDocs := func(name string) string {
		p := createProjectRPC(t, c, name, nil, lead.ID)
		path := filepath.Join(h.store.ProjectDir(p.ID), "docs")
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Errorf("新项目创建了 docs: %v", err)
		}
		if err := os.MkdirAll(path, 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	empty, keep := makeDocs("空目录"), makeDocs("已有文件")
	file := filepath.Join(keep, "keep.md")
	if err := os.WriteFile(file, []byte("保留"), 0o644); err != nil {
		t.Fatal(err)
	}
	p := findProjectByName(t, h, "已有文件")
	legacy := createProjectThread(t, c, lead.ID, "历史会话", &p.ID, nil)
	legacy.TargetDir, legacy.LaunchMode = nil, protocol.ThreadLaunchModeHosted
	if err := h.store.UpsertThread(legacy); err != nil {
		t.Fatal(err)
	}
	stop()
	restarted, _ := startHarnessOnRoot(t, root, newMockHerdrRunner(), true, 0)
	if th := loadThread(t, restarted, legacy.ID); th.TargetDir != nil || th.LaunchMode != protocol.ThreadLaunchModeHosted {
		t.Errorf("历史会话不应迁移: %+v", th)
	}
	if _, err := os.Stat(empty); !os.IsNotExist(err) {
		t.Errorf("未清理空 docs: %v", err)
	}
	if data, err := os.ReadFile(file); err != nil || string(data) != "保留" {
		t.Fatalf("历史文件丢失: %v", err)
	}
}
