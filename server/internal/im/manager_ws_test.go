package im

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	larkws "github.com/larksuite/oapi-sdk-go/v3/ws"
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
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			n := tokenCalls.Add(1)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code":                0,
				"tenant_access_token": "tok-" + string(rune('0'+n)),
				"expire":              7200,
			})
		case r.URL.Path == "/open-apis/bot/v3/info":
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 0,
				"bot":  map[string]any{"app_name": "鹿鹿测试", "open_id": "ou_test_bot"},
			})
		case r.URL.Path == "/open-apis/im/v1/images":
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"code": 0,
				"data": map[string]any{"image_key": "img_uploaded_key"},
			})
		case strings.HasSuffix(r.URL.Path, "/reply"):
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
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
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"reaction_id": "rx_1"}})
		case r.URL.Path == "/open-apis/im/v1/messages/om_card/reactions/rx_1":
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0})
		case r.URL.Path == "/open-apis/im/v1/messages/om_card" && r.Method == http.MethodPatch:
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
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

	tempDir := t.TempDir()
	api := NewFeishuAPIClient(
		protocol.FeishuChannelConfig{AppID: "cli_a_" + strconv.FormatInt(time.Now().UnixNano(), 10), AppSecret: "sec_a", Domain: FeishuDomainChina},
		WithFeishuBaseURL(srv.URL),
		WithFeishuHTTPClient(srv.Client()),
		WithFeishuTempDir(tempDir),
	)

	ctx := context.Background()
	// 1. BotInfo（顺带验证官方 SDK 自动获取并缓存 tenant_access_token）。
	info, err := api.FetchBotInfo(ctx)
	if err != nil || info.AppName != "鹿鹿测试" || info.OpenID != "ou_test_bot" {
		t.Fatalf("FetchBotInfo 异常：(%+v, %v)", info, err)
	}
	if _, err := api.FetchBotInfo(ctx); err != nil {
		t.Fatalf("二次 FetchBotInfo 失败：%v", err)
	}
	if tokenCalls.Load() != 1 {
		t.Fatalf("有效期内官方 SDK 应命中 Token 缓存，实际请求次数=%d", tokenCalls.Load())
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
	// 通过本地 httptest WebSocket 验证官方 larkws.Client 端到端建连、事件推送、卡片回调与 Protobuf ACK。
	ackReceived := make(chan larkws.Frame, 2)
	var srvURL string
	mux := http.NewServeMux()
	mux.HandleFunc("/open-apis/auth/v3/tenant_access_token/internal", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "tenant_access_token": "tok-ws", "expire": 7200})
	})
	mux.HandleFunc("/open-apis/bot/v3/info", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "bot": map[string]any{"app_name": "WSBot", "open_id": "ou_ws"}})
	})
	mux.HandleFunc("/callback/ws/endpoint", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		wsURL := "ws" + strings.TrimPrefix(srvURL, "http") + "/ws?service_id=99&device_id=dev1"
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

		// 1. 推送普通消息事件帧
		msgPush := larkws.Frame{
			SeqID:   10,
			Service: 99,
			Method:  int32(larkws.FrameTypeData),
			Headers: []larkws.Header{
				{Key: larkws.HeaderType, Value: string(larkws.MessageTypeEvent)},
				{Key: larkws.HeaderMessageID, Value: "msg-frame-1"},
				{Key: larkws.HeaderSum, Value: "1"},
				{Key: larkws.HeaderSeq, Value: "0"},
			},
			Payload: []byte(`{"schema":"2.0","header":{"event_id":"ev_1","event_type":"im.message.receive_v1"},"event":{"message":{"message_id":"om_1","chat_id":"oc_1","chat_type":"p2p","message_type":"text","content":"{\"text\":\"ping-ok\"}"}}}`),
		}
		msgBytes, _ := msgPush.Marshal()
		if err := conn.Write(r.Context(), websocket.MessageBinary, msgBytes); err != nil {
			return
		}

		// 2. 推送卡片回调事件帧
		cardPush := larkws.Frame{
			SeqID:   11,
			Service: 99,
			Method:  int32(larkws.FrameTypeData),
			Headers: []larkws.Header{
				{Key: larkws.HeaderType, Value: string(larkws.MessageTypeEvent)},
				{Key: larkws.HeaderMessageID, Value: "card-frame-1"},
				{Key: larkws.HeaderSum, Value: "1"},
				{Key: larkws.HeaderSeq, Value: "0"},
			},
			Payload: []byte(`{"schema":"2.0","header":{"event_id":"ev_card_1","event_type":"card.action.trigger"},"event":{"action":{"value":{"lulubot_surface_id":"s1","lulubot_action":"approve"}}}}`),
		}
		cardBytes, _ := cardPush.Marshal()
		if err := conn.Write(r.Context(), websocket.MessageBinary, cardBytes); err != nil {
			return
		}

		for received := 0; received < 2; {
			_, data, err := conn.Read(r.Context())
			if err != nil {
				return
			}
			var frame larkws.Frame
			if err := frame.Unmarshal(data); err == nil && frame.Method == int32(larkws.FrameTypeData) {
				ackReceived <- frame
				received++
			}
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
	liveWS := NewFeishuWebSocketClient(liveAPI)

	connected := make(chan string, 1)
	eventGot := make(chan []byte, 1)
	liveWS.Start(
		context.Background(),
		func(st protocol.IMConnectionState) {
			if st.State == protocol.IMStateConnected && st.BotDisplayName != nil && *st.BotDisplayName != "" {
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
		func(_ context.Context, _ []byte) []byte {
			return []byte(`{"toast":{"type":"info","content":"card-ack-ok"}}`)
		},
	)
	defer liveWS.Stop()

	select {
	case name := <-connected:
		if name != "WSBot" {
			t.Fatalf("期望连接态 botDisplayName=WSBot，实际=%q", name)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("等待 WebSocket 建连超时")
	}

	select {
	case ev := <-eventGot:
		if !strings.Contains(string(ev), "ping-ok") {
			t.Fatalf("收到事件载荷不符：%s", string(ev))
		}
	case <-time.After(5 * time.Second):
		t.Fatal("等待接收事件超时")
	}

	acksBySeq := make(map[uint64]larkws.Frame)
	for len(acksBySeq) < 2 {
		select {
		case f := <-ackReceived:
			acksBySeq[f.SeqID] = f
		case <-time.After(5 * time.Second):
			t.Fatalf("等待客户端回传 2 条 ACK 超时，已收到 %d 条", len(acksBySeq))
		}
	}
	if msgAck, ok := acksBySeq[10]; !ok || !strings.Contains(string(msgAck.Payload), `"code":200`) {
		t.Fatalf("消息事件 ACK 帧不符：%+v", msgAck)
	}
	cardAck, ok := acksBySeq[11]
	if !ok {
		t.Fatal("缺少卡片回调 ACK 帧")
	}
	var ackObj map[string]any
	if err := json.Unmarshal(cardAck.Payload, &ackObj); err != nil {
		t.Fatalf("卡片 ACK 非法 JSON：%v (%s)", err, string(cardAck.Payload))
	}
	rawB64, _ := ackObj["data"].(string)
	decodedResp, err := base64.StdEncoding.DecodeString(rawB64)
	if err != nil || !strings.Contains(string(decodedResp), "card-ack-ok") {
		t.Fatalf("卡片 ACK data 不符：%q (err=%v, raw=%s)", string(decodedResp), err, string(cardAck.Payload))
	}
}
