package im

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestDeduplicator_CapacityAndEviction(t *testing.T) {
	d := NewDeduplicator(2)
	if d.InsertIfNew("") {
		t.Fatal("空 key 不应插入成功")
	}
	if !d.InsertIfNew("k1") || d.InsertIfNew("k1") {
		t.Fatal("k1 首次应返回 true，重复应返回 false")
	}
	if !d.InsertIfNew("k2") {
		t.Fatal("k2 首次应返回 true")
	}
	if !d.InsertIfNew("k3") {
		t.Fatal("k3 首次应返回 true 并淘汰最旧的 k1")
	}
	if d.Contains("k1") {
		t.Fatal("k1 应已被淘汰")
	}
	if !d.Contains("k2") || !d.Contains("k3") {
		t.Fatal("k2/k3 应仍在去重窗口中")
	}
}

type mockDriver struct {
	mu           sync.Mutex
	kind         string
	started      int
	stopped      int
	onEvent      func(DriverEvent)
	onCardAction func(context.Context, CardActionEvent) *CardActionResponse
	replies      []OutgoingMessage
	finished     int
}

func (m *mockDriver) Kind() string { return m.kind }

func (m *mockDriver) Start(_ context.Context, onEvent func(DriverEvent), onCard func(context.Context, CardActionEvent) *CardActionResponse) error {
	m.mu.Lock()
	m.started++
	m.onEvent = onEvent
	m.onCardAction = onCard
	m.mu.Unlock()
	if onEvent != nil {
		onEvent(DriverEvent{Kind: DriverEventStateChanged, State: StateConnected("MockBot")})
	}
	return nil
}

func (m *mockDriver) Stop(_ context.Context) error {
	m.mu.Lock()
	m.stopped++
	m.mu.Unlock()
	return nil
}

func (m *mockDriver) SendReply(_ context.Context, msg OutgoingMessage, _ ReplyTarget) error {
	m.mu.Lock()
	m.replies = append(m.replies, msg)
	m.mu.Unlock()
	return nil
}

func (m *mockDriver) SendCard(_ context.Context, _ protocol.BotSurface, _ ReplyTarget) (string, error) {
	return "om_mock_card", nil
}

func (m *mockDriver) UpdateCard(_ context.Context, _ string, _ protocol.BotSurface) error {
	return nil
}

func (m *mockDriver) FinishReply(_ context.Context, _ ReplyTarget) {
	m.mu.Lock()
	m.finished++
	m.mu.Unlock()
}

type mockFactory struct {
	mu      sync.Mutex
	drivers []*mockDriver
}

func (f *mockFactory) MakeDriver(_ string, cfg protocol.IMChannelConfig) (Driver, error) {
	d := &mockDriver{kind: cfg.Kind}
	f.mu.Lock()
	f.drivers = append(f.drivers, d)
	f.mu.Unlock()
	return d, nil
}

func (f *mockFactory) TestConnection(_ context.Context, _ protocol.IMChannelConfig) (protocol.IMTestResult, error) {
	name := "MockBot"
	return protocol.IMTestResult{BotDisplayName: &name, Detail: "ok"}, nil
}

