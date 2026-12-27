package main

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

type cliFakeRunner struct {
	mu   sync.Mutex
	sent []string
}

func (r *cliFakeRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	switch spec.Args[0] {
	case "get":
		return `{"name":"` + spec.Args[1] + `","state":"live","status":{"state":"idle"},"turn":1}`, nil
	case "send":
		r.mu.Lock()
		r.sent = append(r.sent, strings.Join(spec.Args, " "))
		r.mu.Unlock()
		return `{"turn":1,"status":"idle"}`, nil
	case "ls":
		return `{"terminals":[]}`, nil
	default:
		return "", nil
	}
}

func (r *cliFakeRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func (r *cliFakeRunner) sentCount() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.sent)
}

func TestCLI(t *testing.T) {
	root := t.TempDir()
	t.Setenv(store.HomeEnvName, root)

	// 创建假的 hc 路径用于 mock runner
	fakeHC := filepath.Join(root, "fake-hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("写入 fake-hc 失败: %v", err)
	}
	runner := &cliFakeRunner{}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "cli-test-session",
	})

	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	now := time.Date(2026, 12, 15, 11, 30, 0, 0, time.UTC)
	bot := protocol.Bot{
		ID:              "bot-1",
		Name:            "Lulu",
		AgentID:         "claude-code",
		WorkspacePath:   filepath.Join(root, "bots", "lulu"),
		MemoryNamespace: "bot-lulu",
		CreatedAt:       protocol.NewTimestamp(now),
		IsLead:          true,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	seedDefaultThreadForBot(t, st, bot)
	if err := st.UpsertTask(protocol.DispatchTask{
		ID:        "tk-1",
		BotID:     "bot-1",
		BotName:   "Lulu",
		Prompt:    "hello cli",
		CreatedAt: protocol.NewTimestamp(now),
		Status:    protocol.TaskStatusCompleted,
		Reply:     &protocol.TaskReply{Text: "hi back", CreatedAt: protocol.NewTimestamp(now.Add(time.Second))},
	}); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}

	eng := engine.New(st, engine.Options{
		Build:                "cli-test",
		HomeDirectory:        root,
		Runtime:              herdr,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	defer eng.Stop()

	srv := transport.NewServer(transport.ServerConfig{
		SocketPath: filepath.Join(st.RunDir(), socketFileName),
		Build:      "cli-test",
		Handler:    eng,
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	defer srv.Close()

	// 1. status 子命令
	var out, errBuf bytes.Buffer
	if code := run([]string{"status"}, &out, &errBuf); code != exitCodeOK {
		t.Fatalf("status 失败 code=%d stderr=%s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "★ Lulu  [claude-code]  offline") {
		t.Fatalf("status 输出不符: %q", out.String())
	}

	// 2. tasks 子命令
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"tasks", "Lulu", "-n", "1"}, &out, &errBuf); code != exitCodeOK {
		t.Fatalf("tasks 失败 code=%d stderr=%s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "hello cli") || !strings.Contains(out.String(), "↳ hi back") {
		t.Fatalf("tasks 输出不符: %q", out.String())
	}

	// 3. send 子命令真实发送 dispatchUserMessage
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"send", "Lulu", "你好", "世界"}, &out, &errBuf); code != exitCodeOK {
		t.Fatalf("send 失败 code=%d stderr=%s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "已发送给 Lulu") {
		t.Fatalf("send 输出不符: %q", out.String())
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && runner.sentCount() == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if runner.sentCount() == 0 {
		t.Fatalf("send 未投递到 herdr runner")
	}

	// 4. hook 与 statusline 上报到本机 server（隔离宿主 Bot 终端环境变量）
	botTerminal := protocol.ThreadTerminalName(bot.ID, 1)
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault,
		Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath, Generation: 1,
		Run:       &protocol.ThreadRun{Generation: 1, TerminalName: botTerminal, State: protocol.ThreadRunRunning},
		CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now),
	}); err != nil {
		t.Fatalf("UpsertThread 失败: %v", err)
	}
	if _, err := callRPC(protocol.MethodReload, nil); err != nil {
		t.Fatalf("重载话题失败: %v", err)
	}
	t.Setenv(mcp.SessionKeyEnvName, botTerminal)
	t.Setenv(mcp.BotIDEnvName, "")
	hookPayload := `{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/tmp/demo.go"},"model":"claude-sonnet-4-6","session_id":"sess-abc"}`
	if code := runWithIO([]string{"hook", "--bot-id", "bot-1", "--home", root}, strings.NewReader(hookPayload), &out, &errBuf); code != exitCodeOK {
		t.Fatalf("hook 应返回 0, got %d", code)
	}
	statusPayload := `{"context_window":{"used_percentage":42.4},"rate_limits":{"five_hour":{"used_percentage":18.6}}}`
	if code := runWithIO([]string{"statusline", "--bot-id", "bot-1", "--home", root}, strings.NewReader(statusPayload), &out, &errBuf); code != exitCodeOK {
		t.Fatalf("statusline 应返回 0, got %d", code)
	}

	snap, err := fetchSnapshot(root)
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	if snap.BotModels["bot-1"] != "claude-sonnet-4-6" {
		t.Fatalf("hook 未更新 botModels: %+v", snap.BotModels)
	}
	if act, ok := snap.ThreadActivities["bot-1"]; !ok || act.Kind != "readingFile" {
		t.Fatalf("hook 未更新 threadActivities: %+v", snap.ThreadActivities)
	}
	if u, ok := snap.BotUsages["bot-1"]; !ok || u.ContextUsedPercent == nil || *u.ContextUsedPercent != 42 {
		t.Fatalf("statusline 未更新 botUsages: %+v", snap.BotUsages)
	}

	// 5. mcp serve stdio 桥接测试（使用官方 MCP Go SDK Client 验证 initialize + tools/list + tools/call bot_list）
	t.Setenv(mcp.BotIDEnvName, "bot-1")
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	errBuf.Reset()
	codeCh := make(chan int, 1)
	go func() {
		code := runWithIO([]string{"mcp", "serve", "--home", root}, inR, outW, &errBuf)
		_ = outW.Close()
		codeCh <- code
	}()
	mcpCtx, mcpCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer mcpCancel()
	mcpClient := sdkmcp.NewClient(&sdkmcp.Implementation{Name: "cli-test", Version: "1.0.0"}, nil)
	mcpSession, err := mcpClient.Connect(mcpCtx, &sdkmcp.IOTransport{Reader: outR, Writer: inW}, nil)
	if err != nil {
		t.Fatalf("mcp serve 握手失败: %v stderr=%s", err, errBuf.String())
	}
	if _, err := mcpSession.ListTools(mcpCtx, nil); err != nil {
		t.Fatalf("mcp serve tools/list 失败: %v", err)
	}
	callRes, err := mcpSession.CallTool(mcpCtx, &sdkmcp.CallToolParams{Name: "bot_list", Arguments: map[string]any{}})
	if err != nil || callRes.IsError || len(callRes.Content) == 0 {
		t.Fatalf("mcp serve tools/call 失败: res=%#v err=%v", callRes, err)
	}
	if txt, ok := callRes.Content[0].(*sdkmcp.TextContent); !ok || !strings.Contains(txt.Text, "Lulu") {
		t.Fatalf("mcp bot_list 应包含 Lulu: %#v", callRes.Content)
	}
	_ = mcpSession.Close()
	if code := <-codeCh; code != exitCodeOK {
		t.Fatalf("mcp serve 退出码异常 code=%d stderr=%s", code, errBuf.String())
	}

	// 6. server 不可达时 hook 与 statusline 必须静默退出 0，绝不阻断 Agent
	deadHome := t.TempDir()
	if code := runWithIO([]string{"hook", "--bot-id", "bot-1", "--home", deadHome}, strings.NewReader(hookPayload), &out, &errBuf); code != exitCodeOK {
		t.Fatalf("server 离线时 hook 必须静默退出 0, got %d", code)
	}
	if code := runWithIO([]string{"statusline", "--bot-id", "bot-1", "--home", deadHome}, strings.NewReader(statusPayload), &out, &errBuf); code != exitCodeOK {
		t.Fatalf("server 离线时 statusline 必须静默退出 0, got %d", code)
	}
}

