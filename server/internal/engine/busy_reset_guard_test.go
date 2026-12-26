package engine

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestBusyDefaultThreadBlocksResetAndSwitchAgent(t *testing.T) {
	eng, st := newAuditEngine(t)

	bot := protocol.Bot{
		ID:            "bot-busy",
		Name:          "Lumi",
		AgentID:       "claude-code",
		WorkspacePath: t.TempDir(),
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault,
		Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath,
		LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: "claude-code",
		Session: protocol.ThreadSession{Integration: "claude-code", ExternalID: "session-orig", State: protocol.ThreadSessionBound},
	}); err != nil {
		t.Fatalf("UpsertThread 失败: %v", err)
	}
	displayPrompt := "处理中"
	pendingTask := protocol.DispatchTask{
		ID:            "task-running",
		BotID:         bot.ID,
		ThreadID:      bot.ID,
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

	beforeCursor := eng.eventLog.Cursor()
	eng.resetBotContext(bot)
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "任务进行中，暂无法清空上下文")
	assertDefaultThreadAgentAndSession(t, st, bot.ID, "claude-code", "session-orig")

	codex := protocol.BuiltinAgents()[1]
	beforeCursor = eng.eventLog.Cursor()
	eng.switchBotAgent(bot, codex)
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "任务进行中，暂无法切换 Agent")
	assertDefaultThreadAgentAndSession(t, st, bot.ID, "claude-code", "session-orig")
}

func TestIdleSwitchAgentUpdatesDefaultThreadAndClearsSession(t *testing.T) {
	eng, st := newAuditEngine(t)
	bot := protocol.Bot{
		ID:            "bot-idle",
		Name:          "Lumi",
		AgentID:       "claude-code",
		WorkspacePath: t.TempDir(),
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	if err := st.UpsertThread(protocol.Thread{
		ID: bot.ID, BotID: bot.ID, Title: bot.Name, Kind: protocol.ThreadKindDefault,
		Status: protocol.ThreadStatusOpen, RunDir: bot.WorkspacePath,
		LaunchMode: protocol.ThreadLaunchModeHosted, AgentID: "claude-code",
		Session: protocol.ThreadSession{Integration: "claude-code", ExternalID: "session-orig", State: protocol.ThreadSessionBound},
	}); err != nil {
		t.Fatalf("UpsertThread 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
	})
	codex := protocol.BuiltinAgents()[1]
	if err := eng.switchBotAgent(bot, codex); err != nil {
		t.Fatalf("switchBotAgent 失败: %v", err)
	}
	gotBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.AgentID != codex.ID {
		t.Fatalf("空闲后切换 Agent 应更新 Bot: %+v", gotBot)
	}
	th := loadThread(t, st, bot.ID)
	if th.AgentID != codex.ID || th.Session.State != protocol.ThreadSessionNone || th.Session.ExternalID != "" {
		t.Fatalf("空闲后切换 Agent 应更新默认话题 Agent 并清空会话: %+v", th)
	}
}

func assertDefaultThreadAgentAndSession(t *testing.T, st interface {
	LoadThreads() []protocol.Thread
}, botID, agentID, externalID string) {
	t.Helper()
	th := loadThread(t, st, botID)
	if th.AgentID != agentID || th.Session.ExternalID != externalID || th.Session.State != protocol.ThreadSessionBound {
		t.Fatalf("默认话题不应被修改: %+v", th)
	}
}

func loadThread(t *testing.T, st interface {
	LoadThreads() []protocol.Thread
}, botID string) protocol.Thread {
	t.Helper()
	for _, th := range st.LoadThreads() {
		if th.ID == botID {
			return th
		}
	}
	t.Fatalf("未找到默认话题 %s", botID)
	return protocol.Thread{}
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
