package engine_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// defaultThreadTerminal 返回指定 Bot 默认话题首次执行的确定性终端名。
func defaultThreadTerminal(botID string) string {
	return protocol.ThreadTerminalName(botID, 1)
}

// mockHerdrRunner 模拟 herdr-core 子进程执行器，完全隔离真实环境。
type mockHerdrRunner struct {
	mu                sync.Mutex
	liveTerms         map[string]bool
	finishedTerms     map[string]bool
	turns             map[string]int
	sentMessages      []sentMessageRecord
	killedTerms       []string
	runCalls          [][]string
	statusSinceMS     map[string]int64
	liveStatus        map[string]string
	killAttempts      int
	killFailures      int
	killFailRemaining int
	rmAttempts        int
	rmFailures        int
	rmFailRemaining   int
	// onRun 在终端启动成功后回调（用于模拟 SessionStart Hook 抢写会话 ID 等启动期行为）
	onRun func(term string)
	// runLeaveOfflineRemaining 模拟恢复启动后终端立即退出的次数，用于覆盖恢复失败转 fresh
	runLeaveOfflineRemaining int
}

type sentMessageRecord struct {
	Terminal string
	Message  string
}

func newMockHerdrRunner() *mockHerdrRunner {
	return &mockHerdrRunner{
		liveTerms:     make(map[string]bool),
		finishedTerms: make(map[string]bool),
		turns:         make(map[string]int),
		statusSinceMS: make(map[string]int64),
		liveStatus:    make(map[string]string),
	}
}

func (m *mockHerdrRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) == 0 {
		return "", nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	switch spec.Args[0] {
	case "run":
		term := ""
		for i := 0; i < len(spec.Args)-1; i++ {
			if spec.Args[i] == "--name" {
				term = spec.Args[i+1]
				break
			}
		}
		m.runCalls = append(m.runCalls, append([]string(nil), spec.Args...))
		if term != "" {
			if m.runLeaveOfflineRemaining > 0 {
				m.runLeaveOfflineRemaining--
			} else {
				m.liveTerms[term] = true
				delete(m.finishedTerms, term)
			}
			if m.onRun != nil {
				m.onRun(term)
			}
		}
		return "", nil
	case "get":
		term := spec.Args[1]
		if !m.liveTerms[term] {
			return `{"name":"` + term + `","state":"finished"}`, nil
		}
		turn := m.turns[term]
		state := m.liveStatus[term]
		if state == "" {
			state = "idle"
		}
		if since := m.statusSinceMS[term]; since > 0 {
			return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":%q},"turn":%d,"status_ms":%d}`, term, state, turn, since), nil
		}
		return fmt.Sprintf(`{"name":%q,"state":"live","status":{"state":%q},"turn":%d}`, term, state, turn), nil
	case "send":
		term := spec.Args[len(spec.Args)-2]
		msg := spec.Args[len(spec.Args)-1]
		m.liveTerms[term] = true
		m.turns[term]++
		m.sentMessages = append(m.sentMessages, sentMessageRecord{Terminal: term, Message: msg})
		return fmt.Sprintf(`{"turn":%d,"status":"idle"}`, m.turns[term]), nil
	case "read":
		// 只返回目标终端自身最近一条消息，避免并发投递时串读其他终端的回显。
		if len(spec.Args) > 1 {
			term := spec.Args[1]
			for i := len(m.sentMessages) - 1; i >= 0; i-- {
				if m.sentMessages[i].Terminal == term {
					return m.sentMessages[i].Message, nil
				}
			}
		}
		return "ready", nil
	case "kill":
		if len(spec.Args) > 1 {
			term := spec.Args[1]
			m.killAttempts++
			if m.killFailRemaining > 0 {
				m.killFailRemaining--
				m.killFailures++
				return "", errors.New("kill failed")
			}
			delete(m.liveTerms, term)
			m.finishedTerms[term] = true
			m.killedTerms = append(m.killedTerms, term)
		}
		return "", nil
	case "rm":
		m.rmAttempts++
		if len(spec.Args) > 1 && m.rmFailRemaining > 0 {
			m.rmFailRemaining--
			m.rmFailures++
			return "", errors.New("rm failed")
		}
		if len(spec.Args) > 1 {
			term := spec.Args[1]
			delete(m.liveTerms, term)
			delete(m.finishedTerms, term)
		}
		return "", nil
	case "ls":
		for _, arg := range spec.Args {
			if arg == rt.SubagentKindLabel {
				return `{"terminals":[]}`, nil
			}
		}
		list := make([]map[string]any, 0, len(m.liveTerms)+len(m.finishedTerms))
		seen := make(map[string]bool)
		for term, live := range m.liveTerms {
			if !live {
				continue
			}
			seen[term] = true
			list = append(list, map[string]any{"name": term, "state": "live"})
		}
		for term := range m.finishedTerms {
			if seen[term] {
				continue
			}
			list = append(list, map[string]any{"name": term, "state": "finished"})
		}
		raw, _ := json.Marshal(map[string]any{"terminals": list})
		return string(raw), nil
	default:
		return "", nil
	}
}