func TestArtifactBaseURLAndStatusActivityAndHookTimeout(t *testing.T) {
	// 1. 0.0.0.0 / :: 绑定地址归一化为 127.0.0.1
	cases := map[string]string{
		"0.0.0.0:7788":   "http://127.0.0.1:7788",
		"[::]:7788":      "http://127.0.0.1:7788",
		"127.0.0.1:8899": "http://127.0.0.1:8899",
	}
	for in, want := range cases {
		if got := generatedContentBaseURLForListenAddr(in); got != want {
			t.Fatalf("generatedContentBaseURLForListenAddr(%q) = %q, want %q", in, got, want)
		}
	}

	// 2. status 活动文案格式化
	file := "main.go"
	if got := formatStatusActivity(protocol.BotActivity{Kind: "readingFile", Detail: &file}); got != "读取 main.go" {
		t.Fatalf("formatStatusActivity 不符: %q", got)
	}

	// 3. stdin 卡死时 readAllWithTimeout 必须在超时后及时返回，绝不永久阻塞
	pr, pw, err := os.Pipe()
	if err != nil {
		t.Fatalf("创建管道失败: %v", err)
	}
	defer func() { _ = pw.Close(); _ = pr.Close() }()
	start := time.Now()
	if data, ok := readAllWithTimeout(pr, 40*time.Millisecond); ok || len(data) != 0 {
		t.Fatalf("卡死 stdin 应超时返回 false: ok=%v len=%d", ok, len(data))
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("stdin 超时返回过慢: %v", elapsed)
	}
}
