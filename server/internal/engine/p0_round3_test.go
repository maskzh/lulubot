package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/group"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestMCPDeleteFail(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	if err := h.store.RecordAgentSession(bot.HerdrSessionName, "conv-mcp-delete"); err != nil {
		t.Fatalf("写入映射失败: %v", err)
	}
	h.runner.mu.Lock()
	h.runner.liveTerms[bot.HerdrSessionName] = true
	h.runner.killFailRemaining = 1
	h.runner.mu.Unlock()
	args, _ := json.Marshal(map[string]any{"bot": bot.Name, "purge_data": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_delete", "arguments": string(args)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "删除 Bot 失败") {
		t.Fatalf("MCP 删除停机失败应返回 ToolError: %+v", r)
	}
	if _, ok := findBotInStore(h, bot.ID); !ok {
		t.Fatalf("MCP 删除失败不应移除 Bot")
	}
	if _, exists := h.store.LoadAgentSessions()[bot.HerdrSessionName]; !exists {
		t.Fatalf("MCP 删除失败应保留会话映射")
	}
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_delete", "arguments": string(args)}); r.Kind != protocol.ReplyKindText || r.Text == nil || !strings.Contains(*r.Text, "已彻底删除") {
		t.Fatalf("重试 MCP 删除应成功: %+v", r)
	}
	if _, ok := findBotInStore(h, bot.ID); ok {
		t.Fatalf("MCP 删除成功后应移除 Bot")
	}
}

func TestResetUnavailable(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	bot.HasConversation = true
	origSID := "session-orig"
	bot.SessionID = &origSID
	if err := h.store.UpsertBot(bot); err != nil {
		t.Fatalf("更新 Bot 失败: %v", err)
	}
	_ = c.call(protocol.MethodReload, nil)
	if err := h.store.RecordAgentSession(bot.HerdrSessionName, "conv-unavailable"); err != nil {
		t.Fatalf("写入映射失败: %v", err)
	}
	hc := filepath.Join(h.root, "hc")
	if err := os.Rename(hc, hc+".bak"); err != nil {
		t.Fatalf("移除 hc 失败: %v", err)
	}
	t.Cleanup(func() { _ = os.Rename(hc+".bak", hc) })
	r := c.call(protocol.MethodResetBotContext, map[string]any{"bot": bot})
	if r.Error == nil || !strings.Contains(r.Error.Message, "运行时不可用") {
		t.Fatalf("运行时不可用时重置应返回可重试错误: %+v", r)
	}
	stored, _ := findBotInStore(h, bot.ID)
	if !stored.HasConversation || stored.SessionID == nil || *stored.SessionID != origSID {
		t.Fatalf("运行时不可用不得提交重置: %+v", stored)
	}
	if _, exists := h.store.LoadAgentSessions()[bot.HerdrSessionName]; !exists {
		t.Fatalf("运行时不可用不得清除会话映射")
	}
}

