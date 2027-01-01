package engine

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestReopenThreadStatusLockedBroadcastsUpsertedAndRestoresTasks 验证共享重开逻辑持久化开放状态、广播 threads.upserted 并恢复任务热内存。
func TestReopenThreadStatusLockedBroadcastsUpsertedAndRestoresTasks(t *testing.T) {
	e, _, lead, projectID := newClosedThreadMemoryEngine(t)
	thread, err := e.createThread(lead.ID, "共享重开会话", nil, &projectID)
	if err != nil {
		t.Fatalf("创建会话失败: %v", err)
	}
	task := memTestTask("task-reopen-shared", lead, thread.ID, time.Now().UTC().Add(-time.Minute), protocol.TaskStatusCompleted, "问题", "回复")
	upsertMemTestTask(t, e, task)
	if _, err := e.closeThread(thread.ID); err != nil {
		t.Fatalf("关闭会话失败: %v", err)
	}
	if ids := hotMemoryTaskIDs(e); ids[task.ID] {
		t.Fatalf("关闭后任务应移出热内存: %v", ids)
	}
	var cursor protocol.EventCursor
	e.doSync(func() { cursor = e.eventLog.Cursor() })

	reopened, err := e.reopenThreadStatusLocked(thread.ID)
	if err != nil {
		t.Fatalf("reopenThreadStatusLocked 失败: %v", err)
	}
	if !reopened.IsOpen() {
		t.Fatalf("重开后会话应为开放: %+v", reopened)
	}
	if !hotMemoryTaskIDs(e)[task.ID] {
		t.Fatalf("重开后历史任务应恢复到热内存")
	}
	var events [][]byte
	e.doSync(func() {
		var ok bool
		events, ok = e.eventLog.EventsAfter(cursor)
		if !ok {
			t.Fatal("无法读取事件日志")
		}
	})
	foundUpserted := false
	for _, raw := range events {
		var env struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
		}
		if json.Unmarshal(raw, &env) != nil || env.Event != protocol.EventThreads {
			continue
		}
		var data protocol.ThreadsEventData
		if json.Unmarshal(env.Data, &data) != nil {
			t.Fatalf("解析 threads 事件失败: %v", err)
		}
		for _, th := range data.Upserted {
			if th.ID == thread.ID && th.IsOpen() {
				foundUpserted = true
			}
		}
	}
	if !foundUpserted {
		t.Fatalf("重开会话应广播 threads.upserted")
	}

	// 对已开放会话幂等：不重复广播
	e.doSync(func() { cursor = e.eventLog.Cursor() })
	again, err := e.reopenThreadStatusLocked(thread.ID)
	if err != nil || again.ID != thread.ID || !again.IsOpen() {
		t.Fatalf("对已开放会话应幂等: thread=%+v err=%v", again, err)
	}
	e.doSync(func() {
		extra, ok := e.eventLog.EventsAfter(cursor)
		if !ok {
			t.Fatal("无法读取事件日志")
		}
		if len(extra) != 0 {
			t.Fatalf("已开放会话重开不应产生新事件: %d", len(extra))
		}
	})
}
