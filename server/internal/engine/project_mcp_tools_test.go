package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func findProjectByName(t *testing.T, h *testHarness, name string) protocol.Project {
	t.Helper()
	for _, p := range loadProjectsFatal(t, h) {
		if p.Name == name {
			return p
		}
	}
	t.Fatalf("未找到项目「%s」", name)
	return protocol.Project{}
}

func mcpCallJSONFast(c *unixRPCClient, botID, tool string, args map[string]any) protocol.EngineReply {
	raw, _ := json.Marshal(args)
	return c.call(protocol.MethodMCPCall, map[string]any{"botId": botID, "sessionKey": "", "tool": tool, "arguments": string(raw)})
}

func mcpCallText(t *testing.T, c *unixRPCClient, botID, tool string, args map[string]any) string {
	t.Helper()
	r := mcpCallJSONFast(c, botID, tool, args)
	if r.Error != nil {
		t.Fatalf("调用 %s 失败: %+v", tool, r.Error)
	}
	if r.Text == nil {
		t.Fatalf("调用 %s 未返回文本: %+v", tool, r)
	}
	return *r.Text
}

func mcpCallError(t *testing.T, c *unixRPCClient, botID, tool string, args map[string]any) string {
	t.Helper()
	r := mcpCallJSONFast(c, botID, tool, args)
	if r.Error == nil {
		t.Fatalf("调用 %s 应被拒绝，实际成功: %+v", tool, r)
	}
	return r.Error.Message
}

