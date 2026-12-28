package engine_test

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestGraceToolEndBackfill(t *testing.T) {
	t.Setenv("TMPDIR", "/tmp")
	h, c, runner, _ := newPostReplyGraceTestEnv(t, 10*time.Second)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId": lead.ID, "prompt": "测试静默窗口回填", "displayPrompt": "测试静默窗口回填",
	})
	waitUntil(t, 2*time.Second, "Lead 任务送达", func() bool { return len(botMessages(h, runner, lead.ID)) == 1 })
	var tk protocol.DispatchTask
	for _, item := range h.store.LoadTasks() {
		if item.BotID == lead.ID && item.Status == protocol.TaskStatusRunning {
			tk = item
			break
		}
	}
	if tk.ID == "" {
		t.Fatal("未找到进行中任务")
	}

	preTool := []byte(`{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"sleep 5","description":"Wait"},"tool_use_id":"call_grace_1"}`)
	if r := c.call(protocol.MethodHook, map[string]any{"botId": lead.ID, "payload": preTool}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("PreToolUse hook 失败: %+v", r)
	}
	rArgs, _ := json.Marshal(map[string]any{"task_id": tk.ID, "text": "先回复"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(rArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	snap := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if got := snap.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
		t.Fatalf("reply 后应进入静默窗口隐藏为 idle，实际: %s", got)
	}

	// 静默窗口内任务已 completed 落盘：迟到 ToolEnd 不回填、不刷新实时态（避免仅改内存导致重启丢 endedAt）
	postTool := []byte(`{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"sleep 5","description":"Wait"},"tool_use_id":"call_grace_1"}`)
	if r := c.call(protocol.MethodHook, map[string]any{"botId": lead.ID, "payload": postTool}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("PostToolUse hook 失败: %+v", r)
	}
	snap = c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	var updated *protocol.DispatchTask
	for i := range snap.Tasks {
		if snap.Tasks[i].ID == tk.ID {
			updated = &snap.Tasks[i]
			break
		}
	}
	if updated == nil || len(updated.Steps) != 1 {
		t.Fatalf("任务步骤数不符: %+v", updated)
	}
	if updated.Steps[0].ID != "call_grace_1" || updated.Steps[0].EndedAt != nil {
		t.Fatalf("已结单落盘任务不得仅改内存回填 endedAt: %+v", updated.Steps[0])
	}
	if got := snap.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
		t.Fatalf("迟到的 ToolEnd 不得刷新实时态，实际: %s", got)
	}

	// 找不到对应 callID 时丢弃，不伪造步骤也不刷新实时态
	unknownPost := []byte(`{"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"/tmp/none.go"},"tool_use_id":"call_unknown"}`)
	if r := c.call(protocol.MethodHook, map[string]any{"botId": lead.ID, "payload": unknownPost}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("未知 PostToolUse hook 失败: %+v", r)
	}
	snap = c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	for i := range snap.Tasks {
		if snap.Tasks[i].ID == tk.ID && len(snap.Tasks[i].Steps) != 1 {
			t.Fatalf("未知 callID 不得伪造步骤: %+v", snap.Tasks[i].Steps)
		}
	}
	if act, ok := snap.ThreadActivities[lead.ID]; ok {
		t.Fatalf("未知 callID 不得刷新实时态: %+v", act)
	}
	if got := snap.ThreadStatuses[lead.ID].State; got != protocol.BotStateIdle {
		t.Fatalf("静默窗口不应被未知 ToolEnd 打断，实际: %s", got)
	}
}
