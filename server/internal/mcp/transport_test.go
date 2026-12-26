package mcp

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
	"sync"
	"testing"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestLoadOrCreateToken(t *testing.T) {
	runDir := filepath.Join(t.TempDir(), "run")
	tok1, err := LoadOrCreateToken(runDir)
	if err != nil {
		t.Fatalf("首次生成令牌失败：%v", err)
	}
	if len(tok1) != TokenByteCount*2 {
		t.Fatalf("令牌长度预期 %d，实际 %d", TokenByteCount*2, len(tok1))
	}
	info, err := os.Stat(filepath.Join(runDir, TokenFileName))
	if err != nil {
		t.Fatalf("读取令牌文件信息失败：%v", err)
	}
	if perm := info.Mode().Perm(); perm != TokenFilePerm {
		t.Fatalf("令牌文件权限预期 0600，实际 %o", perm)
	}

	// 二次调用复用已有令牌
	tok2, err := LoadOrCreateToken(runDir)
	if err != nil || tok2 != tok1 {
		t.Fatalf("二次加载令牌应保持不变：tok1=%q tok2=%q err=%v", tok1, tok2, err)
	}
}

func TestHTTPServer_Auth_Origin_Session_AndSSEKeepAlive(t *testing.T) {
	runDir := filepath.Join(t.TempDir(), "run")
	token, err := LoadOrCreateToken(runDir)
	if err != nil {
		t.Fatal(err)
	}

	bot := sampleBot(false)
	backend := &stubBackend{}

	var capturedSessionKey string
	slowCallDelay := 65 * time.Millisecond

	srv, err := StartHTTPServer(0, token, func(_ context.Context, botID, sessionKey string) *ServerSpec {
		if botID != bot.ID {
			return nil
		}
		capturedSessionKey = sessionKey
		threadKind := protocol.ThreadKindDefault
		if strings.Contains(sessionKey, "-sched-") {
			threadKind = protocol.ThreadKindSchedule
		}
		tb := NewToolbox(ToolboxConfig{
			Caller:       bot,
			ThreadID:     "bot-lulu",
			TerminalName: sessionKey,
			Generation:   1,
			ThreadKind:   threadKind,
			Backend:      backend,
		})
		return &ServerSpec{
			Name:         ServerName,
			Instructions: tb.Instructions(),
			ToolsJSON:    tb.ListingJSON(),
			Call: func(callCtx context.Context, name, args string) (string, error) {
				if name == "bot_list" {
					select {
					case <-time.After(slowCallDelay):
					case <-callCtx.Done():
						return "", callCtx.Err()
					}
				}
				return tb.Call(callCtx, name, args)
			},
		}
	}, WithKeepAliveInterval(20*time.Millisecond))
	if err != nil {
		t.Fatalf("启动本机 MCP HTTP 服务失败：%v", err)
	}
	defer func() {
		_ = srv.Close(context.Background())
	}()

	// 确认只绑 127.0.0.1
	if !strings.HasPrefix(srv.URL(bot.ID), "http://127.0.0.1:") {
		t.Fatalf("MCP HTTP 必须绑定 127.0.0.1，实际 URL：%s", srv.URL(bot.ID))
	}

	client := &http.Client{Timeout: 5 * time.Second}
	doReq := func(method, targetURL, body string, auth bool, extraHeaders map[string]string) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, targetURL, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		if auth {
			req.Header.Set("Authorization", srv.Authorization())
		}
		for k, v := range extraHeaders {
			req.Header.Set(k, v)
		}
		resp, err := client.Do(req)
		if err != nil {
			t.Fatalf("HTTP 请求失败：%v", err)
		}
		return resp
	}

	pingBody := `{"jsonrpc":"2.0","id":1,"method":"ping"}`

	// 1. 缺令牌或错误令牌 -> 401
	resp := doReq(http.MethodPost, srv.URL(bot.ID), pingBody, false, nil)
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("缺少令牌预期 401，实际 %d", resp.StatusCode)
	}
	resp = doReq(http.MethodPost, srv.URL(bot.ID), pingBody, false, map[string]string{"Authorization": "Bearer wrong"})
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("错误令牌预期 401，实际 %d", resp.StatusCode)
	}

	// 2. 带 Origin 头 -> 403
	resp = doReq(http.MethodPost, srv.URL(bot.ID), pingBody, true, map[string]string{"Origin": "https://evil.example"})
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("携带 Origin 头预期 403，实际 %d", resp.StatusCode)
	}

	// 3. GET 方法 -> 405 + Allow: POST
	resp = doReq(http.MethodGet, srv.URL(bot.ID), "", true, nil)
	resp.Body.Close()
	if resp.StatusCode != http.StatusMethodNotAllowed || resp.Header.Get("Allow") != http.MethodPost {
		t.Fatalf("非 POST 请求预期 405 且 Allow: POST，实际 %d / %q", resp.StatusCode, resp.Header.Get("Allow"))
	}

	// 4. 未知 Bot -> 404；非法嵌套路径 -> 404
	resp = doReq(http.MethodPost, srv.URL("nobody"), pingBody, true, nil)
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("未知 Bot 预期 404，实际 %d", resp.StatusCode)
	}
	resp = doReq(http.MethodPost, srv.URL(bot.ID)+"/extra", pingBody, true, nil)
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("多余路径段预期 404，实际 %d", resp.StatusCode)
	}

	// 5. 通知（无 id） -> 202
	resp = doReq(http.MethodPost, srv.URL(bot.ID), `{"jsonrpc":"2.0","method":"notifications/initialized"}`, true, nil)
	resp.Body.Close()
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("通知消息预期 202，实际 %d", resp.StatusCode)
	}

	// 6. X-LuluBot-Session 头透传并生效（定时任务会话不包含 render）
	resp = doReq(http.MethodPost, srv.URL(bot.ID), `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`, true, map[string]string{
		SessionHeaderName: "bot-lulu-sched-deadbeef",
	})
	listBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("tools/list 预期 200，实际 %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	if capturedSessionKey != "bot-lulu-sched-deadbeef" {
		t.Fatalf("未读取到 X-LuluBot-Session，实际 %q", capturedSessionKey)
	}
	if strings.Contains(string(listBytes), `"name":"render"`) {
		t.Fatalf("定时任务会话头生效时 tools/list 不应包含 render")
	}

	// 7. tools/call 走 SSE 流式响应，包含保活注释（: ...）与最终 event: message
	resp = doReq(http.MethodPost, srv.URL(bot.ID), `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"bot_list","arguments":{}}}`, true, nil)
	sseBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	sseText := string(sseBytes)
	if resp.StatusCode != http.StatusOK || !strings.HasPrefix(resp.Header.Get("Content-Type"), "text/event-stream") {
		t.Fatalf("tools/call 预期 200 text/event-stream，实际 %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	if !strings.Contains(sseText, "\n:") && !strings.HasPrefix(sseText, ":") {
		t.Fatalf("慢速 tools/call SSE 流应包含保活注释，实际：\n%s", sseText)
	}
	if !strings.Contains(sseText, "event: message\n") || !strings.Contains(sseText, "Ops（codex · 空闲）") {
		t.Fatalf("SSE 流应包含最终工具执行结果，实际：\n%s", sseText)
	}
}

