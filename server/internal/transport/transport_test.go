package transport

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
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

func TestEventLogRingBufferAndResume(t *testing.T) {
	// 小预算触发淘汰
	log := NewEventLog(180)
	c0 := log.Cursor()
	if c0.Seq != 0 || c0.Epoch == "" {
		t.Fatalf("初始游标异常: %+v", c0)
	}

	var cursors []protocol.EventCursor
	for i := 0; i < 6; i++ {
		ev, err := protocol.NewEngineEvent(protocol.EventToast, protocol.ToastEventData{
			Message: strings.Repeat("x", 40),
		})
		if err != nil {
			t.Fatalf("构造事件失败: %v", err)
		}
		_, cur, err := log.Append(ev)
		if err != nil {
			t.Fatalf("Append 失败: %v", err)
		}
		cursors = append(cursors, cur)
	}

	// 最早游标已被淘汰，应返回 false
	if _, ok := log.EventsAfter(c0); ok {
		t.Fatalf("已淘汰游标 c0 应返回 ok=false")
	}
	// 错误 epoch 应返回 false
	if _, ok := log.EventsAfter(protocol.EventCursor{Epoch: "wrong", Seq: 5}); ok {
		t.Fatalf("错误 epoch 应返回 ok=false")
	}
	// 最近未淘汰游标可补发剩余事件
	missed, ok := log.EventsAfter(cursors[4])
	if !ok || len(missed) != 1 {
		t.Fatalf("从第 5 条补发应得到 1 条事件: ok=%v len=%d", ok, len(missed))
	}
	// 最新游标补发返回空切片且 ok=true
	empty, ok := log.EventsAfter(cursors[5])
	if !ok || len(empty) != 0 {
		t.Fatalf("最新游标补发应返回空切片: ok=%v len=%d", ok, len(empty))
	}
}

type stubHandler struct {
	build string
}

func (h *stubHandler) HandleHello(_ *Conn, _ int, _ protocol.HelloParams) protocol.EngineReply {
	return protocol.HelloReply(protocol.Version, h.build)
}

func (h *stubHandler) HandleRequest(_ *Conn, _ protocol.ClientFrame) (*protocol.EngineReply, StopReason) {
	ok := protocol.OKReply()
	return &ok, StopReasonNone
}

func (h *stubHandler) HandleDisconnect(_ uint64) {}