func TestProjectMCPToolsLeadChainAndArchive(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	worker := createNamedBot(t, h, c, lead, "WorkerLong")
	removed := createNamedBot(t, h, c, lead, "RemovedLong")

	extDir := t.TempDir()
	createdText := mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "MCP项目", "dir": extDir})
	if !strings.Contains(createdText, "已创建项目「MCP项目」") {
		t.Fatalf("project_create 输出不符: %q", createdText)
	}
	project := findProjectByName(t, h, "MCP项目")
	if project.LeadBotID != lead.ID || project.Dir == nil || project.Status != protocol.ProjectStatusActive {
		t.Fatalf("project_create 落盘不符: %+v", project)
	}

	// 参数错误
	if msg := mcpCallError(t, c, lead.ID, "project_create", map[string]any{}); !strings.Contains(msg, "缺少参数 name") {
		t.Fatalf("project_create 缺少 name 应报参数错误: %q", msg)
	}
	missingDir := filepath.Join(t.TempDir(), "not-exist")
	msg := mcpCallError(t, c, lead.ID, "project_create", map[string]any{"name": "坏目录", "dir": missingDir})
	if !strings.Contains(msg, "项目目录不存在") {
		t.Fatalf("project_create 非法目录应报错: %q", msg)
	}
	if msg := mcpCallError(t, c, lead.ID, "project_update", map[string]any{}); !strings.Contains(msg, "缺少参数 project") {
		t.Fatalf("project_update 缺少 project 应报参数错误: %q", msg)
	}
	if msg := mcpCallError(t, c, lead.ID, "project_invite_member", map[string]any{"project": project.ID}); !strings.Contains(msg, "缺少参数 bot") {
		t.Fatalf("project_invite_member 缺少 bot 应报参数错误: %q", msg)
	}

	// 邀请与移除成员
	inviteText := mcpCallText(t, c, lead.ID, "project_invite_member", map[string]any{"project": "MCP项目", "bot": "WorkerLong"})
	if !strings.Contains(inviteText, "WorkerLong") {
		t.Fatalf("project_invite_member 输出不符: %q", inviteText)
	}
	project = findProjectInStore(t, h, project.ID)
	if len(project.MemberBotIDs) != 1 || project.MemberBotIDs[0] != worker.ID {
		t.Fatalf("project_invite_member 未写入成员: %+v", project.MemberBotIDs)
	}
	mcpCallText(t, c, lead.ID, "project_invite_member", map[string]any{"project": project.ID, "bot": "RemovedLong"})
	removeText := mcpCallText(t, c, lead.ID, "project_remove_member", map[string]any{"project": project.ID, "bot": "RemovedLong"})
	if !strings.Contains(removeText, "RemovedLong") {
		t.Fatalf("project_remove_member 输出不符: %q", removeText)
	}
	project = findProjectInStore(t, h, project.ID)
	if len(project.MemberBotIDs) != 1 || project.MemberBotIDs[0] != worker.ID {
		t.Fatalf("project_remove_member 后成员不符: %+v", project.MemberBotIDs)
	}
	if removed.ID == worker.ID {
		t.Fatalf("测试 Bot 冲突")
	}

	// project_list 返回完整统计字段
	listText := mcpCallText(t, c, lead.ID, "project_list", map[string]any{})
	for _, want := range []string{
		project.ID, "MCP项目", "状态=active", "Lead=Lulu", "成员=WorkerLong", "目录=",
		"开放会话=0", "工作中=0", "等确认=0",
	} {
		if !strings.Contains(listText, want) {
			t.Fatalf("project_list 缺少 %q:\n%s", want, listText)
		}
	}

	originalDir := *project.Dir
	// project_update：改名保留目录、设目录
	mcpCallText(t, c, lead.ID, "project_update", map[string]any{"project": project.ID, "name": "MCP项目改"})
	project = findProjectInStore(t, h, project.ID)
	if project.Name != "MCP项目改" || project.Dir == nil || *project.Dir != originalDir {
		t.Fatalf("project_update 改名后目录应保留: %+v", project)
	}
	dir2 := t.TempDir()
	mcpCallText(t, c, lead.ID, "project_update", map[string]any{"project": "MCP项目改", "dir": dir2})
	project = findProjectInStore(t, h, project.ID)
	if project.Dir == nil || *project.Dir == "" {
		t.Fatalf("project_update 设置目录未生效: %+v", project)
	}

	// 创建项目话题后列表统计开放话题数
	thread := createProjectThread(t, c, worker.ID, "项目执行", &project.ID, nil)
	listText = mcpCallText(t, c, lead.ID, "project_list", map[string]any{})
	if !strings.Contains(listText, "开放会话=1") {
		t.Fatalf("project_list 开放话题数不符:\n%s", listText)
	}

	// 修改 Lead 为项目成员
	mcpCallText(t, c, lead.ID, "project_update", map[string]any{"project": project.ID, "lead": "WorkerLong"})
	project = findProjectInStore(t, h, project.ID)
	if project.LeadBotID != worker.ID {
		t.Fatalf("project_update 修改 Lead 未生效: %+v", project)
	}

	// 两阶段归档：先预检返回阻塞项且不改状态，确认后才归档
	startThreadTask(t, h, c, thread.ID, "干活")
	preText := mcpCallText(t, c, lead.ID, "project_archive", map[string]any{"project": project.ID})
	if !strings.Contains(preText, "预检完成") || !strings.Contains(preText, "confirm=true") || !strings.Contains(preText, "阻塞项") {
		t.Fatalf("project_archive 预检输出不符: %q", preText)
	}
	if got := findProjectInStore(t, h, project.ID); got.Status != protocol.ProjectStatusActive {
		t.Fatalf("预检不应改变项目状态: %+v", got)
	}
	archiveText := mcpCallText(t, c, lead.ID, "project_archive", map[string]any{"project": project.ID, "confirm": true})
	if !strings.Contains(archiveText, "已归档项目「MCP项目改」") {
		t.Fatalf("project_archive 确认归档输出不符: %q", archiveText)
	}
	if got := findProjectInStore(t, h, project.ID); got.Status != protocol.ProjectStatusArchived {
		t.Fatalf("项目应已归档: %+v", got)
	}
}