func (m *mockHerdrRunner) StartStream(_ context.Context, _ rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func (m *mockHerdrRunner) messagesFor(terminal string) []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []string
	for _, rec := range m.sentMessages {
		if rec.Terminal == terminal {
			out = append(out, rec.Message)
		}
	}
	return out
}

func (m *mockHerdrRunner) allMessages() []sentMessageRecord {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]sentMessageRecord(nil), m.sentMessages...)
}

func (h *testHarness) LoadThreads() []protocol.Thread { return h.store.LoadThreads() }

type testHarness struct {
	t      *testing.T
	root   string
	sock   string
	store  *store.SQLStore
	runner *mockHerdrRunner
	eng    *engine.Engine
	srv    *transport.Server
}

func newTestHarness(t *testing.T, withMCPHTTP bool) *testHarness {
	t.Helper()
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newMockHerdrRunner()
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-m2",
		Timings: &rt.Timings{
			SessionReadyWait:       20 * time.Millisecond,
			SessionReadyPoll:       5 * time.Millisecond,
			UnreportedStartupWait:  5 * time.Millisecond,
			DeliverySampleInterval: 5 * time.Millisecond,
			StableSamplesRequired:  2,
			DeliverySamples:        5,
			InitialDeliveryAttempt: 1,
		},
	})
	st := mustOpenTestStore(t, root)
	var mcpPort *int
	if withMCPHTTP {
		p := 0
		mcpPort = &p
	}
	eng := engine.New(st, engine.Options{
		Build:                 "m2-test",
		HomeDirectory:         root,
		Runtime:               herdr,
		DisableEventFollower:  true,
		DisableScheduleLoop:   true,
		MCPPort:               mcpPort,
		Secrets:               secrets.New(secrets.NewMemoryStore(nil), nil),
		RenderCardTimeout:     5 * time.Second,
		TurnSettleDuration:    50 * time.Millisecond,
		ScheduleCheckInterval: 50 * time.Millisecond,
		AgentInstalledLookup:  func(string) bool { return true },
		RexInstalledDetector:  func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:       sock,
		Build:            "m2-test",
		ArtifactStore:    st.ArtifactStore(),
		Handler:          eng,
		MacInvokeTimeout: 1 * time.Second,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	eng.SetMacInvoker(srv.InvokeMac)

	t.Cleanup(func() {
		srv.Close()
		eng.Stop()
	})
	return &testHarness{t: t, root: root, sock: sock, store: st, runner: runner, eng: eng, srv: srv}
}

type unixRPCClient struct {
	t      *testing.T
	h      *testHarness
	conn   net.Conn
	reader *bufio.Reader
	nextID int
}

func (h *testHarness) dialUnix(kind protocol.ClientKind) *unixRPCClient {
	h.t.Helper()
	nc, err := net.DialTimeout("unix", h.sock, 3*time.Second)
	if err != nil {
		h.t.Fatalf("Unix 建连失败: %v", err)
	}
	c := &unixRPCClient{t: h.t, h: h, conn: nc, reader: bufio.NewReader(nc), nextID: 1}
	h.t.Cleanup(func() { _ = nc.Close() })
	r := c.call(protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           "test-client",
		Client:          kind,
	})
	if r.Kind != protocol.ReplyKindHello {
		h.t.Fatalf("hello 失败: %+v", r)
	}
	return c
}