func TestServerAuth(t *testing.T) {
	dir := t.TempDir()
	sock := filepath.Join(dir, "run", "server.sock")

	srv := NewServer(ServerConfig{
		SocketPath: sock,
		ListenAddr: "127.0.0.1:0",
		Token:      "secret-token",
		Build:      "test-build",
		Handler:    &stubHandler{build: "test-build"},
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	defer srv.Close()

	// 同路径启动第二个实例必须因单实例锁失败
	srv2 := NewServer(ServerConfig{SocketPath: sock, Build: "b2"})
	if err := srv2.Start(); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("重复启动应返回 ErrAlreadyRunning, got %v", err)
	}

	// 普通 HTTP 请求非 /generated-content/ 返回 426
	httpResp, err := http.Get("http://" + srv.WebSocketAddr() + "/v1")
	if err != nil {
		t.Fatalf("GET /v1 失败: %v", err)
	}
	_ = httpResp.Body.Close()
	if httpResp.StatusCode != http.StatusUpgradeRequired {
		t.Fatalf("非升级 GET /v1 应返回 426, got %d", httpResp.StatusCode)
	}

	wsURL := "ws://" + srv.WebSocketAddr() + protocol.WebSocketPath
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. 远程未握手发送 snapshot 返回 unauthenticated 并断开
	c1, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	snapFrame, _ := protocol.NewClientFrame(1, protocol.MethodSnapshot, nil)
	rawSnap, _ := json.Marshal(snapFrame)
	if err := c1.Write(ctx, websocket.MessageText, rawSnap); err != nil {
		t.Fatalf("发送未握手帧失败: %v", err)
	}
	_, respBytes, err := c1.Read(ctx)
	if err != nil {
		t.Fatalf("读取未握手错误应答失败: %v", err)
	}
	inbound, err := protocol.DecodeServerFrame(respBytes)
	if err != nil || inbound.Frame == nil || inbound.Frame.Reply.Error == nil || inbound.Frame.Reply.Error.Code != protocol.ErrCodeUnauthenticated {
		t.Fatalf("应返回 unauthenticated: %s", respBytes)
	}
	// 服务端应随后关闭连接
	if _, _, err := c1.Read(ctx); err == nil {
		t.Fatalf("未握手拦截后应断开连接")
	}

	// 2. v11 客户端连接 v12 服务端返回 protocol_mismatch、升级提示并断开连接
	c2, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	badVer, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version - 1,
		Build:           "old",
		Client:          protocol.ClientKindMobile,
	})
	rawBadVer, _ := json.Marshal(badVer)
	_ = c2.Write(ctx, websocket.MessageText, rawBadVer)
	_, respBytes, err = c2.Read(ctx)
	if err != nil {
		t.Fatalf("读取版本错误应答失败: %v", err)
	}
	inbound, _ = protocol.DecodeServerFrame(respBytes)
	if inbound.Frame == nil || inbound.Frame.Reply.Error == nil || inbound.Frame.Reply.Error.Code != protocol.ErrCodeProtocolMismatch {
		t.Fatalf("应返回 protocol_mismatch: %s", respBytes)
	}
	if !strings.Contains(inbound.Frame.Reply.Error.Message, "请升级客户端") {
		t.Fatalf("protocol_mismatch 应包含客户端升级提示: %s", respBytes)
	}
	if _, _, err := c2.Read(ctx); err == nil {
		t.Fatalf("协议版本不一致后应断开连接且不进入降级模式")
	}

	// 3. 错误 token 返回 unauthorized
	c3, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	wrongTok := "bad"
	badTokFrame, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           "client",
		Client:          protocol.ClientKindMobile,
		Token:           &wrongTok,
	})
	rawBadTok, _ := json.Marshal(badTokFrame)
	_ = c3.Write(ctx, websocket.MessageText, rawBadTok)
	_, respBytes, err = c3.Read(ctx)
	if err != nil {
		t.Fatalf("读取 token 错误应答失败: %v", err)
	}
	inbound, _ = protocol.DecodeServerFrame(respBytes)
	if inbound.Frame == nil || inbound.Frame.Reply.Error == nil || inbound.Frame.Reply.Error.Code != protocol.ErrCodeUnauthorized {
		t.Fatalf("错误 token 应返回 unauthorized: %s", respBytes)
	}

	// 4. 正确 token 握手成功
	c4, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	defer c4.Close(websocket.StatusNormalClosure, "")
	goodTok := "secret-token"
	okHello, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           "client",
		Client:          protocol.ClientKindMobile,
		Token:           &goodTok,
	})
	rawGood, _ := json.Marshal(okHello)
	_ = c4.Write(ctx, websocket.MessageText, rawGood)
	_, respBytes, err = c4.Read(ctx)
	if err != nil {
		t.Fatalf("读取握手成功应答失败: %v", err)
	}
	inbound, _ = protocol.DecodeServerFrame(respBytes)
	if inbound.Frame == nil || inbound.Frame.Reply.Kind != protocol.ReplyKindHello || inbound.Frame.Reply.Hello.ProtocolVersion != protocol.Version {
		t.Fatalf("正确 token 应握手成功: %s", respBytes)
	}
}

