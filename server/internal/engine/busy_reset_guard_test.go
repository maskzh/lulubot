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

func TestActiveSubagentBlocksResetTopicWithToast(t *testing.T) {
	eng, st := newAuditEngine(t)

	initialSID := "session-with-subagent"
	bot := protocol.Bot{
		ID:               "bot-subagent",
		Name:             "Lumi",
		AgentID:          "claude-code",
		WorkspacePath:    t.TempDir(),
		HerdrSessionName: "bot-subagent",
		SessionID:        &initialSID,
		HasConversation:  true,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
		eng.botStatuses[bot.ID] = protocol.BotRuntimeStatus{State: protocol.BotStateIdle}
		eng.subagentsByBot[bot.ID] = []protocol.SubagentTerminalInfo{{
			Name:    "sub-running",
			AgentID: "claude-code",
			IsLive:  true,
			Status:  protocol.BotRuntimeStatus{State: protocol.BotStateWorking},
		}}
	})

	// 1. 存在活跃子代理时开启新话题：应拦截并发 toast，不轮换 sessionId、不写分割线、不清空子代理
	beforeCursor := eng.eventLog.Cursor()
	eng.resetBotContext(bot)

	if tasks := st.LoadTasks(); len(tasks) != 0 {
		t.Fatalf("存在子代理时开启新话题不应写入 contextReset 分割线: %+v", tasks)
	}
	gotBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.SessionID == nil || *gotBot.SessionID != initialSID || !gotBot.HasConversation {
		t.Fatalf("存在子代理时开启新话题不应重置会话状态: %+v", gotBot)
	}
	if len(eng.subagentsByBot[bot.ID]) != 1 {
		t.Fatalf("存在子代理时开启新话题不应清空子代理状态: %+v", eng.subagentsByBot[bot.ID])
	}
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "子代理运行中，暂无法开启新话题")

	// 2. 子代理结束后再次开启新话题：应正常生效
	eng.doSync(func() {
		delete(eng.subagentsByBot, bot.ID)
	})
	eng.resetBotContext(bot)

	afterBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || afterBot.HasConversation || afterBot.SessionID == nil || *afterBot.SessionID == initialSID {
		t.Fatalf("子代理结束后开启新话题应正常重置: %+v", afterBot)
	}
	if len(st.LoadTasks()) != 1 {
		t.Fatalf("子代理结束后开启新话题应写入 1 条分割线，got=%d", len(st.LoadTasks()))
	}
}

func TestEmptyTopicBlocksRepeatedResetWithToast(t *testing.T) {
	eng, st := newAuditEngine(t)

	initialSID := "session-empty-init"
	bot := protocol.Bot{
		ID:               "bot-empty-topic",
		Name:             "Lumi",
		AgentID:          "claude-code",
		WorkspacePath:    t.TempDir(),
		HerdrSessionName: "bot-empty-topic",
		SessionID:        &initialSID,
		HasConversation:  false,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
	})

	// 1. 新建空话题直接开启新话题：应拦截并弹 toast，不轮换 sessionId，不写分割线
	beforeCursor := eng.eventLog.Cursor()
	eng.resetBotContext(bot)

	if tasks := st.LoadTasks(); len(tasks) != 0 {
		t.Fatalf("空话题开启新话题不应写入 contextReset 分割线: %+v", tasks)
	}
	gotBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.SessionID == nil || *gotBot.SessionID != initialSID {
		t.Fatalf("空话题开启新话题不应轮换 sessionId: %+v", gotBot)
	}
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "当前已是新话题")

	// 2. 空话题下切换 Agent 仍应允许
	codex := protocol.BuiltinAgents()[1]
	eng.switchBotAgent(gotBot, codex)
	gotBot, ok = findStoredBot(st.LoadBots(), bot.ID)
	if !ok || gotBot.AgentID != codex.ID || gotBot.HasConversation {
		t.Fatalf("空话题切换 Agent 应正常生效: %+v", gotBot)
	}

	// 3. 有对话后首次开启新话题应成功，紧接着第二次重复开启应被拦截
	gotBot.HasConversation = true
	if err := st.UpsertBot(gotBot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	eng.doSync(func() {
		eng.reloadLocked(false)
	})

	beforeResetCount := len(st.LoadTasks())
	eng.resetBotContext(gotBot)

	afterFirstBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || afterFirstBot.HasConversation || afterFirstBot.SessionID == nil {
		t.Fatalf("有对话后首次开启新话题应重置 HasConversation 并轮换 sessionId: %+v", afterFirstBot)
	}
	afterFirstCount := len(st.LoadTasks())
	if afterFirstCount != beforeResetCount+1 {
		t.Fatalf("首次开启新话题应新增 1 条分割线，before=%d after=%d", beforeResetCount, afterFirstCount)
	}
	firstResetSID := *afterFirstBot.SessionID

	beforeCursor = eng.eventLog.Cursor()
	eng.resetBotContext(afterFirstBot)

	afterSecondBot, ok := findStoredBot(st.LoadBots(), bot.ID)
	if !ok || afterSecondBot.SessionID == nil || *afterSecondBot.SessionID != firstResetSID {
		t.Fatalf("连续第二次开启新话题不应再次轮换 sessionId: %+v", afterSecondBot)
	}
	if len(st.LoadTasks()) != afterFirstCount {
		t.Fatalf("连续第二次开启新话题不应新增分割线，got=%d want=%d", len(st.LoadTasks()), afterFirstCount)
	}
	assertToastEventSince(t, eng, beforeCursor, bot.ID, "当前已是新话题")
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