func TestRotateUnavailable(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	createArgs, _ := json.Marshal(map[string]any{"name": "轮换不可用", "prompt": "检查服务", "cron": "0 9 * * *", "session_mode": "isolated"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "schedule_create", "arguments": string(createArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("schedule_create 失败: %+v", r)
	}
	sc := h.store.LoadSchedules()[0]
	rotateRuns := 2
	sc.SessionRotateRuns = &rotateRuns
	sc.SessionRuns = 2
	if err := h.store.UpsertSchedule(sc); err != nil {
		t.Fatalf("写入轮换阈值失败: %v", err)
	}
	oldTerm := schedule.SessionName(bot.HerdrSessionName, sc.ID)
	if err := h.store.RecordAgentSession(oldTerm, "old-conv"); err != nil {
		t.Fatalf("写入旧会话映射失败: %v", err)
	}
	hc := filepath.Join(h.root, "hc")
	if err := os.Rename(hc, hc+".bak"); err != nil {
		t.Fatalf("移除 hc 失败: %v", err)
	}
	t.Cleanup(func() { _ = os.Rename(hc+".bak", hc) })
	if r := c.call(protocol.MethodRunScheduleNow, map[string]any{"schedule": sc}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("runScheduleNow 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "轮换不可用状态回写", func() bool {
		items := h.store.LoadSchedules()
		return len(items) > 0 && items[0].LastStatus != nil && items[0].LastStatus.Type == protocol.ScheduleRunFailed
	})
	cur := h.store.LoadSchedules()[0]
	if cur.SessionEpoch != 0 || cur.SessionRuns != rotateRuns {
		t.Fatalf("运行时不可用应回退轮换并保留待轮换轮次: epoch=%d runs=%d", cur.SessionEpoch, cur.SessionRuns)
	}
	if _, exists := h.store.LoadAgentSessions()[oldTerm]; !exists {
		t.Fatalf("运行时不可用不得清除旧会话映射")
	}
	if msgs := h.runner.messagesFor(oldTerm); len(msgs) != 0 {
		t.Fatalf("运行时不可用不得继续投递: %v", msgs)
	}
}

func TestGroupStopUnavailable(t *testing.T) {
	h := newReclaimHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	member := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	member2 := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	member3 := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	grpReply := c.call(protocol.MethodCreateGroup, map[string]any{"name": "测试群", "memberIds": []string{member.ID, member2.ID, member3.ID}})
	if grpReply.Group == nil {
		t.Fatalf("创建群失败: %+v", grpReply)
	}
	grp := *grpReply.Group
	groupTerm := group.SessionName(member.HerdrSessionName, grp.ID)
	if err := h.store.RecordAgentSession(groupTerm, "group-conv"); err != nil {
		t.Fatalf("写入群会话映射失败: %v", err)
	}
	h.runner.mu.Lock()
	h.runner.liveTerms[groupTerm] = true
	h.runner.mu.Unlock()
	hc := filepath.Join(h.root, "hc")
	if err := os.Rename(hc, hc+".bak"); err != nil {
		t.Fatalf("移除 hc 失败: %v", err)
	}
	rmReply := c.call(protocol.MethodRemoveMember, map[string]any{"bot": member, "group": grp})
	if rmReply.Kind != protocol.ReplyKindOK {
		t.Fatalf("removeMember 失败: %+v", rmReply)
	}
	if _, exists := h.store.LoadAgentSessions()[groupTerm]; !exists {
		t.Fatalf("运行时不可用不得清除群会话映射")
	}
	if err := os.Rename(hc+".bak", hc); err != nil {
		t.Fatalf("恢复 hc 失败: %v", err)
	}
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 3*time.Second, "运行时恢复后重试清理群会话", func() bool {
		_, exists := h.store.LoadAgentSessions()[groupTerm]
		h.runner.mu.Lock()
		live := h.runner.liveTerms[groupTerm]
		h.runner.mu.Unlock()
		return !exists && !live
	})
	_ = lead
}

func TestReclaimWorkingToIdle(t *testing.T) {
	h := newReclaimHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	if err := h.store.RecordAgentSession(bot.HerdrSessionName, "conv-working"); err != nil {
		t.Fatalf("写入映射失败: %v", err)
	}
	h.runner.mu.Lock()
	h.runner.liveTerms[bot.HerdrSessionName] = true
	h.runner.liveStatus[bot.HerdrSessionName] = "working"
	h.runner.statusSinceMS[bot.HerdrSessionName] = time.Now().UnixMilli()
	h.runner.killFailRemaining = 1
	h.runner.mu.Unlock()
	r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true})
	if r.Error == nil {
		t.Fatalf("首轮停机失败应返回错误")
	}
	// 失败后状态由 working 转 idle（status_ms 变化），固定属性指纹不应误放弃清理
	h.runner.mu.Lock()
	h.runner.liveStatus[bot.HerdrSessionName] = "idle"
	h.runner.statusSinceMS[bot.HerdrSessionName] = time.Now().UnixMilli()
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 3*time.Second, "working 转 idle 后重试停止", func() bool {
		h.runner.mu.Lock()
		defer h.runner.mu.Unlock()
		return !h.runner.liveTerms[bot.HerdrSessionName] && h.runner.killAttempts >= 2
	})
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("重试删除应成功: %+v", r)
	}
}

func TestSubagentStopPersistFail(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "停止写盘失败", "长任务", "persist")
	finishLeadTasks(t, h, c, lead.ID, "已启动")
	boardDir := filepath.Join(h.root, "bots", store.BotsSharedDirName, rootID)
	if err := os.Chmod(boardDir, 0o555); err != nil {
		t.Fatalf("设置只读目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(boardDir, 0o755) })
	stopArgs, _ := json.Marshal(map[string]any{"id": subID})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)})
	if r.Error == nil {
		t.Fatalf("持久化停止意图失败应返回错误: %+v", r)
	}
	runner.mu.Lock()
	live := runner.liveTerms[subID]
	runner.mu.Unlock()
	if !live {
		t.Fatalf("停止意图写盘失败不得执行 kill")
	}
	if err := os.Chmod(boardDir, 0o755); err != nil {
		t.Fatalf("恢复目录权限失败: %v", err)
	}
	r = c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_stop", "arguments": string(stopArgs)})
	if r.Kind != protocol.ReplyKindText || r.Text == nil || !strings.Contains(*r.Text, "已停止并清理") {
		t.Fatalf("恢复后重试停止应成功: %+v", r)
	}
}

func TestSubagentNotAttemptedNoKill(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	runner.mu.Lock()
	runner.occupiedAllSubagents = true
	runner.mu.Unlock()
	args, _ := json.Marshal(map[string]any{"cwd": t.TempDir(), "task": "同名占用", "name": "occupied", "async": true})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "subagent_start", "arguments": string(args)})
	if r.Error == nil || !strings.Contains(r.Error.Message, "占用") {
		t.Fatalf("同名活跃终端占用应返回错误: %+v", r)
	}
	runner.mu.Lock()
	kills := runner.killAttempts
	runner.mu.Unlock()
	if kills != 0 {
		t.Fatalf("尚未尝试 run 时不得按名 kill 其他任务，kill=%d", kills)
	}
	watched, err := h.store.ListWatchedSubagents()
	if err != nil || len(watched) != 0 {
		t.Fatalf("未尝试 run 应回滚启动登记: watched=%v err=%v", watched, err)
	}
}

