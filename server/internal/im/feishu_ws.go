package im

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"time"

	larkcore "github.com/larksuite/oapi-sdk-go/v3/core"
	"github.com/larksuite/oapi-sdk-go/v3/event/dispatcher"
	"github.com/larksuite/oapi-sdk-go/v3/event/dispatcher/callback"
	larkim "github.com/larksuite/oapi-sdk-go/v3/service/im/v1"
	larkws "github.com/larksuite/oapi-sdk-go/v3/ws"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 飞书 WebSocket 长连接客户端参数常量。
const (
	// FeishuCardCallbackTimeout 卡片回调处理超时上限，预留余量确保在飞书 3 秒限制内发出 ACK。
	FeishuCardCallbackTimeout = 2500 * time.Millisecond
	// feishuWSWriteTimeout 发送单条控制帧或 ACK 帧的写超时时间。
	feishuWSWriteTimeout = 10 * time.Second
	// feishuWSCloseTimeout 停止长连接时等待官方 SDK 优雅退出的超时上限。
	feishuWSCloseTimeout = 3 * time.Second
)

// FeishuWebSocketClient 基于官方 larksuite/oapi-sdk-go/v3/ws 的飞书长连接客户端，
// 负责建连、Protobuf 帧编解码、分片重组、心跳保活、事件/卡片回调分发与自动重连。
type FeishuWebSocketClient struct {
	api *FeishuAPIClient

	mu             sync.Mutex
	stopped        bool
	cancel         context.CancelFunc
	done           chan struct{}
	sdkWS          *larkws.Client
	botDisplayName string
	onBotInfo      func(FeishuBotInfo)
}

// NewFeishuWebSocketClient 构造飞书 WebSocket 长连接客户端。
func NewFeishuWebSocketClient(api *FeishuAPIClient) *FeishuWebSocketClient {
	return &FeishuWebSocketClient{
		api:     api,
		stopped: true,
	}
}

// SetOnBotInfo 注册获取机器人信息成功后的回调（供驱动层异步缓存 open_id，无需在 Start 同步阻塞）。
func (c *FeishuWebSocketClient) SetOnBotInfo(fn func(FeishuBotInfo)) {
	c.mu.Lock()
	c.onBotInfo = fn
	c.mu.Unlock()
}

// Start 启动官方飞书 WebSocket 长连接循环（自动重连，直至调用 Stop 或父 ctx 取消）。
func (c *FeishuWebSocketClient) Start(
	ctx context.Context,
	onStateChange func(protocol.IMConnectionState),
	onEventPayload func([]byte),
	onCardPayload func(context.Context, []byte) []byte,
) {
	c.mu.Lock()
	if !c.stopped {
		c.mu.Unlock()
		return
	}
	runCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	c.stopped = false
	c.cancel = cancel
	c.done = done
	c.botDisplayName = ""
	c.mu.Unlock()

	eventHandler := dispatcher.NewEventDispatcher("", "").
		OnP2MessageReceiveV1(func(_ context.Context, event *larkim.P2MessageReceiveV1) error {
			if onEventPayload != nil && event != nil && event.EventReq != nil && len(event.EventReq.Body) > 0 {
				onEventPayload(append([]byte(nil), event.EventReq.Body...))
			}
			return nil
		}).
		OnP2CardActionTrigger(func(cbParent context.Context, event *callback.CardActionTriggerEvent) (*callback.CardActionTriggerResponse, error) {
			if onCardPayload == nil || event == nil || event.EventReq == nil || len(event.EventReq.Body) == 0 {
				return &callback.CardActionTriggerResponse{}, nil
			}
			cbCtx, cbCancel := context.WithTimeout(cbParent, FeishuCardCallbackTimeout)
			defer cbCancel()
			rawResp := onCardPayload(cbCtx, append([]byte(nil), event.EventReq.Body...))
			if len(rawResp) == 0 {
				return &callback.CardActionTriggerResponse{}, nil
			}
			var out callback.CardActionTriggerResponse
			if err := json.Unmarshal(rawResp, &out); err != nil {
				return &callback.CardActionTriggerResponse{}, nil
			}
			return &out, nil
		})

	emitState := func(st protocol.IMConnectionState) {
		if onStateChange != nil {
			onStateChange(st)
		}
	}

	currentDisplayName := func() string {
		c.mu.Lock()
		defer c.mu.Unlock()
		return c.botDisplayName
	}

	wsClient := larkws.NewClient(
		strings.TrimSpace(c.api.config.AppID),
		strings.TrimSpace(c.api.config.AppSecret),
		larkws.WithDomain(c.api.BaseURL()),
		larkws.WithEventHandler(eventHandler),
		larkws.WithHttpClient(c.api.HTTPClient()),
		larkws.WithAutoReconnect(true),
		larkws.WithWriteTimeout(feishuWSWriteTimeout),
		larkws.WithLogLevel(larkcore.LogLevelError),
		larkws.WithOnReady(func() {
			emitState(StateConnected(currentDisplayName()))
		}),
		larkws.WithOnReconnecting(func() {
			emitState(StateConnecting())
		}),
		larkws.WithOnReconnected(func() {
			emitState(StateConnected(currentDisplayName()))
		}),
		larkws.WithOnError(func(err error) {
			if runCtx.Err() == nil && err != nil {
				emitState(StateFailed(err.Error()))
			}
		}),
		larkws.WithOnDisconnected(func() {
			emitState(StateDisconnected())
		}),
	)

	c.mu.Lock()
	c.sdkWS = wsClient
	c.mu.Unlock()

	emitState(StateConnecting())

	// 异步拉取机器人名称与 open_id，不阻塞 Start 与长连接建连。
	go func() {
		info, err := c.api.FetchBotInfo(runCtx)
		if err != nil || runCtx.Err() != nil {
			return
		}
		c.mu.Lock()
		c.botDisplayName = info.AppName
		onInfo := c.onBotInfo
		c.mu.Unlock()
		if onInfo != nil {
			onInfo(info)
		}
		if info.AppName != "" {
			emitState(StateConnected(info.AppName))
		}
	}()

	go func() {
		defer close(done)
		if err := wsClient.Start(runCtx); err != nil && runCtx.Err() == nil {
			emitState(StateFailed(err.Error()))
		}
		emitState(StateDisconnected())
	}()
}

// Stop 停止官方飞书长连接客户端并等待后台循环退出。
func (c *FeishuWebSocketClient) Stop() {
	c.mu.Lock()
	if c.stopped {
		c.mu.Unlock()
		return
	}
	c.stopped = true
	cancel := c.cancel
	done := c.done
	wsClient := c.sdkWS
	c.cancel = nil
	c.done = nil
	c.sdkWS = nil
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if wsClient != nil {
		closeCtx, closeCancel := context.WithTimeout(context.Background(), feishuWSCloseTimeout)
		_ = wsClient.CloseAndWait(closeCtx)
		closeCancel()
	}
	if done != nil {
		<-done
	}
}
