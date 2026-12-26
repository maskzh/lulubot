package engine_test

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestP1CloseThreadWriteFailReturnsErrorAndKeepsOpen(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	thread := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "不可写话题"}).Thread
	path := filepath.Join(h.root, "state", "threads.json")
	backup := path + ".bak"
	if err := os.Rename(path, backup); err != nil {
		t.Fatalf("移走 threads.json 失败: %v", err)
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatalf("制造不可写 threads.json 失败: %v", err)
	}
	reply := c.call(protocol.MethodCloseThread, map[string]any{"threadId": thread.ID})
	if reply.Error == nil {
		t.Fatalf("写盘失败时 closeThread 必须报错: %+v", reply)
	}
	if err := os.Remove(path); err != nil {
		t.Fatalf("清理临时目录失败: %v", err)
	}
	if err := os.Rename(backup, path); err != nil {
		t.Fatalf("恢复 threads.json 失败: %v", err)
	}
	if got := loadThread(t, h, thread.ID); !got.IsOpen() {
		t.Fatalf("写盘失败不应关闭内存或磁盘话题: %+v", got)
	}
}

func TestP1StoppingSendRejectsWithoutSecondGeneration(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot
	th := loadThread(t, h, bot.ID)
	oldTerm := protocol.ThreadTerminalName(bot.ID, 1)
	th.Generation = 1
	th.Run = &protocol.ThreadRun{Generation: 1, TerminalName: oldTerm, State: protocol.ThreadRunStopping, StartedAt: protocol.NowTimestamp()}
	if err := h.store.UpsertThread(th); err != nil {
		t.Fatalf("写入 stopping 失败: %v", err)
	}
	h.runner.mu.Lock()
	h.runner.liveTerms[oldTerm] = true
	h.runner.killFailRemaining = 100
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodReload, nil)
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "不应另起一代", "displayPrompt": "不应另起一代"})
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		th = loadThread(t, h, bot.ID)
		h.runner.mu.Lock()
		live1 := h.runner.liveTerms[oldTerm]
		live2 := th.Run != nil && h.runner.liveTerms[th.Run.TerminalName]
		h.runner.mu.Unlock()
		if th.Generation > 1 && live1 && live2 {
			t.Fatalf("stopping 话题不得同时存活两代终端: old=%s new=%s", oldTerm, th.Run.TerminalName)
		}
		if th.Run == nil || th.Run.TerminalName != oldTerm || th.Run.State != protocol.ThreadRunStopping {
			t.Fatalf("stopping 话题状态被覆盖: %+v", th.Run)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestP1UpdateBotModelConcurrentDispatchNoRace(t *testing.T) {
	h := newShortTestHarness(t)
	c1 := h.dialUnix(protocol.ClientKindTool)
	c2 := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c1, *c1.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	_ = c1.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "首轮", "displayPrompt": "首轮"})
	waitUntil(t, 2*time.Second, "首轮送达", func() bool { return len(threadMessages(h, h.runner, lead.ID)) == 1 })

	var wg sync.WaitGroup
	updateErrs := make(chan string, 1)
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 12; i++ {
			b := lead
			if i%2 == 0 {
				model := "claude-sonnet-4-6"
				b.Model = &model
			} else {
				model := "claude-opus-4-6"
				b.Model = &model
			}
			if r := c1.call(protocol.MethodUpdateBot, map[string]any{"bot": b}); r.Kind != protocol.ReplyKindOK {
				select {
				case updateErrs <- fmt.Sprintf("%+v", r.Error):
				default:
				}
			}
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 8; i++ {
			_ = c2.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "并发投递", "displayPrompt": "并发投递"})
			time.Sleep(5 * time.Millisecond)
		}
	}()
	wg.Wait()
	select {
	case msg := <-updateErrs:
		t.Fatalf("并发改模型失败: %s", msg)
	default:
	}
}

