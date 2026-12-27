package legacyjson

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func newP1LegacyStore(t *testing.T) *FileStore {
	t.Helper()
	s := NewFileStore(t.TempDir())
	if err := s.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	if err := s.SaveAgents(protocol.BuiltinAgents()); err != nil {
		t.Fatalf("SaveAgents 失败: %v", err)
	}
	writeLegacyFile(t, s.botsFile, `[{"id":"bot1","agentId":"codex","name":"A","workspacePath":"`+filepath.Join(s.botsDir, "bot1")+`","memoryNamespace":"m","herdrSessionName":"bot-old","hasConversation":true,"sessionId":"local-uuid"}]`)
	writeLegacyFile(t, s.tasksFile, `[{"id":"one","botId":"bot1","status":"completed","prompt":"keep"}]`)
	return s
}

func TestP1MigrationBadTaskRowAbortsWithoutOverwrite(t *testing.T) {
	s := newP1LegacyStore(t)
	raw := `[{"id":"one","botId":"bot1","prompt":"ok"},{"id":"two","botId":"bot1","prompt":123}]`
	writeLegacyFile(t, s.tasksFile, raw)
	if err := s.Migrate(); err == nil {
		t.Fatalf("坏单聊任务行迁移必须报错，实际成功")
	}
	if got := s.schemaVersion(); got >= SchemaVersionCurrent {
		t.Fatalf("迁移失败不应写入 schema=%d", got)
	}
	after, err := os.ReadFile(s.tasksFile)
	if err != nil || string(after) != raw {
		t.Fatalf("迁移失败必须保留 tasks.json 原件: err=%v content=%s", err, after)
	}
}

func TestP1MigrationNoHookCodexAndScheduleNotBound(t *testing.T) {
	s := newP1LegacyStore(t)
	writeLegacyFile(t, s.schedulesFile, `[{"id":"sched-iso","botId":"bot1","name":"独立","kind":{"type":"cron","expression":"0 9 * * *"},"prompt":"p","sessionMode":"isolated","enabled":true,"createdAt":"2026-01-01T00:00:00Z"}]`)
	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}
	threads := s.LoadThreads()
	var defaultThread, scheduleThread *protocol.Thread
	for i := range threads {
		switch threads[i].ID {
		case "bot1":
			defaultThread = &threads[i]
		case protocol.ScheduleThreadIDPrefix + "sched-iso":
			scheduleThread = &threads[i]
		}
	}
	if defaultThread == nil || scheduleThread == nil {
		t.Fatalf("缺少迁移话题: %+v", threads)
	}
	if defaultThread.Session.State == protocol.ThreadSessionBound || defaultThread.Session.ExternalID != "" {
		t.Fatalf("无 Hook 记录的 Codex 默认话题不得绑定本地 ID: %+v", defaultThread.Session)
	}
	if defaultThread.Session.Integration != string(protocol.IntegrationCodex) {
		t.Fatalf("默认话题应写入真实 integration: %+v", defaultThread.Session)
	}
	if defaultThread.Generation != 1 || defaultThread.Run == nil || defaultThread.Run.TerminalName != "bot-old" {
		t.Fatalf("旧终端运行态应保留参与启动对账: %+v", defaultThread)
	}
	oldTerm := legacyScheduleSessionName("bot-old", "sched-iso")
	if scheduleThread.Session.State == protocol.ThreadSessionBound {
		t.Fatalf("无 Hook 记录的独立定时话题不得绑定: %+v", scheduleThread.Session)
	}
	if scheduleThread.Generation != 1 || scheduleThread.Run == nil || scheduleThread.Run.TerminalName != oldTerm {
		t.Fatalf("独立定时话题应保留已知旧终端名参与对账: %+v", scheduleThread)
	}
}

func TestP1PruneMissingThreadsAbortsWrites(t *testing.T) {
	s := newP1LegacyStore(t)
	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}
	history := filepath.Join(s.botsDir, "bot1", HistoryFileName)
	writeLegacyFile(t, history, `{"id":"older"}`)
	if err := os.Rename(s.threadsFile, s.threadsFile+".hidden"); err != nil {
		t.Fatalf("移走 threads.json 失败: %v", err)
	}
	if err := s.PruneOrphanedState(); err == nil {
		t.Fatalf("v2 缺 threads.json 时 Prune 必须报错")
	}
	if got := len(s.LoadTasks()); got != 1 {
		t.Fatalf("Prune 失败不应清理任务，实际 %d 条", got)
	}
	if _, err := os.Stat(history); err != nil {
		t.Fatalf("Prune 失败不应删除历史文件: %v", err)
	}
}

