package main

import (
	"bytes"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func seedStageACLIStore(t *testing.T, root string) protocol.Bot {
	t.Helper()
	st, err := store.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	now := time.Date(2026, 12, 22, 10, 0, 0, 0, time.UTC)
	bot := protocol.Bot{
		ID: "bot-cli", Name: "CLI Bot", AgentID: "claude-code",
		WorkspacePath: filepath.Join(root, "bots", "bot-cli"), MemoryNamespace: "bot-cli",
		CreatedAt: protocol.NewTimestamp(now), EnabledMCPs: []string{}, EnabledSkills: []string{}, IMChannels: []protocol.IMChannelConfig{},
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now), LastActiveAt: protocol.NewTimestamp(now),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID: "task-cli", BotID: bot.ID, BotName: bot.Name, Prompt: "导出测试",
		ThreadID: bot.ID, CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatal(err)
	}
	return bot
}

func TestStageAOpenCLIStoreNeverRebuildsBoardJSONL(t *testing.T) {
	root := t.TempDir()
	st, err := store.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.AppendBoardEntry("prj-cli", store.BoardEntry{
		Kind: store.BoardEntryKindNote, TaskID: "task-cli", FromName: "CLI Bot", Text: "hello",
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.PublishBoard("prj-cli"); err != nil {
		t.Fatal(err)
	}
	boardPath := st.BoardFilePath("prj-cli")
	if _, err := os.Stat(boardPath); err != nil {
		t.Fatalf("server 模式应生成 board.jsonl: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(boardPath); err != nil {
		t.Fatal(err)
	}
	cli, err := openCLIStore(root)
	if err != nil {
		t.Fatalf("openCLIStore 失败: %v", err)
	}
	if err := cli.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(boardPath); !os.IsNotExist(err) {
		t.Fatalf("CLI 模式打开不得重建 board.jsonl: %v", err)
	}
}

func TestStageASocketPathForHomePureAndNoSideEffects(t *testing.T) {
	root := t.TempDir()
	got := socketPathForHome(root)
	want := filepath.Join(root, "run", socketFileName)
	if got != want {
		t.Fatalf("socketPathForHome 不符: got=%s want=%s", got, want)
	}
	if _, err := os.Stat(filepath.Join(root, "run")); !os.IsNotExist(err) {
		t.Fatalf("socketPathForHome 不得创建 run 目录: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "state")); !os.IsNotExist(err) {
		t.Fatalf("socketPathForHome 不得创建 state 目录: %v", err)
	}
}

func TestStageAInstanceLockPrecedesStoreOpen(t *testing.T) {
	root := t.TempDir()
	t.Setenv(store.HomeEnvName, root)
	lock, err := transport.AcquireInstanceLock(socketPathForHome(root))
	if err != nil {
		t.Fatalf("首次拿锁失败: %v", err)
	}
	defer lock.Close()
	if second, err := transport.AcquireInstanceLock(socketPathForHome(root)); err == nil {
		_ = second.Close()
		t.Fatal("重复拿实例锁应失败")
	}
	if _, err := os.Stat(filepath.Join(root, "state", store.SQLiteDBFileName)); !os.IsNotExist(err) {
		t.Fatalf("拿锁本身不得创建数据库: %v", err)
	}
	var stdout, stderr bytes.Buffer
	code := runServer([]string{"--secrets-store", "memory", "--mcp-port", "-1"}, &stdout, &stderr)
	if code != exitCodeErr {
		t.Fatalf("实例锁被占用时 runServer 应失败，code=%d", code)
	}
	if !strings.Contains(stderr.String(), transport.ErrAlreadyRunning.Error()) {
		t.Fatalf("错误信息应提示实例已在运行: %s", stderr.String())
	}
	if _, err := os.Stat(filepath.Join(root, "state", store.SQLiteDBFileName)); !os.IsNotExist(err) {
		t.Fatalf("启动锁冲突时不得在 store.Open 前创建/迁移数据库: %v", err)
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	sort.Strings(names)
	if len(names) != 1 || names[0] != "run" {
		t.Fatalf("锁冲突失败不应产生其他目录: %v", names)
	}
}
