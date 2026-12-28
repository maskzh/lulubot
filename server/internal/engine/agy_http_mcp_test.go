package engine_test

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// readAgyLuluMCPConfig 读取会话托管运行目录下 agy 插件的 lulubot MCP 条目。
func readAgyLuluMCPConfig(runDir string) (map[string]any, error) {
	data, err := os.ReadFile(filepath.Join(runDir, ".agents", "plugins", "lulubot", "mcp_config.json"))
	if err != nil {
		return nil, err
	}
	var cfg map[string]any
	if err := json.Unmarshal(data, &cfg); err != nil {
		return nil, err
	}
	servers, _ := cfg["mcpServers"].(map[string]any)
	lulu, _ := servers["lulubot"].(map[string]any)
	if lulu == nil {
		return nil, fmt.Errorf("mcp_config.json 缺少 lulubot 条目: %s", string(data))
	}
	return lulu, nil
}

// agySessionHeader 提取 agy lulubot MCP 条目的 X-LuluBot-Session 请求头。
func agySessionHeader(lulu map[string]any) string {
	headers, _ := lulu["headers"].(map[string]any)
	value, _ := headers[mcp.SessionHeaderName].(string)
	return value
}

func TestAgyMCPBeforeStart(t *testing.T) {
	h := newTestHarness(t, true)
	c := h.dialUnix(protocol.ClientKindTool)
	agy := protocol.BuiltinAgents()[2]
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": agy}).Bot)
	th := loadThread(t, h, bot.ID)

	captured := map[string]map[string]any{}
	captureErrs := map[string]error{}
	h.runner.onRun = func(term string) {
		lulu, err := readAgyLuluMCPConfig(th.RunDir)
		captureErrs[term] = err
		captured[term] = lulu
	}

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "agy 首轮", "displayPrompt": "agy 首轮"})
	waitUntil(t, 2*time.Second, "agy 首条消息送达", func() bool { return len(threadMessages(h, h.runner, bot.ID)) == 1 })

	started := loadThread(t, h, bot.ID)
	term := started.Run.TerminalName
	if term != protocol.ThreadTerminalName(bot.ID, 1) {
		t.Fatalf("首个代次终端名不符: %q", term)
	}
	if err := captureErrs[term]; err != nil {
		t.Fatalf("workerStartTerminal 前 mcp_config.json 尚未写入新代次: %v", err)
	}
	lulu := captured[term]
	if lulu["url"] == nil || lulu["command"] != nil {
		t.Fatalf("agy 应写入 HTTP url 条目，实际 %+v", lulu)
	}
	if got := agySessionHeader(lulu); got != term {
		t.Fatalf("终端启动前 mcp_config 应已写入新代次 %q，实际 %q", term, got)
	}
	headers := lulu["headers"].(map[string]any)
	if auth, _ := headers["Authorization"].(string); !strings.HasPrefix(auth, "Bearer ") {
		t.Fatalf("agy MCP 缺少 Authorization 请求头: %+v", lulu)
	}
}

func TestAgyMCPSessionGen(t *testing.T) {
	h := newTestHarness(t, true)
	c := h.dialUnix(protocol.ClientKindTool)
	agy := protocol.BuiltinAgents()[2]
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateBot, map[string]any{"agent": agy}).Bot)

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "第一轮", "displayPrompt": "第一轮"})
	waitUntil(t, 2*time.Second, "首轮送达", func() bool { return len(threadMessages(h, h.runner, bot.ID)) == 1 })
	first := loadThread(t, h, bot.ID)
	lulu1, err := readAgyLuluMCPConfig(first.RunDir)
	if err != nil {
		t.Fatalf("读取首代 mcp_config 失败: %v", err)
	}
	if got := agySessionHeader(lulu1); got != first.Run.TerminalName {
		t.Fatalf("首代会话头应为 %q，实际 %q", first.Run.TerminalName, got)
	}

	var taskID string
	for _, tk := range h.store.LoadTasks() {
		if tk.ThreadID == bot.ID && tk.Status == protocol.TaskStatusRunning {
			taskID = tk.ID
		}
	}
	replyArgs, _ := json.Marshal(map[string]any{"task_id": taskID, "text": "第一轮答复"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs)}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}

	// 模拟终端停机后再次投递触发换代
	h.runner.mu.Lock()
	delete(h.runner.liveTerms, first.Run.TerminalName)
	h.runner.mu.Unlock()
	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "第二轮", "displayPrompt": "第二轮"})
	waitUntil(t, 2*time.Second, "第二轮送达", func() bool { return len(threadMessages(h, h.runner, bot.ID)) == 2 })

	second := loadThread(t, h, bot.ID)
	if second.Run == nil || second.Run.Generation != first.Run.Generation+1 {
		t.Fatalf("应换代到第 %d 代，实际: %+v", first.Run.Generation+1, second.Run)
	}
	if second.Run.TerminalName == first.Run.TerminalName {
		t.Fatalf("换代后终端名应变化: %q", second.Run.TerminalName)
	}
	lulu2, err := readAgyLuluMCPConfig(second.RunDir)
	if err != nil {
		t.Fatalf("读取新代 mcp_config 失败: %v", err)
	}
	if got := agySessionHeader(lulu2); got != second.Run.TerminalName {
		t.Fatalf("换代后会话头应更新为 %q，实际 %q", second.Run.TerminalName, got)
	}
}