func TestMacInvokeAndMCP(t *testing.T) {
	dir := t.TempDir()
	sock := filepath.Join(dir, "s.sock")
	mcpPort := 0

	srv := NewServer(ServerConfig{
		SocketPath:       sock,
		Build:            "test-mac",
		Handler:          &stubHandler{build: "test-mac"},
		MCPPort:          &mcpPort,
		MCPRunDir:        dir,
		MacInvokeTimeout: 300 * time.Millisecond,
		MCPHandler: func(_ context.Context, botID, _ string) *mcp.ServerSpec {
			return &mcp.ServerSpec{
				Name:         mcp.ServerName,
				Instructions: "bot:" + botID,
				ToolsJSON:    "[]",
			}
		},
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	defer srv.Close()

	// 1. 验证 MCP HTTP 监听与 mcp-token 文件持久化
	if srv.MCPPort() <= 0 || srv.MCPToken() == "" {
		t.Fatalf("MCP HTTP 未正确启动: port=%d token=%q", srv.MCPPort(), srv.MCPToken())
	}
	tokBytes, err := os.ReadFile(filepath.Join(dir, "mcp-token"))
	if err != nil || strings.TrimSpace(string(tokBytes)) != srv.MCPToken() {
		t.Fatalf("mcp-token 落盘不符: err=%v got=%q want=%q", err, string(tokBytes), srv.MCPToken())
	}
	httpReq, _ := http.NewRequest(http.MethodPost, "http://"+srv.MCPAddr()+"/mcp/bot-abc", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}`))
	httpReq.Header.Set("Authorization", "Bearer "+srv.MCPToken())
	httpResp, err := http.DefaultClient.Do(httpReq)
	if err != nil {
		t.Fatalf("MCP HTTP 请求失败: %v", err)
	}
	body, _ := io.ReadAll(httpResp.Body)
	_ = httpResp.Body.Close()
	if httpResp.StatusCode != http.StatusOK || !strings.Contains(string(body), "bot:bot-abc") {
		t.Fatalf("MCP HTTP 应答不符: code=%d body=%s", httpResp.StatusCode, body)
	}

	// 2. 无 App 在线时 InvokeMac 立即返回 ErrNoMacProvider
	if _, err := srv.InvokeMac(context.Background(), protocol.SystemActionRequest{Action: "clipboard_read"}); !errors.Is(err, ErrNoMacProvider) {
		t.Fatalf("无 App 在线应返回 ErrNoMacProvider, got %v", err)
	}

	// 3. 连接两个 App 客户端，验证最近连上者优先承接 invoke
	dialApp := func() (net.Conn, *bufio.Reader) {
		nc, err := net.DialTimeout("unix", sock, 2*time.Second)
		if err != nil {
			t.Fatalf("连接 Unix Socket 失败: %v", err)
		}
		rd := bufio.NewReader(nc)
		hello, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
			ProtocolVersion: protocol.Version, Build: "app-1", Client: protocol.ClientKindApp,
		})
		raw, _ := json.Marshal(hello)
		_, _ = nc.Write(append(raw, '\n'))
		if _, err := rd.ReadBytes('\n'); err != nil {
			t.Fatalf("读取 hello 应答失败: %v", err)
		}
		return nc, rd
	}

	app1, _ := dialApp()
	defer app1.Close()
	app2, rd2 := dialApp()
	defer app2.Close()

	// 在后台响应 app2 收到的 invoke 帧
	errCh := make(chan error, 1)
	go func() {
		line, err := rd2.ReadBytes('\n')
		if err != nil {
			errCh <- err
			return
		}
		in, err := protocol.DecodeServerFrame(bytes.TrimSpace(line))
		if err != nil || in.Frame == nil || in.Frame.Kind != protocol.ServerFrameInvoke {
			errCh <- errors.New("未收到 invoke 帧")
			return
		}
		resFrame, _ := protocol.NewClientFrame(1, protocol.MethodMacResult, protocol.SystemActionResponse{
			ID:     in.Frame.Invoke.ID,
			OK:     true,
			Output: "copied-text",
		})
		raw, _ := json.Marshal(resFrame)
		_, err = app2.Write(append(raw, '\n'))
		errCh <- err
	}()

	resp, err := srv.InvokeMac(context.Background(), protocol.SystemActionRequest{Action: "clipboard_read"})
	if err != nil {
		t.Fatalf("InvokeMac 失败: %v", err)
	}
	if !resp.OK || resp.Output != "copied-text" {
		t.Fatalf("InvokeMac 结果不符: %+v", resp)
	}
	if err := <-errCh; err != nil {
		t.Fatalf("模拟 App 回传失败: %v", err)
	}

	// 4. App 不回传时按超时返回 ErrMacInvokeTimeout
	_, err = srv.InvokeMac(context.Background(), protocol.SystemActionRequest{Action: "open_in_rex"})
	if !errors.Is(err, ErrMacInvokeTimeout) {
		t.Fatalf("未回传应超时返回 ErrMacInvokeTimeout, got %v", err)
	}
}

func TestServerHTTPHandlerReuse(t *testing.T) {
	root := t.TempDir()
	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	html := "<html><body>via-tsnet-handler</body></html>"
	if _, err := st.GeneratedContentStore().PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:    "card",
		Title: "Card",
		HTML:  &html,
	}); err != nil {
		t.Fatalf("发布 Artifact 失败: %v", err)
	}

	// 不配置 ListenAddr，仅将 HTTPHandler() 挂载到外部 HTTP 服务器（模拟内嵌 tsnet :443）
	srv := NewServer(ServerConfig{
		SocketPath:            filepath.Join(root, "s.sock"),
		Build:                 "reuse-test",
		GeneratedContentStore: st.GeneratedContentStore(),
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	defer srv.Close()

	ts := httptest.NewServer(srv.HTTPHandler())
	defer ts.Close()

	// 1. 生成内容 /generated-content/ 路由正常提供服务，旧 /a/ 前缀返回 426
	resp, err := http.Get(ts.URL + "/generated-content/card/")
	if err != nil {
		t.Fatalf("请求生成内容失败: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != html {
		t.Fatalf("生成内容响应异常: code=%d body=%q", resp.StatusCode, body)
	}
	respLegacy, err := http.Get(ts.URL + "/a/card/")
	if err != nil {
		t.Fatalf("请求旧 /a/ 前缀失败: %v", err)
	}
	_ = respLegacy.Body.Close()
	if respLegacy.StatusCode != http.StatusUpgradeRequired {
		t.Fatalf("旧 /a/ 前缀应返回 426, got %d", respLegacy.StatusCode)
	}

	// 2. WebSocket /v1 升级与 hello 握手正常
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + protocol.WebSocketPath
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	defer func() { _ = ws.Close(websocket.StatusNormalClosure, "") }()

	helloFrame, _ := protocol.NewClientFrame(1, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           "ios-1",
		Client:          protocol.ClientKindMobile,
	})
	raw, _ := json.Marshal(helloFrame)
	if err := ws.Write(ctx, websocket.MessageText, raw); err != nil {
		t.Fatalf("发送 hello 失败: %v", err)
	}
	_, replyRaw, err := ws.Read(ctx)
	if err != nil {
		t.Fatalf("读取 hello 应答失败: %v", err)
	}
	in, err := protocol.DecodeServerFrame(replyRaw)
	if err != nil || in.Frame == nil || in.Frame.Reply == nil || in.Frame.Reply.Kind != protocol.ReplyKindHello {
		t.Fatalf("hello 应答异常: err=%v frame=%+v", err, in.Frame)
	}
}

func TestDefaultMCPPortMatchesContract(t *testing.T) {
	if DefaultMCPPort != 7789 {
		t.Fatalf("DefaultMCPPort 必须与契约 7789 一致，实际=%d", DefaultMCPPort)
	}
}

func TestStopServerHoldsLockUntilOnStopFinishesBeforeClientEOF(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "lb-tr-*")
	if err != nil {
		t.Fatalf("创建临时 socket 目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "s.sock")
	onStopStarted := make(chan struct{})
	allowOnStopFinish := make(chan struct{})
	onStopFinished := make(chan struct{})

	handler := &stopTestHandler{}
	srv := NewServer(ServerConfig{
		SocketPath: sockPath,
		Build:      "v-old",
		Handler:    handler,
		OnStop: func(reason StopReason) {
			close(onStopStarted)
			<-allowOnStopFinish
			close(onStopFinished)
		},
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("旧 server 启动失败: %v", err)
	}

	conn, err := net.DialTimeout("unix", sockPath, time.Second)
	if err != nil {
		t.Fatalf("连接旧 server 失败: %v", err)
	}
	defer func() { _ = conn.Close() }()

	// 1. 发送 hello + stopServer
	hello, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version, Build: "v-new", Client: protocol.ClientKindApp,
	})
	stopReq, _ := protocol.NewClientFrame(1, protocol.MethodStopServer, nil)
	for _, f := range []protocol.ClientFrame{hello, stopReq} {
		raw, _ := json.Marshal(f)
		if _, err := conn.Write(append(raw, '\n')); err != nil {
			t.Fatalf("写请求失败: %v", err)
		}
	}

	// 读取 hello + stopServer 的 .ok 应答，并启动协程监听客户端何时观察到 EOF
	reader := bufio.NewReader(conn)
	for i := 0; i < 2; i++ {
		if _, err := reader.ReadBytes('\n'); err != nil {
			t.Fatalf("读取第 %d 个应答失败: %v", i, err)
		}
	}
	eofCh := make(chan struct{})
	go func() {
		_, _ = reader.ReadBytes('\n')
		close(eofCh)
	}()

	select {
	case <-onStopStarted:
	case <-time.After(2 * time.Second):
		t.Fatalf("未触发 OnStop")
	}

	// OnStop 尚未完成时，客户端连接不得提前关闭，且单实例锁仍被旧 server 持有
	select {
	case <-eofCh:
		t.Fatalf("OnStop 完成前不应提前关闭客户端连接")
	case <-time.After(50 * time.Millisecond):
	}
	rival := NewServer(ServerConfig{SocketPath: sockPath, Build: "v-new"})
	if err := rival.Start(); !errors.Is(err, ErrAlreadyRunning) {
		rival.Close()
		t.Fatalf("OnStop 完成前新 server 抢锁应报 ErrAlreadyRunning，实际=%v", err)
	}

	// 放行 OnStop 完成后，客户端收到 EOF，此时新 server 立即启动必须成功无竞态
	close(allowOnStopFinish)
	select {
	case <-eofCh:
	case <-time.After(2 * time.Second):
		t.Fatalf("OnStop 完成后客户端应收到 EOF")
	}
	select {
	case <-onStopFinished:
	default:
		t.Fatalf("客户端收到 EOF 时 OnStop 必须已完成")
	}

	replacement := NewServer(ServerConfig{SocketPath: sockPath, Build: "v-new"})
	if err := replacement.Start(); err != nil {
		t.Fatalf("收到客户端 EOF 后立即拉起新 server 必须成功，实际=%v", err)
	}
	replacement.Close()
}

type stopTestHandler struct{}

func (*stopTestHandler) HandleHello(_ *Conn, _ int, _ protocol.HelloParams) protocol.EngineReply {
	return protocol.HelloReply(protocol.Version, "v-old")
}

func (*stopTestHandler) HandleRequest(_ *Conn, frame protocol.ClientFrame) (*protocol.EngineReply, StopReason) {
	if frame.Method == protocol.MethodStopServer {
		r := protocol.OKReply()
		return &r, StopReasonStopServer
	}
	r := protocol.OKReply()
	return &r, StopReasonNone
}

func (*stopTestHandler) HandleDisconnect(uint64) {}

func TestRemoteClientLifecycleLogs(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "lb-tr-*")
	if err != nil {
		t.Fatalf("创建临时目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sock := filepath.Join(dir, "s.sock")

	var (
		mu   sync.Mutex
		logs []string
	)
	logf := func(format string, args ...any) {
		mu.Lock()
		logs = append(logs, fmt.Sprintf(format, args...))
		mu.Unlock()
	}
	hasLog := func(substr string) bool {
		mu.Lock()
		defer mu.Unlock()
		for _, line := range logs {
			if strings.Contains(line, substr) {
				return true
			}
		}
		return false
	}
	waitLog := func(substr string) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if hasLog(substr) {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		mu.Lock()
		defer mu.Unlock()
		t.Fatalf("超时未等到包含 %q 的日志，当前日志=%v", substr, logs)
	}

	srv := NewServer(ServerConfig{
		SocketPath: sock,
		ListenAddr: "127.0.0.1:0",
		Token:      "sec-tok",
		Build:      "test-build",
		Handler:    &stubHandler{build: "test-build"},
		Logf:       logf,
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	defer srv.Close()

	wsURL := "ws://" + srv.WebSocketAddr() + protocol.WebSocketPath
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. 旧版 Protocol v8 帧（无 method 字段）应记日志并断开
	cLegacy, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	_ = cLegacy.Write(ctx, websocket.MessageText, []byte(`{"id":0,"request":{"hello":{"protocolVersion":8,"build":"unknown","client":"mobile"}}}`))
	_, _, _ = cLegacy.Read(ctx)
	_ = cLegacy.CloseNow()
	waitLog("旧版协议")

	// 2. 协议版本不一致应记握手被拒日志
	cMismatch, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	badVer, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: 8,
		Build:           "old-ios",
		Client:          protocol.ClientKindMobile,
	})
	rawBadVer, _ := json.Marshal(badVer)
	_ = cMismatch.Write(ctx, websocket.MessageText, rawBadVer)
	_, _, _ = cMismatch.Read(ctx)
	_ = cMismatch.CloseNow()
	waitLog("远程客户端握手被拒：mobile，构建 old-ios")

	// 3. 握手成功后应记已连接，主动关闭后应记断开
	cOK, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	goodTok := "sec-tok"
	okHello, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: protocol.Version,
		Build:           "new-ios",
		Client:          protocol.ClientKindMobile,
		Token:           &goodTok,
	})
	rawOK, _ := json.Marshal(okHello)
	_ = cOK.Write(ctx, websocket.MessageText, rawOK)
	_, _, err = cOK.Read(ctx)
	if err != nil {
		t.Fatalf("读取握手成功应答失败: %v", err)
	}
	waitLog("远程客户端已连接：mobile，构建 new-ios")

	_ = cOK.Close(websocket.StatusNormalClosure, "")
	waitLog("远程客户端断开：mobile")
}

func TestGeneratedContentOnlyListenerRejectsWebSocketAndOriginCheck(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "lb-tr-sec-*")
	if err != nil {
		t.Fatalf("创建临时目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	// 1. 仅生成内容回环监听不得暴露 /v1 WebSocket RPC
	artSrv := NewServer(ServerConfig{
		SocketPath:            filepath.Join(dir, "art.sock"),
		Build:                 "test-build",
		GeneratedContentStore: store.NewGeneratedContentStore(filepath.Join(dir, "generated-content")),
		Handler:               &stubHandler{build: "test-build"},
	})
	if err := artSrv.Start(); err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	defer artSrv.Close()

	addr, err := artSrv.StartGeneratedContentHTTPListener("127.0.0.1:0")
	if err != nil {
		t.Fatalf("启动生成内容回环监听失败: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, resp, err := websocket.Dial(ctx, "ws://"+addr+protocol.WebSocketPath, nil); err == nil {
		t.Fatalf("仅生成内容监听不应接受 WebSocket /v1 升级")
	} else if resp != nil && resp.StatusCode == http.StatusSwitchingProtocols {
		t.Fatalf("仅生成内容监听不应返回 101")
	}

	// 2. 开启 --listen 时拒绝带浏览器 Origin 头的跨来源 WebSocket 连接
	wsSrv := NewServer(ServerConfig{
		SocketPath: filepath.Join(dir, "ws.sock"),
		ListenAddr: "127.0.0.1:0",
		Build:      "test-build",
		Handler:    &stubHandler{build: "test-build"},
	})
	if err := wsSrv.Start(); err != nil {
		t.Fatalf("启动 WS Server 失败: %v", err)
	}
	defer wsSrv.Close()

	_, resp, err := websocket.Dial(ctx, "ws://"+wsSrv.WebSocketAddr()+protocol.WebSocketPath, &websocket.DialOptions{
		HTTPHeader: http.Header{"Origin": []string{"https://evil.example.com"}},
	})
	if err == nil {
		t.Fatalf("携带浏览器 Origin 的 WebSocket 连接应被拒绝")
	}
	if resp == nil || resp.StatusCode != http.StatusForbidden {
		t.Fatalf("携带 Origin 应返回 403 Forbidden，实际 resp=%v err=%v", resp, err)
	}
}