func TestStdioBridgeSocket(t *testing.T) {
	// 启动一个模拟 Protocol v10 的 Unix Socket server，验证 SocketClient + StdioBridge 全链路。
	sockPath := filepath.Join(t.TempDir(), "s.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("创建测试 Unix Socket 失败：%v", err)
	}
	defer ln.Close()

	var gotBotID, gotSessionKey string
	var gotCWDs []string
	var gotCallTool, gotCallArgs string

	bot := sampleBot(false)
	tb := NewToolbox(ToolboxConfig{Caller: bot, Backend: &stubBackend{}})

	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		var wg sync.WaitGroup
		for {
			conn, err := ln.Accept()
			if err != nil {
				break
			}
			wg.Add(1)
			go func(c net.Conn) {
				defer wg.Done()
				defer c.Close()
				r := bufio.NewReader(c)
				for {
					line, err := readLineUnbounded(r)
					if err != nil {
						return
					}
					trimmed := bytes.TrimSpace(line)
					if len(trimmed) == 0 {
						continue
					}
					var cf protocol.ClientFrame
					if err := json.Unmarshal(trimmed, &cf); err != nil {
						return
					}
					var reply protocol.EngineReply
					switch cf.Method {
					case protocol.MethodHello:
						reply = protocol.HelloReply(protocol.Version, "test-server")
					case protocol.MethodMCPSession:
						var p MCPSessionParams
						_ = cf.DecodeParams(&p)
						if p.BotID != nil {
							gotBotID = *p.BotID
						}
						if p.SessionKey != nil {
							gotSessionKey = *p.SessionKey
						}
						gotCWDs = p.CWDs
						reply = protocol.MCPSessionReply(&protocol.MCPSession{
							Caller:       bot,
							Instructions: tb.Instructions(),
							Tools:        tb.ListingJSON(),
						})
					case protocol.MethodMCPCall:
						var p MCPCallParams
						_ = cf.DecodeParams(&p)
						gotCallTool = p.Tool
						gotCallArgs = p.Arguments
						out, callErr := tb.Call(context.Background(), p.Tool, p.Arguments)
						if callErr != nil {
							reply = protocol.ErrorReply(protocol.ErrCodeFailed, callErr.Error())
						} else {
							reply = protocol.TextReply(out)
						}
					default:
						reply = protocol.ErrorReply(protocol.ErrCodeUnknownMethod, "unknown")
					}
					sf := protocol.NewReplyFrame(cf.ID, reply)
					data, _ := json.Marshal(sf)
					_, _ = c.Write(append(data, '\n'))
				}
			}(conn)
		}
		wg.Wait()
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	sockClient, err := DialSocketClient(ctx, sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("连接测试 Unix Socket 失败：%v", err)
	}
	defer sockClient.Close()

	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	var stderr bytes.Buffer

	bridge := NewStdioBridge(StdioBridgeConfig{
		Client: sockClient,
		LookupEnv: func(key string) string {
			switch key {
			case BotIDEnvName:
				return bot.ID
			case SessionKeyEnvName:
				return "bot-lulu"
			default:
				return ""
			}
		},
		CWDResolver: func() []string { return []string{"/tmp/workspace/bot-1"} },
		In:          inR,
		Out:         outW,
		Err:         &stderr,
	})

	bridgeDone := make(chan error, 1)
	go func() {
		err := bridge.Run(ctx)
		_ = outW.Close()
		bridgeDone <- err
	}()

	client := sdkmcp.NewClient(&sdkmcp.Implementation{Name: "test-stdio", Version: "1.0.0"}, nil)
	session, err := client.Connect(ctx, &sdkmcp.IOTransport{Reader: outR, Writer: inW}, nil)
	if err != nil {
		t.Fatalf("Stdio MCP 客户端握手失败：%v (stderr=%s)", err, stderr.String())
	}

	listRes, err := session.ListTools(ctx, nil)
	if err != nil || len(listRes.Tools) == 0 {
		t.Fatalf("Stdio tools/list 失败：res=%#v err=%v", listRes, err)
	}
	hasBotList := false
	for _, tl := range listRes.Tools {
		if tl.Name == "bot_list" {
			hasBotList = true
			break
		}
	}
	if !hasBotList {
		t.Fatalf("Stdio tools/list 缺少 bot_list：%#v", listRes.Tools)
	}

	callRes, err := session.CallTool(ctx, &sdkmcp.CallToolParams{Name: "bot_list", Arguments: map[string]any{}})
	if err != nil || callRes.IsError || len(callRes.Content) == 0 {
		t.Fatalf("Stdio tools/call 失败：res=%#v err=%v", callRes, err)
	}
	if txt, ok := callRes.Content[0].(*sdkmcp.TextContent); !ok || !strings.Contains(txt.Text, "Ops（codex · 空闲）") {
		t.Fatalf("Stdio tools/call 返回内容不符：%#v", callRes.Content)
	}

	_ = session.Close()
	if err := <-bridgeDone; err != nil {
		t.Fatalf("StdioBridge.Run 失败：%v (stderr=%s)", err, stderr.String())
	}
	_ = sockClient.Close()
	_ = ln.Close()
	<-serverDone

	if gotBotID != bot.ID || gotSessionKey != "bot-lulu" || len(gotCWDs) != 1 || gotCWDs[0] != "/tmp/workspace/bot-1" {
		t.Fatalf("调用方身份识别参数不匹配：botID=%q sessionKey=%q cwds=%#v", gotBotID, gotSessionKey, gotCWDs)
	}
	if gotCallTool != "bot_list" || gotCallArgs != "{}" {
		t.Fatalf("mcpCall 转发参数不匹配：tool=%q args=%q", gotCallTool, gotCallArgs)
	}
}