func TestProjectMCPToolsPermissions(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	worker := createNamedBot(t, h, c, lead, "普通成员")
	projectLead := createNamedBot(t, h, c, lead, "项目LeadBot")

	// 全局 Lead 创建项目 A（lead 指定项目 Lead Bot）与项目 B（默认自己）
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "项目A", "lead": "项目LeadBot"})
	projectA := findProjectByName(t, h, "项目A")
	if projectA.LeadBotID != projectLead.ID {
		t.Fatalf("项目 A 的 Lead 不符: %+v", projectA)
	}
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "项目B"})
	projectB := findProjectByName(t, h, "项目B")
	if projectB.LeadBotID != lead.ID {
		t.Fatalf("项目 B 的 Lead 不符: %+v", projectB)
	}

	// 项目 Lead 的 project_list 只见自己任 Lead 的项目
	listText := mcpCallText(t, c, projectLead.ID, "project_list", map[string]any{})
	if !strings.Contains(listText, projectA.ID) || strings.Contains(listText, projectB.ID) {
		t.Fatalf("项目 Lead 应只看自己任 Lead 的项目:\n%s", listText)
	}
	// 项目 Lead 可管理自己的项目，但不能创建新项目
	mcpCallText(t, c, projectLead.ID, "project_update", map[string]any{"project": "项目A", "name": "项目A改"})
	if got := findProjectInner(t, h, projectA.ID); got.Name != "项目A改" {
		t.Fatalf("项目 Lead 更新自己项目失败: %+v", got)
	}
	if msg := mcpCallError(t, c, projectLead.ID, "project_create", map[string]any{"name": "越权项目"}); !strings.Contains(msg, "project_create") && !strings.Contains(msg, "全局 Lead") {
		t.Fatalf("项目 Lead 不应能 project_create: %q", msg)
	}
	// 项目 Lead 越权操作其他项目全部拒绝
	otherOps := []struct {
		tool string
		args map[string]any
	}{
		{"project_update", map[string]any{"project": projectB.ID, "name": "篡改"}},
		{"project_invite_member", map[string]any{"project": projectB.ID, "bot": "普通成员"}},
		{"project_remove_member", map[string]any{"project": projectB.ID, "bot": "普通成员"}},
		{"project_archive", map[string]any{"project": projectB.ID, "confirm": true}},
	}
	for _, op := range otherOps {
		msg := mcpCallError(t, c, projectLead.ID, op.tool, op.args)
		if !strings.Contains(msg, "只有全局 Lead 或项目") {
			t.Fatalf("项目 Lead 越权调用 %s 应被拒绝: %q", op.tool, msg)
		}
	}
	if got := findProjectInner(t, h, projectB.ID); got.Name != "项目B" || got.Status != protocol.ProjectStatusActive {
		t.Fatalf("越权调用不应修改项目 B: %+v", got)
	}

	// 普通非 Lead Bot：工具列表不暴露全部 6 个 project_* 工具，直接调用也被拒绝
	workerSession := c.call(protocol.MethodMCPSession, map[string]any{"botId": worker.ID, "cwds": []string{}})
	if workerSession.MCPSession == nil || strings.Contains(workerSession.MCPSession.Tools, "project_") {
		t.Fatalf("普通 Bot 不应暴露 project_* 工具: %+v", workerSession.MCPSession)
	}
	allTools := []string{"project_list", "project_create", "project_update", "project_invite_member", "project_remove_member", "project_archive"}
	workerActions := []map[string]any{
		{},
		{"name": "不应该"},
		{"project": projectA.ID, "name": "不应该"},
		{"project": projectA.ID, "bot": worker.ID},
		{"project": projectA.ID, "bot": worker.ID},
		{"project": projectA.ID, "confirm": true},
	}
	for i, tool := range allTools {
		if msg := mcpCallError(t, c, worker.ID, tool, workerActions[i]); msg == "" {
			t.Fatalf("普通 Bot 调用 %s 应被拒绝", tool)
		}
	}
	// 全局 Lead 暴露全部 6 个；项目 Lead 暴露 5 个但不暴露 project_create
	leadSession := c.call(protocol.MethodMCPSession, map[string]any{"botId": lead.ID, "cwds": []string{}})
	leadTools := leadSession.MCPSession.Tools
	for _, tool := range allTools {
		if !strings.Contains(leadTools, `"`+tool+`"`) {
			t.Fatalf("全局 Lead 应暴露 %s: %s", tool, leadTools)
		}
	}
	projectLeadSession := c.call(protocol.MethodMCPSession, map[string]any{"botId": projectLead.ID, "cwds": []string{}})
	projectLeadTools := projectLeadSession.MCPSession.Tools
	for _, tool := range allTools[2:] {
		if !strings.Contains(projectLeadTools, `"`+tool+`"`) {
			t.Fatalf("项目 Lead 应暴露 %s: %s", tool, projectLeadTools)
		}
	}
	if strings.Contains(projectLeadTools, `"project_create"`) {
		t.Fatalf("项目 Lead 不应暴露 project_create: %s", projectLeadTools)
	}
}

