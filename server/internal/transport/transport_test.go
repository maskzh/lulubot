package transport

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/protocol"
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

	// 普通 HTTP 请求非 /a/ 返回 426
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

	// 2. 协议版本不一致返回 protocol_mismatch 并断开
	c2, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS 建连失败: %v", err)
	}
	badVer, _ := protocol.NewClientFrame(0, protocol.MethodHello, protocol.HelloParams{
		ProtocolVersion: 8,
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