func TestStdioBridge_FallbackWhenNoSession(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	bridge := NewStdioBridge(StdioBridgeConfig{
		Client: nil,
		CWDs:   []string{},
		In:     inR,
		Out:    outW,
		Err:    &bytes.Buffer{},
	})
	bridgeDone := make(chan error, 1)
	go func() {
		err := bridge.Run(ctx)
		_ = outW.Close()
		bridgeDone <- err
	}()

	client := sdkmcp.NewClient(&sdkmcp.Implementation{Name: "test-fallback", Version: "1.0.0"}, nil)
	session, err := client.Connect(ctx, &sdkmcp.IOTransport{Reader: outR, Writer: inW}, nil)
	if err != nil {
		t.Fatalf("空会话降级握手失败：%v", err)
	}
	listRes, err := session.ListTools(ctx, nil)
	if err != nil || len(listRes.Tools) != 0 {
		t.Fatalf("降级模式 tools/list 应返回空数组：res=%#v err=%v", listRes, err)
	}
	if callRes, callErr := session.CallTool(ctx, &sdkmcp.CallToolParams{Name: "reply", Arguments: map[string]any{}}); callErr == nil && (callRes == nil || !callRes.IsError) {
		t.Fatalf("降级模式 tools/call 应返回错误：res=%#v err=%v", callRes, callErr)
	}
	_ = session.Close()
	if err := <-bridgeDone; err != nil {
		t.Fatalf("空会话降级运行失败：%v", err)
	}
}