func TestAgyMCPRecoverCold(t *testing.T) {
	h := newTestHarness(t, true)
	c := h.dialUnix(protocol.ClientKindTool)
	agy := protocol.BuiltinAgents()[2]
	bot := prepareColdStartHistory(t, h, c, agy, "恢复前提问", "恢复前答复")
	th := loadThread(t, h, bot.ID)
	for _, item := range h.store.LoadThreads() {
		if item.ID != bot.ID {
			continue
		}
		item.Session = protocol.ThreadSession{Integration: string(agy.Integration), ExternalID: "stale-conversation-id", State: protocol.ThreadSessionBound}
		if err := h.store.UpsertThread(item); err != nil {
			t.Fatalf("写入旧会话映射失败: %v", err)
		}
		if r := c.call(protocol.MethodReload, nil); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("reload 失败: %+v", r)
		}
	}

	captured := map[string]map[string]any{}
	captureErrs := map[string]error{}
	h.runner.onRun = func(term string) {
		lulu, err := readAgyLuluMCPConfig(th.RunDir)
		captureErrs[term] = err
		captured[term] = lulu
	}
	h.runner.mu.Lock()
	delete(h.runner.liveTerms, defaultThreadTerminal(bot.ID))
	h.runner.runCalls = nil
	h.runner.runLeaveOfflineRemaining = 1
	h.runner.mu.Unlock()

	_ = c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": bot.ID, "prompt": "恢复失败后追问", "displayPrompt": "恢复失败后追问"})
	waitUntil(t, 2*time.Second, "恢复失败转 fresh 后消息送达", func() bool { return len(botMessages(h, h.runner, bot.ID)) == 2 })

	finalThread := loadThread(t, h, bot.ID)
	if finalThread.Run == nil || finalThread.Run.Generation != th.Run.Generation+2 {
		t.Fatalf("恢复失败降级冷启动应连续换代两次，当前 Run=%+v", finalThread.Run)
	}
	if len(captured) != 2 {
		t.Fatalf("恢复与冷启动两次 run 都应观察到 mcp_config，实际 %d 次", len(captured))
	}
	for term, lulu := range captured {
		if err := captureErrs[term]; err != nil {
			t.Fatalf("终端 %q 启动前 mcp_config 未写入: %v", term, err)
		}
		if got := agySessionHeader(lulu); got != term {
			t.Fatalf("终端 %q 启动前写入的会话头应为自身代次，实际 %q", term, got)
		}
	}
	lulu := captured[finalThread.Run.TerminalName]
	if err := captureErrs[finalThread.Run.TerminalName]; err != nil || lulu == nil {
		t.Fatalf("冷启动新代次未在启动前写入 mcp_config: %v", err)
	}
}

func TestAgyScheduleMCPTools(t *testing.T) {
	h := newTestHarness(t, true)
	c := h.dialUnix(protocol.ClientKindTool)
	agy := protocol.BuiltinAgents()[2]
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": agy}).Bot)
	installThreadRunForTest(t, h, c, bot.ID)

	createArgs, _ := json.Marshal(map[string]any{
		"name":         "agy 巡检",
		"prompt":       "检查状态",
		"cron":         "0 9 * * *",
		"session_mode": "isolated",
	})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": bot.ID, "tool": "schedule_create", "arguments": string(createArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("schedule_create 失败: %+v", r)
	}
	scheds := h.store.LoadSchedules()
	if len(scheds) != 1 {
		t.Fatalf("期望 1 条定时任务，实际 %d", len(scheds))
	}
	if r := c.call(protocol.MethodRunScheduleNow, map[string]any{"schedule": scheds[0]}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("runScheduleNow 失败: %+v", r)
	}

	var schedThreadID string
	waitUntil(t, 2*time.Second, "定时任务后台会话启动并送达", func() bool {
		for _, item := range h.store.LoadThreads() {
			if item.BotID == bot.ID && item.Kind == protocol.ThreadKindSchedule && item.Run != nil &&
				len(threadMessages(h, h.runner, item.ID)) > 0 {
				schedThreadID = item.ID
				return true
			}
		}
		return false
	})
	th := loadThread(t, h, schedThreadID)
	lulu, err := readAgyLuluMCPConfig(th.RunDir)
	if err != nil {
		t.Fatalf("读取定时任务会话 mcp_config 失败: %v", err)
	}
	headers := lulu["headers"].(map[string]any)
	if got := agySessionHeader(lulu); got != th.Run.TerminalName {
		t.Fatalf("定时任务会话 mcp_config 应写入自身终端名 %q，实际 %q", th.Run.TerminalName, got)
	}

	url, _ := lulu["url"].(string)
	req, err := http.NewRequest(http.MethodPost, url, strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	if err != nil {
		t.Fatalf("构造 MCP 请求失败: %v", err)
	}
	for k, v := range headers {
		if s, ok := v.(string); ok {
			req.Header.Set(k, s)
		}
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("HTTP MCP tools/list 请求失败: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("HTTP MCP tools/list 状态异常: code=%d body=%s", resp.StatusCode, body)
	}
	text := string(body)
	for _, want := range []string{`"name":"reply"`, `"name":"post"`, `"name":"artifact_list"`} {
		if !strings.Contains(text, want) {
			t.Fatalf("定时任务会话工具列表缺少核心工具 %s: %s", want, text)
		}
	}
	for _, unwanted := range []string{`"name":"render"`, `"name":"schedule_create"`, `"name":"subagent_start"`} {
		if strings.Contains(text, unwanted) {
			t.Fatalf("定时任务会话工具列表应裁剪掉 %s: %s", unwanted, text)
		}
	}
}
