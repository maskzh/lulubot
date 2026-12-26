package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
)

func TestDeleteBotStopFailKeepsData(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	if err := os.MkdirAll(bot.WorkspacePath, 0o755); err != nil {
		t.Fatalf("创建工作目录失败: %v", err)
	}
	keepFile := filepath.Join(bot.WorkspacePath, "keep.txt")
	if err := os.WriteFile(keepFile, []byte("keep"), 0o644); err != nil {
		t.Fatalf("写入工作目录文件失败: %v", err)
	}
	if err := h.store.RecordAgentSession(bot.HerdrSessionName, "conv-keep"); err != nil {
		t.Fatalf("写入会话映射失败: %v", err)
	}
	h.runner.mu.Lock()
	h.runner.liveTerms[bot.HerdrSessionName] = true
	h.runner.killFailRemaining = 1
	h.runner.mu.Unlock()

	r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true})
	if r.Error == nil {
		t.Fatalf("停机失败时删除 Bot 应返回错误")
	}
	if _, ok := findBotInStore(h, bot.ID); !ok {
		t.Fatalf("停机失败时不得删除 Bot 记录")
	}
	if _, err := os.Stat(keepFile); err != nil {
		t.Fatalf("停机失败时不得清理工作目录: %v", err)
	}
	if _, exists := h.store.LoadAgentSessions()[bot.HerdrSessionName]; !exists {
		t.Fatalf("停机失败时应保留会话归属映射")
	}
	time.Sleep(80 * time.Millisecond)
	if _, ok := findBotInStore(h, bot.ID); !ok {
		t.Fatalf("停机失败后不应异步继续删除 Bot")
	}

	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("重试删除 Bot 应成功: %+v", r)
	}
	if _, ok := findBotInStore(h, bot.ID); ok {
		t.Fatalf("成功删除后 Bot 记录应移除")
	}
	waitUntil(t, 2*time.Second, "确认停止后清理工作目录", func() bool {
		_, err := os.Stat(bot.WorkspacePath)
		return os.IsNotExist(err)
	})
}

