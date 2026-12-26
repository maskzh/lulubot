package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestP2ArchiveIdempotentPreservesHistoryAndRejectsManagedDir(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "归档幂等项目", nil, lead.ID)
	createRole := mcpCallJSON(c, lead.ID, "bot_create", map[string]any{"name": "Secretary", "project": project.ID, "template_bot": lead.Name})
	if createRole.Error != nil {
		t.Fatalf("创建项目角色失败: %+v", createRole.Error)
	}
	var role protocol.Bot
	for _, b := range h.store.LoadBots() {
		if b.Name == "Secretary" {
			role = b
		}
	}
	if role.ID == "" {
		t.Fatal("未找到项目角色")
	}
	extra := createProjectThread(t, c, role.ID, "角色额外话题", nil, nil)
	if err := os.MkdirAll(extra.RunDir, 0o755); err != nil {
		t.Fatal(err)
	}
	rec := protocol.TaskHistoryRecord{Task: protocol.DispatchTask{ID: "older", ThreadID: extra.ID, BotID: role.ID, Prompt: "history", CreatedAt: protocol.NowTimestamp(), Status: protocol.TaskStatusCompleted}}
	raw, _ := json.Marshal(rec)
	if err := os.WriteFile(filepath.Join(extra.RunDir, "history.jsonl"), append(raw, '\n'), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(extra.RunDir, "marker.txt"), []byte("user-file"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(extra.RunDir, "AGENTS.md"), []byte("managed"), 0o600); err != nil {
		t.Fatal(err)
	}
	extTarget := t.TempDir()
	if err := os.Symlink(extTarget, filepath.Join(extra.RunDir, "target")); err != nil {
		t.Fatal(err)
	}
	codexConfig := filepath.Join(t.TempDir(), ".codex")
	if err := os.MkdirAll(codexConfig, 0o755); err != nil {
		t.Fatal(err)
	}
	codexMarker := filepath.Join(codexConfig, "hooks.json")
	if err := os.WriteFile(codexMarker, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(codexConfig, filepath.Join(extra.RunDir, ".codex")); err != nil {
		t.Fatal(err)
	}
	roleDefaultTask := startThreadTask(t, h, c, role.ID, "项目角色默认话题任务")

	// Dir 不得落入 LuluBot 托管数据目录（包括 RunDir 与其子目录）
	insideDir := filepath.Join(extra.RunDir, "dir")
	if err := os.MkdirAll(insideDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if r := c.call(protocol.MethodUpdateProject, map[string]any{"projectId": project.ID, "dir": insideDir}); r.Error == nil {
		t.Fatalf("更新项目 Dir 到托管数据目录应被拒绝: %+v", r)
	}
	if r := c.call(protocol.MethodCreateProject, map[string]any{"name": "越界项目", "dir": h.root, "leadBotId": lead.ID}); r.Error == nil {
		t.Fatalf("创建项目 Dir 到托管数据目录应被拒绝: %+v", r)
	}

	first := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": project.ID, "confirm": true})
	if first.Error != nil || first.Project == nil || !first.Project.Archived {
		t.Fatalf("首次归档失败: %+v", first)
	}
	firstAt := findProjectInStore(t, h, project.ID).ArchivedAt
	time.Sleep(1100 * time.Millisecond)
	second := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": project.ID, "confirm": true})
	if second.Error != nil || second.Project == nil || !second.Project.Archived {
		t.Fatalf("重复归档失败: %+v", second)
	}
	got := findProjectInStore(t, h, project.ID)
	if got.ArchivedAt == nil || firstAt == nil || !got.ArchivedAt.Equal(*firstAt) {
		t.Fatalf("重复归档不得改写 ArchivedAt: first=%v second=%v", firstAt, got.ArchivedAt)
	}
	if history := h.store.LoadTaskHistory(extra.ID, nil, 30).Tasks; len(history) != 1 {
		t.Fatalf("归档必须保留对话历史 history.jsonl: len=%d", len(history))
	}
	if _, err := os.Stat(filepath.Join(extra.RunDir, "history.jsonl")); err != nil {
		t.Fatalf("history.jsonl 应保留: %v", err)
	}
	if _, err := os.Stat(filepath.Join(extra.RunDir, "marker.txt")); err != nil {
		t.Fatalf("用户文件应保留: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(extra.RunDir, "AGENTS.md")); !os.IsNotExist(err) {
		t.Fatalf("可再生的托管配置 AGENTS.md 应被清理: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(extra.RunDir, "target")); !os.IsNotExist(err) {
		t.Fatalf("可再生的托管软链 target 应被清理: %v", err)
	}
	if _, err := os.Stat(codexMarker); err != nil {
		t.Fatalf("中间目录软链指向的外部 hooks.json 绝不能被误删: %v", err)
	}
	if info, err := os.Lstat(extra.RunDir); err != nil || !info.IsDir() {
		t.Fatalf("绝不应递归删除项目角色 RunDir: %v", err)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == roleDefaultTask.ID && protocol.IsPendingTaskStatus(tk.Status) {
			t.Fatalf("归档必须取消项目角色默认话题存量任务: status=%s", tk.Status)
		}
	}
}

func TestP2ProjectRPCErrorsAndArchiveAbort(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	project := createProjectRPC(t, c, "错误传播项目", nil, lead.ID)
	if r := c.call(protocol.MethodRemoveProjectMember, map[string]any{"projectId": project.ID, "botId": lead.ID}); r.Error == nil {
		t.Fatalf("移除 lead 应返回错误: %+v", r)
	}
	if r := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": "prj-missing", "confirm": true}); r.Error == nil {
		t.Fatalf("归档不存在项目应返回错误: %+v", r)
	}
	// 归档首段保存失败时不得继续清理托管文件
	second := createProjectRPC(t, c, "失败中止项目", nil, lead.ID)
	roleRes := mcpCallJSON(c, lead.ID, "bot_create", map[string]any{"name": "AbortRole", "project": second.ID, "template_bot": lead.Name})
	if roleRes.Error != nil {
		t.Fatalf("创建项目角色失败: %+v", roleRes.Error)
	}
	var role protocol.Bot
	for _, b := range h.store.LoadBots() {
		if b.Name == "AbortRole" {
			role = b
		}
	}
	extra := createProjectThread(t, c, role.ID, "待清理话题", nil, nil)
	if err := os.MkdirAll(extra.RunDir, 0o755); err != nil {
		t.Fatal(err)
	}
	managed := filepath.Join(extra.RunDir, "AGENTS.md")
	if err := os.WriteFile(managed, []byte("managed"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(h.root, "state", "projects.json"), []byte("[{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if r := c.call(protocol.MethodUpdateProject, map[string]any{"projectId": project.ID, "name": "updated"}); r.Error == nil {
		t.Fatalf("损坏 projects.json 时更新项目应返回错误: %+v", r)
	}
	if r := c.call(protocol.MethodArchiveProject, map[string]any{"projectId": second.ID, "confirm": true}); r.Error == nil {
		t.Fatalf("损坏 projects.json 时归档首段应返回错误: %+v", r)
	}
	if _, err := os.Stat(managed); err != nil {
		t.Fatalf("归档首段失败不得继续执行清理: %v", err)
	}
}

func TestP2PrivateThreadIndependentAndDispatchAuth(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := createNamedBot(t, h, c, lead, "AuthMember")
	outsider := createNamedBot(t, h, c, lead, "AuthOutsider")
	project := createProjectRPC(t, c, "权限项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, member.ID)

	// 长期角色私聊彻底独立：不被项目吸走，仍可做非项目协作
	memberPrivateTask := startThreadTask(t, h, c, member.ID, "成员私聊任务")
	if r := mcpCallInThread(t, h, c, member.ID, member.ID, "board_post", map[string]any{"text": "私聊写项目板"}); r.Error == nil {
		t.Fatalf("私聊话题不应能写项目看板: %+v", r)
	}
	if r := mcpCallInThread(t, h, c, member.ID, member.ID, "board_snapshot", map[string]any{}); r.Error == nil {
		t.Fatalf("私聊话题不应能读项目看板: %+v", r)
	}
	if r := mcpCallInThread(t, h, c, member.ID, member.ID, "bot_message_send", map[string]any{
		"bot": outsider.Name, "message": "私聊里的临时协作", "task_id": memberPrivateTask.ID,
	}); r.Error != nil {
		t.Fatalf("长期角色私聊派单不应受项目星型限制: %+v", r)
	}

	leadThread := createProjectThread(t, c, lead.ID, "lead-权限话题", &project.ID, nil)
	memberThread := createProjectThread(t, c, member.ID, "成员-权限话题", &project.ID, nil)
	leadTask := startThreadTask(t, h, c, leadThread.ID, "lead 开工")
	memberTask := startThreadTask(t, h, c, memberThread.ID, "成员开工")
	_ = startThreadTask(t, h, c, outsider.ID, "外部私聊任务")

	// 非成员从外部私聊向项目话题派单被拒
	if r := mcpCallInThread(t, h, c, outsider.ID, outsider.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "thread": memberThread.ID, "message": "越权派单",
	}); r.Error == nil {
		t.Fatalf("非成员向项目话题派单应被拒绝: %+v", r)
	}

	// 卡片 threadId 绑定必须属于本项目且属于当前负责人
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "board_post", map[string]any{
		"text": "建卡", "card": map[string]any{"id": "c-bind", "rev": 1, "title": "绑定", "status": "todo", "ownerBotId": member.ID},
	}); r.Error != nil {
		t.Fatalf("建卡失败: %+v", r.Error)
	}
	if r := mcpCallInThread(t, h, c, member.ID, memberThread.ID, "board_post", map[string]any{
		"text": "改绑外部私聊", "card": map[string]any{"id": "c-bind", "rev": 2, "threadId": outsider.ID},
	}); r.Error == nil {
		t.Fatalf("卡片绑定项目外私聊话题应被拒绝: %+v", r)
	}
	state, err := h.store.LoadBoardState(project.ID)
	if err != nil || state.Cards["c-bind"].ThreadID != "" {
		t.Fatalf("被拒的卡片 threadId 不应写入投影: card=%+v err=%v", state.Cards["c-bind"], err)
	}

	// 熔断回合内派单被拒（先写唯一熔断 system 条目）
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Kind: store.BoardEntryKindSystem, TurnID: leadTask.TurnID,
		DedupKey: protocol.BoardCircuitBreakDedupPrefix + leadTask.TurnID,
	}); err != nil {
		t.Fatal(err)
	}
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "bot_message_send", map[string]any{
		"bot": member.Name, "message": "熔断后继续派单", "task_id": leadTask.ID,
	}); r.Error == nil {
		t.Fatalf("已熔断回合派单应被拒绝: %+v", r)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == member.ID && tk.TurnID == leadTask.TurnID && tk.ID != memberTask.ID {
			t.Fatalf("熔断后不应创建新任务: %+v", tk)
		}
	}

	// 被移除长期成员的项目话题被停止，旧终端写板/读板/派单/回复全部拒绝
	oldSessionKey := loadThread(t, h, memberThread.ID).Run.TerminalName
	if r := c.call(protocol.MethodRemoveProjectMember, map[string]any{"projectId": project.ID, "botId": member.ID}); r.Error != nil {
		t.Fatalf("移除成员失败: %+v", r.Error)
	}
	if th := loadThread(t, h, memberThread.ID); th.IsOpen() {
		t.Fatalf("移除成员后其项目话题应停止: %+v", th)
	}
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": memberThread.ID, "prompt": "移除后新任务", "displayPrompt": "移除后新任务"}); r.Error == nil {
		t.Fatalf("被移除成员原项目话题应拒收新用户任务: %+v", r)
	}
	for _, tool := range []string{"board_post", "board_snapshot", "bot_message_send", "reply"} {
		args := map[string]any{}
		switch tool {
		case "board_post":
			args["text"] = "移除后仍写板"
		case "bot_message_send":
			args["bot"], args["message"], args["task_id"] = lead.Name, "移除后派单", memberTask.ID
		case "reply":
			args["task_id"], args["text"] = memberTask.ID, "移除后回复"
		}
		raw, _ := json.Marshal(args)
		r := c.call(protocol.MethodMCPCall, map[string]any{
			"botId": member.ID, "sessionKey": oldSessionKey, "tool": tool, "arguments": string(raw),
		})
		if r.Error == nil {
			t.Fatalf("被移除成员旧终端调用 %s 应被拒绝: %+v", tool, r)
		}
	}
}