func TestStdioBridge_SkipsAncestorLookupWhenBotIDProvided(t *testing.T) {
	calledResolver := false
	bridge := NewStdioBridge(StdioBridgeConfig{
		Client: nil,
		BotID:  "bot-explicit",
		CWDResolver: func() []string {
			calledResolver = true
			return []string{"/tmp"}
		},
		In:  strings.NewReader(""),
		Out: &bytes.Buffer{},
		Err: &bytes.Buffer{},
	})
	if err := bridge.Run(context.Background()); err != nil {
		t.Fatalf("StdioBridge Run 失败：%v", err)
	}
	// 注意：显式注入 CWDResolver 仍受测试控制；但未注入 CWDResolver 且提供 BotID 时不会扫描父进程链
	if !calledResolver {
		t.Fatalf("显式注入的 CWDResolver 应按测试配置执行")
	}

	// 验证未注入 CWDResolver 且提供 BotID 时直接传空 cwds 给 ServerClient
	var seenCWDs []string
	fake := &recordingServerClient{
		onSession: func(_ string, cwds []string) {
			seenCWDs = cwds
		},
	}
	bridge2 := NewStdioBridge(StdioBridgeConfig{
		Client: fake,
		BotID:  "bot-explicit",
		In:     strings.NewReader(""),
		Out:    &bytes.Buffer{},
		Err:    &bytes.Buffer{},
	})
	if err := bridge2.Run(context.Background()); err != nil {
		t.Fatalf("StdioBridge2 Run 失败：%v", err)
	}
	if len(seenCWDs) != 0 {
		t.Fatalf("已提供 BotID 时不应扫描祖先进程 CWD，实际=%v", seenCWDs)
	}
}

