package engine_test

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/asr"
	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/im"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/tailnet"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// mockIMDriver 模拟单个 IM 渠道驱动（记录出站回复与卡片，支持主动注入入站消息与卡片回调）。
type mockIMDriver struct {
	mu           sync.Mutex
	onEvent      func(im.DriverEvent)
	onCardAction func(context.Context, im.CardActionEvent) *im.CardActionResponse
	stopped      bool
	replies      []string
	cardsSent    []protocol.BotSurface
	cardsUpdated []protocol.BotSurface
	finishedCnt  int
}

func (d *mockIMDriver) Kind() string { return im.ChannelKindFeishu }

func (d *mockIMDriver) Start(
	_ context.Context,
	onEvent func(im.DriverEvent),
	onCardAction func(context.Context, im.CardActionEvent) *im.CardActionResponse,
) error {
	d.mu.Lock()
	d.onEvent = onEvent
	d.onCardAction = onCardAction
	d.mu.Unlock()
	if onEvent != nil {
		onEvent(im.DriverEvent{
			Kind:  im.DriverEventStateChanged,
			State: im.StateConnected("测试飞书助手"),
		})
	}
	return nil
}

func (d *mockIMDriver) Stop(_ context.Context) error {
	d.mu.Lock()
	d.stopped = true
	d.mu.Unlock()
	return nil
}

func (d *mockIMDriver) SendReply(_ context.Context, msg im.OutgoingMessage, _ im.ReplyTarget) error {
	d.mu.Lock()
	d.replies = append(d.replies, msg.Markdown)
	d.mu.Unlock()
	return nil
}

func (d *mockIMDriver) SendCard(_ context.Context, sf protocol.BotSurface, _ im.ReplyTarget) (string, error) {
	d.mu.Lock()
	d.cardsSent = append(d.cardsSent, sf)
	d.mu.Unlock()
	return "om_card_001", nil
}

func (d *mockIMDriver) UpdateCard(_ context.Context, _ string, sf protocol.BotSurface) error {
	d.mu.Lock()
	d.cardsUpdated = append(d.cardsUpdated, sf)
	d.mu.Unlock()
	return nil
}

func (d *mockIMDriver) FinishReply(_ context.Context, _ im.ReplyTarget) {
	d.mu.Lock()
	d.finishedCnt++
	d.mu.Unlock()
}

func (d *mockIMDriver) emitMessage(msg im.IncomingMessage) {
	d.mu.Lock()
	cb := d.onEvent
	d.mu.Unlock()
	if cb != nil {
		cb(im.DriverEvent{Kind: im.DriverEventMessageReceived, Message: &msg})
	}
}

func (d *mockIMDriver) triggerCardAction(ev im.CardActionEvent) *im.CardActionResponse {
	d.mu.Lock()
	cb := d.onCardAction
	d.mu.Unlock()
	if cb == nil {
		return nil
	}
	return cb(context.Background(), ev)
}

type mockIMFactory struct {
	mu      sync.Mutex
	drivers map[im.ChannelKey]*mockIMDriver
}

func newMockIMFactory() *mockIMFactory {
	return &mockIMFactory{drivers: make(map[im.ChannelKey]*mockIMDriver)}
}

func (f *mockIMFactory) MakeDriver(botID string, cfg protocol.IMChannelConfig) (im.Driver, error) {
	drv := &mockIMDriver{}
	f.mu.Lock()
	f.drivers[im.ChannelKey{BotID: botID, ChannelID: cfg.ID}] = drv
	f.mu.Unlock()
	return drv, nil
}

func (f *mockIMFactory) TestConnection(_ context.Context, cfg protocol.IMChannelConfig) (protocol.IMTestResult, error) {
	if !im.IsFeishuConfigured(cfg.Feishu) {
		return protocol.IMTestResult{}, im.ErrInvalidConfiguration
	}
	name := "测试飞书助手"
	return protocol.IMTestResult{BotDisplayName: &name, Detail: "连接成功：" + name}, nil
}

func (f *mockIMFactory) get(botID, channelID string) *mockIMDriver {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.drivers[im.ChannelKey{BotID: botID, ChannelID: channelID}]
}

// mockTailnetController 模拟内嵌 Tailscale 节点控制器。
type mockTailnetController struct {
	mu          sync.Mutex
	status      protocol.TailnetStatus
	peers       []protocol.TailnetPeer
	startCalls  []string
	stopCalls   int
	logoutCalls int
}

func newMockTailnetController() *mockTailnetController {
	return &mockTailnetController{status: tailnet.StatusDisabled()}
}

