package mcp

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

type stubBackend struct {
	lastReplyTaskID    string
	lastReplyText      string
	lastReplyTitle     string
	lastReplyClose     *bool
	lastPostTaskID     string
	lastPostLabel      string
	lastRender         RenderCardParams
	lastSubagentStart  SubagentStartParams
	lastSubagentModels string
	lastMacReq         protocol.SystemActionRequest
	lastCreatedBot     CreateBotParams
	lastSchedule       ScheduleCreateParams
	lastDeletedBot     string
	lastDeletedPurge   bool
	lastProjectCreate  ProjectCreateParams
	lastProjectUpdate  ProjectUpdateParams
	lastProjectMember  ProjectMemberParams
	lastProjectRemove  ProjectMemberParams
	lastProjectArchive ProjectArchiveParams
}

func (b *stubBackend) Reply(_ context.Context, _ Caller, taskID, text, title string, closeThread *bool) (string, error) {
	b.lastReplyTaskID = taskID
	b.lastReplyText = text
	b.lastReplyTitle = title
	b.lastReplyClose = closeThread
	return "replied:" + taskID, nil
}
func (b *stubBackend) Post(_ context.Context, _ Caller, taskID, text, label string) (string, error) {
	b.lastPostTaskID = taskID
	b.lastPostLabel = label
	return "posted:" + text, nil
}
func (b *stubBackend) UpdateProfile(_ context.Context, _ Caller, p ProfileUpdateParams) (string, error) {
	if p.Name != nil {
		return "updated:" + *p.Name, nil
	}
	return "updated", nil
}
func (b *stubBackend) RenderCard(_ context.Context, _ Caller, p RenderCardParams) (string, error) {
	b.lastRender = p
	return `{"surface_id":"s-1","status":"active"}`, nil
}
func (b *stubBackend) ListBots(_ context.Context, _ Caller) (string, error) {
	return "- Ops（codex · 空闲）", nil
}
func (b *stubBackend) SendBotMessage(_ context.Context, _ Caller, targetBot, message, parentTaskID, thread string) (string, error) {
	if parentTaskID != "" {
		return "sent:" + targetBot + ":" + message + ":" + parentTaskID, nil
	}
	if thread != "" {
		return "sent:" + targetBot + ":" + message + ":" + thread, nil
	}
	return "sent:" + targetBot + ":" + message, nil
}
func (b *stubBackend) CancelBotMessage(_ context.Context, _ Caller, taskID, reason string) (string, error) {
	return "cancelled:" + taskID + ":" + reason, nil
}
func (b *stubBackend) BoardPost(_ context.Context, _ Caller, text string) (string, error) {
	return "board-posted:" + text, nil
}
func (b *stubBackend) BoardSnapshot(_ context.Context, _ Caller) (string, error) {
	return "board-snapshot", nil
}
func (b *stubBackend) CreateBot(_ context.Context, _ Caller, p CreateBotParams) (string, error) {
	b.lastCreatedBot = p
	return "created:" + p.Name, nil
}
func (b *stubBackend) UpdateBot(_ context.Context, _ Caller, p UpdateBotParams) (string, error) {
	return "bot-updated:" + p.BotName, nil
}
func (b *stubBackend) DeleteBot(_ context.Context, _ Caller, name string, purgeData bool) (string, error) {
	b.lastDeletedBot = name
	b.lastDeletedPurge = purgeData
	return "bot-deleted:" + name, nil
}
func (b *stubBackend) ListProjects(_ context.Context, _ Caller) (string, error) {
	return "project-list", nil
}
func (b *stubBackend) CreateProject(_ context.Context, _ Caller, p ProjectCreateParams) (string, error) {
	b.lastProjectCreate = p
	return "project-created:" + p.Name, nil
}
func (b *stubBackend) UpdateProject(_ context.Context, _ Caller, p ProjectUpdateParams) (string, error) {
	b.lastProjectUpdate = p
	return "project-updated:" + p.Project, nil
}
func (b *stubBackend) InviteProjectMember(_ context.Context, _ Caller, p ProjectMemberParams) (string, error) {
	b.lastProjectMember = p
	return "project-invited:" + p.Bot, nil
}
func (b *stubBackend) RemoveProjectMember(_ context.Context, _ Caller, p ProjectMemberParams) (string, error) {
	b.lastProjectRemove = p
	return "project-removed:" + p.Bot, nil
}
func (b *stubBackend) ArchiveProject(_ context.Context, _ Caller, p ProjectArchiveParams) (string, error) {
	b.lastProjectArchive = p
	return "project-archive:" + p.Project, nil
}
func (b *stubBackend) ScheduleCreate(_ context.Context, _ Caller, p ScheduleCreateParams) (string, error) {
	b.lastSchedule = p
	return "sched-created:" + p.Name, nil
}
func (b *stubBackend) ScheduleList(_ context.Context, _ Caller, _ ScheduleListParams) (string, error) {
	return "sched-list", nil
}
func (b *stubBackend) ScheduleUpdate(_ context.Context, _ Caller, p ScheduleUpdateParams) (string, error) {
	return "sched-updated:" + p.ID, nil
}
func (b *stubBackend) ScheduleDelete(_ context.Context, _ Caller, id string) (string, error) {
	return "sched-deleted:" + id, nil
}
func (b *stubBackend) SubagentStart(_ context.Context, _ Caller, p SubagentStartParams) (string, error) {
	b.lastSubagentStart = p
	return "sub-started", nil
}
func (b *stubBackend) SubagentModels(_ context.Context, _ Caller, agentID string) (string, error) {
	b.lastSubagentModels = agentID
	return "models-ok", nil
}
func (b *stubBackend) SubagentList(_ context.Context, _ Caller, _ bool) (string, error) {
	return "sub-list", nil
}
func (b *stubBackend) SubagentWait(_ context.Context, _ Caller, _ SubagentWaitParams) (string, error) {
	return "sub-wait", nil
}
func (b *stubBackend) SubagentRead(_ context.Context, _ Caller, id string, _ int) (string, error) {
	return "sub-read:" + id, nil
}
func (b *stubBackend) SubagentSend(_ context.Context, _ Caller, id, _ string, _ bool) (string, error) {
	return "sub-send:" + id, nil
}
func (b *stubBackend) SubagentInterrupt(_ context.Context, _ Caller, id string) (string, error) {
	return "sub-int:" + id, nil
}
func (b *stubBackend) SubagentStop(_ context.Context, _ Caller, id string) (string, error) {
	return "sub-stop:" + id, nil
}
func (b *stubBackend) InvokeMac(_ context.Context, req protocol.SystemActionRequest) (string, error) {
	b.lastMacReq = req
	return "mac-ok:" + req.Action, nil
}