type recordingServerClient struct {
	onSession func(botID string, cwds []string)
}

func (r *recordingServerClient) MCPSession(_ context.Context, botID string, cwds []string, _ string) (*protocol.MCPSession, error) {
	if r.onSession != nil {
		r.onSession(botID, cwds)
	}
	return nil, nil
}

func (r *recordingServerClient) MCPCall(_ context.Context, _, _, _, _ string) (string, error) {
	return "", nil
}

func TestSocketClientConcurrentCallAndCancel(t *testing.T) {
	sockDir, err := os.MkdirTemp("/tmp", "lb-mcp-conc-*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sockPath := filepath.Join(sockDir, "server.sock")

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	blockStarted := make(chan struct{})
	releaseBlock := make(chan struct{})
	defer close(releaseBlock)

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				r := bufio.NewReader(c)
				for {
					line, err := readLineUnbounded(r)
					if err != nil {
						return
					}
					trimmed := bytes.TrimSpace(line)
					if len(trimmed) == 0 {
						continue
					}
					var cf protocol.ClientFrame
					if err := json.Unmarshal(trimmed, &cf); err != nil {
						return
					}
					var reply protocol.EngineReply
					switch cf.Method {
					case protocol.MethodHello:
						reply = protocol.HelloReply(protocol.Version, "test-server")
					case protocol.MethodMCPCall:
						var p MCPCallParams
						_ = cf.DecodeParams(&p)
						if p.Tool == "slow_wait" {
							select {
							case <-blockStarted:
							default:
								close(blockStarted)
							}
							<-releaseBlock
							reply = protocol.TextReply("done-slow")
						} else {
							reply = protocol.TextReply("fast-ok")
						}
					default:
						reply = protocol.ErrorReply(protocol.ErrCodeUnknownMethod, "unknown")
					}
					sf := protocol.NewReplyFrame(cf.ID, reply)
					data, _ := json.Marshal(sf)
					_, _ = c.Write(append(data, '\n'))
				}
			}(conn)
		}
	}()

	sockClient, err := DialSocketClient(context.Background(), sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("连接失败: %v", err)
	}
	defer sockClient.Close()

	// 1. 启动一个无 deadline 的长阻塞调用 slow_wait
	slowCtx, slowCancel := context.WithCancel(context.Background())
	slowErrCh := make(chan error, 1)
	go func() {
		_, err := sockClient.MCPCall(slowCtx, "b1", "", "slow_wait", "{}")
		slowErrCh <- err
	}()
	<-blockStarted

	// 2. 阻塞期间并发调用 fast_read 必须立刻返回，不得被 slow_wait 堵死
	fastCtx, fastCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer fastCancel()
	out, err := sockClient.MCPCall(fastCtx, "b1", "", "fast_read", "{}")
	if err != nil || out != "fast-ok" {
		t.Fatalf("并发 fast_read 不应被长阻塞调用堵死: out=%q err=%v", out, err)
	}

	// 3. 取消无 deadline 的 slowCtx 后，slow_wait 必须立即解除阻塞返回错误
	slowCancel()
	select {
	case err := <-slowErrCh:
		if err == nil {
			t.Fatalf("取消后的 slow_wait 应返回错误")
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("取消无 deadline 的 ctx 后 slow_wait 仍卡死未退出")
	}
}
