package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

type coreCmdFakeRunner struct{}

func (r *coreCmdFakeRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) > 0 && spec.Args[0] == "ls" {
		return `{"terminals":[]}`, nil
	}
	return `{"status":"idle"}`, nil
}

func (r *coreCmdFakeRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func startCoreCLITestServer(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	t.Setenv(store.HomeEnvName, root)
	fakeHC := filepath.Join(root, "fake-hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("写入 fake-hc 失败: %v", err)
	}
	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	now := time.Date(2026, 12, 23, 10, 0, 0, 0, time.UTC)
	lead := protocol.Bot{
		ID: "bot-1", Name: "Lulu", AgentID: "claude-code", WorkspacePath: filepath.Join(root, "bots", "lulu"),
		HerdrSessionName: "bot-lulu", MemoryNamespace: "bot-lulu", CreatedAt: protocol.NewTimestamp(now), IsLead: true,
	}
	helper := protocol.Bot{
		ID: "bot-2", Name: "小助手", AgentID: "codex", WorkspacePath: filepath.Join(root, "bots", "helper"),
		HerdrSessionName: "bot-helper", MemoryNamespace: "bot-helper", CreatedAt: protocol.NewTimestamp(now),
	}
	for _, b := range []protocol.Bot{lead, helper} {
		if err := st.UpsertBot(b); err != nil {
			t.Fatalf("UpsertBot 失败: %v", err)
		}
	}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID: "tk-1", BotID: "bot-1", BotName: "Lulu", Prompt: "hello core cli",
		CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusCompleted,
		Reply: &protocol.TaskReply{Text: "hi back", CreatedAt: protocol.NewTimestamp(now.Add(time.Second))},
	}); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}
	if err := st.UpsertGroup(protocol.BotGroup{
		ID: "group-1", Name: "讨论组", MemberIDs: []string{"bot-1", "bot-2"}, CreatedAt: protocol.NewTimestamp(now),
	}); err != nil {
		t.Fatalf("UpsertGroup 失败: %v", err)
	}
	if err := st.UpsertSchedule(protocol.BotSchedule{
		ID: "sched-1", BotID: "bot-2", Name: "日报", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")},
		Prompt: "汇总今日进展", SessionMode: protocol.ScheduleSessionIsolated, Enabled: true, CreatedAt: protocol.NewTimestamp(now),
	}); err != nil {
		t.Fatalf("UpsertSchedule 失败: %v", err)
	}
	if err := st.UpsertSurface(protocol.BotSurface{
		ID: "sf-1", BotID: "bot-1", Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now),
	}); err != nil {
		t.Fatalf("UpsertSurface 失败: %v", err)
	}

	runner := &coreCmdFakeRunner{}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{Runner: runner, BundledHCPath: fakeHC, SessionName: "core-cli-test"})
	eng := engine.New(st, engine.Options{
		Build: "core-cli-test", HomeDirectory: root, Runtime: herdr,
		DisableEventFollower: true, DisableScheduleLoop: true,
		Secrets: secrets.New(secrets.NewMemoryStore(nil), nil), AgentInstalledLookup: func(string) bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	srv := transport.NewServer(transport.ServerConfig{SocketPath: filepath.Join(st.RunDir(), socketFileName), Build: "core-cli-test", Handler: eng})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	t.Cleanup(srv.Close)
	return root
}

func strPtr(s string) *string { return &s }

func runCoreCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var out, errBuf bytes.Buffer
	code := runWithIO(args, strings.NewReader(""), &out, &errBuf)
	return code, out.String(), errBuf.String()
}

func assertCLIOK(t *testing.T, args ...string) string {
	t.Helper()
	code, out, errOut := runCoreCLI(t, args...)
	if code != exitCodeOK {
		t.Fatalf("%v 失败 code=%d stdout=%s stderr=%s", args, code, out, errOut)
	}
	return out
}