type stubMemory struct {
	records           []MemoryRecord
	lastSearchNS      string
	lastListNS        string
	lastSaveNamespace string
}

func (m *stubMemory) Search(_ context.Context, _ protocol.Bot, _ string, ns *string, _ int) ([]MemoryRecord, error) {
	if ns != nil {
		m.lastSearchNS = *ns
	}
	return m.records, nil
}
func (m *stubMemory) List(_ context.Context, _ protocol.Bot, ns *string, _ int) ([]MemoryRecord, error) {
	if ns != nil {
		m.lastListNS = *ns
	}
	return m.records, nil
}
func (m *stubMemory) Save(_ context.Context, caller protocol.Bot, title, content string, tags []string, ns *string) (MemoryRecord, error) {
	scope := caller.MemoryNamespace
	if ns != nil && *ns != "" {
		scope = *ns
	}
	m.lastSaveNamespace = scope
	rec := MemoryRecord{ID: "mem-1", Namespace: scope, Title: title, Content: content, Tags: tags}
	m.records = append(m.records, rec)
	return rec, nil
}
func (m *stubMemory) Update(_ context.Context, _ protocol.Bot, id string, _, _ *string, _ []string) (MemoryRecord, error) {
	return MemoryRecord{ID: id}, nil
}
func (m *stubMemory) Delete(_ context.Context, _ protocol.Bot, _ string) error {
	return nil
}

func sampleBot(isLead bool, disabled ...string) protocol.Bot {
	return protocol.Bot{
		ID:                 "bot-1",
		Name:               "Lulu",
		AgentID:            "claude-code",
		MemoryNamespace:    "bot-1",
		IsLead:             isLead,
		DisabledToolGroups: disabled,
	}
}

func TestProtocol_JSONRPCMethods(t *testing.T) {
	ctx := context.Background()
	srv := NewSDKServer(ServerSpec{
		Name:         "lulubot",
		Instructions: "请遵循规范",
		ToolsJSON: `[
			{"name":"echo","description":"回显","inputSchema":{"type":"object","properties":{"x":{"type":"number"}}}},
			{"name":"fail","description":"模拟失败","inputSchema":{"type":"object","properties":{}}}
		]`,
		Call: func(_ context.Context, name, args string) (string, error) {
			if name == "fail" {
				return "", ToolError{Message: "执行失败"}
			}
			return name + ":" + args, nil
		},
	})

	clientTransport, serverTransport := sdkmcp.NewInMemoryTransports()
	srvSession, err := srv.Connect(ctx, serverTransport, nil)
	if err != nil {
		t.Fatalf("启动内存 MCP 服务端失败：%v", err)
	}
	defer srvSession.Close()

	client := sdkmcp.NewClient(&sdkmcp.Implementation{Name: "test-client", Version: "1.0.0"}, nil)
	session, err := client.Connect(ctx, clientTransport, nil)
	if err != nil {
		t.Fatalf("MCP initialize 握手失败：%v", err)
	}
	defer session.Close()

	// 1. initialize instructions
	if initRes := session.InitializeResult(); initRes == nil || initRes.Instructions != "请遵循规范" {
		t.Fatalf("initialize 结果不符合预期：%#v", initRes)
	}

	// 2. tools/list
	listRes, err := session.ListTools(ctx, nil)
	if err != nil || len(listRes.Tools) != 2 || listRes.Tools[0].Name != "echo" {
		t.Fatalf("tools/list 响应不符合预期：res=%#v err=%v", listRes, err)
	}

	// 4. tools/call 成功与失败（工具业务错误返回 isError: true）
	okRes, err := session.CallTool(ctx, &sdkmcp.CallToolParams{Name: "echo", Arguments: map[string]any{"x": 1}})
	if err != nil || okRes.IsError || len(okRes.Content) == 0 {
		t.Fatalf("tools/call 成功响应不符合预期：res=%#v err=%v", okRes, err)
	}
	if txt, ok := okRes.Content[0].(*sdkmcp.TextContent); !ok || !strings.Contains(txt.Text, `echo:{"x":1}`) {
		t.Fatalf("tools/call 返回文本不符合预期：%#v", okRes.Content)
	}

	errRes, err := session.CallTool(ctx, &sdkmcp.CallToolParams{Name: "fail", Arguments: map[string]any{}})
	if err != nil || !errRes.IsError || len(errRes.Content) == 0 {
		t.Fatalf("tools/call 失败响应不符合预期：res=%#v err=%v", errRes, err)
	}
	if txt, ok := errRes.Content[0].(*sdkmcp.TextContent); !ok || !strings.Contains(txt.Text, "执行失败") {
		t.Fatalf("tools/call 失败文本不符合预期：%#v", errRes.Content)
	}
}

