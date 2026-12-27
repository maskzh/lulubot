package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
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
	st, err := store.Open(root, store.OpenOptions{Mode: store.OpenModeCLI})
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

func hashDirFiles(t *testing.T, root string) map[string][32]byte {
	t.Helper()
	out := make(map[string][32]byte)
	err := filepath.Walk(root, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		if info.IsDir() {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		out[filepath.ToSlash(rel)] = sha256.Sum256(data)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestStageAStoreExportReadOnlyLegacyLayout(t *testing.T) {
	root := t.TempDir()
	bot := seedStageACLIStore(t, root)
	stateDir := filepath.Join(root, "state")
	before := hashDirFiles(t, stateDir)

	outDir := filepath.Join(t.TempDir(), "export")
	var stdout, stderr bytes.Buffer
	code := runStore([]string{"export", "--to", outDir, "--home", root}, &stdout, &stderr)
	if code != exitCodeOK {
		t.Fatalf("store export 失败 code=%d stderr=%s", code, stderr.String())
	}
	if !strings.Contains(stdout.String(), outDir) {
		t.Fatalf("导出提示缺少目标目录: %s", stdout.String())
	}
	// 只读导出不得改动 state 目录下任何数据库文件
	after := hashDirFiles(t, stateDir)
	if len(before) != len(after) {
		t.Fatalf("只读导出改变了 state 文件集合: before=%v after=%v", before, after)
	}
	for name, sum := range before {
		if after[name] != sum {
			t.Fatalf("只读导出改写了 %s", name)
		}
	}
	for _, rel := range []string{"state/bots.json", "state/threads.json", "state/tasks.json", "state/surfaces.json", "state/schedules.json", "state/schema.json"} {
		if _, err := os.Stat(filepath.Join(outDir, filepath.FromSlash(rel))); err != nil {
			t.Fatalf("导出缺少旧布局文件 %s: %v", rel, err)
		}
	}
	var bots []protocol.Bot
	raw, err := os.ReadFile(filepath.Join(outDir, "state", "bots.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &bots); err != nil || len(bots) != 1 || bots[0].ID != bot.ID {
		t.Fatalf("导出 bots.json 不符: %+v err=%v", bots, err)
	}
	var tasks []protocol.DispatchTask
	raw, err = os.ReadFile(filepath.Join(outDir, "state", "tasks.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &tasks); err != nil || len(tasks) != 1 || tasks[0].ID != "task-cli" {
		t.Fatalf("导出 tasks.json 不符: %+v err=%v", tasks, err)
	}
}

func TestStageAStoreExportMissingDBDoesNotCreateState(t *testing.T) {
	root := t.TempDir()
	outDir := filepath.Join(t.TempDir(), "export")
	var stdout, stderr bytes.Buffer
	if code := runStore([]string{"export", "--to", outDir, "--home", root}, &stdout, &stderr); code != exitCodeErr {
		t.Fatalf("缺少数据库时 store export 应失败，code=%d", code)
	}
	if _, err := os.Stat(filepath.Join(root, "state", store.SQLiteDBFileName)); !os.IsNotExist(err) {
		t.Fatalf("只读导出失败不得创建数据库: %v", err)
	}
	if _, err := os.Stat(outDir); !os.IsNotExist(err) {
		t.Fatalf("失败时不应创建导出目录: %v", err)
	}
	if code := runStore([]string{"export", "--home", root}, &stdout, &stderr); code != exitCodeErr {
		t.Fatalf("缺少 --to 应失败，code=%d", code)
	}
}

func TestStageAOpenCLIStoreNeverRebuildsBoardJSONL(t *testing.T) {
	root := t.TempDir()
	st, err := store.Open(root, store.OpenOptions{Mode: store.OpenModeServer})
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