func TestCLICoreCommands(t *testing.T) {
	startCoreCLITestServer(t)

	// Bot 管理
	if out := assertCLIOK(t, "bot", "list"); !strings.Contains(out, "bot-1") || !strings.Contains(out, "小助手") {
		t.Fatalf("bot list 输出不符: %q", out)
	}
	if out := assertCLIOK(t, "bot", "show", "小助手"); !strings.Contains(out, "codex") || !strings.Contains(out, "bot-2") {
		t.Fatalf("bot show 输出不符: %q", out)
	}
	assertCLIOK(t, "bot", "update", "小助手", "--name", "助手2", "--summary", "测试摘要", "--model", "gpt-5", "--disabled-tool-groups", "schedules,memory")
	if out := assertCLIOK(t, "bot", "show", "助手2"); !strings.Contains(out, "测试摘要") || !strings.Contains(out, "gpt-5") || !strings.Contains(out, "memory、schedules") {
		t.Fatalf("bot update 未生效: %q", out)
	}
	assertCLIOK(t, "bot", "update", "助手2", "--disabled-tool-groups", "")
	assertCLIOK(t, "bot", "switch-agent", "助手2", "claude-code")
	assertCLIOK(t, "bot", "reset-context", "助手2")
	if out := assertCLIOK(t, "bot", "create", "--agent", "codex"); !strings.Contains(out, "已创建 Bot") {
		t.Fatalf("bot create 输出不符: %q", out)
	}
	assertCLIOK(t, "bot", "permission", "Lulu", "allow")
	assertCLIOK(t, "bot", "answer", "Lulu", "可以继续")
	if code, _, _ := runCoreCLI(t, "bot", "delete", "Lulu"); code == exitCodeOK {
		t.Fatal("删除主助手应失败")
	}

	// Agent 管理
	if out := assertCLIOK(t, "agent", "list"); !strings.Contains(out, "claude-code") {
		t.Fatalf("agent list 输出不符: %q", out)
	}
	assertCLIOK(t, "agent", "update", "my-agent", "--name", "My Agent", "--command", "my-agent --flag", "--integration", "codex")
	if out := assertCLIOK(t, "agent", "list"); !strings.Contains(out, "my-agent  My Agent") {
		t.Fatalf("agent update 未生效: %q", out)
	}
	assertCLIOK(t, "agent", "remove", "my-agent")
	if code, _, _ := runCoreCLI(t, "agent", "remove", "claude-code"); code == exitCodeOK {
		t.Fatal("移除内置 Agent 应失败")
	}

	// 会话与任务
	if out := assertCLIOK(t, "chat", "history", "Lulu", "-n", "5"); !strings.Contains(out, "hello core cli") || !strings.Contains(out, "↳ hi back") {
		t.Fatalf("chat history 输出不符: %q", out)
	}
	if out := assertCLIOK(t, "chat", "search", "core"); !strings.Contains(out, "Lulu") || !strings.Contains(out, "hello core cli") {
		t.Fatalf("chat search 输出不符: %q", out)
	}
	assertCLIOK(t, "chat", "read", "Lulu")
	assertCLIOK(t, "chat", "unread", "Lulu")
	assertCLIOK(t, "chat", "pin", "Lulu")
	assertCLIOK(t, "chat", "unpin", "Lulu")
	assertCLIOK(t, "chat", "stop", "Lulu")
	assertCLIOK(t, "task", "retry", "tk-1")
	assertCLIOK(t, "task", "cancel", "tk-1")

	// 交互卡片与子代理
	if out := assertCLIOK(t, "surface", "list", "--bot", "Lulu"); !strings.Contains(out, "sf-1") {
		t.Fatalf("surface list 输出不符: %q", out)
	}
	assertCLIOK(t, "surface", "submit", "sf-1", "confirm", "--data", `{"ok":true}`)
	assertCLIOK(t, "surface", "dismiss", "sf-1")
	if out := assertCLIOK(t, "subagent", "list"); !strings.Contains(out, "没有编码子代理") {
		t.Fatalf("subagent list 输出不符: %q", out)
	}

	// 群聊
	if out := assertCLIOK(t, "group", "list"); !strings.Contains(out, "讨论组") || !strings.Contains(out, "Lulu") {
		t.Fatalf("group list 输出不符: %q", out)
	}
	if out := assertCLIOK(t, "group", "create", "新群", "Lulu", "助手2"); !strings.Contains(out, "已创建群聊") {
		t.Fatalf("group create 输出不符: %q", out)
	}
	assertCLIOK(t, "group", "rename", "新群", "改名牌")
	assertCLIOK(t, "group", "remove-member", "改名牌", "助手2")
	assertCLIOK(t, "group", "delete", "改名牌")

	// 定时任务
	if out := assertCLIOK(t, "schedule", "list", "助手2"); !strings.Contains(out, "sched-1") || !strings.Contains(out, "cron 0 9 * * *") {
		t.Fatalf("schedule list 输出不符: %q", out)
	}
	assertCLIOK(t, "schedule", "disable", "日报")
	if out := assertCLIOK(t, "schedule", "list"); !strings.Contains(out, "暂停") {
		t.Fatalf("schedule disable 未生效: %q", out)
	}
	assertCLIOK(t, "schedule", "enable", "日报")
	if out := assertCLIOK(t, "schedule", "create", "助手2", "--name", "提醒", "--prompt", "喝水", "--in", "60"); !strings.Contains(out, "已创建定时任务") {
		t.Fatalf("schedule create 输出不符: %q", out)
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	var createdID string
	for _, sc := range snap.Schedules {
		if sc.Name == "提醒" {
			createdID = sc.ID
		}
	}
	if createdID == "" {
		t.Fatalf("schedule create 未落盘: %+v", snap.Schedules)
	}
	if out := assertCLIOK(t, "schedule", "update", "提醒", "--name", "提醒2", "--max-runs", "3"); !strings.Contains(out, "提醒2") {
		t.Fatalf("schedule update 输出不符: %q", out)
	}
	assertCLIOK(t, "schedule", "delete", "提醒2")
	assertCLIOK(t, "schedule", "run", "sched-1")

	// Tailnet
	if out := assertCLIOK(t, "tailnet", "status"); !strings.Contains(out, "状态：") {
		t.Fatalf("tailnet status 输出不符: %q", out)
	}
	if out := assertCLIOK(t, "tailnet", "peers"); !strings.Contains(out, "没有其他在线设备") {
		t.Fatalf("tailnet peers 输出不符: %q", out)
	}
	assertCLIOK(t, "tailnet", "logout")

	// 生成内容、服务控制与 MCP 调用
	if out := assertCLIOK(t, "content", "list"); !strings.Contains(out, "没有生成内容") {
		t.Fatalf("content list 输出不符: %q", out)
	}
	assertCLIOK(t, "reload")
	assertCLIOK(t, "refresh")
	if out := assertCLIOK(t, "mcp", "call", "Lulu", "bot_list", "--args", "{}"); !strings.Contains(out, "助手2") {
		t.Fatalf("mcp call 输出不符: %q", out)
	}
	if code, _, _ := runCoreCLI(t, "transcribe", filepath.Join(t.TempDir(), "missing.wav")); code == exitCodeOK {
		t.Fatal("不存在的音频文件应失败")
	}
}