func TestToolbox_SchemaFilteringAndScheduleWhitelist(t *testing.T) {
	ctx := context.Background()
	backend := &stubBackend{}
	mem := &stubMemory{}
	artStore := store.NewArtifactStore(t.TempDir())
	agents := []AgentOption{
		{ID: "claude-code", Name: "Claude Code", IsInstalled: true},
		{ID: "codex", Name: "Codex", IsInstalled: true},
		{ID: "pi", Name: "Pi", IsInstalled: false},
	}

	// Lead 开启全量工具（含记忆、subagent_models、3 个 Lead 专属 Bot 管理工具与 6 个项目工具，共 49 个）
	leadTB := NewToolbox(ToolboxConfig{
		Caller:    sampleBot(true),
		Agents:    agents,
		Backend:   backend,
		Artifacts: artStore,
		Memory:    mem,
	})
	if len(leadTB.Tools()) != 49 {
		t.Fatalf("Lead 全量工具数量预期 49，实际 %d", len(leadTB.Tools()))
	}

	// 检查 subagent_start 包含可选 model 与 effort，且 subagent_models 必传 agent
	var subStart, subModels Tool
	for _, tool := range leadTB.Tools() {
		switch tool.Name {
		case "subagent_start":
			subStart = tool
		case "subagent_models":
			subModels = tool
		}
	}
	if _, hasModel := subStart.Properties["model"]; !hasModel {
		t.Fatalf("subagent_start schema 应包含可选 model 参数")
	}
	if slices.Contains(subStart.Required, "model") {
		t.Fatalf("subagent_start 的 model 参数应为可选")
	}
	if _, hasEffort := subStart.Properties["effort"]; !hasEffort {
		t.Fatalf("subagent_start schema 应包含可选 effort 参数")
	}
	if slices.Contains(subStart.Required, "effort") {
		t.Fatalf("subagent_start 的 effort 参数应为可选")
	}
	if !slices.Contains(subModels.Required, "agent") {
		t.Fatalf("subagent_models 的 agent 参数应为必传：%v", subModels.Required)
	}

	// 普通 Bot 不包含 bot_create/update/delete，且 bot_memory_save 不包含 namespace 参数
	workerTB := NewToolbox(ToolboxConfig{
		Caller:    sampleBot(false, protocol.ToolGroupCards, protocol.ToolGroupAppleServices),
		Agents:    agents,
		Backend:   backend,
		Artifacts: artStore,
		Memory:    mem,
	})
	for _, tool := range workerTB.Tools() {
		if tool.Name == "bot_create" || tool.Name == "render" || tool.Name == "reminders_list" {
			t.Fatalf("普通 Bot 或已禁用工具组不应出现在清单中：%s", tool.Name)
		}
		if tool.Name == "bot_memory_save" {
			if _, hasNS := tool.Properties["namespace"]; hasNS {
				t.Fatalf("普通 Bot 的 bot_memory_save 不应暴露 namespace 参数")
			}
		}
	}
	// 直接调用已禁用工具组应被拦截
	if _, err := workerTB.Call(ctx, "render", `{"components":[]}`); err == nil || !strings.Contains(err.Error(), "未对当前 Bot 开启") {
		t.Fatalf("调用已禁用的 cards 工具应报错拦截，实际：%v", err)
	}

	// 定时任务后台会话按白名单裁剪：只允许 core + artifacts + memory + appleServices（且与自身禁用项取交集）
	schedTB := NewToolbox(ToolboxConfig{
		Caller:     sampleBot(false, protocol.ToolGroupMemory),
		ThreadKind: protocol.ThreadKindSchedule,
		Agents:     agents,
		Backend:    backend,
		Artifacts:  artStore,
		Memory:     mem,
	})
	names := make(map[string]bool)
	for _, tool := range schedTB.Tools() {
		names[tool.Name] = true
	}
	for _, mustHave := range []string{"reply", "post", "bot_profile_update", "artifact_publish", "reminders_list"} {
		if !names[mustHave] {
			t.Fatalf("定时任务会话应保留工具 %s", mustHave)
		}
	}
	for _, mustDrop := range []string{"render", "bot_list", "bot_message_send", "schedule_create", "subagent_start", "bot_memory_search"} {
		if names[mustDrop] {
			t.Fatalf("定时任务会话不应包含工具 %s", mustDrop)
		}
	}
	if _, err := schedTB.Call(ctx, "schedule_create", `{"name":"loop","prompt":"hi"}`); err == nil {
		t.Fatalf("定时任务会话直接调用 schedule_create 应被拦截")
	}
}