func findBotInStore(h *testHarness, botID string) (protocol.Bot, bool) {
	for _, b := range h.store.LoadBots() {
		if b.ID == botID {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func TestResetBotStopFailKeepsState(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	bot.HasConversation = true
	if err := h.store.UpsertBot(bot); err != nil {
		t.Fatalf("更新 Bot 失败: %v", err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("reload 失败: %+v", r)
	}
	if err := h.store.RecordAgentSession(bot.HerdrSessionName, "conv-old"); err != nil {
		t.Fatalf("写入会话映射失败: %v", err)
	}
	origSID := ""
	if bot.SessionID != nil {
		origSID = *bot.SessionID
	}
	h.runner.mu.Lock()
	h.runner.liveTerms[bot.HerdrSessionName] = true
	h.runner.killFailRemaining = 1
	h.runner.mu.Unlock()

	r := c.call(protocol.MethodResetBotContext, map[string]any{"bot": bot})
	if r.Error == nil {
		t.Fatalf("旧终端停止失败时重置应返回错误")
	}
	stored, ok := findBotInStore(h, bot.ID)
	if !ok || !stored.HasConversation || (stored.SessionID != nil && *stored.SessionID != origSID) {
		t.Fatalf("停机失败不得提交重置状态: %+v", stored)
	}
	if _, exists := h.store.LoadAgentSessions()[bot.HerdrSessionName]; !exists {
		t.Fatalf("停机失败不得清除会话映射")
	}

	if r := c.call(protocol.MethodResetBotContext, map[string]any{"bot": bot}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("重试重置应成功: %+v", r)
	}
	stored, _ = findBotInStore(h, bot.ID)
	if stored.HasConversation || stored.SessionID == nil || *stored.SessionID == origSID {
		t.Fatalf("重置成功应轮换会话并清空对话状态: %+v", stored)
	}
	if _, exists := h.store.LoadAgentSessions()[bot.HerdrSessionName]; exists {
		t.Fatalf("确认停止后应清除会话映射")
	}
}

func TestScheduleRotateStopFail(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	createArgs, _ := json.Marshal(map[string]any{
		"name": "轮换失败验证", "prompt": "检查服务", "cron": "0 9 * * *", "session_mode": "isolated",
	})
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
	h.runner.mu.Lock()
	h.runner.liveTerms[oldTerm] = true
	h.runner.killFailRemaining = 1
	h.runner.mu.Unlock()
	if r := c.call(protocol.MethodRunScheduleNow, map[string]any{"schedule": sc}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("runScheduleNow 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "轮换停机失败状态回写", func() bool {
		for _, item := range h.store.LoadSchedules() {
			if item.ID == sc.ID && item.LastStatus != nil && item.LastStatus.Type == protocol.ScheduleRunFailed {
				return true
			}
		}
		return false
	})
	cur := h.store.LoadSchedules()[0]
	if cur.SessionEpoch != 0 || cur.SessionRuns != rotateRuns {
		t.Fatalf("轮换停机失败应回退代次并保留待轮换轮次: epoch=%d runs=%d", cur.SessionEpoch, cur.SessionRuns)
	}
	if _, exists := h.store.LoadAgentSessions()[oldTerm]; !exists {
		t.Fatalf("轮换停机失败不得清除旧会话映射")
	}
	if msgs := h.runner.messagesFor(oldTerm); len(msgs) != 0 {
		t.Fatalf("轮换停机失败不得继续向旧终端投递: %v", msgs)
	}

	if r := c.call(protocol.MethodRunScheduleNow, map[string]any{"schedule": cur}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("重试 runScheduleNow 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "重试轮换成功", func() bool {
		items := h.store.LoadSchedules()
		return len(items) > 0 && items[0].SessionEpoch == 1 && len(h.runner.messagesFor(oldTerm)) > 0
	})
	if _, exists := h.store.LoadAgentSessions()[oldTerm]; exists {
		t.Fatalf("确认旧终端停止后应清除旧会话映射")
	}
}

func TestReclaimRetryFinishedRecord(t *testing.T) {
	h := newReclaimHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"bot": bot, "prompt": "触发回收", "displayPrompt": "触发回收"})
	waitUntil(t, 2*time.Second, "首条消息送达", func() bool { return len(h.runner.messagesFor(bot.HerdrSessionName)) == 1 })
	var taskID string
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == bot.ID {
			taskID = tk.ID
		}
	}
	replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": "完成"})
	_ = c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)})
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})
	waitUntil(t, 2*time.Second, "任务结单", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == bot.ID && protocol.IsPendingTaskStatus(tk.Status) {
				return false
			}
		}
		return true
	})

	// kill 成功但 rm 失败：留下 finished 记录，后续回收循环应按待清理记录重试移除
	h.runner.mu.Lock()
	h.runner.liveTerms[bot.HerdrSessionName] = true
	h.runner.statusSinceMS[bot.HerdrSessionName] = time.Now().Add(-2 * time.Hour).UnixMilli()
	h.runner.rmFailRemaining = 1
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 3*time.Second, "finished 记录被后续重试清理", func() bool {
		h.runner.mu.Lock()
		defer h.runner.mu.Unlock()
		_, stillFinished := h.runner.finishedTerms[bot.HerdrSessionName]
		return h.runner.rmFailures >= 1 && !stillFinished && h.runner.rmAttempts >= 2
	})
	h.runner.mu.Lock()
	defer h.runner.mu.Unlock()
	if h.runner.liveTerms[bot.HerdrSessionName] {
		t.Fatalf("回收后终端不应仍存活")
	}
	if !strings.Contains(strings.Join(h.runner.killedTerms, ","), bot.HerdrSessionName) {
		t.Fatalf("应记录到回收 kill 调用")
	}
}