func TestP1PruneDoesNotTraverseSymlinkInThreadsRoot(t *testing.T) {
	s := newP1LegacyStore(t)
	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}
	external := t.TempDir()
	externalHistory := filepath.Join(external, HistoryFileName)
	writeLegacyFile(t, externalHistory, "external")
	if err := os.Symlink(external, filepath.Join(s.threadsDir, "alias")); err != nil {
		t.Fatalf("创建软链失败: %v", err)
	}
	if err := s.PruneOrphanedState(); err != nil {
		t.Fatalf("Prune 失败: %v", err)
	}
	if _, err := os.Stat(externalHistory); err != nil {
		t.Fatalf("Prune 不得穿越软链删除外部历史: %v", err)
	}
}

func TestP1DeleteBotManagedHistoryOnly(t *testing.T) {
	s := NewFileStore(t.TempDir())
	if err := s.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	external := t.TempDir()
	externalHistory := filepath.Join(external, HistoryFileName)
	writeLegacyFile(t, externalHistory, "external")
	symlinkDir := filepath.Join(s.botsDir, "bot-link")
	if err := os.MkdirAll(s.botsDir, dirPerm); err != nil {
		t.Fatalf("创建 bots 目录失败: %v", err)
	}
	if err := os.Symlink(external, symlinkDir); err != nil {
		t.Fatalf("创建软链目录失败: %v", err)
	}
	realDir := filepath.Join(s.botsDir, "bot-real")
	realHistory := filepath.Join(realDir, HistoryFileName)
	writeLegacyFile(t, realHistory, "managed")
	now := protocol.NowTimestamp()
	for _, item := range []struct {
		id, name, dir string
	}{{"bot-link", "Link", symlinkDir}, {"bot-real", "Real", realDir}} {
		bot := protocol.Bot{
			ID: item.id, Name: item.name, AgentID: "codex", WorkspacePath: item.dir,
			MemoryNamespace: item.name, CreatedAt: now,
		}
		if err := s.UpsertBot(bot); err != nil {
			t.Fatalf("UpsertBot 失败: %v", err)
		}
		th := protocol.Thread{
			ID: item.id, BotID: item.id, Title: item.name, Kind: protocol.ThreadKindDefault,
			Status: protocol.ThreadStatusOpen, RunDir: item.dir, LaunchMode: protocol.ThreadLaunchModeHosted,
			CreatedAt: now, UpdatedAt: now, LastActiveAt: now,
		}
		if err := s.UpsertThread(th); err != nil {
			t.Fatalf("UpsertThread 失败: %v", err)
		}
	}
	if err := s.DeleteBot("bot-link"); err != nil {
		t.Fatalf("删除软链 Bot 失败: %v", err)
	}
	if _, err := os.Stat(externalHistory); err != nil {
		t.Fatalf("DeleteBot 不得穿越软链删除外部历史: %v", err)
	}
	if err := s.DeleteBot("bot-real"); err != nil {
		t.Fatalf("删除实体 Bot 失败: %v", err)
	}
	if _, err := os.Stat(realHistory); !os.IsNotExist(err) {
		t.Fatalf("DeleteBot 应清理托管实体目录内历史: err=%v", err)
	}
}

func TestP1LoadThreadsStrictRejectsMissingOrCorrupt(t *testing.T) {
	s := newP1LegacyStore(t)
	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}
	writeLegacyFile(t, s.threadsFile, "{bad-json")
	if _, err := s.LoadThreadsChecked(); err == nil {
		t.Fatalf("损坏的 threads.json 必须报错")
	}
	if err := s.UpsertThread(protocol.Thread{ID: "new", BotID: "bot1"}); err == nil {
		t.Fatalf("损坏的 threads.json 不得被覆盖写入")
	}
	after, _ := os.ReadFile(s.threadsFile)
	if string(after) != "{bad-json" {
		t.Fatalf("UpsertThread 失败不得改写原文件: %s", after)
	}
	if err := os.Remove(s.threadsFile); err != nil {
		t.Fatal(err)
	}
	if _, err := s.LoadThreadsChecked(); err == nil || !strings.Contains(err.Error(), "threads.json") {
		t.Fatalf("v2 缺失 threads.json 必须报错: %v", err)
	}
}

func TestP1PruneEmptyThreadsIndexKeepsTasksAndCursors(t *testing.T) {
	s := newP1LegacyStore(t)
	writeLegacyFile(t, s.readCursorsFile, `{"bot1":1766707200.5}`)
	if err := s.Migrate(); err != nil {
		t.Fatalf("Migrate 失败: %v", err)
	}
	writeLegacyFile(t, s.threadsFile, "[]")
	if err := s.PruneOrphanedState(); err != nil {
		t.Fatalf("空话题索引 Prune 不应报错: %v", err)
	}
	if got := len(s.LoadTasks()); got != 1 {
		t.Fatalf("已有 Bot 但话题索引为空时不得删除任务，实际 %d 条", got)
	}
	cursors, ok := s.LoadReadCursors()
	if !ok {
		t.Fatalf("已读游标不应被删除")
	}
	if _, exists := cursors["bot1"]; !exists {
		t.Fatalf("空话题索引不得删除已读游标: %+v", cursors)
	}
}
