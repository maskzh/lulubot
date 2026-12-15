package main

import (
	"bytes"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func TestCLI(t *testing.T) {
	root := t.TempDir()
	t.Setenv(store.HomeEnvName, root)

	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	now := time.Date(2026, 12, 15, 11, 30, 0, 0, time.UTC)
	bot := protocol.Bot{
		ID:               "bot-1",
		Name:             "Lulu",
		AgentID:          "codex",
		WorkspacePath:    filepath.Join(root, "bots", "lulu"),
		HerdrSessionName: "bot-lulu",
		MemoryNamespace:  "bot-lulu",
		CreatedAt:        protocol.NewTimestamp(now),
		IsLead:           true,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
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

	eng := engine.New(st, engine.Options{Build: "cli-test"})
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

	// status 子命令
	var out, errBuf bytes.Buffer
	if code := run([]string{"status"}, &out, &errBuf); code != exitCodeOK {
		t.Fatalf("status 失败 code=%d stderr=%s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "★ Lulu  [codex]  offline") {
		t.Fatalf("status 输出不符: %q", out.String())
	}

	// tasks 子命令
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"tasks", "Lulu", "-n", "1"}, &out, &errBuf); code != exitCodeOK {
		t.Fatalf("tasks 失败 code=%d stderr=%s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "hello cli") || !strings.Contains(out.String(), "↳ hi back") {
		t.Fatalf("tasks 输出不符: %q", out.String())
	}

	// 占位子命令提示
	for _, sub := range []string{"mcp", "hook", "statusline", "send"} {
		out.Reset()
		errBuf.Reset()
		if code := run([]string{sub}, &out, &errBuf); code != exitCodeErr || !strings.Contains(errBuf.String(), "M2") {
			t.Fatalf("占位子命令 %s 输出异常: code=%d stderr=%q", sub, code, errBuf.String())
		}
	}
}