func findProjectInner(t *testing.T, h *testHarness, id string) protocol.Project {
	t.Helper()
	for _, p := range loadProjectsFatal(t, h) {
		if p.ID == id {
			return p
		}
	}
	t.Fatalf("未找到项目 %s", id)
	return protocol.Project{}
}

func TestProjectMCPToolsNameResolutionAndStrictConfirm(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	projectLead := createNamedBot(t, h, c, lead, "项目LeadB")

	// 同名（忽略大小写）项目按名称操作必须报歧义并列出 ID
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "same"})
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "SAME"})
	same1 := findProjectByName(t, h, "same")
	same2 := findProjectByName(t, h, "SAME")
	ambMsg := mcpCallError(t, c, lead.ID, "project_update", map[string]any{"project": "same", "name": "不应改名"})
	if !strings.Contains(ambMsg, "匹配到多个项目") || !strings.Contains(ambMsg, same1.ID) || !strings.Contains(ambMsg, same2.ID) {
		t.Fatalf("同名项目应报歧义并列出 ID: %q", ambMsg)
	}
	if findProjectInner(t, h, same1.ID).Name != "same" || findProjectInner(t, h, same2.ID).Name != "SAME" {
		t.Fatalf("歧义调用不应修改任何项目")
	}

	// 项目名称等于另一项目完整 ID 时，完整 ID 优先且无权时不回退到同名项目
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "目标项目B"})
	projectB := findProjectByName(t, h, "目标项目B")
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": projectB.ID, "lead": "项目LeadB"})
	projectA := findProjectByName(t, h, projectB.ID)
	if projectA.ID == projectB.ID {
		t.Fatalf("测试项目 ID 不应相同")
	}
	mcpCallText(t, c, lead.ID, "project_update", map[string]any{"project": projectB.ID, "name": "B已改名"})
	if got := findProjectInner(t, h, projectB.ID); got.Name != "B已改名" {
		t.Fatalf("完整 ID 应优先命中 ID 对应项目: %+v", got)
	}
	if got := findProjectInner(t, h, projectA.ID); got.Name != projectB.ID {
		t.Fatalf("名称等于 B 完整 ID 的项目不应被误改: %+v", got)
	}
	leakMsg := mcpCallError(t, c, projectLead.ID, "project_update", map[string]any{"project": projectB.ID, "name": "越权"})
	if strings.Contains(leakMsg, projectB.ID) || strings.Contains(leakMsg, "B已改名") {
		t.Fatalf("无权错误不得回显无权项目名称或 ID: %q", leakMsg)
	}
	if got := findProjectInner(t, h, projectA.ID); got.Name != projectB.ID {
		t.Fatalf("无权调用不得回退修改同名项目: %+v", got)
	}

	// confirm 严格布尔：字符串 / null 直接报参数错误且项目保持 active
	for _, raw := range []map[string]any{
		{"project": projectB.ID, "confirm": " True "},
		{"project": projectB.ID, "confirm": nil},
	} {
		msg := mcpCallError(t, c, lead.ID, "project_archive", raw)
		if !strings.Contains(msg, "confirm 必须为布尔值") {
			t.Fatalf("非布尔 confirm 应报参数错误: %q", msg)
		}
	}
	if got := findProjectInner(t, h, projectB.ID); got.Status != protocol.ProjectStatusActive {
		t.Fatalf("非法 confirm 不应归档项目: %+v", got)
	}

	// project_list 展示项目角色，project_remove_member 拒绝移除未受邀者
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "角色项目"})
	roleProject := findProjectByName(t, h, "角色项目")
	roleName := "项目角色X"
	roleRes := mcpCallJSONFast(c, lead.ID, "bot_create", map[string]any{"name": roleName, "project": roleProject.ID, "template_bot": lead.Name})
	if roleRes.Error != nil {
		t.Fatalf("创建项目角色失败: %+v", roleRes.Error)
	}
	listText := mcpCallText(t, c, lead.ID, "project_list", map[string]any{})
	lineA := ""
	for _, line := range strings.Split(listText, "\n") {
		if strings.Contains(line, roleProject.ID) {
			lineA = line
			break
		}
	}
	if !strings.Contains(lineA, roleName) {
		t.Fatalf("project_list 成员应包含项目角色:\n%s", listText)
	}
	if msg := mcpCallError(t, c, lead.ID, "project_remove_member", map[string]any{"project": roleProject.ID, "bot": roleName}); !strings.Contains(msg, "不是项目受邀成员") {
		t.Fatalf("移除项目角色应如实报错: %q", msg)
	}
	uninvited := createNamedBot(t, h, c, lead, "未受邀长期")
	if msg := mcpCallError(t, c, lead.ID, "project_remove_member", map[string]any{"project": roleProject.ID, "bot": uninvited.Name}); !strings.Contains(msg, "不是项目受邀成员") {
		t.Fatalf("移除未受邀成员应如实报错: %q", msg)
	}

	// archiving 状态拒绝更新属性
	archiving := findProjectInner(t, h, projectB.ID)
	archiving.Status = protocol.ProjectStatusArchiving
	if err := h.store.UpsertProject(archiving); err != nil {
		t.Fatalf("写入 archiving 状态失败: %v", err)
	}
	c.call(protocol.MethodReload, nil)
	if msg := mcpCallError(t, c, lead.ID, "project_update", map[string]any{"project": projectB.ID, "name": "归档中不应改"}); !strings.Contains(msg, "正在归档") {
		t.Fatalf("archiving 项目应拒绝更新: %q", msg)
	}
}