func (m *mockTailnetController) Start(hostname string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.startCalls = append(m.startCalls, hostname)
	dns := hostname + ".tail.ts.net"
	addr := "100.64.1.8"
	m.status = protocol.TailnetStatus{
		State:   protocol.TailnetStateRunning,
		DNSName: &dns,
		Address: &addr,
	}
	return nil
}

func (m *mockTailnetController) Stop() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.stopCalls++
	m.status = tailnet.StatusDisabled()
	return nil
}

func (m *mockTailnetController) Status() protocol.TailnetStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

func (m *mockTailnetController) Peers(_ context.Context) []protocol.TailnetPeer {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.peers == nil {
		return []protocol.TailnetPeer{}
	}
	return append([]protocol.TailnetPeer(nil), m.peers...)
}

func (m *mockTailnetController) Logout() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.logoutCalls++
	m.status = tailnet.StatusNeedsLogin("https://login.tailscale.com/a/mock-relogin")
	return nil
}

func buildValidPCMWAV(sampleRate uint32, numSamples int) []byte {
	dataSize := uint32(numSamples * 2)
	buf := make([]byte, 44+dataSize)
	copy(buf[0:4], "RIFF")
	binary.LittleEndian.PutUint32(buf[4:8], 36+dataSize)
	copy(buf[8:12], "WAVE")
	copy(buf[12:16], "fmt ")
	binary.LittleEndian.PutUint32(buf[16:20], 16)
	binary.LittleEndian.PutUint16(buf[20:22], 1)
	binary.LittleEndian.PutUint16(buf[22:24], 1)
	binary.LittleEndian.PutUint32(buf[24:28], sampleRate)
	binary.LittleEndian.PutUint32(buf[28:32], sampleRate*2)
	binary.LittleEndian.PutUint16(buf[32:34], 2)
	binary.LittleEndian.PutUint16(buf[34:36], 16)
	copy(buf[36:40], "data")
	binary.LittleEndian.PutUint32(buf[40:44], dataSize)
	return buf
}

type m3Harness struct {
	*testHarness
	imFactory     *mockIMFactory
	tailnetCtrl   *mockTailnetController
	asrServer     *httptest.Server
	getLastAuth   func() string
	getLastPath   func() string
	getLastUpload func() (fileName, partType string)
}