func (c *unixRPCClient) call(method string, params any) protocol.EngineReply {
	c.t.Helper()
	if method == protocol.MethodMCPCall || method == protocol.MethodHook || method == protocol.MethodStatusLine {
		params = c.withMCPThreadSession(params)
	}
	id := c.nextID
	c.nextID++
	frame, err := protocol.NewClientFrame(id, method, params)
	if err != nil {
		c.t.Fatalf("构造帧 %s 失败: %v", method, err)
	}
	raw, _ := json.Marshal(frame)
	_ = c.conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.conn.Write(append(raw, '\n')); err != nil {
		c.t.Fatalf("发送 %s 失败: %v", method, err)
	}
	for {
		line, err := c.reader.ReadBytes('\n')
		if err != nil {
			c.t.Fatalf("读取 %s 应答失败: %v", method, err)
		}
		in, err := protocol.DecodeServerFrame(bytes.TrimSpace(line))
		if err != nil || in.Frame == nil {
			c.t.Fatalf("解码帧失败: err=%v line=%s", err, line)
		}
		if in.Frame.Kind == protocol.ServerFrameReply && in.Frame.ReplyID == id {
			return *in.Frame.Reply
		}
	}
}

// withMCPThreadSession 测试辅助：未显式传 sessionKey 时根据工具参数里的 task_id 所属话题补齐当前终端名，模拟真实 Agent 的 MCP 会话头。
func (c *unixRPCClient) withMCPThreadSession(params any) any {
	src, ok := params.(map[string]any)
	if !ok || c.h == nil {
		return params
	}
	if _, has := src["sessionKey"]; has {
		return params
	}
	cp := make(map[string]any, len(src)+1)
	for k, v := range src {
		cp[k] = v
	}
	var taskID string
	if rawArgs, ok := src["arguments"].(string); ok && rawArgs != "" {
		var args map[string]any
		if json.Unmarshal([]byte(rawArgs), &args) == nil {
			if tid, ok := args["task_id"].(string); ok {
				taskID = tid
			}
		}
	}
	targetThreadID := ""
	for _, tk := range c.h.store.LoadTasks() {
		if tk.ID == taskID {
			targetThreadID = tk.ThreadID
			break
		}
	}
	botID, _ := src["botId"].(string)
	// 仅当匹配话题仍开放且存在未结束任务（可能异步拉起终端）时才等待；否则无需白等轮询超时。
	waitable := false
	threads := c.h.store.LoadThreads()
	tasks := c.h.store.LoadTasks()
	for _, th := range threads {
		if targetThreadID != "" && th.ID != targetThreadID {
			continue
		}
		if targetThreadID == "" && (botID == "" || th.BotID != botID || th.ID != botID) {
			continue
		}
		if th.Run != nil && th.Run.TerminalName != "" {
			cp["sessionKey"] = th.Run.TerminalName
			return cp
		}
		if !th.IsOpen() {
			continue
		}
		for _, tk := range tasks {
			if tk.ThreadID == th.ID && protocol.IsPendingTaskStatus(tk.Status) {
				waitable = true
				break
			}
		}
	}
	if !waitable {
		return cp
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		for _, th := range c.h.store.LoadThreads() {
			if targetThreadID != "" && th.ID != targetThreadID {
				continue
			}
			if targetThreadID == "" && (botID == "" || th.BotID != botID || th.ID != botID) {
				continue
			}
			if th.Run != nil && th.Run.TerminalName != "" {
				cp["sessionKey"] = th.Run.TerminalName
				return cp
			}
		}
		if time.Now().After(deadline) {
			return cp
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// installThreadRunForTest 为测试话题写入一代运行中的执行意图并触发热重载，模拟 Agent 终端已在运行。
func installThreadRunForTest(t *testing.T, h *testHarness, c *unixRPCClient, botID string) protocol.Thread {
	t.Helper()
	var th protocol.Thread
	found := false
	for _, item := range h.store.LoadThreads() {
		if item.ID == botID {
			th = item
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("未找到测试话题 %s", botID)
	}
	if th.Generation <= 0 {
		th.Generation = 1
	}
	th.Run = &protocol.ThreadRun{
		Generation:   th.Generation,
		TerminalName: protocol.ThreadTerminalName(th.ID, th.Generation),
		State:        protocol.ThreadRunRunning,
	}
	if err := h.store.UpsertThread(th); err != nil {
		t.Fatalf("写入测试执行意图失败: %v", err)
	}
	for _, b := range h.store.LoadBots() {
		if b.ID != botID {
			continue
		}
		if r := c.call(protocol.MethodUpdateBot, map[string]any{"bot": b}); r.Kind != protocol.ReplyKindOK {
			t.Fatalf("触发热重载失败: %+v", r)
		}
		break
	}
	return th
}

// messageSource 统一的测试消息查询接口（普通 mock 与子代理 mock 均实现）。
type messageSource interface {
	allMessages() []sentMessageRecord
}

// botMessages 返回指定 Bot 名下所有话题已收到消息的文本（按发送顺序）。
func botMessages(h interface{ LoadThreads() []protocol.Thread }, src messageSource, botID string) []string {
	terms := make(map[string]struct{})
	for _, th := range h.LoadThreads() {
		if th.BotID != botID {
			continue
		}
		maxGen := th.Generation
		if maxGen < 1 {
			maxGen = 1
		}
		for gen := 1; gen <= maxGen; gen++ {
			terms[protocol.ThreadTerminalName(th.ID, gen)] = struct{}{}
		}
		if th.Run != nil && th.Run.TerminalName != "" {
			terms[th.Run.TerminalName] = struct{}{}
		}
	}
	var out []string
	for _, rec := range src.allMessages() {
		if _, ok := terms[rec.Terminal]; ok {
			out = append(out, rec.Message)
		}
	}
	return out
}

func waitUntil(t *testing.T, timeout time.Duration, desc string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("等待条件超时：%s", desc)
}

// enableAllToolGroups 测试辅助：将 Bot 的全部可选内置能力设为开启（新 Bot 默认全部关闭）。
func enableAllToolGroups(c *unixRPCClient, bot protocol.Bot) protocol.Bot {
	c.t.Helper()
	bot.DisabledToolGroups = []string{}
	if r := c.call(protocol.MethodUpdateBot, map[string]any{"bot": bot}); r.Kind != protocol.ReplyKindOK {
		c.t.Fatalf("开启全部内置能力失败: %+v", r)
	}
	return bot
}

func TestM2SingleChat(t *testing.T) {
	h := newTestHarness(t, true)
	c := h.dialUnix(protocol.ClientKindTool)

	// 1. 创建 Lead Bot 与普通 Bot
	claude := protocol.BuiltinAgents()[0]
	leadReply := c.call(protocol.MethodCreateLead, map[string]any{"agent": claude})
	if leadReply.Kind != protocol.ReplyKindBot || leadReply.Bot == nil || !leadReply.Bot.IsLead {
		t.Fatalf("createLead 失败: %+v", leadReply)
	}
	lead := enableAllToolGroups(c, *leadReply.Bot)

	// 新建 Bot 尚未发过消息时，resetBotContext 应拦截并不写入分割线
	if r := c.call(protocol.MethodResetBotContext, map[string]any{"bot": lead}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("resetBotContext 调用失败: %+v", r)
	}
	if tasksAfterEmptyReset := h.store.LoadTasks(); len(tasksAfterEmptyReset) != 0 {
		t.Fatalf("空话题 resetBotContext 不应写入 contextReset 分割线: %+v", tasksAfterEmptyReset)
	}

	// 2. 发送带临时图片附件的消息，验证附件拷贝到 inbox 并重映射胶囊路径
	tmpImg := filepath.Join(h.root, "shot.png")
	_ = os.WriteFile(tmpImg, []byte("fake-png-bytes"), 0o644)
	attKey := "att-img-1"
	dispReply := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId":      lead.ID,
		"prompt":        "请帮我看一下这张截图",
		"displayPrompt": "请帮我看一下这张截图",
		"segments": []protocol.MessageSegment{
			{
				Type: protocol.SegmentTypeToken,
				Token: &protocol.InlineToken{
					ID:            "tok-1",
					Kind:          "image",
					Title:         "shot.png",
					Symbol:        "photo",
					OpenPathOrURL: strPtr(tmpImg),
					AttachmentKey: &attKey,
				},
			},
		},
		"attachments": protocol.MessageAttachments{
			Items: []protocol.AttachmentItem{
				{ID: attKey, Kind: "image", DisplayName: "shot.png", PathOrURL: tmpImg, IsTemporary: true},
			},
		},
	})
	if dispReply.Kind != protocol.ReplyKindOK {
		t.Fatalf("dispatchUserMessage 失败: %+v", dispReply)
	}

	// 等待后台投递到 mock herdr
	waitUntil(t, 2*time.Second, "任务送达 herdr", func() bool {
		return len(botMessages(h, h.runner, lead.ID)) > 0
	})

	var activeTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.Status == protocol.TaskStatusRunning {
			activeTask = tk
			break
		}
	}
	if activeTask.ID == "" {
		t.Fatalf("未找到运行中的任务")
	}
	if activeTask.Attachments == nil || len(activeTask.Attachments.Items) != 1 || !strings.Contains(activeTask.Attachments.Items[0].PathOrURL, filepath.Join("inbox", activeTask.ID)) {
		t.Fatalf("附件未归档到 inbox: %+v", activeTask.Attachments)
	}
	if len(activeTask.Segments) != 1 || activeTask.Segments[0].Token.OpenPathOrURL == nil || !strings.Contains(*activeTask.Segments[0].Token.OpenPathOrURL, "inbox") {
		t.Fatalf("内联胶囊路径未重映射: %+v", activeTask.Segments)
	}

	// 3. mcpCall post（带 task_id）过程同步
	postArgs, _ := json.Marshal(map[string]any{"task_id": activeTask.ID, "text": "正在分析截图内容…"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "post", "arguments": string(postArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("mcpCall post 失败: %+v", r)
	}

	// 4. 并发调用 blocking render，随后调用 submitSurfaceAction 立即解除阻塞
	renderArgs, _ := json.Marshal(map[string]any{
		"surface_id": "sf-block-1",
		"task_id":    activeTask.ID,
		"title":      "确认发布环境",
		"mode":       "blocking",
		"data":       map[string]any{"env": []string{"staging"}},
		"components": []map[string]any{
			{"id": "root", "component": "Column", "children": []string{"btn"}},
			{"id": "btn", "component": "Button", "child": "btn_txt", "action": map[string]any{"event": map[string]any{"name": "confirm"}}},
			{"id": "btn_txt", "component": "Text", "text": "确认"},
		},
	})
	renderCh := make(chan protocol.EngineReply, 1)
	go func() {
		c2 := h.dialUnix(protocol.ClientKindTool)
		renderCh <- c2.call(protocol.MethodMCPCall, map[string]any{
			"botId": lead.ID, "tool": "render", "arguments": string(renderArgs),
		})
	}()

	var createdSurface protocol.BotSurface
	waitUntil(t, 2*time.Second, "blocking 卡片落盘", func() bool {
		for _, sf := range h.store.LoadSurfaces() {
			if sf.ID == "sf-block-1" && sf.Status == protocol.SurfaceStatusActive {
				createdSurface = sf
				return true
			}
		}
		return false
	})

	subReply := c.call(protocol.MethodSubmitSurfaceAction, map[string]any{
		"surface":    createdSurface,
		"actionName": "confirm",
		"data":       map[string]any{"env": []string{"prod"}},
	})
	if subReply.Kind != protocol.ReplyKindOK {
		t.Fatalf("submitSurfaceAction 失败: %+v", subReply)
	}
	select {
	case renderReply := <-renderCh:
		if renderReply.Kind != protocol.ReplyKindText || renderReply.Text == nil ||
			!strings.Contains(*renderReply.Text, `"status":"resolved"`) || !strings.Contains(*renderReply.Text, `"confirm"`) {
			t.Fatalf("blocking render 返回异常: %+v", renderReply)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("submitSurfaceAction 未解除 blocking render 等待")
	}

	// 5. mcpCall reply 完成任务，验证状态收敛与 topics/*.jsonl 归档
	replyArgs, _ := json.Marshal(map[string]any{"task_id": activeTask.ID, "text": "已按 prod 环境完成处理。"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": lead.ID, "tool": "reply", "arguments": string(replyArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("mcpCall reply 失败: %+v", r)
	}

	waitUntil(t, 2*time.Second, "任务完成并归档话题", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.ID == activeTask.ID && tk.Status == protocol.TaskStatusCompleted && tk.Reply != nil {
				return true
			}
		}
		return false
	})
	topicFiles, _ := os.ReadDir(filepath.Join(lead.WorkspacePath, "topics"))
	if len(topicFiles) == 0 {
		t.Fatalf("终态任务未写入 topics/*.jsonl 归档")
	}

	// 5.5 完成对话后，resetBotContext 应写入 contextReset 分割线并清空默认话题会话绑定
	hasResetMarker := false
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ThreadID == lead.ID && tk.Status == protocol.TaskStatusContextReset {
			hasResetMarker = true
			break
		}
	}
	if hasResetMarker {
		t.Fatalf("重置前不应已有 contextReset 分割线")
	}
	if r := c.call(protocol.MethodResetBotContext, map[string]any{"bot": lead}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("resetBotContext 失败: %+v", r)
	}
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == lead.ID && tk.ThreadID == lead.ID && tk.Status == protocol.TaskStatusContextReset {
			hasResetMarker = true
			break
		}
	}
	if !hasResetMarker {
		t.Fatalf("有对话后 resetBotContext 应写入 contextReset 分割线: %+v", h.store.LoadTasks())
	}
	for _, th := range h.store.LoadThreads() {
		if th.ID == lead.ID {
			if th.Session.State != protocol.ThreadSessionNone || th.Session.ExternalID != "" {
				t.Fatalf("resetBotContext 应清空默认话题会话绑定: %+v", th)
			}
		}
	}

	// 6. 验证 Engine 托管的本机 Streamable HTTP MCP 入口
	installThreadRunForTest(t, h, c, lead.ID)
	access := h.eng.MCPHTTPAccess()
	if access == nil || access.Port <= 0 || access.Token == "" {
		t.Fatalf("Engine 托管 MCP HTTP 未启动")
	}
	reqBody := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"bot_list","arguments":{}}}`
	httpReq, _ := http.NewRequest(http.MethodPost, access.URL(lead.ID), strings.NewReader(reqBody))
	httpReq.Header.Set("Authorization", access.Authorization())
	var leadTerminal string
	for _, th := range h.store.LoadThreads() {
		if th.ID == lead.ID && th.Run != nil {
			leadTerminal = th.Run.TerminalName
			break
		}
	}
	if leadTerminal == "" {
		t.Fatalf("未找到 Lead 默认话题终端")
	}
	httpReq.Header.Set(mcp.SessionHeaderName, leadTerminal)
	httpResp, err := http.DefaultClient.Do(httpReq)
	if err != nil {
		t.Fatalf("HTTP MCP 请求失败: %v", err)
	}
	body, _ := io.ReadAll(httpResp.Body)
	_ = httpResp.Body.Close()
	if httpResp.StatusCode != http.StatusOK || !strings.Contains(string(body), lead.Name) {
		t.Fatalf("HTTP MCP bot_list 响应异常: code=%d body=%s", httpResp.StatusCode, body)
	}
}

func TestM2ScheduleAndMacInvoke(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)
	installThreadRunForTest(t, h, c, bot.ID)

	// 1. 通过 MCP schedule_create 创建独立后台周期定时任务
	createArgs, _ := json.Marshal(map[string]any{
		"name":         "每日巡检",
		"prompt":       "检查服务健康状态",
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
		t.Fatalf("期望 1 条定时任务, got %d", len(scheds))
	}
	sc := scheds[0]

	// 立即触发执行
	if r := c.call(protocol.MethodRunScheduleNow, map[string]any{"schedule": sc}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("runScheduleNow 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "定时任务消息送达独立会话", func() bool {
		for _, m := range h.runner.allMessages() {
			if strings.HasPrefix(m.Terminal, protocol.ThreadTerminalPrefix()) && strings.Contains(m.Message, sc.ID) {
				return true
			}
		}
		return false
	})

	// 暂停并删除定时任务
	if r := c.call(protocol.MethodToggleScheduleEnabled, map[string]any{"schedule": sc}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("toggleScheduleEnabled 失败: %+v", r)
	}
	if h.store.LoadSchedules()[0].Enabled {
		t.Fatalf("toggleScheduleEnabled 应暂停定时任务")
	}
	if r := c.call(protocol.MethodDeleteSchedule, map[string]any{"schedule": sc}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("deleteSchedule 失败: %+v", r)
	}
	if len(h.store.LoadSchedules()) != 0 {
		t.Fatalf("deleteSchedule 应删除定时任务")
	}

	// 2. 反向 mac.invoke：无 App 在线立即返回清晰错误
	noAppReply := c.call(protocol.MethodOpenInRex, map[string]any{"bot": bot})
	if noAppReply.Error == nil || !strings.Contains(noAppReply.Error.Message, "未连接") {
		t.Fatalf("无 App 在线调用 openInRex 应返回未连接错误: %+v", noAppReply)
	}
	noAppMCP := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": bot.ID, "tool": "clipboard_read", "arguments": "{}",
	})
	if noAppMCP.Error == nil || !strings.Contains(noAppMCP.Error.Message, "未连接") {
		t.Fatalf("无 App 在线调用 clipboard_read 应返回未连接错误: %+v", noAppMCP)
	}

	// 3. Mac App 连接后，同一连接上调用 openInRex 并在收到 invoke 后回传 macResult（验证零死锁）
	appConn, err := net.DialTimeout("unix", h.sock, 3*time.Second)
	if err != nil {
		t.Fatalf("App 连接失败: %v", err)
	}
	defer appConn.Close()
	appRd := bufio.NewReader(appConn)
	sendRaw := func(f protocol.ClientFrame) {
		raw, _ := json.Marshal(f)
		_, _ = appConn.Write(append(raw, '\n'))
	}
	helloF, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "mac-app", Client: protocol.ClientKindApp,
	})
	sendRaw(helloF)
	_, _ = appRd.ReadBytes('\n')

	// 在同一条 App 连接上发 openInRex（带 threadId），随后读到 invoke 帧并回传 macResult，最后读到 openInRex 的 ok 应答
	rexF, _ := protocol.NewClientFrame(10, protocol.MethodOpenInRex, map[string]any{"bot": bot, "threadId": "thread-1"})
	sendRaw(rexF)

	gotRexReply := false
	_ = appConn.SetDeadline(time.Now().Add(3 * time.Second))
	for !gotRexReply {
		line, err := appRd.ReadBytes('\n')
		if err != nil {
			t.Fatalf("App 读取帧失败: %v", err)
		}
		in, err := protocol.DecodeServerFrame(bytes.TrimSpace(line))
		if err != nil || in.Frame == nil {
			t.Fatalf("解码帧失败: %v", err)
		}
		switch in.Frame.Kind {
		case protocol.ServerFrameInvoke:
			if in.Frame.Invoke.Action != rt.OpenInRexAction {
				t.Fatalf("invoke action 不符: %+v", in.Frame.Invoke)
			}
			if in.Frame.Invoke.Arguments[rt.OpenInRexThreadArg] != "thread-1" {
				t.Fatalf("open_in_rex 应透传 thread_id: %+v", in.Frame.Invoke)
			}
			resF, _ := protocol.NewClientFrame(11, protocol.MethodMacResult, protocol.SystemActionResponse{
				ID:     in.Frame.Invoke.ID,
				OK:     true,
				Output: "opened",
			})
			sendRaw(resF)
		case protocol.ServerFrameReply:
			if in.Frame.ReplyID == 10 {
				if in.Frame.Reply.Kind != protocol.ReplyKindOK {
					t.Fatalf("openInRex 应成功: %+v", in.Frame.Reply)
				}
				gotRexReply = true
			}
		}
	}
}

func TestM2HookAndStatusLine(t *testing.T) {
	h := newTestHarness(t, false)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	bot := *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot

	// 发起一个任务以便观察 taskSteps 追加
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{
		"threadId":      bot.ID,
		"prompt":        "检查代码",
		"displayPrompt": "检查代码",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("dispatchUserMessage 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "任务进入 running", func() bool {
		for _, tk := range h.store.LoadTasks() {
			if tk.BotID == bot.ID && tk.Status == protocol.TaskStatusRunning {
				return true
			}
		}
		return false
	})

	hookPayload := []byte(`{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/main.go"},"model":"claude-opus-4-6","session_id":"conv-xyz"}`)
	if r := c.call(protocol.MethodHook, map[string]any{
		"botId":   bot.ID,
		"payload": hookPayload,
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("hook 失败: %+v", r)
	}
	statusPayload := []byte(`{"context_window":{"used_percentage":55.2},"rate_limits":{"five_hour":{"used_percentage":12.1},"seven_day":{"used_percentage":34.9}}}`)
	if r := c.call(protocol.MethodStatusLine, map[string]any{
		"botId":   bot.ID,
		"payload": statusPayload,
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("statusLine 失败: %+v", r)
	}

	snapReply := c.call(protocol.MethodSnapshot, nil)
	if snapReply.Kind != protocol.ReplyKindSnapshot || snapReply.Snapshot == nil {
		t.Fatalf("snapshot 失败: %+v", snapReply)
	}
	snap := snapReply.Snapshot.Snapshot
	if snap.BotModels[bot.ID] != "claude-opus-4-6" {
		t.Fatalf("botModels 不符: %+v", snap.BotModels)
	}
	if snap.ThreadActivities[bot.ID].Kind != "readingFile" {
		t.Fatalf("threadActivities 不符: %+v", snap.ThreadActivities)
	}
	if u := snap.BotUsages[bot.ID]; u.ContextUsedPercent == nil || *u.ContextUsedPercent != 55 || u.SevenDayUsedPercent == nil || *u.SevenDayUsedPercent != 35 {
		t.Fatalf("botUsages 不符: %+v", u)
	}
	threadSessionOK := false
	for _, th := range h.store.LoadThreads() {
		if th.ID == bot.ID && th.Session.ExternalID == "conv-xyz" && th.Session.State == protocol.ThreadSessionBound {
			threadSessionOK = true
		}
	}
	if !threadSessionOK {
		t.Fatalf("Hook 未把外部会话 ID 回写到话题: %+v", h.store.LoadThreads())
	}
	foundStep := false
	for _, tk := range snap.Tasks {
		if tk.BotID == bot.ID && len(tk.Steps) > 0 && tk.Steps[0].Kind == "readingFile" && tk.Steps[0].Detail == "main.go" {
			foundStep = true
			break
		}
	}
	if !foundStep {
		t.Fatalf("未向进行中任务追加过程步骤: %+v", snap.Tasks)
	}
}