func TestToolbox_Execution_SubagentModel_RenderValidation_Mac_Memory(t *testing.T) {
	ctx := context.Background()
	backend := &stubBackend{}
	mem := &stubMemory{}
	tb := NewToolbox(ToolboxConfig{
		Caller:  sampleBot(true),
		Backend: backend,
		Memory:  mem,
	})

	// 1. subagent_start 透传 model 与 effort 参数
	if _, err := tb.Call(ctx, "subagent_start", `{"cwd":"/tmp/repo","task":"修 bug","agent":"codex","name":"fix-1","model":"gpt-5.4","effort":"high"}`); err != nil {
		t.Fatalf("subagent_start 执行失败：%v", err)
	}
	if backend.lastSubagentStart.Model == nil || *backend.lastSubagentStart.Model != "gpt-5.4" {
		t.Fatalf("subagent_start 未透传 model 参数：%#v", backend.lastSubagentStart)
	}
	if backend.lastSubagentStart.Effort == nil || *backend.lastSubagentStart.Effort != "high" {
		t.Fatalf("subagent_start 未透传 effort 参数：%#v", backend.lastSubagentStart)
	}
	if _, err := tb.Call(ctx, "subagent_models", `{}`); err == nil {
		t.Fatalf("subagent_models 缺少必传 agent 应报错")
	}
	if _, err := tb.Call(ctx, "subagent_models", `{"agent":"codex"}`); err != nil {
		t.Fatalf("subagent_models 执行失败：%v", err)
	}
	if backend.lastSubagentModels != "codex" {
		t.Fatalf("subagent_models 未透传 agent 参数：%q", backend.lastSubagentModels)
	}

	// 2. render 在执行前自动规范化 path -> @path 并执行 A2UI 校验
	if _, err := tb.Call(ctx, "render", `{"components":[{"id":"root","component":"Column","children":["missing"]}]}`); err == nil {
		t.Fatalf("非法 A2UI 组件树应在进入 Backend 前被拒绝")
	}
	validCardArgs := `{"title":"参数","components":[{"id":"root","component":"Column","children":["n"]},{"id":"n","component":"TextField","label":"备注","value":{"path":"/note"}}]}`
	if _, err := tb.Call(ctx, "render", validCardArgs); err != nil {
		t.Fatalf("合法 render 调用失败：%v", err)
	}
	if got := backend.lastRender.Components[1]["value"].Object["@path"].Str; got != "/note" {
		t.Fatalf("render 应先规范化 path 为 @path，实际：%#v", backend.lastRender.Components[1]["value"])
	}

	// 3. Mac 工具参数桥接
	if _, err := tb.Call(ctx, "reminders_list", `{"list":"工作","include_completed":true}`); err != nil {
		t.Fatalf("reminders_list 调用失败：%v", err)
	}
	if backend.lastMacReq.Action != "reminders_list" || backend.lastMacReq.Arguments["include_completed"] != "true" || backend.lastMacReq.Arguments["list"] != "工作" {
		t.Fatalf("Mac 参数桥接不符合预期：%#v", backend.lastMacReq)
	}

	// 4. 记忆工具写入与格式化
	saved, err := tb.Call(ctx, "bot_memory_save", `{"title":"偏好","content":"使用中文注释","tags":["规范","Go"],"namespace":"shared"}`)
	if err != nil || !strings.Contains(saved, "已保存：mem-1（shared）") {
		t.Fatalf("bot_memory_save 返回异常：%q, err=%v", saved, err)
	}
	listed, err := tb.Call(ctx, "bot_memory_list", `{}`)
	if err != nil || !strings.Contains(listed, "规范、Go") || !strings.Contains(listed, "使用中文注释") {
		t.Fatalf("bot_memory_list 格式化异常：%q, err=%v", listed, err)
	}

	// 5. bot_delete 默认不清理数据，显式传 purge_data=true 时透传
	if _, err := tb.Call(ctx, "bot_delete", `{"bot":"Ops"}`); err != nil {
		t.Fatalf("bot_delete 默认调用失败：%v", err)
	}
	if backend.lastDeletedBot != "Ops" || backend.lastDeletedPurge {
		t.Fatalf("bot_delete 默认不应开启 purgeData：name=%q purge=%v", backend.lastDeletedBot, backend.lastDeletedPurge)
	}
	if _, err := tb.Call(ctx, "bot_delete", `{"bot":"Ops","purge_data":true}`); err != nil {
		t.Fatalf("bot_delete purge_data=true 调用失败：%v", err)
	}
	if backend.lastDeletedBot != "Ops" || !backend.lastDeletedPurge {
		t.Fatalf("bot_delete 未透传 purge_data=true：name=%q purge=%v", backend.lastDeletedBot, backend.lastDeletedPurge)
	}
}