func TestP1CancelSelfDispatchSeparatesTurnsAndPropagatesReason(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	sendUser := func(p string) protocol.DispatchTask {
		_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": p, "displayPrompt": p})
		waitUntil(t, 2*time.Second, "根任务运行 "+p, func() bool {
			tk, ok := runningTaskOnThread(h, lead.ID)
			return ok && tk.Prompt == p && len(threadMessages(h, h.runner, lead.ID)) > 0
		})
		tk, _ := runningTaskOnThread(h, lead.ID)
		return tk
	}
	tool := func(name string, args map[string]any) protocol.EngineReply {
		raw, _ := json.Marshal(args)
		return c.call(protocol.MethodMCPCall, map[string]any{
			"botId": lead.ID, "sessionKey": loadThread(t, h, lead.ID).Run.TerminalName,
			"tool": name, "arguments": string(raw),
		})
	}
	first := sendUser("第一回合问题")
	id1, childThread := parseBotSendReply(t, tool("bot_message_send", map[string]any{"bot": lead.Name, "message": "第一回合", "thread": "new", "task_id": first.ID}))
	waitUntil(t, 2*time.Second, "第一回合子任务送达", func() bool { return len(threadMessages(h, h.runner, childThread)) == 1 })
	if r := tool("reply", map[string]any{"task_id": first.ID, "text": "完成"}); r.Error != nil {
		t.Fatalf("第一回合 reply 失败: %v", r.Error)
	}
	waitUntil(t, 2*time.Second, "第一回合结束", func() bool { _, ok := runningTaskOnThread(h, lead.ID); return !ok })
	second := sendUser("第二回合问题")
	id2, _ := parseBotSendReply(t, tool("bot_message_send", map[string]any{"bot": lead.Name, "message": "第二回合", "thread": childThread, "task_id": second.ID}))
	if id1 == id2 {
		t.Fatalf("不同父回合的自派纠偏不应合并: %s", id1)
	}

	// 排队任务取消：保留原因并按发起话题回流
	if r := tool("bot_message_cancel", map[string]any{"task_id": id2, "reason": "queued_stop_77"}); r.Error != nil {
		t.Fatalf("取消排队子任务失败: %v", r.Error)
	}
	entries, err := h.store.LoadBoardEntries(second.ID)
	if err != nil {
		t.Fatalf("读取协作板失败: %v", err)
	}
	foundQueued := false
	for _, e := range entries {
		if e.TaskID == id2 && e.Kind == "system" {
			foundQueued = true
			if e.TargetBotID != lead.ID {
				t.Fatalf("排队取消回流目标应为发起 Bot，实际 %q text=%q", e.TargetBotID, e.Text)
			}
			if !strings.Contains(e.Text, "queued_stop_77") {
				t.Fatalf("排队取消回流未保留原因: %q", e.Text)
			}
		}
	}
	if !foundQueued {
		t.Fatalf("缺少排队取消系统条目")
	}

	// 运行任务取消：同样保留原因并按发起话题回流
	if r := tool("bot_message_cancel", map[string]any{"task_id": id1, "reason": "stop_reason_42"}); r.Error != nil {
		t.Fatalf("取消运行子任务失败: %v", r.Error)
	}
	entries, err = h.store.LoadBoardEntries(first.ID)
	if err != nil {
		t.Fatalf("读取协作板失败: %v", err)
	}
	for _, e := range entries {
		if e.TaskID == id1 && e.Kind == "system" {
			if e.TargetBotID != lead.ID {
				t.Fatalf("运行取消回流目标应为发起 Bot，实际 %q text=%q", e.TargetBotID, e.Text)
			}
			if !strings.Contains(e.Text, "stop_reason_42") {
				t.Fatalf("运行取消回流未保留原因: %q", e.Text)
			}
			return
		}
	}
	t.Fatalf("缺少运行取消系统条目")
}

func TestP1MCPCrossBotAndUnknownSessionRejected(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	other := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	thread := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "绑定校验"}).Thread
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "启动", "displayPrompt": "启动"})
	waitUntil(t, 2*time.Second, "话题终端启动", func() bool { return len(threadMessages(h, h.runner, thread.ID)) == 1 })
	term := loadThread(t, h, thread.ID).Run.TerminalName
	rawArgs, _ := json.Marshal(map[string]any{"name": "跨 Bot", "prompt": "p", "cron": "0 9 * * *"})
	for _, tc := range []struct {
		name string
		bot  string
		key  string
	}{
		{"跨 Bot 终端名", other.ID, term},
		{"伪造代次终端名", lead.ID, protocol.ThreadTerminalName(thread.ID, loadThread(t, h, thread.ID).Generation+1)},
		{"短键兜底旧格式", lead.ID, "th-" + protocol.ThreadTerminalKey(thread.ID)},
	} {
		r := c.call(protocol.MethodMCPCall, map[string]any{"botId": tc.bot, "sessionKey": tc.key, "tool": "schedule_create", "arguments": string(rawArgs)})
		if r.Error == nil {
			t.Fatalf("%s 应被拒绝: %+v", tc.name, r)
		}
	}
}

