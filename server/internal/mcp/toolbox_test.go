package mcp

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

type stubBackend struct {
	lastReplyTaskID   string
	lastReplyText     string
	lastPostTaskID    string
	lastPostLabel     string
	lastRender        RenderCardParams
	lastSubagentStart SubagentStartParams
	lastMacReq        protocol.SystemActionRequest
	lastCreatedBot    CreateBotParams
	lastSchedule      ScheduleCreateParams
}

func (b *stubBackend) Reply(_ context.Context, _ protocol.Bot, taskID, text string) (string, error) {
	b.lastReplyTaskID = taskID
	b.lastReplyText = text
	return "replied:" + taskID, nil
}
func (b *stubBackend) Post(_ context.Context, _ protocol.Bot, taskID, text, label string) (string, error) {
	b.lastPostTaskID = taskID
	b.lastPostLabel = label
	return "posted:" + text, nil
}
func (b *stubBackend) UpdateProfile(_ context.Context, _ protocol.Bot, p ProfileUpdateParams) (string, error) {
	if p.Name != nil {
		return "updated:" + *p.Name, nil
	}
	return "updated", nil
}
func (b *stubBackend) RenderCard(_ context.Context, _ protocol.Bot, p RenderCardParams) (string, error) {
	b.lastRender = p
	return `{"surface_id":"s-1","status":"active"}`, nil
}
func (b *stubBackend) ListBots(_ context.Context, _ protocol.Bot) (string, error) {
	return "- Ops（codex · 空闲）", nil
}
func (b *stubBackend) SendBotMessage(_ context.Context, _ protocol.Bot, targetBot, message string) (string, error) {
	return "sent:" + targetBot + ":" + message, nil
}
func (b *stubBackend) CreateBot(_ context.Context, _ protocol.Bot, p CreateBotParams) (string, error) {
	b.lastCreatedBot = p
	return "created:" + p.Name, nil
}
func (b *stubBackend) UpdateBot(_ context.Context, _ protocol.Bot, p UpdateBotParams) (string, error) {
	return "bot-updated:" + p.BotName, nil
}
func (b *stubBackend) DeleteBot(_ context.Context, _ protocol.Bot, name string) (string, error) {
	return "bot-deleted:" + name, nil
}
func (b *stubBackend) ScheduleCreate(_ context.Context, _ protocol.Bot, p ScheduleCreateParams) (string, error) {
	b.lastSchedule = p
	return "sched-created:" + p.Name, nil
}
func (b *stubBackend) ScheduleList(_ context.Context, _ protocol.Bot, _ ScheduleListParams) (string, error) {
	return "sched-list", nil
}
func (b *stubBackend) ScheduleUpdate(_ context.Context, _ protocol.Bot, p ScheduleUpdateParams) (string, error) {
	return "sched-updated:" + p.ID, nil
}
func (b *stubBackend) ScheduleDelete(_ context.Context, _ protocol.Bot, id string) (string, error) {
	return "sched-deleted:" + id, nil
}
func (b *stubBackend) SubagentStart(_ context.Context, _ protocol.Bot, p SubagentStartParams) (string, error) {
	b.lastSubagentStart = p
	return "sub-started", nil
}
func (b *stubBackend) SubagentList(_ context.Context, _ protocol.Bot, _ bool) (string, error) {
	return "sub-list", nil
}
func (b *stubBackend) SubagentWait(_ context.Context, _ protocol.Bot, _ SubagentWaitParams) (string, error) {
	return "sub-wait", nil
}
func (b *stubBackend) SubagentRead(_ context.Context, _ protocol.Bot, id string, _ int) (string, error) {
	return "sub-read:" + id, nil
}
func (b *stubBackend) SubagentSend(_ context.Context, _ protocol.Bot, id, _ string, _ bool) (string, error) {
	return "sub-send:" + id, nil
}
func (b *stubBackend) SubagentInterrupt(_ context.Context, _ protocol.Bot, id string) (string, error) {
	return "sub-int:" + id, nil
}
func (b *stubBackend) SubagentStop(_ context.Context, _ protocol.Bot, id string) (string, error) {
	return "sub-stop:" + id, nil
}
func (b *stubBackend) InvokeMac(_ context.Context, req protocol.SystemActionRequest) (string, error) {
	b.lastMacReq = req
	return "mac-ok:" + req.Action, nil
}

type stubMemory struct {
	records []MemoryRecord
}

func (m *stubMemory) Search(_ context.Context, _ protocol.Bot, _ string, _ *string, _ int) ([]MemoryRecord, error) {
	return m.records, nil
}
func (m *stubMemory) List(_ context.Context, _ protocol.Bot, _ *string, _ int) ([]MemoryRecord, error) {
	return m.records, nil
}
func (m *stubMemory) Save(_ context.Context, caller protocol.Bot, title, content string, tags []string, ns *string) (MemoryRecord, error) {
	scope := caller.MemoryNamespace
	if ns != nil && *ns != "" {
		scope = *ns
	}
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
		HerdrSessionName:   "bot-lulu",
		MemoryNamespace:    "bot-1",
		IsLead:             isLead,
		DisabledToolGroups: disabled,
	}
}

