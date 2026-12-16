package engine

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestBusyBotBlocksResetTopicAndSwitchAgentWithToast(t *testing.T) {
	eng, st := newAuditEngine(t)

	initialSID := "session-orig"
	bot := protocol.Bot{
		ID:               "bot-busy",
		Name:             "Lumi",
		AgentID:          "claude-code",
		WorkspacePath:    t.TempDir(),
		HerdrSessionName: "bot-busy",
		SessionID:        &initialSID,
		HasConversation:  true,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	displayPrompt := "处理中"
	pendingTask := protocol.DispatchTask{
		ID:            "task-running",
		BotID:         bot.ID,
		BotName:       bot.Name,
		Prompt:        "处理中",
		DisplayPrompt: &displayPrompt,
		Status:        protocol.TaskStatusRunning,
		CreatedAt:     protocol.NewTimestamp(time.Now().UTC()),
	}
	if err := st.UpsertTask(pendingTask); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
	})

	// 1. 有进行中任务时开启新话题：应拦截并发 toast，不取消任务、不轮换 sessionId、不写分割线
	beforeCursor := eng.eventLog.Cursor()
	eng.resetBotContext(bot)

	tasks := st.LoadTasks()
	if len(tasks) != 1 || tasks[0].ID != pendingTask.ID || tasks[0].Status != protocol.TaskStatusRunning {
		t.Fatalf("忙时开启新话题不应取消任务或插入分割线: %+v", tasks)
	}
	gotBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.SessionID == nil || *gotBot.SessionID != initialSID || !gotBot.HasConversation {
		t.Fatalf("忙时开启新话题不应重置会话状态: %+v", gotBot)
	}
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "任务进行中，暂无法开启新话题")

	// 2. 任务结束但运行态仍为 working 时切换 Agent：应拦截并发 toast，不切换 agentId
	pendingTask.Status = protocol.TaskStatusCompleted
	if err := st.UpsertTask(pendingTask); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
		eng.botStatuses[bot.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateWorking}
	})

	codex := protocol.BuiltinAgents()[1]
	beforeCursor = eng.eventLog.Cursor()
	eng.switchBotAgent(bot, codex)

	gotBot, ok = findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.AgentID != "claude-code" || gotBot.SessionID == nil || *gotBot.SessionID != initialSID {
		t.Fatalf("working 态切换 Agent 不应生效: %+v", gotBot)
	}
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "任务进行中，暂无法切换 Agent")

	// 3. 恢复空闲后切换 Agent：应正常生效并写入新话题分割线
	eng.doSync(func() {
		eng.botStatuses[bot.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateIdle}
	})
	eng.switchBotAgent(bot, codex)

	gotBot, ok = findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.AgentID != codex.ID || gotBot.HasConversation {
		t.Fatalf("空闲后切换 Agent 应正常生效: %+v", gotBot)
	}
	if gotBot.SessionID == nil || *gotBot.SessionID == initialSID {
		t.Fatalf("空闲后切换 Agent 应轮换 sessionId: %+v", gotBot.SessionID)
	}
}

func findStoredBot(bots []protocol.Bot, id string) (protocol.Bot, bool) {
	for _, b := range bots {
		if b.ID == id {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func assertToastEventSince(t *testing.T, eng *Engine, after protocol.EventCursor, wantConversationID string, wantSubstr string) {
	t.Helper()
	events, ok := eng.eventLog.EventsAfter(after)
	if !ok {
		t.Fatalf("无法读取事件日志（after=%+v）", after)
	}
	for _, raw := range events {
		var env struct {
			Event string          `json:"event"`
			Data  json.RawMessage `json:"data"`
		}
		if json.Unmarshal(raw, &env) != nil || env.Event != protocol.EventToast {
			continue
		}
		var data protocol.ToastEventData
		if json.Unmarshal(env.Data, &data) != nil {
			continue
		}
		cid := ""
		if data.ConversationID != nil {
			cid = *data.ConversationID
		}
		if cid == wantConversationID && strings.Contains(data.Message, wantSubstr) {
			return
		}
	}
	t.Fatalf("未收到预期的 toast 事件（conversation=%q, substr=%q），events=%d", wantConversationID, wantSubstr, len(events))
}