func TestP1DispatchThreadAutoClosesOnIdleReclaim(t *testing.T) {
	root, err := os.MkdirTemp("", "lb-reclaim-")
	if err != nil {
		t.Fatalf("创建短数据目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	h, _ := startHarnessOnRoot(t, root, newMockHerdrRunner(), false, time.Hour)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": lead.ID, "prompt": "主话题待命", "displayPrompt": "主话题待命"})
	waitUntil(t, 2*time.Second, "主话题消息送达", func() bool { return len(threadMessages(h, h.runner, lead.ID)) == 1 })
	rootTask, ok := runningTaskOnThread(h, lead.ID)
	if !ok {
		t.Fatalf("主话题应存在运行中任务")
	}

	sendArgs, _ := json.Marshal(map[string]any{
		"bot": lead.Name, "message": "派单任务", "thread": "new", "task_id": rootTask.ID,
	})
	r := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "bot_message_send", "arguments": string(sendArgs)})
	childTaskID, childThreadID := parseBotSendReply(t, r)
	waitUntil(t, 2*time.Second, "派单话题收到任务", func() bool { return len(threadMessages(h, h.runner, childThreadID)) == 1 })
	if th := loadThread(t, h, childThreadID); !th.IsOpen() || th.Kind != protocol.ThreadKindDispatch {
		t.Fatalf("派单话题初始应为开放派单话题: %+v", th)
	}

	replyChild, _ := json.Marshal(map[string]any{"task_id": childTaskID, "text": "派单完成"})
	if resp := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(replyChild)}); resp.Kind != protocol.ReplyKindText {
		t.Fatalf("派单 reply 失败: %+v", resp)
	}
	waitUntil(t, 2*time.Second, "派单任务进入终态", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.ID == childTaskID && tk.Reply != nil && !protocol.IsPendingTaskStatus(tk.Status) {
				return true
			}
		}
		return false
	})
	if th := loadThread(t, h, childThreadID); !th.IsOpen() {
		t.Fatalf("派单任务完成后话题不应立即关闭: %+v", th)
	}

	// 话题仍开放时支持对同一任务补充 reply
	supplement, _ := json.Marshal(map[string]any{"task_id": childTaskID, "text": "派单补充"})
	if resp := c.call(protocol.MethodMCPCall, map[string]any{"botId": lead.ID, "tool": "reply", "arguments": string(supplement)}); resp.Kind != protocol.ReplyKindText {
		t.Fatalf("派单话题补充 reply 失败: %+v", resp)
	}

	// 模拟派单话题空闲满回收时限，空闲回收停止终端后顺带关闭话题
	term := loadThread(t, h, childThreadID).Run.TerminalName
	h.runner.mu.Lock()
	h.runner.liveTerms[term] = true
	h.runner.liveStatus[term] = protocol.BotStateIdle
	h.runner.statusSinceMS[term] = time.Now().Add(-2 * time.Hour).UnixMilli()
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodRefreshBotStates, map[string]any{})

	waitUntil(t, 3*time.Second, "派单话题空闲回收后自动关闭", func() bool {
		return loadThread(t, h, childThreadID).Status == protocol.ThreadStatusClosed
	})
	found := false
	for _, tk := range h.store.LoadTasks() {
		if tk.ID == childTaskID && tk.Reply != nil {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("自动关闭派单话题后任务历史应保留")
	}
}

func TestP1DispatchToClosedThreadRejected(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	thread := c.call(protocol.MethodCreateThread, map[string]any{"botId": lead.ID, "title": "待关闭话题"}).Thread
	if thread == nil {
		t.Fatalf("创建话题失败")
	}
	_ = c.call(protocol.MethodCloseThread, map[string]any{"threadId": thread.ID})
	reply := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": thread.ID, "prompt": "不应入队", "displayPrompt": "不应入队"})
	if reply.Error == nil {
		t.Fatalf("已关闭话题不应接受新任务: %+v", reply)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.ThreadID == thread.ID && tk.Prompt == "不应入队" {
			t.Fatalf("已关闭话题不应写入任务记录: %+v", tk)
		}
	}
}