func TestProtocol_JSONRPCMethods(t *testing.T) {
	ctx := context.Background()
	proto := NewProtocol("lulubot", "请遵循规范", `[{"name":"echo","description":"回显","inputSchema":{"type":"object","properties":{},"required":[]}}]`,
		func(_ context.Context, name, args string) (string, error) {
			if name == "fail" {
				return "", ToolError{Message: "执行失败"}
			}
			return name + ":" + args, nil
		})

	// 1. initialize
	initResp := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`))
	var initObj map[string]any
	if err := json.Unmarshal(initResp, &initObj); err != nil {
		t.Fatalf("解析 initialize 响应失败：%v", err)
	}
	res := initObj["result"].(map[string]any)
	if res["protocolVersion"] != "2025-06-18" || res["instructions"] != "请遵循规范" {
		t.Fatalf("initialize 结果不符合预期：%#v", res)
	}

	// 2. notifications/initialized 无 id 返回 nil
	if got := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)); got != nil {
		t.Fatalf("通知消息不应返回响应，实际：%s", string(got))
	}

	// 3. ping
	pingResp := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","id":"p1","method":"ping"}`))
	if !strings.Contains(string(pingResp), `"id":"p1"`) || !strings.Contains(string(pingResp), `"result":{}`) {
		t.Fatalf("ping 响应不符合预期：%s", string(pingResp))
	}

	// 4. tools/list
	listResp := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`))
	if !strings.Contains(string(listResp), `"name":"echo"`) {
		t.Fatalf("tools/list 响应缺少工具：%s", string(listResp))
	}

	// 5. tools/call 成功与失败
	okResp := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"x":1}}}`))
	if !strings.Contains(string(okResp), `"isError":false`) || !strings.Contains(string(okResp), `echo:{\"x\":1}`) {
		t.Fatalf("tools/call 成功响应不符合预期：%s", string(okResp))
	}
	errResp := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fail","arguments":{}}}`))
	if !strings.Contains(string(errResp), `"isError":true`) || !strings.Contains(string(errResp), "执行失败") {
		t.Fatalf("tools/call 失败响应不符合预期：%s", string(errResp))
	}

	// 6. 未知方法返回 -32601
	unknownResp := proto.Respond(ctx, []byte(`{"jsonrpc":"2.0","id":5,"method":"resources/list"}`))
	if !strings.Contains(string(unknownResp), `-32601`) {
		t.Fatalf("未知方法应返回 -32601，实际：%s", string(unknownResp))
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

	// Lead 开启全量工具（含记忆与 3 个 Lead 专属 Bot 管理工具，共 41 个）
	leadTB := NewToolbox(ToolboxConfig{
		Caller:    sampleBot(true),
		Agents:    agents,
		Backend:   backend,
		Artifacts: artStore,
		Memory:    mem,
	})
	if len(leadTB.Tools()) != 41 {
		t.Fatalf("Lead 全量工具数量预期 41，实际 %d", len(leadTB.Tools()))
	}

	// 检查 subagent_start 包含可选 model 参数
	var subStart Tool
	for _, tool := range leadTB.Tools() {
		if tool.Name == "subagent_start" {
			subStart = tool
			break
		}
	}
	if _, hasModel := subStart.Properties["model"]; !hasModel {
		t.Fatalf("subagent_start schema 应包含可选 model 参数")
	}
	if slices.Contains(subStart.Required, "model") {
		t.Fatalf("subagent_start 的 model 参数应为可选")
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
		SessionKey: "bot-lulu-sched-a1b2c3d4",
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

	// 1. subagent_start 透传 model 参数
	if _, err := tb.Call(ctx, "subagent_start", `{"cwd":"/tmp/repo","task":"修 bug","agent":"codex","name":"fix-1","model":"gpt-5.4"}`); err != nil {
		t.Fatalf("subagent_start 执行失败：%v", err)
	}
	if backend.lastSubagentStart.Model == nil || *backend.lastSubagentStart.Model != "gpt-5.4" {
		t.Fatalf("subagent_start 未透传 model 参数：%#v", backend.lastSubagentStart)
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
	if err != nil || emptyList != "暂无已发布的 Artifact。" {
		t.Fatalf("空列表输出不符合预期：%q, err=%v", emptyList, err)
	}

	// 1. 通过 html + files 发布 v1
	pub1, err := tb.Call(ctx, "artifact_publish", `{"id":"demo-app","title":"演示页","description":"第一版","html":"<h1>v1</h1>","files":{"app.js":"console.log(1)"}}`)
	if err != nil {
		t.Fatalf("artifact_publish v1 失败：%v", err)
	}
	if !strings.Contains(pub1, "[演示页](artifact://demo-app)") || !strings.Contains(pub1, "version: v1") || !strings.Contains(pub1, "http://127.0.0.1:7788/a/demo-app/") {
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
	if err != nil || !strings.Contains(delOut, "已删除 Artifact：demo-app") {
		t.Fatalf("artifact_delete 失败：%q, err=%v", delOut, err)
	}
	if _, err := tb.Call(ctx, "artifact_read", `{"id":"demo-app"}`); err == nil {
		t.Fatalf("删除后 artifact_read 应报错")
	}
}
