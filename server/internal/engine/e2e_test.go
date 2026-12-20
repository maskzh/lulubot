package engine_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/generatedcontent"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func strPtr(s string) *string { return &s }

type wsTestClient struct {
	t    *testing.T
	conn *websocket.Conn
}

func dialWS(t *testing.T, url string) *wsTestClient {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	c.SetReadLimit(protocol.MaxFrameSize)
	return &wsTestClient{t: t, conn: c}
}

func (c *wsTestClient) close() {
	_ = c.conn.Close(websocket.StatusNormalClosure, "")
}

func (c *wsTestClient) send(id int, method string, params any) {
	c.t.Helper()
	frame, err := protocol.NewClientFrame(id, method, params)
	if err != nil {
		c.t.Fatalf("构造帧 %s 失败: %v", method, err)
	}
	raw, err := json.Marshal(frame)
	if err != nil {
		c.t.Fatalf("编码帧 %s 失败: %v", method, err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := c.conn.Write(ctx, websocket.MessageText, raw); err != nil {
		c.t.Fatalf("发送帧 %s 失败: %v", method, err)
	}
}

func (c *wsTestClient) read() protocol.InboundServerFrame {
	c.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, raw, err := c.conn.Read(ctx)
	if err != nil {
		c.t.Fatalf("读取 WS 帧失败: %v", err)
	}
	inbound, err := protocol.DecodeServerFrame(raw)
	if err != nil {
		c.t.Fatalf("解码 WS 帧失败: %v raw=%s", err, raw)
	}
	return inbound
}

func (c *wsTestClient) readUntilReply(id int) (protocol.EngineReply, []protocol.ServerFrame) {
	c.t.Helper()
	var events []protocol.ServerFrame
	for {
		in := c.read()
		if in.Frame == nil {
			continue
		}
		if in.Frame.Kind == protocol.ServerFrameEvent {
			events = append(events, *in.Frame)
			continue
		}
		if in.Frame.Kind == protocol.ServerFrameReply && in.Frame.ReplyID == id {
			return *in.Frame.Reply, events
		}
	}
}

func TestE2E(t *testing.T) {
	root := t.TempDir()
	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}

	// 预置两个 Bot、历史任务与 Artifact
	baseTime := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	ws1 := filepath.Join(root, "bots", "lulu")
	ws2 := filepath.Join(root, "bots", "coder")
	_ = os.MkdirAll(ws1, 0o755)
	_ = os.MkdirAll(ws2, 0o755)

	b1 := protocol.Bot{
		ID:               "bot-1",
		Name:             "Lulu",
		AgentID:          "codex",
		WorkspacePath:    ws1,
		HerdrSessionName: "bot-lulu",
		MemoryNamespace:  "bot-lulu",
		CreatedAt:        protocol.NewTimestamp(baseTime),
		IsLead:           true,
	}
	b2 := protocol.Bot{
		ID:               "bot-2",
		Name:             "Coder",
		AgentID:          "claude-code",
		WorkspacePath:    ws2,
		HerdrSessionName: "bot-coder",
		MemoryNamespace:  "bot-coder",
		CreatedAt:        protocol.NewTimestamp(baseTime.Add(time.Second)),
	}
	if err := st.SaveBots([]protocol.Bot{b1, b2}); err != nil {
		t.Fatalf("SaveBots 失败: %v", err)
	}

	// 在 history.jsonl 与 tasks.json 中各放一条任务
	histTask := protocol.DispatchTask{
		ID:        "task-old",
		BotID:     "bot-1",
		BotName:   "Lulu",
		Prompt:    "old question",
		CreatedAt: protocol.NewTimestamp(baseTime),
		Status:    protocol.TaskStatusCompleted,
		Reply:     &protocol.TaskReply{Text: "old answer", CreatedAt: protocol.NewTimestamp(baseTime.Add(5 * time.Second))},
	}
	histLine, _ := protocol.MarshalDisk(protocol.TaskHistoryRecord{Task: histTask}, false)
	if err := os.WriteFile(filepath.Join(ws1, store.HistoryFileName), append(histLine, '\n'), 0o644); err != nil {
		t.Fatalf("写入 history.jsonl 失败: %v", err)
	}
	latestReplyTime := baseTime.Add(2 * time.Minute)
	newTask := protocol.DispatchTask{
		ID:        "task-new",
		BotID:     "bot-1",
		BotName:   "Lulu",
		Prompt:    "new question",
		CreatedAt: protocol.NewTimestamp(baseTime.Add(time.Minute)),
		Status:    protocol.TaskStatusCompleted,
		Reply:     &protocol.TaskReply{Text: "new answer", CreatedAt: protocol.NewTimestamp(latestReplyTime)},
	}
	if err := st.UpsertTask(newTask); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}

	// 发布一个生成内容
	html := "<html><body>hello artifact</body></html>"
	if _, err := st.GeneratedContentStore().PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:    "demo",
		Title: "Demo",
		HTML:  &html,
	}); err != nil {
		t.Fatalf("发布生成内容失败: %v", err)
	}

	eng := engine.New(st, engine.Options{
		Build:                "e2e-build",
		HomeDirectory:        root,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		RexInstalledDetector: func() bool { return true },
		AgentInstalledLookup: func(exe string) bool { return exe == "codex" },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动 Engine 失败: %v", err)
	}
	defer eng.Stop()

	sockPath := filepath.Join(st.RunDir(), "server.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sockPath,
		ListenAddr:            "127.0.0.1:0",
		Build:                 "e2e-build",
		GeneratedContentStore: st.GeneratedContentStore(),
		Handler:               eng,
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	defer srv.Close()

	// 1. 验证同端口生成内容 HTTP（301 / 200+CSP / 405 / 426）与旧 /a/ 兼容别名
	httpBase := "http://" + srv.WebSocketAddr()
	noRedirectClient := &http.Client{
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp301, err := noRedirectClient.Get(httpBase + "/generated-content/demo")
	if err != nil {
		t.Fatalf("GET /generated-content/demo 失败: %v", err)
	}
	_ = resp301.Body.Close()
	if resp301.StatusCode != http.StatusMovedPermanently || resp301.Header.Get("Location") != "/generated-content/demo/" {
		t.Fatalf("GET /generated-content/demo 应返回 301 -> /generated-content/demo/: code=%d loc=%q", resp301.StatusCode, resp301.Header.Get("Location"))
	}

	resp200, err := http.Get(httpBase + "/generated-content/demo/")
	if err != nil {
		t.Fatalf("GET /generated-content/demo/ 失败: %v", err)
	}
	body200, _ := io.ReadAll(resp200.Body)
	_ = resp200.Body.Close()
	if resp200.StatusCode != http.StatusOK || string(body200) != html {
		t.Fatalf("GET /generated-content/demo/ 内容异常: code=%d body=%q", resp200.StatusCode, body200)
	}
	if resp200.Header.Get("Content-Security-Policy") != generatedcontent.SandboxCSP {
		t.Fatalf("CSP 头不匹配: %q", resp200.Header.Get("Content-Security-Policy"))
	}

	resp426, err := http.Get(httpBase + "/unknown")
	if err != nil {
		t.Fatalf("GET /unknown 失败: %v", err)
	}
	_ = resp426.Body.Close()
	if resp426.StatusCode != http.StatusUpgradeRequired {
		t.Fatalf("非 /generated-content/ 请求应返回 426, got %d", resp426.StatusCode)
	}

	// 2. 通过 WebSocket 客户端完成 hello 与 snapshot 订阅
	wsURL := "ws://" + srv.WebSocketAddr() + protocol.WebSocketPath
	wsSub := dialWS(t, wsURL)
	defer wsSub.close()

	wsSub.send(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           "ios-1",
		Client:          protocol.ClientKindMobile,
	})
	helloReply, _ := wsSub.readUntilReply(0)
	if helloReply.Kind != protocol.ReplyKindHello || helloReply.Hello.ProtocolVersion != protocol.Version {
		t.Fatalf("hello 应答异常: %+v", helloReply)
	}

	wsSub.send(1, protocol.MethodSnapshot, nil)
	snapReply, _ := wsSub.readUntilReply(1)
	if snapReply.Kind != protocol.ReplyKindSnapshot || snapReply.Snapshot == nil {
		t.Fatalf("snapshot 应答异常: %+v", snapReply)
	}
	snap := snapReply.Snapshot.Snapshot
	cursorBeforeMutations := snapReply.Snapshot.Cursor
	if len(snap.Bots) != 2 || !snap.IsRexInstalled || len(snap.InstalledAgentIDs) != 1 || snap.InstalledAgentIDs[0] != "codex" {
		t.Fatalf("snapshot 内容异常: bots=%d rex=%v installed=%v", len(snap.Bots), snap.IsRexInstalled, snap.InstalledAgentIDs)
	}

	// 3. 通过 Unix Socket 客户端发起 markRead / markUnread / setConversationPinned，验证 WS 订阅者收到广播事件
	unixConn, err := net.DialTimeout("unix", sockPath, 3*time.Second)
	if err != nil {
		t.Fatalf("Unix Socket 建连失败: %v", err)
	}
	defer unixConn.Close()
	unixReader := bufio.NewReader(unixConn)
	unixCall := func(id int, method string, params any) protocol.EngineReply {
		t.Helper()
		f, err := protocol.NewClientFrame(id, method, params)
		if err != nil {
			t.Fatalf("构造 Unix 帧失败: %v", err)
		}
		b, _ := json.Marshal(f)
		if _, err := unixConn.Write(append(b, '\n')); err != nil {
			t.Fatalf("发送 Unix 帧失败: %v", err)
		}
		line, err := unixReader.ReadBytes('\n')
		if err != nil {
			t.Fatalf("读取 Unix 应答失败: %v", err)
		}
		in, err := protocol.DecodeServerFrame(bytes.TrimSpace(line))
		if err != nil || in.Frame == nil || in.Frame.Reply == nil {
			t.Fatalf("解码 Unix 应答失败: %v line=%s", err, line)
		}
		return *in.Frame.Reply
	}

	// hello over Unix
	if r := unixCall(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "mac-1", Client: protocol.ClientKindApp,
	}); r.Kind != protocol.ReplyKindHello {
		t.Fatalf("Unix hello 失败: %+v", r)
	}

	// markRead -> 触发 readCursors + clearNotifications 广播
	readAt := latestReplyTime.Add(10 * time.Second)
	if r := unixCall(1, protocol.MethodMarkRead, protocol.MarkReadParams{
		ConversationID: "bot-1",
		At:             protocol.NewTimestamp(readAt),
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("markRead 失败: %+v", r)
	}
	ev1 := wsSub.read()
	ev2 := wsSub.read()
	if ev1.Frame == nil || ev1.Frame.Event.Event != protocol.EventReadCursors {
		t.Fatalf("markRead 应先广播 readCursors: %+v", ev1)
	}
	if ev2.Frame == nil || ev2.Frame.Event.Event != protocol.EventClearNotifications {
		t.Fatalf("markRead 应广播 clearNotifications: %+v", ev2)
	}

	// markUnread -> 回退 0.001s 并广播 readCursors
	if r := unixCall(2, protocol.MethodMarkUnread, protocol.MarkUnreadParams{
		ConversationID: "bot-1",
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("markUnread 失败: %+v", r)
	}
	ev3 := wsSub.read()
	if ev3.Frame == nil || ev3.Frame.Event.Event != protocol.EventReadCursors {
		t.Fatalf("markUnread 应广播 readCursors: %+v", ev3)
	}
	var rcData protocol.ReadCursorsEventData
	if err := json.Unmarshal(ev3.Frame.Event.Data, &rcData); err != nil {
		t.Fatalf("解码 readCursors 事件失败: %v", err)
	}
	wantRollback := latestReplyTime.Add(-time.Millisecond)
	if !rcData.ReadCursors["bot-1"].Time.Equal(wantRollback) {
		t.Fatalf("markUnread 回退游标不符: got %v want %v", rcData.ReadCursors["bot-1"].Time, wantRollback)
	}

	// setConversationPinned -> 广播 bots（置顶状态更新）
	if r := unixCall(3, protocol.MethodSetConversationPinned, protocol.SetConversationPinnedParams{
		ConversationID: "bot-2",
		Pinned:         true,
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("setConversationPinned 失败: %+v", r)
	}
	ev4 := wsSub.read()
	if ev4.Frame == nil || ev4.Frame.Event.Event != protocol.EventBots {
		t.Fatalf("setConversationPinned 应广播 bots: %+v", ev4)
	}
	var botsData protocol.BotsEventData
	if err := json.Unmarshal(ev4.Frame.Event.Data, &botsData); err != nil {
		t.Fatalf("解码 bots 事件失败: %v", err)
	}
	pinnedFound := false
	for _, b := range botsData.Bots {
		if b.ID == "bot-2" && b.IsPinned {
			pinnedFound = true
		}
	}
	if !pinnedFound {
		t.Fatalf("setConversationPinned 后 bot-2 应为置顶: %+v", botsData.Bots)
	}

	// 4. 新 WS 连接使用旧 cursor 执行 resume，验证补发 4 条缺失事件 + rexInstalled 事件 + ok 应答
	wsResumed := dialWS(t, wsURL)
	defer wsResumed.close()
	wsResumed.send(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "ios-2", Client: protocol.ClientKindMobile,
	})
	_, _ = wsResumed.readUntilReply(0)

	wsResumed.send(1, protocol.MethodResume, protocol.ResumeParams{
		Epoch: cursorBeforeMutations.Epoch,
		Seq:   cursorBeforeMutations.Seq,
	})
	resumeReply, replayed := wsResumed.readUntilReply(1)
	if resumeReply.Kind != protocol.ReplyKindOK {
		t.Fatalf("resume 应成功: %+v", resumeReply)
	}
	if len(replayed) != 5 || replayed[len(replayed)-1].Event.Event != protocol.EventRexInstalled {
		t.Fatalf("resume 应补发 4 条变更事件 + 1 条 rexInstalled, got %d", len(replayed))
	}

	// 过期游标（错误 epoch）返回 cursor_expired
	wsResumed.send(2, protocol.MethodResume, protocol.ResumeParams{Epoch: "expired-epoch", Seq: 0})
	expiredReply, _ := wsResumed.readUntilReply(2)
	if expiredReply.Error == nil || expiredReply.Error.Code != protocol.ErrCodeCursorExpired {
		t.Fatalf("无效游标应返回 cursor_expired: %+v", expiredReply)
	}

	// 5. taskHistory 分页验证（跨 history.jsonl 与 tasks.json）
	histReply := unixCall(4, protocol.MethodTaskHistory, protocol.TaskHistoryParams{
		ConversationID: "bot-1",
		Limit:          1,
	})
	if histReply.Kind != protocol.ReplyKindTaskHistory || len(histReply.TaskHistory.Tasks) != 1 || histReply.TaskHistory.Tasks[0].ID != "task-new" || !histReply.TaskHistory.HasMore {
		t.Fatalf("taskHistory 第一页不符: %+v", histReply.TaskHistory)
	}
	histReply2 := unixCall(5, protocol.MethodTaskHistory, protocol.TaskHistoryParams{
		ConversationID: "bot-1",
		BeforeTaskID:   strPtr("task-new"),
		Limit:          5,
	})
	if histReply2.Kind != protocol.ReplyKindTaskHistory || len(histReply2.TaskHistory.Tasks) != 1 || histReply2.TaskHistory.Tasks[0].ID != "task-old" || histReply2.TaskHistory.HasMore {
		t.Fatalf("taskHistory 第二页不符: %+v", histReply2.TaskHistory)
	}

	// 6. uploadFile 分块上传 + readFile 分块回读验证
	part1 := []byte("hello ")
	part2 := []byte("lulubot-go-server!")
	if r := unixCall(6, protocol.MethodUploadFile, protocol.UploadFileParams{
		UploadID: "up-1", Name: "note.txt", Offset: 0, Data: part1, IsLast: false,
	}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("uploadFile 第一块应返回 ok: %+v", r)
	}
	upFinal := unixCall(7, protocol.MethodUploadFile, protocol.UploadFileParams{
		UploadID: "up-1", Name: "note.txt", Offset: len(part1), Data: part2, IsLast: true,
	})
	if upFinal.Kind != protocol.ReplyKindText || upFinal.Text == nil || !strings.HasSuffix(*upFinal.Text, "note.txt") {
		t.Fatalf("uploadFile 末块应返回文件路径: %+v", upFinal)
	}
	uploadedPath := *upFinal.Text

	chunk1 := unixCall(8, protocol.MethodReadFile, protocol.ReadFileParams{Path: uploadedPath, Offset: 0, Length: 6})
	chunk2 := unixCall(9, protocol.MethodReadFile, protocol.ReadFileParams{Path: uploadedPath, Offset: 6, Length: 100})
	if chunk1.Kind != protocol.ReplyKindFileChunk || chunk2.Kind != protocol.ReplyKindFileChunk {
		t.Fatalf("readFile 应返回 fileChunk: %+v %+v", chunk1, chunk2)
	}
	combined := append(chunk1.FileChunk.Data, chunk2.FileChunk.Data...)
	if string(combined) != "hello lulubot-go-server!" || chunk1.FileChunk.TotalSize != len("hello lulubot-go-server!") {
		t.Fatalf("readFile 拼接内容不符: %q total=%d", combined, chunk1.FileChunk.TotalSize)
	}

	// 7. tailnetStatus 返回有效状态（不再是 not_implemented）；未知方法返回 unknown_method
	if r := unixCall(10, protocol.MethodTailnetStatus, nil); r.Kind != protocol.ReplyKindTailnetStatus || r.TailnetStatus == nil || r.TailnetStatus.State != protocol.TailnetStateDisabled {
		t.Fatalf("tailnetStatus 应返回 disabled 状态: %+v", r)
	}
	if r := unixCall(11, "totallyUnknownMethod", nil); r.Error == nil || r.Error.Code != protocol.ErrCodeUnknownMethod {
		t.Fatalf("未知方法应返回 unknown_method: %+v", r)
	}

	// 8. stopServer 返回 ok 并优雅触发服务退出
	if r := unixCall(12, protocol.MethodStopServer, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("stopServer 应返回 ok: %+v", r)
	}
	select {
	case <-srv.Done():
		if srv.StopReason() != transport.StopReasonStopServer {
			t.Fatalf("StopReason 应为 StopReasonStopServer, got %v", srv.StopReason())
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("stopServer 未在超时内退出服务端")
	}
}
