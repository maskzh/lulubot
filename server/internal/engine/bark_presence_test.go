package engine

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/notify"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// TestBarkPresenceSuppressionAndDisconnect 验证统一前台活跃抑制规则及断连清理。
func TestBarkPresenceSuppressionAndDisconnect(t *testing.T) {
	var mu sync.Mutex
	var received []notify.BarkPayload
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p notify.BarkPayload
		_ = json.NewDecoder(r.Body).Decode(&p)
		mu.Lock()
		received = append(received, p)
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	st := mustOpenTestStore(t, t.TempDir())
	eng := New(st, Options{
		Build:                "bark-test",
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		BarkSender:           notify.NewBarkSender(srv.Client()),
		Secrets:              secrets.New(secrets.NewMemoryStore(map[string]string{secrets.BarkPushURL: srv.URL + "/devKey123"}), nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动引擎失败: %v", err)
	}
	defer eng.Stop()

	// 开启 Bark 推送
	settings := protocol.DefaultServerSettings()
	settings.BarkPushEnabled = true
	eng.doSync(func() {
		eng.updateServerSettingsLocked(settings)
	})

	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建测试 Bot 失败: %v", err)
	}

	countPayloads := func() int {
		mu.Lock()
		defer mu.Unlock()
		return len(received)
	}
	waitPayloads := func(want int) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if countPayloads() == want {
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		t.Fatalf("等待 Bark 推送数达到 %d 超时，当前 %d", want, countPayloads())
	}

	triggerNotify := func(text string) {
		eng.doSync(func() {
			s := text
			eng.notifyLocked(bot, protocol.BotNotificationKind{
				Kind:    protocol.NotifyKindReply,
				Summary: &s,
			}, nil)
		})
	}

	// 1. 无客户端在线 -> 应推送
	triggerNotify("无客户端")
	waitPayloads(1)

	// 2. macOS 在前台且聚焦目标会话 -> 应抑制
	eng.doSync(func() {
		eng.clientPresences[101] = clientPresence{
			Platform:              protocol.ClientPlatformMacOS,
			IsActive:              true,
			FocusedConversationID: bot.ID,
		}
	})
	triggerNotify("macOS 正在看")
	time.Sleep(100 * time.Millisecond)
	if countPayloads() != 1 {
		t.Fatalf("macOS 聚焦目标会话时应抑制 Bark，实际收到 %d", countPayloads())
	}

	// 3. macOS 在前台即使聚焦其他会话也遵循统一规则抑制
	eng.doSync(func() {
		eng.clientPresences[101] = clientPresence{
			Platform:              protocol.ClientPlatformMacOS,
			IsActive:              true,
			FocusedConversationID: "other-bot",
		}
	})
	triggerNotify("macOS 看别的会话")
	time.Sleep(100 * time.Millisecond)
	if countPayloads() != 1 {
		t.Fatalf("macOS 任意前台活跃态都应抑制 Bark，实际收到 %d", countPayloads())
	}

	// 4. macOS 退到后台 -> 恢复推送
	eng.doSync(func() {
		eng.clientPresences[101] = clientPresence{
			Platform:              protocol.ClientPlatformMacOS,
			IsActive:              false,
			FocusedConversationID: bot.ID,
		}
	})
	triggerNotify("macOS 在后台")
	waitPayloads(2)

	// 5. iOS 在前台活跃（即使未聚焦该会话）-> 应抑制
	eng.doSync(func() {
		eng.clientPresences[202] = clientPresence{
			Platform:              protocol.ClientPlatformIOS,
			IsActive:              true,
			FocusedConversationID: "",
		}
	})
	triggerNotify("iOS 在前台")
	time.Sleep(100 * time.Millisecond)
	if countPayloads() != 2 {
		t.Fatalf("iOS 在前台时应抑制 Bark，实际收到 %d", countPayloads())
	}

	// 6. iOS 连接断开自动清理 presence -> 恢复推送
	eng.HandleDisconnect(202)
	triggerNotify("iOS 已断开")
	waitPayloads(3)
}

// TestBarkProjectNotificationPayload 验证项目会话的 Bark 标题、分组与深链路由，以及非项目会话兼容行为。
func TestBarkProjectNotificationPayload(t *testing.T) {
	var mu sync.Mutex
	var received []notify.BarkPayload
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p notify.BarkPayload
		_ = json.NewDecoder(r.Body).Decode(&p)
		mu.Lock()
		received = append(received, p)
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	st := mustOpenTestStore(t, t.TempDir())
	eng := New(st, Options{
		Build:                "bark-project-test",
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		BarkSender:           notify.NewBarkSender(srv.Client()),
		Secrets:              secrets.New(secrets.NewMemoryStore(map[string]string{secrets.BarkPushURL: srv.URL + "/devKey123"}), nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动引擎失败: %v", err)
	}
	defer eng.Stop()
	settings := protocol.DefaultServerSettings()
	settings.BarkPushEnabled = true
	eng.doSync(func() { eng.updateServerSettingsLocked(settings) })

	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建测试 Bot 失败: %v", err)
	}
	projectRes, err := eng.createProject(createProjectParams{Name: "龙虾项目", LeadBotID: &bot.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	projectID := projectRes.Project.ID
	projectThread, err := eng.createThread(bot.ID, "修复通知", nil, &projectID)
	if err != nil {
		t.Fatalf("创建项目会话失败: %v", err)
	}
	privateThread, err := eng.createThread(bot.ID, "私聊会话", nil, nil)
	if err != nil {
		t.Fatalf("创建私聊会话失败: %v", err)
	}

	payloads := func() []notify.BarkPayload {
		mu.Lock()
		defer mu.Unlock()
		return append([]notify.BarkPayload{}, received...)
	}
	waitCount := func(want int) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if len(payloads()) >= want {
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		t.Fatalf("等待 Bark 推送数达到 %d 超时，当前 %d", want, len(payloads()))
	}
	summary := "已完成"
	questionTitle := "选哪个方案"

	// 1. 项目会话普通回复：项目名 · Bot 名，副标题为会话标题，按项目归组
	eng.doSync(func() {
		eng.notifyLocked(bot, protocol.BotNotificationKind{Kind: protocol.NotifyKindReply, Summary: &summary}, &projectThread.ID)
	})
	waitCount(1)
	got := payloads()[0]
	if got.Title != "龙虾项目 · "+bot.Name || got.Subtitle != "修复通知" || got.Group != projectID {
		t.Fatalf("项目回复标题/副标题/分组不符: %+v", got)
	}
	wantURL := "lulubot://open?conversation=" + url.QueryEscape(projectThread.ID) + "&project=" + url.QueryEscape(projectID)
	if got.URL != wantURL {
		t.Fatalf("项目回复深链不符: got=%q want=%q", got.URL, wantURL)
	}

	// 2. 项目会话状态类通知：保留状态副标题
	eng.doSync(func() {
		eng.notifyLocked(bot, protocol.BotNotificationKind{Kind: protocol.NotifyKindQuestion, Title: &questionTitle}, &projectThread.ID)
	})
	waitCount(2)
	got = payloads()[1]
	if got.Title != "龙虾项目 · "+bot.Name || got.Subtitle != "需要你回答" || got.Group != projectID {
		t.Fatalf("项目阻塞提问载荷不符: %+v", got)
	}

	// 3. 非项目会话保持旧行为：仅 conversation 深链、按会话键归组
	eng.doSync(func() {
		eng.notifyLocked(bot, protocol.BotNotificationKind{Kind: protocol.NotifyKindReply, Summary: &summary}, &privateThread.ID)
	})
	waitCount(3)
	got = payloads()[2]
	if got.Title != bot.Name+" · 私聊会话" || got.Subtitle != "" || got.Group != privateThread.ID {
		t.Fatalf("非项目会话载荷不符: %+v", got)
	}
	if got.URL != "lulubot://open?conversation="+url.QueryEscape(privateThread.ID) {
		t.Fatalf("非项目会话深链不符: %q", got.URL)
	}
}

// TestBlockingSurfaceNotifyRoutesProjectThread 验证阻塞交互卡片通知携带项目会话 ID 并生成项目深链。
func TestBlockingSurfaceNotifyRoutesProjectThread(t *testing.T) {
	var mu sync.Mutex
	var received []notify.BarkPayload
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p notify.BarkPayload
		_ = json.NewDecoder(r.Body).Decode(&p)
		mu.Lock()
		received = append(received, p)
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	st := mustOpenTestStore(t, t.TempDir())
	eng := New(st, Options{
		Build:                "bark-surface-test",
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		BarkSender:           notify.NewBarkSender(srv.Client()),
		Secrets:              secrets.New(secrets.NewMemoryStore(map[string]string{secrets.BarkPushURL: srv.URL + "/devKey123"}), nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动引擎失败: %v", err)
	}
	defer eng.Stop()
	settings := protocol.DefaultServerSettings()
	settings.BarkPushEnabled = true
	eng.doSync(func() { eng.updateServerSettingsLocked(settings) })

	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建测试 Bot 失败: %v", err)
	}
	projectRes, err := eng.createProject(createProjectParams{Name: "龙虾项目", LeadBotID: &bot.ID})
	if err != nil {
		t.Fatalf("创建项目失败: %v", err)
	}
	projectID := projectRes.Project.ID
	thread, err := eng.createThread(bot.ID, "发布确认", nil, &projectID)
	if err != nil {
		t.Fatalf("创建项目会话失败: %v", err)
	}
	now := protocol.NowTimestamp()
	title := "确认发布"
	if err := st.UpsertSurface(protocol.BotSurface{
		ID: "sf-project", BotID: bot.ID, ThreadID: thread.ID, Generation: 1,
		Mode: protocol.SurfaceModeBlocking, Status: protocol.SurfaceStatusActive,
		Title: &title, CreatedAt: now, UpdatedAt: now,
	}); err != nil {
		t.Fatalf("写入阻塞卡片失败: %v", err)
	}
	eng.doSync(func() { eng.reloadSurfacesLocked(false) })

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(received)
		mu.Unlock()
		if n == 1 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	mu.Lock()
	if len(received) != 1 {
		mu.Unlock()
		t.Fatalf("阻塞卡片应触发 1 次 Bark 推送，实际 %d", len(received))
	}
	got := received[0]
	mu.Unlock()
	wantURL := "lulubot://open?conversation=" + url.QueryEscape(thread.ID) + "&project=" + url.QueryEscape(projectID)
	if got.Title != "龙虾项目 · "+bot.Name || got.Subtitle != "需要你回答" || got.Body != title || got.Group != projectID || got.URL != wantURL {
		t.Fatalf("阻塞卡片项目通知载荷不符: %+v（期望 URL=%s）", got, wantURL)
	}
}

// TestProactivePostNotifiesOnceAndTestBarkPushRPC 验证主动 Post 仅触发一次 proactivePost 通知与 testBarkPush RPC。
func TestProactivePostNotifiesOnceAndTestBarkPushRPC(t *testing.T) {
	var mu sync.Mutex
	var received []notify.BarkPayload
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p notify.BarkPayload
		_ = json.NewDecoder(r.Body).Decode(&p)
		mu.Lock()
		received = append(received, p)
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	st := mustOpenTestStore(t, t.TempDir())
	eng := New(st, Options{
		Build:                "bark-post-test",
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		BarkSender:           notify.NewBarkSender(srv.Client()),
		Secrets:              secrets.New(secrets.NewMemoryStore(map[string]string{secrets.BarkPushURL: srv.URL + "/savedKey"}), nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动引擎失败: %v", err)
	}
	defer eng.Stop()

	settings := protocol.DefaultServerSettings()
	settings.BarkPushEnabled = true
	eng.doSync(func() {
		eng.updateServerSettingsLocked(settings)
	})

	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建测试 Bot 失败: %v", err)
	}

	// 1. 主动 Post（不带 taskID）应只触发一次 proactivePost 通知（不会同时触发 reply）
	backend := &engineMCPBackend{eng: eng}
	caller := installTestThreadCaller(t, eng, bot.ID)
	if _, err := backend.Post(context.Background(), caller, "", "今日早报内容", "定时任务 · 早报"); err != nil {
		t.Fatalf("主动 Post 失败: %v", err)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(received)
		mu.Unlock()
		if n >= 1 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	// 稍等确认没有重复推送
	time.Sleep(100 * time.Millisecond)

	mu.Lock()
	if len(received) != 1 {
		mu.Unlock()
		t.Fatalf("主动 Post 应仅触发 1 次 Bark 推送，实际 %d 次", len(received))
	}
	got := received[0]
	mu.Unlock()
	if got.Subtitle != "定时任务 · 早报" || got.Body != "今日早报内容" || got.Level != "active" {
		t.Fatalf("主动 Post Bark 载荷不符: %+v", got)
	}

	// 2. testBarkPush RPC：未传 url 时回退已保存的 barkPushURL
	reply, reason := eng.HandleRequest(nil, protocol.ClientFrame{
		ID:     1,
		Method: protocol.MethodTestBarkPush,
		Params: json.RawMessage(`{}`),
	})
	if reason != transport.StopReasonNone || reply == nil || reply.Error != nil {
		t.Fatalf("testBarkPush 回退已保存地址应成功: reply=%+v", reply)
	}

	// 3. testBarkPush RPC：传入非法 URL 应报错
	badReply, _ := eng.HandleRequest(nil, protocol.ClientFrame{
		ID:     2,
		Method: protocol.MethodTestBarkPush,
		Params: json.RawMessage(`{"url":"not-a-url"}`),
	})
	if badReply == nil || badReply.Error == nil {
		t.Fatalf("非法 url 应返回错误")
	}
}

// blockingBarkSecretStore 对指定密钥名的读取阻塞到 release 关闭，用于验证密钥读取不占用引擎主循环。
type blockingBarkSecretStore struct {
	mu        sync.Mutex
	values    map[string]string
	blockName string
	block     <-chan struct{}
}

func (s *blockingBarkSecretStore) StoredValue(name string) (string, bool, error) {
	if name == s.blockName {
		<-s.block
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	v, ok := s.values[name]
	return v, ok, nil
}

func (s *blockingBarkSecretStore) StoreValue(name string, value *string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if value == nil {
		delete(s.values, name)
	} else {
		s.values[name] = *value
	}
	return nil
}

// TestBarkDispatchReadsSecretsOffEngineLoop 验证 Bark 推送读取密钥（钥匙串可能阻塞）不在引擎锁内执行。
func TestBarkDispatchReadsSecretsOffEngineLoop(t *testing.T) {
	var mu sync.Mutex
	received := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var p notify.BarkPayload
		_ = json.NewDecoder(r.Body).Decode(&p)
		mu.Lock()
		received++
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	release := make(chan struct{})
	var releaseOnce sync.Once
	releaseNow := func() { releaseOnce.Do(func() { close(release) }) }
	defer releaseNow()

	st := mustOpenTestStore(t, t.TempDir())
	eng := New(st, Options{
		Build:                "bark-secret-lock-test",
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		BarkSender:           notify.NewBarkSender(srv.Client()),
		Secrets: secrets.New(&blockingBarkSecretStore{
			values:    map[string]string{secrets.BarkPushURL: srv.URL + "/devKey123"},
			blockName: secrets.BarkPushURL,
			block:     release,
		}, nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("启动引擎失败: %v", err)
	}
	defer eng.Stop()

	settings := protocol.DefaultServerSettings()
	settings.BarkPushEnabled = true
	eng.doSync(func() {
		eng.updateServerSettingsLocked(settings)
	})
	bot, err := eng.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatalf("创建测试 Bot 失败: %v", err)
	}

	done := make(chan struct{})
	go func() {
		eng.doSync(func() {
			s := "密钥读取不应阻塞"
			eng.notifyLocked(bot, protocol.BotNotificationKind{
				Kind:    protocol.NotifyKindReply,
				Summary: &s,
			}, nil)
		})
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(600 * time.Millisecond):
		releaseNow()
		t.Fatal("notifyLocked 在引擎锁内等待密钥存储读取")
	}

	releaseNow()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := received
		mu.Unlock()
		if n == 1 {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	t.Fatalf("释放密钥读取后应收到 1 条 Bark 推送，实际 %d", received)
}
