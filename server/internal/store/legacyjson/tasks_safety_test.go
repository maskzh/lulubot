package legacyjson

import (
	"os"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestTransientReadFailureAbortsTaskWrites(t *testing.T) {
	s := NewFileStore(t.TempDir())
	if err := s.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	now := protocol.NewTimestamp(time.Now().UTC())
	if err := s.UpsertTask(protocol.DispatchTask{
		ID:          "task-keep",
		BotID:       "bot-1",
		BotName:     "Bot1",
		ThreadID:    "thread-1",
		Prompt:      "important",
		Status:      protocol.TaskStatusCompleted,
		CreatedAt:   now,
		FollowUps:   []protocol.TaskFollowUp{},
		PostReplies: []protocol.TaskReply{},
		Steps:       []protocol.TaskStep{},
	}); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}

	if err := os.Chmod(s.tasksFile, 0o000); err != nil {
		t.Fatalf("chmod 0000 失败: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(s.tasksFile, 0o644) })

	if err := s.UpsertTask(protocol.DispatchTask{
		ID:        "task-new",
		BotID:     "bot-1",
		ThreadID:  "thread-1",
		Prompt:    "new",
		Status:    protocol.TaskStatusRunning,
		CreatedAt: now,
	}); err == nil {
		t.Fatalf("无读权限时 UpsertTask 应返回错误而非覆盖任务文件")
	}
	if _, _, err := s.UpdateTask("task-keep", func(tk *protocol.DispatchTask) bool {
		tk.Status = protocol.TaskStatusFailed
		return true
	}); err == nil {
		t.Fatalf("无读权限时 UpdateTask 应返回错误")
	}
	if err := s.DeleteTask("task-keep"); err == nil {
		t.Fatalf("无读权限时 DeleteTask 应返回错误")
	}

	if err := os.Chmod(s.tasksFile, 0o644); err != nil {
		t.Fatalf("chmod 0644 失败: %v", err)
	}
	restored := s.LoadTasks()
	if len(restored) != 1 || restored[0].ID != "task-keep" {
		t.Fatalf("恢复权限后原任务应完好保留: %+v", restored)
	}

	// DeleteBot 遇到 tasks.json 读失败时必须在删除 Bot 与话题前中止，不得产生半删状态
	if err := s.SaveBots([]protocol.Bot{{ID: "bot-1", Name: "Bot1", CreatedAt: now}}); err != nil {
		t.Fatalf("SaveBots 失败: %v", err)
	}
	if err := os.Chmod(s.tasksFile, 0o000); err != nil {
		t.Fatalf("chmod 0000 失败: %v", err)
	}
	if err := s.DeleteBot("bot-1"); err == nil {
		t.Fatalf("tasks.json 不可读时 DeleteBot 应返回错误")
	}
	_ = os.Chmod(s.tasksFile, 0o644)
	if bots := s.LoadBots(); len(bots) != 1 || bots[0].ID != "bot-1" {
		t.Fatalf("DeleteBot 失败后不应出现半删状态: %+v", bots)
	}
}

func TestReadLossyArrayFastPathFallbackAndOrdering(t *testing.T) {
	s := NewFileStore(t.TempDir())
	if err := s.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	newer := time.Date(2026, 12, 27, 8, 10, 0, 0, time.UTC)
	older := time.Date(2026, 12, 27, 8, 5, 0, 0, time.UTC)

	if err := s.UpsertTask(protocol.DispatchTask{
		ID: "task-newer", BotID: "bot-1", ThreadID: "th-1", Prompt: "n",
		Status: protocol.TaskStatusCompleted, CreatedAt: protocol.NewTimestamp(newer),
	}); err != nil {
		t.Fatalf("UpsertTask(newer) 失败: %v", err)
	}
	if err := s.UpsertTask(protocol.DispatchTask{
		ID: "task-older", BotID: "bot-1", ThreadID: "th-1", Prompt: "o",
		Status: protocol.TaskStatusCompleted, CreatedAt: protocol.NewTimestamp(older),
	}); err != nil {
		t.Fatalf("UpsertTask(older) 失败: %v", err)
	}
	loaded := s.LoadTasks()
	if len(loaded) != 2 || loaded[0].ID != "task-newer" || loaded[1].ID != "task-older" {
		t.Fatalf("落盘与读取倒序不一致: %+v", loaded)
	}

	// 单条损坏时快速解码回退逐条容错解码
	corrupt := `[{"id":"task-ok","botId":"bot-1","botName":"B","threadId":"th-1","prompt":"ok","status":"completed","createdAt":"2026-12-27T08:00:00Z","followUps":[],"postReplies":[],"steps":[]},{"id":12345}]`
	if err := os.WriteFile(s.tasksFile, []byte(corrupt), 0o644); err != nil {
		t.Fatalf("写入损坏 JSON 失败: %v", err)
	}
	recovered := s.LoadTasks()
	if len(recovered) != 1 || recovered[0].ID != "task-ok" {
		t.Fatalf("单条损坏回退解码失败: %+v", recovered)
	}
}