func TestSubagentFinishedFinal(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "已退出最终结果", "运行任务", "final")
	finishLeadTasks(t, h, c, lead.ID, "已启动")
	ageWatchStarting(t, h, rootID, subID, "launch-final")
	zero := 0
	runner.mu.Lock()
	runner.subagents[subID].Live = false
	runner.subagents[subID].State = protocol.BotStateOffline
	runner.subagents[subID].Turn = 2
	runner.subagents[subID].ExitCode = &zero
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "已退出 Starting 补报最终结果并唤醒", func() bool {
		st, _ := h.store.LoadBoardState(rootID)
		_, exists := st.Subagents[subID]
		return !exists && boardHasExitEntry(t, h, rootID) && len(runner.messagesFor(lead.HerdrSessionName)) == 2
	})
}

func TestSubagentReportWriteRetry(t *testing.T) {
	h, runner := newSubagentHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead, rootID, subID := startAsyncSub(t, h, c, runner, "写盘失败重试", "运行任务", "write-retry")
	finishLeadTasks(t, h, c, lead.ID, "已启动")
	path := h.store.BoardFilePath(rootID)
	if err := os.Rename(path, path+".orig"); err != nil {
		t.Fatalf("移走 board.jsonl 失败: %v", err)
	}
	if err := os.Mkdir(path, 0o755); err != nil {
		t.Fatalf("创建阻塞目录失败: %v", err)
	}
	runner.mu.Lock()
	runner.subagents[subID].Turn = 3
	runner.subagents[subID].State = protocol.BotStateIdle
	runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	st, _ := h.store.LoadBoardState(rootID)
	if w := st.Subagents[subID]; w.LastReportedTurn == 3 {
		t.Fatalf("日志追加失败不得推进 LastReportedTurn: %+v", w)
	}
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatalf("移走阻塞目录失败: %v", err)
	}
	if err := os.Rename(path+".orig", path); err != nil {
		t.Fatalf("恢复 board.jsonl 失败: %v", err)
	}
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "恢复后补报一次", func() bool {
		entries, _ := h.store.LoadBoardEntries(rootID)
		count := 0
		for _, e := range entries {
			if strings.HasPrefix(e.DedupKey, "subagent-turn:"+subID+":") {
				count++
			}
		}
		return count == 1 && len(runner.messagesFor(lead.HerdrSessionName)) == 2
	})
	time.Sleep(60 * time.Millisecond)
	entries, _ := h.store.LoadBoardEntries(rootID)
	count := 0
	for _, e := range entries {
		if strings.HasPrefix(e.DedupKey, "subagent-turn:"+subID+":") {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("恢复后不应重复写汇报，实际 %d", count)
	}
	if msgs := runner.messagesFor(lead.HerdrSessionName); len(msgs) != 2 {
		t.Fatalf("恢复后应只唤醒一次父 Bot，实际消息数 %d", len(msgs))
	}
}

func TestNoHookUnavailableGuard(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"bot": bot, "prompt": "check", "displayPrompt": "check"})
	waitUntil(t, 2*time.Second, "消息送达且已有对话", func() bool {
		b, ok := findBotInStore(h, bot.ID)
		return ok && b.HasConversation && len(h.runner.messagesFor(bot.HerdrSessionName)) > 0
	})
	var taskID string
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == bot.ID {
			taskID = tk.ID
		}
	}
	replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": "完成"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "任务结单", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == bot.ID && protocol.IsPendingTaskStatus(tk.Status) {
				return false
			}
		}
		return true
	})
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	if _, exists := h.store.LoadAgentSessions()[bot.HerdrSessionName]; exists {
		t.Fatalf("不应存在 Hook 会话映射")
	}
	hc := filepath.Join(h.root, "hc")
	if err := os.Rename(hc, hc+".bak"); err != nil {
		t.Fatalf("移除 hc 失败: %v", err)
	}
	t.Cleanup(func() { _ = os.Rename(hc+".bak", hc) })
	if r := c.call(protocol.MethodResetBotContext, map[string]any{"bot": bot}); r.Error == nil || !strings.Contains(r.Error.Message, "运行时不可用") {
		t.Fatalf("无映射但可能有活终端时重置应被拦截: %+v", r)
	}
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true}); r.Error == nil || !strings.Contains(r.Error.Message, "运行时不可用") {
		t.Fatalf("无映射但可能有活终端时删除应被拦截: %+v", r)
	}
	if _, ok := findBotInStore(h, bot.ID); !ok {
		t.Fatalf("拦截后应保留 Bot 记录")
	}
	h.runner.mu.Lock()
	live := h.runner.liveTerms[bot.HerdrSessionName]
	h.runner.mu.Unlock()
	if !live {
		t.Fatalf("拦截后不应停止/删除活终端")
	}
}
