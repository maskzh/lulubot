package main

import (
	"bytes"
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestStoreCheckVerifiesValidAndRejectsCorruptedTaskBody(t *testing.T) {
	home := filepath.Join(t.TempDir(), "home")
	st, err := store.Open(home)
	if err != nil {
		t.Fatal(err)
	}
	base := protocol.NewTimestamp(time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC))
	if err := st.SaveAgents([]protocol.ExternalAgent{{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi}}); err != nil {
		t.Fatal(err)
	}
	bot := protocol.Bot{
		ID: "bot-check", Name: "Check", AgentID: "pi", WorkspacePath: filepath.Join(home, "bots", "bot-check"),
		MemoryNamespace: "bot-check", CreatedAt: base,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault, Status: protocol.ThreadStatusOpen,
		RunDir: bot.WorkspacePath, LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: bot.AgentID,
		CreatedAt: base, UpdatedAt: base, LastActiveAt: base,
	}); err != nil {
		t.Fatal(err)
	}
	taskID := "task-check"
	if err := st.UpsertSurface(protocol.BotSurface{
		ID: "sf-check", BotID: bot.ID, ThreadID: bot.ID, TaskID: &taskID,
		Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive, CreatedAt: base, UpdatedAt: base,
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID: taskID, BotID: bot.ID, BotName: bot.Name, Prompt: "check", ThreadID: bot.ID,
		CreatedAt: base, Status: protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertSchedule(protocol.BotSchedule{
		ID: "sc-check", BotID: bot.ID, Name: "check", Kind: protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtrMain("0 9 * * *")},
		Prompt: "p", Enabled: true, CreatedAt: base,
	}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := st.AppendBoardEntry("prj-check", store.BoardEntry{
		Timestamp: base, Kind: "root", TaskID: taskID, FromBotID: bot.ID,
	}); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(home, "state", store.SQLiteDBFileName)
	var out bytes.Buffer
	if err := verifyStoreDatabase(dbPath, &out); err != nil {
		t.Fatalf("合法数据库应通过 store-check：%v", err)
	}
	if !strings.Contains(out.String(), "store-check ok") {
		t.Fatalf("缺少 store-check 输出：%s", out.String())
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	db, err := sql.Open("sqlite", "file:"+dbPath+"?mode=rw")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`UPDATE tasks SET body=? WHERE id=?`, `{"id":"task-check","createdAt":"broken-time"}`, taskID); err != nil {
		t.Fatal(err)
	}
	_ = db.Close()
	if err := verifyStoreDatabase(dbPath, &bytes.Buffer{}); err == nil {
		t.Fatal("坏 body 应被 store-check 拒绝")
	}
}

func strPtrMain(s string) *string { return &s }

func TestStoreCheckRejectsZeroByteAndUninitializedDatabase(t *testing.T) {
	emptyPath := filepath.Join(t.TempDir(), "empty.db")
	if err := os.WriteFile(emptyPath, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := verifyStoreDatabase(emptyPath, &bytes.Buffer{}); err == nil {
		t.Fatal("零字节数据库应被 store-check 拒绝")
	}
	var out, errOut bytes.Buffer
	if code := runStoreCheck([]string{"--db", emptyPath}, &out, &errOut); code != exitCodeErr {
		t.Fatalf("store-check 对零字节数据库应返回非 0，实际 code=%d out=%q err=%q", code, out.String(), errOut.String())
	}
}