func TestProjectMCPInstructions(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	manager := createNamedBot(t, h, c, lead, "项目负责人")
	member := createNamedBot(t, h, c, lead, "项目成员")
	mcpCallText(t, c, lead.ID, "project_create", map[string]any{"name": "A//B", "lead": manager.ID})
	p := findProjectByName(t, h, "A//B")
	if p.Dir == nil || filepath.Base(*p.Dir) != "A-B" {
		t.Errorf("未生成默认目录: %+v", p.Dir)
	} else if info, err := os.Stat(*p.Dir); err != nil || !info.IsDir() {
		t.Errorf("默认目录不存在: %v", err)
	}
	inviteProjectRPC(t, c, p.ID, member.ID)
	path := filepath.Join(h.store.ProjectDir(p.ID), "instructions.md")
	body := "  交付前先评审\n\n- 逐项验收\n"
	args := map[string]any{"project": p.ID, "instructions": body}
	mcpCallError(t, c, member.ID, "project_update", args)
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("越权写入: %v", err)
	}
	check := func(want string) {
		t.Helper()
		th := createProjectThread(t, c, member.ID, "验证指令", &p.ID, nil)
		startThreadTask(t, h, c, th.ID, "读取约定")
		data, err := os.ReadFile(filepath.Join(th.RunDir, "AGENTS.md"))
		if err != nil {
			t.Fatal(err)
		}
		heading := "### 项目自定义指令\n"
		if want == "" && strings.Contains(string(data), heading) || want != "" && !strings.Contains(string(data), heading+want) {
			t.Fatalf("合成指令不符，预期 %q，得到 %s", want, data)
		}
	}
	check("")
	mcpCallText(t, c, manager.ID, "project_update", args)
	if data, err := os.ReadFile(path); err != nil || string(data) != body {
		t.Fatalf("指令未完整写入: %q %v", data, err)
	}
	check(body)
	args["instructions"] = "替换后的指令"
	mcpCallText(t, c, lead.ID, "project_update", args)
	check("替换后的指令")
	args["instructions"] = ""
	mcpCallText(t, c, manager.ID, "project_update", args)
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("未删除指令: %v", err)
	}
	check("")
}
