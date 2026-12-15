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
	"testing"
	"time"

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

	srv, err := StartHTTPServer(0, token, func(ctx context.Context, botID, sessionKey string, body []byte) []byte {
		if botID != bot.ID {
			return nil
		}
		capturedSessionKey = sessionKey
		tb := NewToolbox(ToolboxConfig{
			Caller:     bot,
			SessionKey: sessionKey,
			Backend:    backend,
		})
		proto := NewProtocol(ServerName, tb.Instructions(), tb.ListingJSON(), func(callCtx context.Context, name, args string) (string, error) {
			if name == "bot_list" {
				select {
				case <-time.After(slowCallDelay):
				case <-callCtx.Done():
					return "", callCtx.Err()
				}
			}
			return tb.Call(callCtx, name, args)
		})
		return proto.Respond(ctx, body)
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
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Type") != "application/json" {
		t.Fatalf("tools/list 预期 200 application/json，实际 %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	if capturedSessionKey != "bot-lulu-sched-deadbeef" {
		t.Fatalf("未读取到 X-LuluBot-Session，实际 %q", capturedSessionKey)
	}
	if strings.Contains(string(listBytes), `"name":"render"`) {
		t.Fatalf("定时任务会话头生效时 tools/list 不应包含 render")
	}

	// 7. tools/call 走 SSE 流式响应，包含 : keep-alive 注释与最终 event: message
	resp = doReq(http.MethodPost, srv.URL(bot.ID), `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"bot_list","arguments":{}}}`, true, nil)
	sseBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	sseText := string(sseBytes)
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Type") != "text/event-stream" {
		t.Fatalf("tools/call 预期 200 text/event-stream，实际 %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	if !strings.Contains(sseText, ": keep-alive\n\n") {
		t.Fatalf("慢速 tools/call SSE 流应包含保活注释，实际：\n%s", sseText)
	}
	if !strings.Contains(sseText, "event: message\ndata: ") || !strings.Contains(sseText, "Ops（codex · 空闲）") {
		t.Fatalf("SSE 流应包含最终工具执行结果，实际：\n%s", sseText)
	}
}

func TestStdioBridgeSocket(t *testing.T) {
	// 启动一个模拟 Protocol v9 的 Unix Socket server，验证 SocketClient + StdioBridge 全链路。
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
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		r := bufio.NewReader(conn)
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
			_, _ = conn.Write(append(data, '\n'))
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	sockClient, err := DialSocketClient(ctx, sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("连接测试 Unix Socket 失败：%v", err)
	}
	defer sockClient.Close()

	stdin := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"bot_list","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"ping"}`,
		"",
	}, "\n")
	var stdout, stderr bytes.Buffer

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
		In:          strings.NewReader(stdin),
		Out:         &stdout,
		Err:         &stderr,
	})

	if err := bridge.Run(ctx); err != nil {
		t.Fatalf("StdioBridge.Run 失败：%v (stderr=%s)", err, stderr.String())
	}
	_ = sockClient.Close()
	<-serverDone

	if gotBotID != bot.ID || gotSessionKey != "bot-lulu" || len(gotCWDs) != 1 || gotCWDs[0] != "/tmp/workspace/bot-1" {
		t.Fatalf("调用方身份识别参数不匹配：botID=%q sessionKey=%q cwds=%#v", gotBotID, gotSessionKey, gotCWDs)
	}
	if gotCallTool != "bot_list" || gotCallArgs != "{}" {
		t.Fatalf("mcpCall 转发参数不匹配：tool=%q args=%q", gotCallTool, gotCallArgs)
	}

	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	if len(lines) != 4 {
		t.Fatalf("预期输出 4 条 JSON-RPC 响应（通知不回），实际 %d 条：\n%s", len(lines), stdout.String())
	}
	if !strings.Contains(lines[0], `"protocolVersion":"2025-06-18"`) {
		t.Fatalf("第 1 条应为 initialize 响应：%s", lines[0])
	}
	if !strings.Contains(lines[1], `"name":"bot_list"`) {
		t.Fatalf("第 2 条应为 tools/list 响应：%s", lines[1])
	}
	if !strings.Contains(lines[2], "Ops（codex · 空闲）") || !strings.Contains(lines[2], `"isError":false`) {
		t.Fatalf("第 3 条应为 tools/call 响应：%s", lines[2])
	}
	if !strings.Contains(lines[3], `"id":4`) {
		t.Fatalf("第 4 条应为 ping 响应：%s", lines[3])
	}
}

func TestStdioBridge_FallbackWhenNoSession(t *testing.T) {
	var stdout bytes.Buffer
	bridge := NewStdioBridge(StdioBridgeConfig{
		Client: nil,
		CWDs:   []string{},
		In:     strings.NewReader("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"reply\",\"arguments\":{}}}\n"),
		Out:    &stdout,
		Err:    &bytes.Buffer{},
	})
	if err := bridge.Run(context.Background()); err != nil {
		t.Fatalf("空会话降级运行失败：%v", err)
	}
	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("预期 2 行输出，实际 %d：\n%s", len(lines), stdout.String())
	}
	if !strings.Contains(lines[0], `"tools":[]`) {
		t.Fatalf("降级模式 tools/list 应返回空数组：%s", lines[0])
	}
	if !strings.Contains(lines[1], `"isError":true`) || !strings.Contains(lines[1], "未知工具：reply") {
		t.Fatalf("降级模式 tools/call 应返回未知工具错误：%s", lines[1])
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