func newM3Harness(t *testing.T, forceTailnet bool, tailnetHost string) *m3Harness {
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
		SessionName:   "test-m3",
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
	imFactory := newMockIMFactory()
	imMgr := im.NewManager(imFactory)
	sec := secrets.New(secrets.NewMemoryStore(nil), nil)

	var authMu sync.Mutex
	var lastAuth string
	var lastPath string
	var lastFileName string
	var lastPartType string
	asrSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var fileName, partType string
		if mr, err := r.MultipartReader(); err == nil {
			if part, err := mr.NextPart(); err == nil {
				fileName = part.FileName()
				partType = part.Header.Get("Content-Type")
				_, _ = io.ReadAll(part)
			}
		}
		authMu.Lock()
		lastAuth = r.Header.Get("Authorization")
		lastPath = r.URL.Path
		lastFileName = fileName
		lastPartType = partType
		authMu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"  你好，这是语音转写结果  "}`))
	}))
	t.Cleanup(asrSrv.Close)

	transcriber := asr.NewTranscriber(sec, asr.WithEndpoint(asrSrv.URL), asr.WithHTTPClient(asrSrv.Client()))
	tnCtrl := newMockTailnetController()

	eng := engine.New(st, engine.Options{
		Build:                 "m3-test",
		HomeDirectory:         root,
		Runtime:               herdr,
		DisableEventFollower:  true,
		DisableScheduleLoop:   true,
		IMManager:             imMgr,
		Secrets:               sec,
		Transcriber:           transcriber,
		Tailnet:               tnCtrl,
		ForceEnableTailnet:    forceTailnet,
		TailnetHostname:       tailnetHost,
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
		SocketPath:    sock,
		ListenAddr:    "127.0.0.1:0",
		Build:         "m3-test",
		ArtifactStore: st.ArtifactStore(),
		Handler:       eng,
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
	return &m3Harness{
		testHarness: &testHarness{t: t, root: root, sock: sock, store: st, runner: runner, eng: eng, srv: srv},
		imFactory:   imFactory,
		tailnetCtrl: tnCtrl,
		asrServer:   asrSrv,
		getLastAuth: func() string {
			authMu.Lock()
			defer authMu.Unlock()
			return lastAuth
		},
		getLastPath: func() string {
			authMu.Lock()
			defer authMu.Unlock()
			return lastPath
		},
		getLastUpload: func() (string, string) {
			authMu.Lock()
			defer authMu.Unlock()
			return lastFileName, lastPartType
		},
	}
}

func TestM3IMRoundtrip(t *testing.T) {
	h := newM3Harness(t, false, "")
	c := h.dialUnix(protocol.ClientKindTool)

	// 订阅 WS 事件以验证 imStatuses 广播
	wsSub := dialWS(t, "ws://"+h.srv.WebSocketAddr()+protocol.WebSocketPath)
	defer wsSub.close()
	wsSub.send(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "mac-1", Client: protocol.ClientKindApp,
	})
	_, _ = wsSub.readUntilReply(0)
	wsSub.send(1, protocol.MethodSnapshot, nil)
	_, _ = wsSub.readUntilReply(1)

	claude := protocol.BuiltinAgents()[0]
	bot := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot)

	feishuCfg := protocol.IMChannelConfig{
		ID:      "ch-feishu-1",
		Kind:    im.ChannelKindFeishu,
		Enabled: true,
		Feishu: &protocol.FeishuChannelConfig{
			AppID:     "cli_test_app",
			AppSecret: "sec_test_123",
			Domain:    im.FeishuDomainChina,
		},
		Policy: protocol.IMChannelPolicy{
			ChatScope:               im.ChatScopeDirectAndGroupMention,
			ShowInDesktopTranscript: true,
		},
	}

	// 1. testIMConnection
	testReply := c.call(protocol.MethodTestIMConnection, map[string]any{"config": feishuCfg})
	if testReply.Kind != protocol.ReplyKindIMTest || testReply.IMTest == nil || testReply.IMTest.BotDisplayName == nil || *testReply.IMTest.BotDisplayName != "测试飞书助手" {
		t.Fatalf("testIMConnection 返回异常: %+v", testReply)
	}

	// 2. updateIMChannel 启动渠道并广播 imStatuses
	if r := c.call(protocol.MethodUpdateIMChannel, map[string]any{"config": feishuCfg, "bot": bot}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("updateIMChannel 失败: %+v", r)
	}
	drv := h.imFactory.get(bot.ID, feishuCfg.ID)
	if drv == nil {
		t.Fatalf("updateIMChannel 未拉起 mock IM 驱动")
	}

	snap := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if len(snap.IMStatuses) != 1 || snap.IMStatuses[0].Status.State != protocol.IMStateConnected {
		t.Fatalf("snapshot 中 imStatuses 应为 connected: %+v", snap.IMStatuses)
	}

	// 3. 收到飞书入站消息（发两次相同 messageID 验证去重），投递给 Bot
	incoming := im.IncomingMessage{
		ChannelID:   feishuCfg.ID,
		ChannelKind: im.ChannelKindFeishu,
		MessageID:   "om_msg_100",
		ChatID:      "oc_chat_1",
		ChatType:    im.ChatTypeDirect,
		SenderID:    "ou_user_1",
		Text:        "帮我查一下今天的发布状态",
		ReceivedAt:  time.Now(),
	}
	drv.emitMessage(incoming)
	drv.emitMessage(incoming) // 重复消息应被去重

	waitUntil(t, 2*time.Second, "IM 入站任务送达 herdr", func() bool {
		return len(botMessages(h, h.runner, bot.ID)) == 1
	})

	var imTask protocol.DispatchTask
	for _, tk := range h.store.LoadTasks() {
		if tk.BotID == bot.ID && tk.IMSource != nil && tk.IMSource.MessageID == "om_msg_100" {
			imTask = tk
			break
		}
	}
	if imTask.ID == "" {
		t.Fatalf("未找到带 imSource 的任务")
	}

	// 4. Bot 渲染一张 blocking 卡片并同步发送到飞书，随后通过飞书卡片回调提交解决
	renderArgs, _ := json.Marshal(map[string]any{
		"surface_id": "sf-im-1",
		"task_id":    imTask.ID,
		"title":      "确认发版",
		"mode":       "blocking",
		"components": []map[string]any{
			{"id": "root", "component": "Column", "children": []string{"btn"}},
			{"id": "btn", "component": "Button", "child": "txt", "action": map[string]any{"event": map[string]any{"name": "approve"}}},
			{"id": "txt", "component": "Text", "text": "同意"},
		},
	})
	renderDone := make(chan protocol.EngineReply, 1)
	go func() {
		c2 := h.dialUnix(protocol.ClientKindTool)
		renderDone <- c2.call(protocol.MethodMCPCall, map[string]any{
			"botId": bot.ID, "tool": "render", "arguments": string(renderArgs),
		})
	}()

	waitUntil(t, 2*time.Second, "卡片同步发往飞书", func() bool {
		drv.mu.Lock()
		defer drv.mu.Unlock()
		return len(drv.cardsSent) == 1
	})

	ack := drv.triggerCardAction(im.CardActionEvent{
		ChannelID:   feishuCfg.ID,
		ChannelKind: im.ChannelKindFeishu,
		SurfaceID:   "sf-im-1",
		BotID:       bot.ID,
		ActionName:  "approve",
		MessageID:   "om_card_001",
		ChatID:      "oc_chat_1",
	})
	if ack == nil || ack.ToastType != "success" || ack.UpdatedSurface == nil || ack.UpdatedSurface.Status != protocol.SurfaceStatusResolved {
		t.Fatalf("飞书卡片回调 ACK 异常: %+v", ack)
	}
	select {
	case rr := <-renderDone:
		if rr.Kind != protocol.ReplyKindText || rr.Text == nil || !strings.Contains(*rr.Text, `"approve"`) {
			t.Fatalf("blocking render 应因飞书回调解除: %+v", rr)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("飞书卡片回调未唤醒 blocking render")
	}

	// 5. Bot 调用 MCP reply 完成任务，回复自动回传到飞书
	replyArgs, _ := json.Marshal(map[string]any{"task_id": imTask.ID, "text": "今日发布全部绿灯通过。"})
	if r := c.call(protocol.MethodMCPCall, map[string]any{
		"botId": bot.ID, "tool": "reply", "arguments": string(replyArgs),
	}); r.Kind != protocol.ReplyKindText {
		t.Fatalf("reply 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "回复回传到飞书", func() bool {
		drv.mu.Lock()
		defer drv.mu.Unlock()
		return len(drv.replies) == 1 && drv.replies[0] == "今日发布全部绿灯通过。"
	})

	// 6. removeIMChannel 断开驱动并更新 imStatuses 为 disconnected
	if r := c.call(protocol.MethodRemoveIMChannel, map[string]any{"id": feishuCfg.ID, "bot": bot}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("removeIMChannel 失败: %+v", r)
	}
	drv.mu.Lock()
	stopped := drv.stopped
	drv.mu.Unlock()
	if !stopped {
		t.Fatalf("removeIMChannel 应停止原 IM 驱动")
	}
	snapAfter := c.call(protocol.MethodSnapshot, nil).Snapshot.Snapshot
	if len(snapAfter.IMStatuses) != 1 || snapAfter.IMStatuses[0].Status.State != protocol.IMStateDisconnected {
		t.Fatalf("removeIMChannel 后 imStatuses 应为 disconnected: %+v", snapAfter.IMStatuses)
	}
}

func TestM3SecretsAndASR(t *testing.T) {
	h := newM3Harness(t, false, "")
	c := h.dialUnix(protocol.ClientKindTool)

	// 订阅 WS 事件以捕获 speechRecognitionAvailable 广播
	wsSub := dialWS(t, "ws://"+h.srv.WebSocketAddr()+protocol.WebSocketPath)
	defer wsSub.close()
	wsSub.send(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "ios-1", Client: protocol.ClientKindMobile,
	})
	_, _ = wsSub.readUntilReply(0)
	wsSub.send(1, protocol.MethodSnapshot, nil)
	snapReply, _ := wsSub.readUntilReply(1)
	if snapReply.Snapshot.Snapshot.SpeechRecognitionAvailable {
		t.Fatalf("未配置密钥时 speechRecognitionAvailable 应为 false")
	}
	if !snapReply.Snapshot.Snapshot.SpeechAcceptsOggOpus {
		t.Fatalf("快照应声明 speechAcceptsOggOpus=true")
	}

	// 1. secretStatus 初始未配置
	st1 := c.call(protocol.MethodSecretStatus, map[string]any{"name": secrets.DeepSeekAPIKey})
	if st1.Kind != protocol.ReplyKindSecretStatus || st1.SecretStatus == nil || st1.SecretStatus.IsConfigured {
		t.Fatalf("初始 secretStatus 应未配置: %+v", st1)
	}

	// 2. setSecret 写入后，返回已配置并广播 speechRecognitionAvailable=true
	val := "sk-deepseek-mock-999"
	st2 := c.call(protocol.MethodSetSecret, map[string]any{"name": secrets.DeepSeekAPIKey, "value": val})
	if st2.Kind != protocol.ReplyKindSecretStatus || st2.SecretStatus == nil || !st2.SecretStatus.IsConfigured || st2.SecretStatus.Source == nil || *st2.SecretStatus.Source != secrets.SourceKeychain {
		t.Fatalf("setSecret 返回状态异常: %+v", st2)
	}
	evEnable := wsSub.read()
	if evEnable.Frame == nil || evEnable.Frame.Event == nil || evEnable.Frame.Event.Event != protocol.EventSpeechRecognitionAvailable {
		t.Fatalf("setSecret 应广播 speechRecognitionAvailable 事件: %+v", evEnable)
	}
	var srData protocol.SpeechRecognitionAvailableEventData
	_ = json.Unmarshal(evEnable.Frame.Event.Data, &srData)
	if !srData.SpeechRecognitionAvailable {
		t.Fatalf("事件载荷应为 speechRecognitionAvailable=true")
	}

	// 3. transcribeAudio 携带合法 WAV 调通 mock DeepSeek ASR
	wav := buildValidPCMWAV(16000, 1600)
	asrReply := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": wav})
	if asrReply.Kind != protocol.ReplyKindText || asrReply.Text == nil || *asrReply.Text != "你好，这是语音转写结果" {
		t.Fatalf("transcribeAudio 结果异常: %+v", asrReply)
	}
	if got := h.getLastAuth(); got != "Bearer sk-deepseek-mock-999" {
		t.Fatalf("ASR 请求未携带正确 Authorization 头: %q", got)
	}
	if name, partType := h.getLastUpload(); name != asr.UploadFileName || partType != asr.UploadWAVContentType {
		t.Fatalf("WAV 上传元信息不符: filename=%q content-type=%q", name, partType)
	}

	// 3'. transcribeAudio 携带 Swift 生成的 Ogg Opus 样本按 a.ogg + audio/ogg 上传
	ogg, err := os.ReadFile(filepath.Join("..", "asr", "testdata", "swift_opus.ogg"))
	if err != nil {
		t.Fatalf("读取 Ogg Opus 样本失败: %v", err)
	}
	oggReply := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": ogg})
	if oggReply.Kind != protocol.ReplyKindText || oggReply.Text == nil || *oggReply.Text != "你好，这是语音转写结果" {
		t.Fatalf("Ogg Opus transcribeAudio 结果异常: %+v", oggReply)
	}
	if name, partType := h.getLastUpload(); name != asr.UploadOggFileName || partType != asr.UploadOggContentType {
		t.Fatalf("Ogg 上传元信息不符: filename=%q content-type=%q", name, partType)
	}

	// 4. setSecret 传 nil 清除密钥 -> 广播 speechRecognitionAvailable=false，再转写报错
	st3 := c.call(protocol.MethodSetSecret, map[string]any{"name": secrets.DeepSeekAPIKey, "value": nil})
	if st3.Kind != protocol.ReplyKindSecretStatus || st3.SecretStatus == nil || st3.SecretStatus.IsConfigured {
		t.Fatalf("清除后 secretStatus 应为未配置: %+v", st3)
	}
	evDisable := wsSub.read()
	if evDisable.Frame == nil || evDisable.Frame.Event == nil || evDisable.Frame.Event.Event != protocol.EventSpeechRecognitionAvailable {
		t.Fatalf("清除密钥应广播 speechRecognitionAvailable 事件: %+v", evDisable)
	}
	_ = json.Unmarshal(evDisable.Frame.Event.Data, &srData)
	if srData.SpeechRecognitionAvailable {
		t.Fatalf("事件载荷应为 speechRecognitionAvailable=false")
	}

	asrFail := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": wav})
	if asrFail.Error == nil || !strings.Contains(asrFail.Error.Message, "未配置") {
		t.Fatalf("清除密钥后 transcribeAudio 应报错: %+v", asrFail)
	}
}

func TestM3TailnetToggleAndLogout(t *testing.T) {
	h := newM3Harness(t, false, "my-box-lulubot")
	c := h.dialUnix(protocol.ClientKindTool)

	// 初始为 disabled
	st0 := c.call(protocol.MethodTailnetStatus, nil)
	if st0.Kind != protocol.ReplyKindTailnetStatus || st0.TailnetStatus == nil || st0.TailnetStatus.State != protocol.TailnetStateDisabled {
		t.Fatalf("初始 tailnetStatus 应为 disabled: %+v", st0)
	}

	// 打开远程访问开关 -> 自动启动 tailnet 节点
	settings := protocol.DefaultServerSettings()
	settings.EnableRemoteAccess = true
	if r := c.call(protocol.MethodUpdateServerSettings, map[string]any{"settings": settings}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("updateServerSettings 失败: %+v", r)
	}
	st1 := c.call(protocol.MethodTailnetStatus, nil)
	if st1.Kind != protocol.ReplyKindTailnetStatus || st1.TailnetStatus == nil ||
		st1.TailnetStatus.State != protocol.TailnetStateRunning ||
		st1.TailnetStatus.DNSName == nil || *st1.TailnetStatus.DNSName != "my-box-lulubot.tail.ts.net" {
		t.Fatalf("开启远程访问后 tailnetStatus 应为 running: %+v", st1)
	}

	// tailnetLogout -> 注销并进入 needsLogin
	if r := c.call(protocol.MethodTailnetLogout, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("tailnetLogout 失败: %+v", r)
	}
	st2 := c.call(protocol.MethodTailnetStatus, nil)
	if st2.Kind != protocol.ReplyKindTailnetStatus || st2.TailnetStatus == nil || st2.TailnetStatus.State != protocol.TailnetStateNeedsLogin {
		t.Fatalf("tailnetLogout 后应进入 needsLogin: %+v", st2)
	}

	// 关闭远程访问开关 -> 自动停止节点回到 disabled
	settings.EnableRemoteAccess = false
	if r := c.call(protocol.MethodUpdateServerSettings, map[string]any{"settings": settings}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("关闭远程访问失败: %+v", r)
	}
	st3 := c.call(protocol.MethodTailnetStatus, nil)
	if st3.Kind != protocol.ReplyKindTailnetStatus || st3.TailnetStatus == nil || st3.TailnetStatus.State != protocol.TailnetStateDisabled {
		t.Fatalf("关闭远程访问后 tailnetStatus 应为 disabled: %+v", st3)
	}
}

func TestM3All55Methods(t *testing.T) {
	h := newM3Harness(t, true, "audit-lulubot")
	c := h.dialUnix(protocol.ClientKindTool)

	// Protocol v10 全部 57 个 RPC 方法清单（不含 stopServer / shutdown 在循环内触发退出，单独校验）
	all56 := []string{
		protocol.MethodHello,
		protocol.MethodSnapshot,
		protocol.MethodResume,
		protocol.MethodTaskHistory,
		protocol.MethodSearchMessages,
		protocol.MethodReadFile,
		protocol.MethodUploadFile,
		protocol.MethodReload,
		protocol.MethodMarkRead,
		protocol.MethodMarkUnread,
		protocol.MethodSetConversationPinned,
		protocol.MethodStopServer,
		protocol.MethodShutdown,
		protocol.MethodRefreshBotStates,
		protocol.MethodUpdateServerSettings,
		protocol.MethodUpdateBot,
		protocol.MethodDeleteBot,
		protocol.MethodResetBotContext,
		protocol.MethodSwitchBotAgent,
		protocol.MethodCreateLead,
		protocol.MethodMakeLead,
		protocol.MethodCreateBot,
		protocol.MethodUpdateAgent,
		protocol.MethodRemoveAgent,
		protocol.MethodStopSubagent,
		protocol.MethodTailnetStatus,
		protocol.MethodTailnetLogout,
		protocol.MethodTailnetPeers,
		protocol.MethodOpenInRex,
		protocol.MethodAnswerBlocked,
		protocol.MethodRespondToPermission,
		protocol.MethodSubmitSurfaceAction,
		protocol.MethodDismissSurface,
		protocol.MethodDispatchUserMessage,
		protocol.MethodRetryTask,
		protocol.MethodCancelTask,
		protocol.MethodStopConversation,
		protocol.MethodCreateThread,
		protocol.MethodCloseThread,
		protocol.MethodRenameThread,
		protocol.MethodRunScheduleNow,
		protocol.MethodToggleScheduleEnabled,
		protocol.MethodDeleteSchedule,
		protocol.MethodUpdateIMChannel,
		protocol.MethodRemoveIMChannel,
		protocol.MethodTestIMConnection,
		protocol.MethodMCPSession,
		protocol.MethodMCPCall,
		protocol.MethodHook,
		protocol.MethodStatusLine,
		protocol.MethodRefreshBotUsage,
		protocol.MethodMacResult,
		protocol.MethodTranscribeAudio,
		protocol.MethodSecretStatus,
		protocol.MethodSetSecret,
	}
	if len(all56) != 55 {
		t.Fatalf("Protocol v13 应精确包含 55 个方法, got %d", len(all56))
	}

	for _, method := range all56 {
		if method == protocol.MethodStopServer || method == protocol.MethodShutdown {
			continue
		}
		var params any
		if method == protocol.MethodHello {
			params = protocol.HelloParams{
				ProtocolVersion: protocol.Version,
				Build:           "audit",
				Client:          protocol.ClientKindTool,
			}
		}
		reply := c.call(method, params)
		if reply.Error != nil && (reply.Error.Code == protocol.ErrCodeNotImplemented || reply.Error.Code == protocol.ErrCodeUnknownMethod) {
			t.Errorf("方法 %q 仍返回 %s: %s", method, reply.Error.Code, reply.Error.Message)
		}
	}

	// 验证 stopServer 与 shutdown 也真实路由（触发 shutdown 退出）
	if r := c.call(protocol.MethodShutdown, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("shutdown 应返回 ok: %+v", r)
	}
	select {
	case <-h.srv.Done():
		if h.srv.StopReason() != transport.StopReasonShutdown {
			t.Fatalf("StopReason 应为 StopReasonShutdown, got %v", h.srv.StopReason())
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("shutdown 未触发服务退出")
	}

	// ForceEnableTailnet=true 启动时自动拉起 tailnet，Stop 后应停止
	h.eng.Stop()
	h.tailnetCtrl.mu.Lock()
	startedCnt := len(h.tailnetCtrl.startCalls)
	stoppedCnt := h.tailnetCtrl.stopCalls
	h.tailnetCtrl.mu.Unlock()
	if startedCnt == 0 || stoppedCnt == 0 {
		t.Fatalf("ForceEnableTailnet 启动与 Stop 生命周期未触发: start=%d stop=%d", startedCnt, stoppedCnt)
	}
}

func TestM3SpeechProviderSettings(t *testing.T) {
	h := newM3Harness(t, false, "")
	c := h.dialUnix(protocol.ClientKindTool)

	wsSub := dialWS(t, "ws://"+h.srv.WebSocketAddr()+protocol.WebSocketPath)
	defer wsSub.close()
	wsSub.send(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "ios-1", Client: protocol.ClientKindMobile,
	})
	_, _ = wsSub.readUntilReply(0)
	wsSub.send(1, protocol.MethodSnapshot, nil)
	_, _ = wsSub.readUntilReply(1)

	const magpieKey = "sk-magpie-speech-123"
	const deepseekKey = "sk-deepseek-speech-456"

	// 启用 Magpie 扩展并切到 Magpie 提供商：无需 API Key 即可用并广播。
	settings := protocol.DefaultServerSettings()
	settings.SpeechToTextProvider = protocol.SpeechProviderMagpie
	settings.MagpieEnabled = true
	settings.MagpieBaseURL = h.asrServer.URL + "/magpie"
	settings.DeepSeekBaseURL = h.asrServer.URL + "/deepseek/v1"
	if r := c.call(protocol.MethodUpdateServerSettings, map[string]any{"settings": settings}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("updateServerSettings 失败: %+v", r)
	}
	var srData protocol.SpeechRecognitionAvailableEventData
	readSpeechAvailableEvent(t, wsSub, &srData)
	if !srData.SpeechRecognitionAvailable {
		t.Fatalf("事件载荷应为 speechRecognitionAvailable=true: %+v", srData)
	}

	wav := buildValidPCMWAV(16000, 3200)
	asrReply := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": wav})
	if asrReply.Kind != protocol.ReplyKindText || asrReply.Text == nil || *asrReply.Text != "你好，这是语音转写结果" {
		t.Fatalf("Magpie 提供商转写结果异常: %+v", asrReply)
	}
	if got := h.getLastAuth(); got != "" {
		t.Fatalf("Magpie 未配置 Key 时不应带 Authorization: %q", got)
	}
	if got := h.getLastPath(); got != "/magpie/v1/audio/transcriptions" {
		t.Fatalf("Magpie 应使用扩展的 Base URL，实际路径=%q", got)
	}

	// 配置 Magpie 可选 API Key 后按 Bearer 发送。
	if st := c.call(protocol.MethodSetSecret, map[string]any{"name": secrets.MagpieAPIKey, "value": magpieKey}); st.Kind != protocol.ReplyKindSecretStatus || st.SecretStatus == nil || !st.SecretStatus.IsConfigured {
		t.Fatalf("setSecret 写入 Magpie Key 失败: %+v", st)
	}
	if reply := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": wav}); reply.Kind != protocol.ReplyKindText || reply.Text == nil {
		t.Fatalf("Magpie 带可选 Key 转写失败: %+v", reply)
	}
	if got := h.getLastAuth(); got != "Bearer "+magpieKey {
		t.Fatalf("Magpie 应携带自己的 Key: %q", got)
	}

	// 切回 DeepSeek：未配置 Key 时不可用；配置后可用且使用 DeepSeek 扩展的 Base URL。
	settings.SpeechToTextProvider = protocol.SpeechProviderDeepSeek
	if r := c.call(protocol.MethodUpdateServerSettings, map[string]any{"settings": settings}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("切回 DeepSeek 失败: %+v", r)
	}
	srData = protocol.SpeechRecognitionAvailableEventData{}
	readSpeechAvailableEvent(t, wsSub, &srData)
	if srData.SpeechRecognitionAvailable {
		t.Fatalf("切回 DeepSeek 未配置 Key 时应不可用")
	}
	if st := c.call(protocol.MethodSetSecret, map[string]any{"name": secrets.DeepSeekAPIKey, "value": deepseekKey}); st.Kind != protocol.ReplyKindSecretStatus || st.SecretStatus == nil || !st.SecretStatus.IsConfigured {
		t.Fatalf("setSecret 写入 DeepSeek Key 失败: %+v", st)
	}
	srData = protocol.SpeechRecognitionAvailableEventData{}
	readSpeechAvailableEvent(t, wsSub, &srData)
	if !srData.SpeechRecognitionAvailable {
		t.Fatalf("配置 DeepSeek Key 后应可用")
	}
	if reply := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": wav}); reply.Kind != protocol.ReplyKindText || reply.Text == nil {
		t.Fatalf("DeepSeek 提供商转写失败: %+v", reply)
	}
	if got := h.getLastAuth(); got != "Bearer "+deepseekKey {
		t.Fatalf("DeepSeek 应携带 DeepSeek Key: %q", got)
	}
	if got := h.getLastPath(); got != "/deepseek/v1/tools/asr" {
		t.Fatalf("DeepSeek 应使用扩展的 Base URL，实际路径=%q", got)
	}

	// 再切回 Magpie：扩展配置与 Magpie Key 都还在，无需重填即可继续转写。
	settings.SpeechToTextProvider = protocol.SpeechProviderMagpie
	if r := c.call(protocol.MethodUpdateServerSettings, map[string]any{"settings": settings}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("切回 Magpie 失败: %+v", r)
	}
	if reply := c.call(protocol.MethodTranscribeAudio, map[string]any{"audio": wav}); reply.Kind != protocol.ReplyKindText || reply.Text == nil {
		t.Fatalf("切回 Magpie 后转写失败: %+v", reply)
	}
	if got := h.getLastAuth(); got != "Bearer "+magpieKey {
		t.Fatalf("切回 Magpie 后应携带 Magpie Key: %q", got)
	}
	if got := h.getLastPath(); got != "/magpie/v1/audio/transcriptions" {
		t.Fatalf("切回 Magpie 后应使用 Magpie 扩展 Base URL，实际路径=%q", got)
	}

	// 关闭 Magpie 扩展后回落为不可用并广播。
	settings.MagpieEnabled = false
	if r := c.call(protocol.MethodUpdateServerSettings, map[string]any{"settings": settings}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("关闭 Magpie 扩展失败: %+v", r)
	}
	srData = protocol.SpeechRecognitionAvailableEventData{}
	readSpeechAvailableEvent(t, wsSub, &srData)
	if srData.SpeechRecognitionAvailable {
		t.Fatalf("关闭 Magpie 扩展后应不可用")
	}
}

// readSpeechAvailableEvent 跳过其它广播事件，读取下一条 speechRecognitionAvailable 并解析载荷。
func readSpeechAvailableEvent(t *testing.T, ws *wsTestClient, out *protocol.SpeechRecognitionAvailableEventData) {
	t.Helper()
	for i := 0; i < 8; i++ {
		ev := ws.read()
		if ev.Frame == nil || ev.Frame.Event == nil {
			t.Fatalf("读取事件失败: %+v", ev)
		}
		if ev.Frame.Event.Event != protocol.EventSpeechRecognitionAvailable {
			continue
		}
		if err := json.Unmarshal(ev.Frame.Event.Data, out); err != nil {
			t.Fatalf("解析 speechRecognitionAvailable 载荷失败: %v", err)
		}
		return
	}
	t.Fatal("未收到 speechRecognitionAvailable 事件")
}