func TestManager_SyncDedupAndLifecycle(t *testing.T) {
	factory := &mockFactory{}
	mgr := NewManager(factory)

	var (
		mu       sync.Mutex
		states   []protocol.IMConnectionState
		incoming []IncomingMessage
	)
	mgr.ConfigureHandlers(Handlers{
		OnStateChange: func(_ ChannelKey, st protocol.IMConnectionState) {
			mu.Lock()
			states = append(states, st)
			mu.Unlock()
		},
		OnIncomingMessage: func(_ string, msg IncomingMessage) {
			mu.Lock()
			incoming = append(incoming, msg)
			mu.Unlock()
		},
		OnCardAction: func(_ context.Context, _ string, action CardActionEvent) *CardActionResponse {
			return &CardActionResponse{ToastType: "success", ToastContent: action.ActionName}
		},
	})

	bot := protocol.Bot{
		ID: "bot-1",
		IMChannels: []protocol.IMChannelConfig{
			{
				ID:      "feishu",
				Kind:    ChannelKindFeishu,
				Enabled: true,
				Policy:  protocol.DefaultIMChannelPolicy(),
				Feishu:  &protocol.FeishuChannelConfig{AppID: "cli_1", AppSecret: "sec_1", Domain: FeishuDomainChina},
			},
		},
	}

	ctx := context.Background()
	mgr.Sync(ctx, []protocol.Bot{bot})
	key := ChannelKey{BotID: "bot-1", ChannelID: "feishu"}
	if st := mgr.State(key); st.State != protocol.IMStateConnected {
		t.Fatalf("期望已连接，实际=%+v", st)
	}

	// 相同配置再次 Sync 不应重启驱动。
	mgr.Sync(ctx, []protocol.Bot{bot})
	if len(factory.drivers) != 1 {
		t.Fatalf("配置未变更不应重建驱动，实际创建次数=%d", len(factory.drivers))
	}

	// 重复消息应被去重。
	firstDriver := factory.drivers[0]
	msg := IncomingMessage{ChannelID: "feishu", ChannelKind: ChannelKindFeishu, MessageID: "om_dup", ChatID: "oc_1", ChatType: ChatTypeDirect, Text: "hi"}
	firstDriver.onEvent(DriverEvent{Kind: DriverEventMessageReceived, Message: &msg})
	firstDriver.onEvent(DriverEvent{Kind: DriverEventMessageReceived, Message: &msg})

	mu.Lock()
	gotCount := len(incoming)
	mu.Unlock()
	if gotCount != 1 {
		t.Fatalf("重复消息应只投递 1 次，实际=%d", gotCount)
	}

	// 卡片回调转发。
	resp := firstDriver.onCardAction(ctx, CardActionEvent{SurfaceID: "s1", BotID: "bot-1", ActionName: "approve"})
	if resp == nil || resp.ToastContent != "approve" {
		t.Fatalf("卡片回调返回值异常：%+v", resp)
	}

	// 路由回复与卡片。
	src := protocol.IMMessageSource{ChannelID: "feishu", ChannelKind: ChannelKindFeishu, ChatID: "oc_1", MessageID: "om_dup", ChatType: ChatTypeDirect}
	if err := mgr.SendReply(ctx, "bot-1", src, "收到"); err != nil {
		t.Fatalf("SendReply 失败：%v", err)
	}
	mgr.FinishReply(ctx, "bot-1", src)
	if cardID, err := mgr.SendCard(ctx, "bot-1", src, protocol.BotSurface{ID: "s1"}); err != nil || cardID != "om_mock_card" {
		t.Fatalf("SendCard 异常：(%q, %v)", cardID, err)
	}

	// 配置变更应停旧启新，且旧驱动后续回调被忽略。
	bot.IMChannels[0].Feishu.AppSecret = "sec_2"
	mgr.Sync(ctx, []protocol.Bot{bot})
	if len(factory.drivers) != 2 || firstDriver.stopped != 1 {
		t.Fatalf("配置变更应停旧启新：drivers=%d oldStopped=%d", len(factory.drivers), firstDriver.stopped)
	}
	staleMsg := IncomingMessage{ChannelID: "feishu", ChannelKind: ChannelKindFeishu, MessageID: "om_stale", ChatID: "oc_1", ChatType: ChatTypeDirect, Text: "stale"}
	firstDriver.onEvent(DriverEvent{Kind: DriverEventMessageReceived, Message: &staleMsg})
	mu.Lock()
	gotCountAfterStale := len(incoming)
	mu.Unlock()
	if gotCountAfterStale != 1 {
		t.Fatalf("旧驱动的延迟回调应被忽略，实际=%d", gotCountAfterStale)
	}

	// StopAll 应全部断连。
	mgr.StopAll(ctx)
	if st := mgr.State(key); st.State != protocol.IMStateDisconnected {
		t.Fatalf("StopAll 后应为 disconnected，实际=%+v", st)
	}
}

