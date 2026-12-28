package transport

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestFrameWriteTimeoutScalesWithPayloadSize(t *testing.T) {
	// 小帧与零长度帧应保持基础超时下限
	if got := frameWriteTimeout(0); got != writeTimeoutBase {
		t.Fatalf("零字节帧超时期望 %v，实际 %v", writeTimeoutBase, got)
	}
	if got := frameWriteTimeout(1024); got < writeTimeoutBase || got > writeTimeoutBase+time.Second {
		t.Fatalf("1 KiB 帧超时异常：%v", got)
	}

	// 5.5 MiB 快照在 3 Mbps 低带宽中继下需超过 15 秒传输，超时必须明显大于 10 秒基础值
	snapshotBytes := 5*1024*1024 + 512*1024
	gotSnapshot := frameWriteTimeout(snapshotBytes)
	if gotSnapshot < 60*time.Second {
		t.Fatalf("5.5 MiB 快照写超时过短：%v（低带宽中继下会被提前掐断）", gotSnapshot)
	}

	// 超大帧必须封顶，避免半开连接无限挂起写协程
	if got := frameWriteTimeout(64 << 20); got != writeTimeoutMax {
		t.Fatalf("64 MiB 帧超时应封顶为 %v，实际 %v", writeTimeoutMax, got)
	}
}

func TestConnWriteErrorTriggersCallbackAndCloses(t *testing.T) {
	writeErr := errors.New("模拟写超时")
	var (
		mu       sync.Mutex
		gotBytes int
		gotErr   error
		closed   bool
	)
	done := make(chan struct{})

	conn := newConn(
		1,
		true,
		"100.78.91.116:12345",
		func([]byte) error { return writeErr },
		func() {
			mu.Lock()
			closed = true
			mu.Unlock()
			close(done)
		},
		func(payloadBytes int, err error) {
			mu.Lock()
			gotBytes = payloadBytes
			gotErr = err
			mu.Unlock()
		},
	)

	payload := []byte(strings.Repeat("a", 4096))
	conn.SendRaw(payload)

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatalf("写失败后连接未在预期时间内关闭")
	}

	mu.Lock()
	defer mu.Unlock()
	if !closed {
		t.Fatalf("写失败后应关闭底层连接")
	}
	if gotBytes != len(payload) || !errors.Is(gotErr, writeErr) {
		t.Fatalf("写失败回调参数异常：bytes=%d err=%v", gotBytes, gotErr)
	}
}

func TestWebSocketNegotiatesPerMessageDeflateAndKeepsBackwardCompat(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "lb-tr-deflate-*")
	if err != nil {
		t.Fatalf("创建临时目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	srv := NewServer(ServerConfig{
		SocketPath: filepath.Join(dir, "server.sock"),
		ListenAddr: "127.0.0.1:0",
		Build:      "test-build",
		Handler:    &stubHandler{build: "test-build"},
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	defer srv.Close()

	wsURL := "ws://" + srv.WebSocketAddr() + protocol.WebSocketPath
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. 支持压缩的客户端应协商启用 permessage-deflate + server_no_context_takeover
	cComp, respComp, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		CompressionMode: websocket.CompressionNoContextTakeover,
	})
	if err != nil {
		t.Fatalf("压缩 WS 建连失败: %v", err)
	}
	defer cComp.CloseNow()
	ext := strings.ToLower(respComp.Header.Get("Sec-WebSocket-Extensions"))
	if !strings.Contains(ext, "permessage-deflate") || !strings.Contains(ext, "server_no_context_takeover") {
		t.Fatalf("期望协商 permessage-deflate; server_no_context_takeover，实际头：%q", ext)
	}

	// 2. 不支持压缩的旧客户端不带扩展头仍可正常建连
	cPlain, respPlain, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		t.Fatalf("无压缩旧客户端 WS 建连失败: %v", err)
	}
	defer cPlain.CloseNow()
	if got := respPlain.Header.Get("Sec-WebSocket-Extensions"); got != "" {
		t.Fatalf("无压缩客户端不应收到压缩扩展头，实际：%q", got)
	}
}