func TestToolbox_ArtifactCRUD(t *testing.T) {
	ctx := context.Background()
	tmpDir := t.TempDir()
	artStore := store.NewArtifactStore(tmpDir)
	tb := NewToolbox(ToolboxConfig{
		Caller:          sampleBot(false),
		Artifacts:       artStore,
		ArtifactBaseURL: "http://127.0.0.1:7788",
	})

	// 初始为空
	emptyList, err := tb.Call(ctx, "artifact_list", `{}`)
	if err != nil || emptyList != "暂无已发布的制品。" {
		t.Fatalf("空列表输出不符合预期：%q, err=%v", emptyList, err)
	}

	// 1. 通过 html + files 发布 v1
	pub1, err := tb.Call(ctx, "artifact_publish", `{"id":"demo-app","title":"演示页","description":"第一版","html":"<h1>v1</h1>","files":{"app.js":"console.log(1)"}}`)
	if err != nil {
		t.Fatalf("artifact_publish v1 失败：%v", err)
	}
	if !strings.Contains(pub1, "[演示页](artifact://demo-app)") || !strings.Contains(pub1, "version: v1") || !strings.Contains(pub1, "http://127.0.0.1:7788/artifacts/demo-app/") {
		t.Fatalf("artifact_publish v1 返回不符合预期：\n%s", pub1)
	}

	// 2. 通过 source_dir 迭代发布 v2（跳过隐藏文件与目录）
	srcDir := filepath.Join(tmpDir, "site-src")
	if err := os.MkdirAll(filepath.Join(srcDir, ".hidden"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(srcDir, "index.html"), []byte("<h1>v2</h1>"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(srcDir, "style.css"), []byte("body{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(srcDir, ".hidden", "secret.txt"), []byte("no"), 0o644); err != nil {
		t.Fatal(err)
	}
	pub2Args, _ := json.Marshal(map[string]any{
		"id":         "demo-app",
		"title":      "演示页",
		"source_dir": srcDir,
	})
	pub2, err := tb.Call(ctx, "artifact_publish", string(pub2Args))
	if err != nil || !strings.Contains(pub2, "version: v2") {
		t.Fatalf("artifact_publish v2 失败：%q, err=%v", pub2, err)
	}

	// 3. artifact_list
	listOut, err := tb.Call(ctx, "artifact_list", `{"bot_only":true}`)
	if err != nil || !strings.Contains(listOut, "`demo-app` (v2)") || !strings.Contains(listOut, "artifact://demo-app") {
		t.Fatalf("artifact_list 输出异常：\n%s, err=%v", listOut, err)
	}

	// 4. artifact_read（读最新 v2 与指定 v1）
	readV2, err := tb.Call(ctx, "artifact_read", `{"id":"demo-app"}`)
	if err != nil || !strings.Contains(readV2, "<h1>v2</h1>") || !strings.Contains(readV2, "style.css") || strings.Contains(readV2, "secret.txt") {
		t.Fatalf("artifact_read v2 输出异常：\n%s, err=%v", readV2, err)
	}
	readV1, err := tb.Call(ctx, "artifact_read", `{"id":"demo-app","version":1,"file":"app.js"}`)
	if err != nil || !strings.Contains(readV1, "console.log(1)") || !strings.Contains(readV1, "artifact://demo-app/v1") {
		t.Fatalf("artifact_read v1 输出异常：\n%s, err=%v", readV1, err)
	}

	// 5. artifact_delete
	delOut, err := tb.Call(ctx, "artifact_delete", `{"id":"demo-app"}`)
	if err != nil || !strings.Contains(delOut, "已删除制品：demo-app") {
		t.Fatalf("artifact_delete 失败：%q, err=%v", delOut, err)
	}
	if _, err := tb.Call(ctx, "artifact_read", `{"id":"demo-app"}`); err == nil {
		t.Fatalf("删除后 artifact_read 应报错")
	}
}

func TestBotMessageSendOptionalTaskID(t *testing.T) {
	ctx := context.Background()
	caller := protocol.Bot{ID: "b1", Name: "Lulu", DisabledToolGroups: []string{}}
	tb := NewToolbox(ToolboxConfig{Caller: caller, Backend: &stubBackend{}})

	out1, err := tb.Call(ctx, "bot_message_send", `{"bot":"Ops","message":"check"}`)
	if err != nil || out1 != "sent:Ops:check" {
		t.Fatalf("不传 task_id 应兼容: out=%q err=%v", out1, err)
	}
	out2, err := tb.Call(ctx, "bot_message_send", `{"bot":"Ops","message":"check","task_id":"t-root-1"}`)
	if err != nil || out2 != "sent:Ops:check:t-root-1" {
		t.Fatalf("传入 task_id 应透传给后端: out=%q err=%v", out2, err)
	}
}

func TestSubagentStartAsyncAndTaskIDParams(t *testing.T) {
	ctx := context.Background()
	caller := protocol.Bot{ID: "b1", Name: "Lulu", DisabledToolGroups: []string{}}
	stub := &stubBackend{}
	tb := NewToolbox(ToolboxConfig{Caller: caller, Backend: stub})

	if _, err := tb.Call(ctx, "subagent_start", `{"cwd":"/tmp","task":"run tests","task_id":"t-root-9","async":true}`); err != nil {
		t.Fatalf("subagent_start 调用失败: %v", err)
	}
	if !stub.lastSubagentStart.Async || stub.lastSubagentStart.TaskID == nil || *stub.lastSubagentStart.TaskID != "t-root-9" {
		t.Fatalf("subagent_start 未透传 async / task_id: %+v", stub.lastSubagentStart)
	}
}

func TestToolbox_ProjectToolsExposureAndArgs(t *testing.T) {
	ctx := context.Background()
	backend := &stubBackend{}
	names := func(tb *Toolbox) map[string]bool {
		out := map[string]bool{}
		for _, tool := range tb.Tools() {
			out[tool.Name] = true
		}
		return out
	}

	// 全局 Lead 暴露全部 6 个项目工具
	leadTB := NewToolbox(ToolboxConfig{Caller: sampleBot(true), Backend: backend})
	leadNames := names(leadTB)
	for _, tool := range []string{"project_list", "project_create", "project_update", "project_invite_member", "project_remove_member", "project_archive"} {
		if !leadNames[tool] {
			t.Fatalf("全局 Lead 应暴露 %s", tool)
		}
	}
	if _, err := leadTB.Call(ctx, "project_list", `{}`); err != nil {
		t.Fatalf("project_list 调用失败：%v", err)
	}
	if _, err := leadTB.Call(ctx, "project_create", `{"name":"项目A","dir":"/tmp/a","lead":"Ops"}`); err != nil {
		t.Fatalf("project_create 调用失败：%v", err)
	}
	if backend.lastProjectCreate.Name != "项目A" || backend.lastProjectCreate.Dir == nil || *backend.lastProjectCreate.Dir != "/tmp/a" ||
		backend.lastProjectCreate.Lead == nil || *backend.lastProjectCreate.Lead != "Ops" {
		t.Fatalf("project_create 参数透传不符：%+v", backend.lastProjectCreate)
	}
	if _, err := leadTB.Call(ctx, "project_create", `{}`); err == nil || !strings.Contains(err.Error(), "缺少参数 name") {
		t.Fatalf("project_create 缺少 name 应报错：%v", err)
	}
	if _, err := leadTB.Call(ctx, "project_update", `{}`); err == nil || !strings.Contains(err.Error(), "缺少参数 project") {
		t.Fatalf("project_update 缺少 project 应报错：%v", err)
	}
	if _, err := leadTB.Call(ctx, "project_update", `{"project":"p-1","name":"新名","dir":"/tmp/b","instructions":"新约定","lead":"Ops"}`); err != nil {
		t.Fatalf("project_update 调用失败：%v", err)
	}
	if p := backend.lastProjectUpdate; p.Project != "p-1" || p.Name == nil || *p.Name != "新名" || p.Dir == nil || *p.Dir != "/tmp/b" ||
		p.Instructions == nil || *p.Instructions != "新约定" || p.Lead == nil || *p.Lead != "Ops" {
		t.Fatalf("project_update 参数透传不符：%+v", p)
	}
	if _, err := leadTB.Call(ctx, "project_invite_member", `{"project":"p-1"}`); err == nil || !strings.Contains(err.Error(), "缺少参数 bot") {
		t.Fatalf("project_invite_member 缺少 bot 应报错：%v", err)
	}
	if _, err := leadTB.Call(ctx, "project_invite_member", `{"project":"p-1","bot":"Ops"}`); err != nil {
		t.Fatalf("project_invite_member 调用失败：%v", err)
	}
	if p := backend.lastProjectMember; p.Project != "p-1" || p.Bot != "Ops" {
		t.Fatalf("project_invite_member 参数透传不符：%+v", p)
	}
	if _, err := leadTB.Call(ctx, "project_remove_member", `{"project":"p-1","bot":"Ops"}`); err != nil {
		t.Fatalf("project_remove_member 调用失败：%v", err)
	}
	if p := backend.lastProjectRemove; p.Project != "p-1" || p.Bot != "Ops" {
		t.Fatalf("project_remove_member 参数透传不符：%+v", p)
	}
	// 两阶段归档：默认 confirm=false
	if _, err := leadTB.Call(ctx, "project_archive", `{"project":"p-1"}`); err != nil {
		t.Fatalf("project_archive 预检调用失败：%v", err)
	}
	if p := backend.lastProjectArchive; p.Project != "p-1" || p.Confirm {
		t.Fatalf("project_archive 默认应为预检：%+v", p)
	}
	if _, err := leadTB.Call(ctx, "project_archive", `{"project":"p-1","confirm":true}`); err != nil {
		t.Fatalf("project_archive 确认调用失败：%v", err)
	}
	if p := backend.lastProjectArchive; !p.Confirm {
		t.Fatalf("project_archive 应透传 confirm=true：%+v", p)
	}

	// 项目 Lead（非全局 Lead）暴露 5 个工具，不暴露 project_create
	projectLeadTB := NewToolbox(ToolboxConfig{Caller: sampleBot(false), IsProjectLead: true, Backend: backend})
	projectLeadNames := names(projectLeadTB)
	if projectLeadNames["project_create"] {
		t.Fatalf("项目 Lead 不应暴露 project_create")
	}
	for _, tool := range []string{"project_list", "project_update", "project_invite_member", "project_remove_member", "project_archive"} {
		if !projectLeadNames[tool] {
			t.Fatalf("项目 Lead 应暴露 %s", tool)
		}
	}
	// 普通 Bot 不暴露且直接调用被拒绝
	workerTB := NewToolbox(ToolboxConfig{Caller: sampleBot(false), Backend: backend})
	for _, tool := range []string{"project_list", "project_create", "project_update", "project_invite_member", "project_remove_member", "project_archive"} {
		if names(workerTB)[tool] {
			t.Fatalf("普通 Bot 不应暴露 %s", tool)
		}
		if _, err := workerTB.Call(ctx, tool, `{}`); err == nil {
			t.Fatalf("普通 Bot 直接调用 %s 应被拒绝", tool)
		}
	}
}

func TestToolbox_BoardPostRejectsCardAndSchemaHasNoCard(t *testing.T) {
	backend := &stubBackend{}
	tb := NewToolbox(ToolboxConfig{Caller: sampleBot(false), ProjectID: "prj-1", Backend: backend})
	var boardTool Tool
	for _, tool := range tb.Tools() {
		if tool.Name == "board_post" {
			boardTool = tool
		}
	}
	if boardTool.Name == "" {
		t.Fatalf("项目内应暴露 board_post")
	}
	if _, hasCard := boardTool.Properties["card"]; hasCard {
		t.Fatalf("board_post schema 不应再包含 card 参数")
	}
	if _, err := tb.Call(context.Background(), "board_post", `{"text":"说明","card":{"id":"c-1"}}`); err == nil || err.Error() != "卡片已停用，事项请用会话承载" {
		t.Fatalf("带 card 调用应直接拒绝并给出固定提示: %v", err)
	}
	out, err := tb.Call(context.Background(), "board_post", `{"text":"  普通说明  "}`)
	if err != nil || out != "board-posted:普通说明" {
		t.Fatalf("board_post 只写 note 失败: out=%q err=%v", out, err)
	}
}

func TestToolbox_ReplyAcceptsOptionalTitle(t *testing.T) {
	backend := &stubBackend{}
	tb := NewToolbox(ToolboxConfig{Caller: sampleBot(false), Backend: backend})
	if _, err := tb.Call(context.Background(), "reply", `{"task_id":"t-1","text":"结论","title":"自动标题"}`); err != nil {
		t.Fatalf("reply 带 title 应成功: %v", err)
	}
	if backend.lastReplyTaskID != "t-1" || backend.lastReplyText != "结论" || backend.lastReplyTitle != "自动标题" {
		t.Fatalf("reply title 未透传: task=%q text=%q title=%q", backend.lastReplyTaskID, backend.lastReplyText, backend.lastReplyTitle)
	}
	if _, err := tb.Call(context.Background(), "reply", `{"task_id":"t-2","text":"结论"}`); err != nil {
		t.Fatalf("reply 不带 title 应成功: %v", err)
	}
	if backend.lastReplyTitle != "" {
		t.Fatalf("未传 title 应为空: %q", backend.lastReplyTitle)
	}
	if backend.lastReplyClose != nil {
		t.Fatalf("未传 close 应透传 nil，实际 %v", *backend.lastReplyClose)
	}
	if _, err := tb.Call(context.Background(), "reply", `{"task_id":"t-3","text":"结论","close":true}`); err != nil {
		t.Fatalf("reply 带 close 应成功: %v", err)
	}
	if backend.lastReplyClose == nil || !*backend.lastReplyClose {
		t.Fatalf("close=true 应透传 *true 给后端")
	}
	if _, err := tb.Call(context.Background(), "reply", `{"task_id":"t-4","text":"结论","close":false}`); err != nil {
		t.Fatalf("reply 带 close=false 应成功: %v", err)
	}
	if backend.lastReplyClose == nil || *backend.lastReplyClose {
		t.Fatalf("close=false 应透传 *false 给后端")
	}
}

func TestToolbox_ProjectMemoryAliases(t *testing.T) {
	ctx := context.Background()
	projectNS := "project-prj-1"
	toolProps := func(tb *Toolbox, name string) map[string]map[string]any {
		for _, tool := range tb.Tools() {
			if tool.Name == name {
				return tool.Properties
			}
		}
		t.Fatalf("缺少工具 %s", name)
		return nil
	}

	// 活跃项目普通成员：可搜/列项目记忆，且暴露 namespace 可写入本项目共享记忆
	activeMem := &stubMemory{}
	activeTB := NewToolbox(ToolboxConfig{
		Caller:                 sampleBot(false),
		Backend:                &stubBackend{},
		Memory:                 activeMem,
		ProjectMemoryNamespace: projectNS,
		ProjectMemoryWritable:  true,
	})
	if _, ok := toolProps(activeTB, "bot_memory_search")["namespace"]; !ok {
		t.Fatal("项目话题下普通成员的 bot_memory_search 应暴露 namespace 参数")
	}
	if _, ok := toolProps(activeTB, "bot_memory_save")["namespace"]; !ok {
		t.Fatal("活跃项目普通成员应暴露 bot_memory_save 的 namespace 参数")
	}
	if _, err := activeTB.Call(ctx, "bot_memory_search", `{"query":"架构","namespace":"project"}`); err != nil {
		t.Fatalf("成员按 project 别名搜索失败: %v", err)
	}
	if activeMem.lastSearchNS != projectNS {
		t.Fatalf("project 别名应映射到项目命名空间 %s，实际 %q", projectNS, activeMem.lastSearchNS)
	}
	if _, err := activeTB.Call(ctx, "bot_memory_list", `{"namespace":"project"}`); err != nil {
		t.Fatalf("成员按 project 别名列出项目记忆失败: %v", err)
	}
	if activeMem.lastListNS != projectNS {
		t.Fatalf("list 的 project 别名应映射到 %s，实际 %q", projectNS, activeMem.lastListNS)
	}
	saved, err := activeTB.Call(ctx, "bot_memory_save", `{"title":"拍板","content":"采用方案 A","namespace":"project"}`)
	if err != nil || !strings.Contains(saved, "（"+projectNS+"）") {
		t.Fatalf("活跃项目普通成员写 project 记忆失败: saved=%q err=%v", saved, err)
	}
	if activeMem.lastSaveNamespace != projectNS {
		t.Fatalf("project 别名应写入 %s，实际 %q", projectNS, activeMem.lastSaveNamespace)
	}
	if _, err := activeTB.Call(ctx, "bot_memory_save", `{"title":"习惯","content":"写中文注释"}`); err != nil {
		t.Fatalf("成员默认保存失败: %v", err)
	}
	if activeMem.lastSaveNamespace != "bot-1" {
		t.Fatalf("省略 namespace 应默认存到自己的 bot-1，实际 %q", activeMem.lastSaveNamespace)
	}
	if _, err := activeTB.Call(ctx, "bot_memory_save", `{"title":"习惯","content":"内容","namespace":"bot"}`); err != nil || activeMem.lastSaveNamespace != "bot-1" {
		t.Fatalf("bot 别名应映射到自身命名空间: ns=%q err=%v", activeMem.lastSaveNamespace, err)
	}
	for _, name := range []string{"bot_memory_update", "bot_memory_delete"} {
		for _, tool := range activeTB.Tools() {
			if tool.Name == name && !strings.Contains(tool.Description, "本项目共享记忆") {
				t.Fatalf("活跃项目成员的 %s 描述应说明可维护本项目共享记忆: %s", name, tool.Description)
			}
		}
	}

	// 归档项目普通成员：项目记忆只读，不暴露 save 的 namespace 参数，描述注明只读
	archivedMemberMem := &stubMemory{}
	archivedMemberTB := NewToolbox(ToolboxConfig{
		Caller:                 sampleBot(false),
		Backend:                &stubBackend{},
		Memory:                 archivedMemberMem,
		ProjectMemoryNamespace: "project-prj-archived",
		ProjectMemoryWritable:  false,
	})
	if _, ok := toolProps(archivedMemberTB, "bot_memory_save")["namespace"]; ok {
		t.Fatal("归档项目普通成员的 bot_memory_save 不应暴露 namespace 参数")
	}
	for _, tool := range archivedMemberTB.Tools() {
		if tool.Name == "bot_memory_save" && !strings.Contains(tool.Description, "当前项目记忆只读") {
			t.Fatalf("归档项目普通成员的 save 描述应注明项目记忆只读: %s", tool.Description)
		}
	}
	if _, err := archivedMemberTB.Call(ctx, "bot_memory_search", `{"query":"架构","namespace":"project"}`); err != nil {
		t.Fatalf("归档项目成员仍可按 project 别名搜索项目记忆: %v", err)
	}
	if archivedMemberMem.lastSearchNS != "project-prj-archived" {
		t.Fatalf("归档项目 project 别名应映射到项目命名空间，实际 %q", archivedMemberMem.lastSearchNS)
	}

	// 全局 Lead 位于归档项目话题：save 描述与提示应注明项目记忆只读，不引导写 project
	archivedLeadTB := NewToolbox(ToolboxConfig{
		Caller:                 sampleBot(true),
		Backend:                &stubBackend{},
		Memory:                 &stubMemory{},
		ProjectMemoryNamespace: "project-prj-archived",
		ProjectMemoryWritable:  false,
	})
	for _, tool := range archivedLeadTB.Tools() {
		if tool.Name == "bot_memory_save" {
			if !strings.Contains(tool.Description, "当前项目记忆只读") {
				t.Fatalf("归档项目话题的 save 描述应注明项目记忆只读: %s", tool.Description)
			}
			nsProp, ok := tool.Properties["namespace"]
			if !ok || !strings.Contains(nsProp["description"].(string), "当前项目记忆只读") {
				t.Fatalf("归档项目话题的 namespace 提示应注明项目记忆只读: %#v", tool.Properties["namespace"])
			}
		}
	}

	// 非项目话题不接受 project 别名
	plainMem := &stubMemory{}
	plainTB := NewToolbox(ToolboxConfig{Caller: sampleBot(false), Backend: &stubBackend{}, Memory: plainMem})
	if _, ok := toolProps(plainTB, "bot_memory_search")["namespace"]; ok {
		t.Fatal("非项目话题下普通 Bot 的 bot_memory_search 不应暴露 namespace 参数")
	}
	if _, err := plainTB.Call(ctx, "bot_memory_search", `{"query":"架构","namespace":"project"}`); err == nil || !strings.Contains(err.Error(), "当前会话不属于项目") {
		t.Fatalf("非项目话题使用 project 别名应报错: %v", err)
	}
}