func TestFeishuAPIClient_MockHTTP(t *testing.T) {
	var (
		tokenCalls     atomic.Int32
		replyCardFails atomic.Bool
		gotReplyTypes  []string
		gotMu          sync.Mutex
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/open-apis/auth/v3/tenant_access_token/internal":
			n := tokenCalls.Add(1)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code":                0,
				"tenant_access_token": "tok-" + string(rune('0'+n)),
				"expire":              7200,
			})
		case r.URL.Path == "/open-apis/bot/v3/info":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 0,
				"bot":  map[string]any{"app_name": "鹿鹿测试", "open_id": "ou_test_bot"},
			})
		case r.URL.Path == "/open-apis/im/v1/images":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 0,
				"data": map[string]any{"image_key": "img_uploaded_key"},
			})
		case strings.HasSuffix(r.URL.Path, "/reply"):
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			gotMu.Lock()
			gotReplyTypes = append(gotReplyTypes, body["msg_type"])
			gotMu.Unlock()
			if body["msg_type"] == "interactive" && replyCardFails.Load() {
				_ = json.NewEncoder(w).Encode(map[string]any{"code": 230001, "msg": "card rejected"})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"message_id": "om_reply_1"}})
		case r.URL.Path == "/open-apis/im/v1/messages/om_card/reactions":
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"reaction_id": "rx_1"}})
		case r.URL.Path == "/open-apis/im/v1/messages/om_card/reactions/rx_1":
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0})
		case r.URL.Path == "/open-apis/im/v1/messages/om_card" && r.Method == http.MethodPatch:
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0})
		case strings.Contains(r.URL.Path, "/resources/img_dl"):
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write([]byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A})
		case strings.Contains(r.URL.Path, "/resources/file_dl"):
			_, _ = w.Write([]byte("hello file"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	now := time.Date(2026, 12, 15, 12, 0, 0, 0, time.UTC)
	tempDir := t.TempDir()
	api := NewFeishuAPIClient(
		protocol.FeishuChannelConfig{AppID: "cli_a", AppSecret: "sec_a", Domain: FeishuDomainChina},
		WithFeishuBaseURL(srv.URL),
		WithFeishuHTTPClient(srv.Client()),
		WithFeishuTempDir(tempDir),
		WithFeishuClock(func() time.Time { return now }),
	)

	ctx := context.Background()
	// 1. Token 缓存与过期刷新。
	t1, err := api.TenantAccessToken(ctx, false)
	if err != nil || t1 != "tok-1" {
		t.Fatalf("首次取 token 失败：(%q, %v)", t1, err)
	}
	t2, err := api.TenantAccessToken(ctx, false)
	if err != nil || t2 != "tok-1" || tokenCalls.Load() != 1 {
		t.Fatalf("有效期内应命中缓存：(%q, calls=%d)", t2, tokenCalls.Load())
	}
	now = now.Add(2 * time.Hour)
	t3, err := api.TenantAccessToken(ctx, false)
	if err != nil || t3 != "tok-2" || tokenCalls.Load() != 2 {
		t.Fatalf("过期后应刷新 token：(%q, calls=%d)", t3, tokenCalls.Load())
	}

	// 2. BotInfo。
	info, err := api.FetchBotInfo(ctx)
	if err != nil || info.AppName != "鹿鹿测试" || info.OpenID != "ou_test_bot" {
		t.Fatalf("FetchBotInfo 异常：(%+v, %v)", info, err)
	}

	// 3. 图片上传 + Markdown 卡片失败自动降级纯文本。
	localImg := filepath.Join(tempDir, "demo.png")
	if err := os.WriteFile(localImg, []byte{0x89, 0x50, 0x4E, 0x47}, 0o600); err != nil {
		t.Fatal(err)
	}
	replyCardFails.Store(true)
	if err := api.SendMarkdownReply(ctx, "见图\n![图]("+localImg+")", ReplyTarget{ChatID: "oc_1", ReplyToMessageID: "om_1"}); err != nil {
		t.Fatalf("卡片降级纯文本应成功：%v", err)
	}
	gotMu.Lock()
	if len(gotReplyTypes) != 2 || gotReplyTypes[0] != "interactive" || gotReplyTypes[1] != "text" {
		t.Fatalf("期望先发 interactive 失败后降级 text，实际=%v", gotReplyTypes)
	}
	gotMu.Unlock()

	// 4. 媒体下载（落盘在 t.TempDir()）。
	imgPath, err := api.DownloadImage(ctx, "om_1", "img_dl")
	if err != nil || !strings.HasPrefix(imgPath, tempDir) || !strings.HasSuffix(imgPath, ".png") {
		t.Fatalf("DownloadImage 异常：(%q, %v)", imgPath, err)
	}
	filePath, err := api.DownloadFile(ctx, "om_1", "file_dl", "../report.txt")
	if err != nil || !strings.HasPrefix(filePath, tempDir) || filepath.Base(filePath) != "report.txt" {
		t.Fatalf("DownloadFile 异常：(%q, %v)", filePath, err)
	}

	// 5. Reaction & UpdateCard。
	rxID, err := api.AddReaction(ctx, "om_card", "Typing")
	if err != nil || rxID != "rx_1" {
		t.Fatalf("AddReaction 异常：(%q, %v)", rxID, err)
	}
	if err := api.DeleteReaction(ctx, "om_card", rxID); err != nil {
		t.Fatalf("DeleteReaction 失败：%v", err)
	}
	if err := api.UpdateInteractiveCard(ctx, "om_card", `{"schema":"2.0"}`); err != nil {
		t.Fatalf("UpdateInteractiveCard 失败：%v", err)
	}
}

func TestFeishuWebSocketClient_ProcessFramesAndLiveMockServer(t *testing.T) {
	api := NewFeishuAPIClient(protocol.FeishuChannelConfig{AppID: "cli_ws", AppSecret: "sec_ws"})
	ws := NewFeishuWebSocketClient(api)
	ctx := context.Background()

	// 1. 分片重组验证（2 片事件）。
	part1 := FeishuFrame{
		SeqID:  1,
		Method: FeishuMethodData,
		Headers: []FeishuFrameHeader{
			{Key: FeishuHeaderType, Value: FeishuTypeEvent},
			{Key: FeishuHeaderMessageID, Value: "chunk-1"},
			{Key: FeishuHeaderSum, Value: "2"},
			{Key: FeishuHeaderSeq, Value: "0"},
		},
		Payload: []byte(`{"header":{"event_type":"im.message.receive_v1"},`),
	}
	part2 := FeishuFrame{
		SeqID:  2,
		Method: FeishuMethodData,
		Headers: []FeishuFrameHeader{
			{Key: FeishuHeaderType, Value: FeishuTypeEvent},
			{Key: FeishuHeaderMessageID, Value: "chunk-1"},
			{Key: FeishuHeaderSum, Value: "2"},
			{Key: FeishuHeaderSeq, Value: "1"},
		},
		Payload: []byte(`"event":{}}`),
	}
	if _, _, ok := ws.ProcessDataFrame(ctx, part1, nil, FeishuCardCallbackTimeout); ok {
		t.Fatal("未收齐分片前不应返回 ACK 或事件")
	}
	ack, payload, ok := ws.ProcessDataFrame(ctx, part2, nil, FeishuCardCallbackTimeout)
	if !ok {
		t.Fatal("收齐分片后应返回 ACK 与完整载荷")
	}
	if string(payload) != `{"header":{"event_type":"im.message.receive_v1"},"event":{}}` {
		t.Fatalf("重组载荷不符：%s", string(payload))
	}
	if string(ack.Payload) != `{"code":200}` {
		t.Fatalf("普通事件 ACK 应为 {\"code\":200}，实际=%s", string(ack.Payload))
	}
	if _, hasRT := ack.HeaderValue(FeishuHeaderBizRT); !hasRT {
		t.Fatal("ACK 帧应附带 biz_rt 帧头")
	}

	// 2. 卡片回调 ACK 含 base64 data。
	cardFrame := FeishuFrame{
		SeqID:  3,
		Method: FeishuMethodData,
		Headers: []FeishuFrameHeader{
			{Key: FeishuHeaderType, Value: FeishuTypeEvent},
		},
		Payload: []byte(`{"header":{"event_type":"card.action.trigger"},"event":{}}`),
	}
	cardAck, cardEventPayload, ok := ws.ProcessDataFrame(ctx, cardFrame, func(_ context.Context, _ []byte) []byte {
		return []byte(`{"toast":{"type":"info","content":"ok"}}`)
	}, time.Second)
	if !ok || cardEventPayload != nil {
		t.Fatalf("卡片回调应走 cardAck 分支且不作为普通事件抛出：ok=%v payload=%v", ok, cardEventPayload)
	}
	var ackObj map[string]any
	if err := json.Unmarshal(cardAck.Payload, &ackObj); err != nil {
		t.Fatalf("卡片 ACK 非法 JSON：%v", err)
	}
	rawB64, _ := ackObj["data"].(string)
	decodedResp, err := base64.StdEncoding.DecodeString(rawB64)
	if err != nil || string(decodedResp) != `{"toast":{"type":"info","content":"ok"}}` {
		t.Fatalf("卡片 ACK base64 data 不符：%q (err=%v)", string(decodedResp), err)
	}

	// 3. 本地 httptest WebSocket 端到端收帧与回 ACK。
	ackReceived := make(chan FeishuFrame, 1)
	var srvURL string
	mux := http.NewServeMux()
	mux.HandleFunc("/open-apis/auth/v3/tenant_access_token/internal", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "tenant_access_token": "tok-ws", "expire": 7200})
	})
	mux.HandleFunc("/open-apis/bot/v3/info", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "bot": map[string]any{"app_name": "WSBot", "open_id": "ou_ws"}})
	})
	mux.HandleFunc("/callback/ws/endpoint", func(w http.ResponseWriter, r *http.Request) {
		wsURL := "ws" + strings.TrimPrefix(srvURL, "http") + "/ws?service_id=99"
		_ = json.NewEncoder(w).Encode(map[string]any{
			"code": 0,
			"data": map[string]any{
				"URL":          wsURL,
				"ClientConfig": map[string]any{"PingInterval": 60},
			},
		})
	})
	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close(websocket.StatusNormalClosure, "") }()

		push := FeishuFrame{
			SeqID:   10,
			Service: 99,
			Method:  FeishuMethodData,
			Headers: []FeishuFrameHeader{{Key: FeishuHeaderType, Value: FeishuTypeEvent}},
			Payload: []byte(`{"header":{"event_type":"im.message.receive_v1"},"event":{"ping":"ok"}}`),
		}
		if err := conn.Write(r.Context(), websocket.MessageBinary, push.Encode()); err != nil {
			return
		}
		_, data, err := conn.Read(r.Context())
		if err != nil {
			return
		}
		if frame, err := DecodeFeishuFrame(data); err == nil {
			ackReceived <- frame
		}
		<-r.Context().Done()
	})
	srv := httptest.NewServer(mux)
	srvURL = srv.URL
	defer srv.Close()

	liveAPI := NewFeishuAPIClient(
		protocol.FeishuChannelConfig{AppID: "cli_ws", AppSecret: "sec_ws"},
		WithFeishuBaseURL(srv.URL),
		WithFeishuHTTPClient(srv.Client()),
	)
	liveWS := NewFeishuWebSocketClient(liveAPI, WithFeishuReconnectBackoff(20*time.Millisecond, 100*time.Millisecond))

	connected := make(chan string, 1)
	eventGot := make(chan []byte, 1)
	liveWS.Start(
		context.Background(),
		func(st protocol.IMConnectionState) {
			if st.State == protocol.IMStateConnected && st.BotDisplayName != nil {
				select {
				case connected <- *st.BotDisplayName:
				default:
				}
			}
		},
		func(payload []byte) {
			select {
			case eventGot <- payload:
			default:
			}
		},
		nil,
	)
	defer liveWS.Stop()

	select {
	case name := <-connected:
		if name != "WSBot" {
			t.Fatalf("期望连接态 botDisplayName=WSBot，实际=%q", name)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("等待 WebSocket 建连超时")
	}

	select {
	case ev := <-eventGot:
		if !strings.Contains(string(ev), `"ping":"ok"`) {
			t.Fatalf("收到事件载荷不符：%s", string(ev))
		}
	case <-time.After(3 * time.Second):
		t.Fatal("等待接收事件超时")
	}

	select {
	case ackFrame := <-ackReceived:
		if ackFrame.SeqID != 10 || string(ackFrame.Payload) != `{"code":200}` {
			t.Fatalf("回传 ACK 帧不符：%+v", ackFrame)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("等待客户端回传 ACK 超时")
	}
}
