package im

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 飞书 WebSocket 长连接客户端参数常量。
const (
	// FeishuInitialReconnectDelay 断线重连初始退避时间。
	FeishuInitialReconnectDelay = 2 * time.Second
	// FeishuMaxReconnectDelay 断线重连最大退避时间。
	FeishuMaxReconnectDelay = 60 * time.Second
	// feishuChunkTimeout 未完成分片缓存的最长保留时间。
	feishuChunkTimeout = 15 * time.Second
	// FeishuCardCallbackTimeout 卡片回调处理超时上限，预留余量确保在飞书 3 秒限制内发出 ACK。
	FeishuCardCallbackTimeout = 2500 * time.Millisecond
	// feishuMinCardCallbackTimeout 卡片回调最小超时保护下限。
	feishuMinCardCallbackTimeout = 50 * time.Millisecond
	// feishuWSReadLimit WebSocket 单帧读取上限（16 MiB）。
	feishuWSReadLimit = 16 << 20
	// feishuWSWriteTimeout 发送单条控制帧或 ACK 帧的写超时时间。
	feishuWSWriteTimeout = 10 * time.Second
)

type feishuChunkBucket struct {
	total     int
	parts     map[int][]byte
	createdAt time.Time
}

// FeishuWSOption 自定义 FeishuWebSocketClient 的退避参数（用于单测加速重连验证）。
type FeishuWSOption func(*FeishuWebSocketClient)

// WithFeishuReconnectBackoff 覆盖断线重连的初始与最大退避时长。
func WithFeishuReconnectBackoff(initial, maxDelay time.Duration) FeishuWSOption {
	return func(c *FeishuWebSocketClient) {
		if initial > 0 {
			c.initialBackoff = initial
		}
		if maxDelay > 0 {
			c.maxBackoff = maxDelay
		}
	}
}

// FeishuWebSocketClient 飞书 WebSocket 长连接客户端（建连、心跳、分片重组、即时 ACK 与指数退避重连）。
type FeishuWebSocketClient struct {
	api            *FeishuAPIClient
	initialBackoff time.Duration
	maxBackoff     time.Duration

	mu        sync.Mutex
	stopped   bool
	cancel    context.CancelFunc
	done      chan struct{}
	onBotInfo func(FeishuBotInfo)
	chunksMu  sync.Mutex
	chunks    map[string]*feishuChunkBucket
}

// SetOnBotInfo 注册获取机器人信息成功后的回调（供驱动层异步缓存 open_id，无需在 Start 同步阻塞）。
func (c *FeishuWebSocketClient) SetOnBotInfo(fn func(FeishuBotInfo)) {
	c.mu.Lock()
	c.onBotInfo = fn
	c.mu.Unlock()
}

// NewFeishuWebSocketClient 构造飞书 WebSocket 长连接客户端。
func NewFeishuWebSocketClient(api *FeishuAPIClient, opts ...FeishuWSOption) *FeishuWebSocketClient {
	c := &FeishuWebSocketClient{
		api:            api,
		initialBackoff: FeishuInitialReconnectDelay,
		maxBackoff:     FeishuMaxReconnectDelay,
		stopped:        true,
		chunks:         make(map[string]*feishuChunkBucket),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(c)
		}
	}
	return c
}

// Start 启动后台长连接循环（自动重连，直至调用 Stop 或父 ctx 取消）。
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
	c.mu.Unlock()

	go func() {
		defer close(done)
		c.connectionLoop(runCtx, onStateChange, onEventPayload, onCardPayload)
	}()
}

// Stop 停止长连接并等待后台循环退出。
func (c *FeishuWebSocketClient) Stop() {
	c.mu.Lock()
	if c.stopped {
		c.mu.Unlock()
		return
	}
	c.stopped = true
	cancel := c.cancel
	done := c.done
	c.cancel = nil
	c.done = nil
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if done != nil {
		<-done
	}
	c.clearChunks()
}

func (c *FeishuWebSocketClient) isStopped() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.stopped
}

func (c *FeishuWebSocketClient) connectionLoop(
	ctx context.Context,
	onStateChange func(protocol.IMConnectionState),
	onEventPayload func([]byte),
	onCardPayload func(context.Context, []byte) []byte,
) {
	backoff := c.initialBackoff

	for !c.isStopped() && ctx.Err() == nil {
		if onStateChange != nil {
			onStateChange(StateConnecting())
		}

		botInfo, infoErr := c.api.FetchBotInfo(ctx)
		if infoErr == nil {
			c.mu.Lock()
			cb := c.onBotInfo
			c.mu.Unlock()
			if cb != nil {
				cb(botInfo)
			}
		}
		endpoint, err := c.api.FetchWSEndpoint(ctx)
		if err != nil {
			if c.isStopped() || ctx.Err() != nil {
				break
			}
			if onStateChange != nil {
				onStateChange(StateFailed(err.Error()))
			}
		} else {
			if c.isStopped() || ctx.Err() != nil {
				break
			}
			dialCtx, dialCancel := context.WithTimeout(ctx, feishuRequestTimeout)
			conn, _, dialErr := websocket.Dial(dialCtx, endpoint.URL, &websocket.DialOptions{
				HTTPClient: c.api.HTTPClient(),
			})
			dialCancel()
			if dialErr != nil {
				if c.isStopped() || ctx.Err() != nil {
					break
				}
				if onStateChange != nil {
					onStateChange(StateFailed(dialErr.Error()))
				}
			} else {
				conn.SetReadLimit(feishuWSReadLimit)
				if onStateChange != nil {
					onStateChange(StateConnected(botInfo.AppName))
				}
				backoff = c.initialBackoff

				serviceID := extractFeishuServiceID(endpoint.URL)
				connErr := c.serveConnection(ctx, conn, serviceID, endpoint.PingInterval, onEventPayload, onCardPayload)
				_ = conn.Close(websocket.StatusGoingAway, "")
				c.clearChunks()

				if c.isStopped() || ctx.Err() != nil {
					break
				}
				if connErr != nil && onStateChange != nil {
					onStateChange(StateFailed(connErr.Error()))
				}
			}
		}

		if c.isStopped() || ctx.Err() != nil {
			break
		}
		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			break
		case <-timer.C:
		}
		backoff *= 2
		if backoff > c.maxBackoff {
			backoff = c.maxBackoff
		}
	}

	if c.isStopped() && onStateChange != nil {
		onStateChange(StateDisconnected())
	}
}

func (c *FeishuWebSocketClient) serveConnection(
	parentCtx context.Context,
	conn *websocket.Conn,
	serviceID int32,
	pingInterval time.Duration,
	onEventPayload func([]byte),
	onCardPayload func(context.Context, []byte) []byte,
) error {
	connCtx, cancel := context.WithCancel(parentCtx)
	defer cancel()

	var writeMu sync.Mutex
	writeBinary := func(data []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		wCtx, wCancel := context.WithTimeout(connCtx, feishuWSWriteTimeout)
		defer wCancel()
		return conn.Write(wCtx, websocket.MessageBinary, data)
	}

	// 启动心跳保活协程。
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		ticker := time.NewTicker(pingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-connCtx.Done():
				return
			case <-ticker.C:
				pingFrame := FeishuFrame{
					Service: serviceID,
					Method:  FeishuMethodControl,
					Headers: []FeishuFrameHeader{{Key: FeishuHeaderType, Value: FeishuTypePing}},
				}
				if err := writeBinary(pingFrame.Encode()); err != nil {
					_ = conn.Close(websocket.StatusAbnormalClosure, "")
					cancel()
					return
				}
				c.pruneExpiredChunks()
			}
		}
	}()

	var readErr error
	for connCtx.Err() == nil {
		_, data, err := conn.Read(connCtx)
		if err != nil {
			readErr = err
			break
		}
		frame, err := DecodeFeishuFrame(data)
		if err != nil {
			continue
		}
		ackFrame, eventPayload, ok := c.ProcessDataFrame(connCtx, frame, onCardPayload, FeishuCardCallbackTimeout)
		if !ok {
			continue
		}
		_ = writeBinary(ackFrame.Encode())
		if len(eventPayload) > 0 && onEventPayload != nil {
			onEventPayload(eventPayload)
		}
	}

	cancel()
	wg.Wait()
	return readErr
}

// ProcessDataFrame 处理单个数据帧（支持 event 与 card 帧），返回待发回的 ACK 帧及（普通事件时）重组后的完整载荷。
func (c *FeishuWebSocketClient) ProcessDataFrame(
	ctx context.Context,
	frame FeishuFrame,
	onCardPayload func(context.Context, []byte) []byte,
	cardTimeout time.Duration,
) (FeishuFrame, []byte, bool) {
	if frame.Method == FeishuMethodControl || frame.Method != FeishuMethodData {
		return FeishuFrame{}, nil, false
	}
	msgType, _ := frame.HeaderValue(FeishuHeaderType)
	if msgType != FeishuTypeEvent && msgType != FeishuTypeCard {
		return FeishuFrame{}, nil, false
	}

	startedAt := time.Now()
	fullPayload, complete := c.reassemblePayload(frame)
	if !complete {
		return FeishuFrame{}, nil, false
	}

	// 飞书长连接下发 card.action.trigger 时帧头 type 实际为 "event"，同时兼容显式 "card" 帧。
	isCardAction := msgType == FeishuTypeCard || IsFeishuCardActionEvent(fullPayload)
	if !isCardAction {
		ack := makeFeishuAckFrame(frame, nil, startedAt)
		return ack, fullPayload, true
	}

	if onCardPayload == nil {
		ack := makeFeishuAckFrame(frame, nil, startedAt)
		return ack, nil, true
	}

	if cardTimeout < feishuMinCardCallbackTimeout {
		cardTimeout = feishuMinCardCallbackTimeout
	}
	responseData := runCardCallbackWithTimeout(ctx, cardTimeout, func(cbCtx context.Context) []byte {
		return onCardPayload(cbCtx, fullPayload)
	})
	ack := makeFeishuAckFrame(frame, responseData, startedAt)
	return ack, nil, true
}

// EncodeFeishuAckPayload 构造飞书长连接 ACK 帧载荷（无业务数据时 {"code":200}，有数据时 data 为 base64）。
func EncodeFeishuAckPayload(responseData []byte) []byte {
	if len(responseData) == 0 {
		return []byte(`{"code":200}`)
	}
	payload := map[string]any{
		"code": 200,
		"data": base64.StdEncoding.EncodeToString(responseData),
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		return []byte(`{"code":200}`)
	}
	return encoded
}

func makeFeishuAckFrame(frame FeishuFrame, responseData []byte, startedAt time.Time) FeishuFrame {
	elapsedMs := max(int64(0), time.Since(startedAt).Milliseconds())
	headers := make([]FeishuFrameHeader, len(frame.Headers), len(frame.Headers)+1)
	copy(headers, frame.Headers)
	headers = append(headers, FeishuFrameHeader{
		Key:   FeishuHeaderBizRT,
		Value: strconv.FormatInt(elapsedMs, 10),
	})
	ack := frame
	ack.Headers = headers
	ack.Payload = EncodeFeishuAckPayload(responseData)
	return ack
}

func runCardCallbackWithTimeout(
	parentCtx context.Context,
	timeout time.Duration,
	fn func(context.Context) []byte,
) []byte {
	cbCtx, cancel := context.WithTimeout(parentCtx, timeout)
	defer cancel()

	ch := make(chan []byte, 1)
	go func() {
		ch <- fn(cbCtx)
	}()

	select {
	case res := <-ch:
		return res
	case <-cbCtx.Done():
		return nil
	}
}

func (c *FeishuWebSocketClient) reassemblePayload(frame FeishuFrame) ([]byte, bool) {
	sum := 1
	if rawSum, ok := frame.HeaderValue(FeishuHeaderSum); ok {
		if parsed, err := strconv.Atoi(rawSum); err == nil && parsed > 0 {
			sum = parsed
		}
	}
	seq := 0
	if rawSeq, ok := frame.HeaderValue(FeishuHeaderSeq); ok {
		if parsed, err := strconv.Atoi(rawSeq); err == nil && parsed >= 0 {
			seq = parsed
		}
	}
	msgID, _ := frame.HeaderValue(FeishuHeaderMessageID)
	if sum <= 1 || msgID == "" {
		return frame.Payload, true
	}

	c.chunksMu.Lock()
	defer c.chunksMu.Unlock()

	bucket := c.chunks[msgID]
	if bucket == nil {
		bucket = &feishuChunkBucket{
			total:     sum,
			parts:     make(map[int][]byte, sum),
			createdAt: time.Now(),
		}
		c.chunks[msgID] = bucket
	}
	partCopy := make([]byte, len(frame.Payload))
	copy(partCopy, frame.Payload)
	bucket.parts[seq] = partCopy

	if len(bucket.parts) < sum {
		return nil, false
	}
	delete(c.chunks, msgID)

	totalLen := 0
	for i := 0; i < sum; i++ {
		totalLen += len(bucket.parts[i])
	}
	combined := make([]byte, 0, totalLen)
	for i := 0; i < sum; i++ {
		combined = append(combined, bucket.parts[i]...)
	}
	return combined, true
}

func (c *FeishuWebSocketClient) pruneExpiredChunks() {
	c.chunksMu.Lock()
	defer c.chunksMu.Unlock()
	now := time.Now()
	for id, bucket := range c.chunks {
		if now.Sub(bucket.createdAt) > feishuChunkTimeout {
			delete(c.chunks, id)
		}
	}
}

func (c *FeishuWebSocketClient) clearChunks() {
	c.chunksMu.Lock()
	defer c.chunksMu.Unlock()
	c.chunks = make(map[string]*feishuChunkBucket)
}

func extractFeishuServiceID(rawURL string) int32 {
	parsed, err := url.Parse(rawURL)
	if err != nil {
		return 0
	}
	raw := strings.TrimSpace(parsed.Query().Get("service_id"))
	if raw == "" {
		return 0
	}
	v, err := strconv.ParseInt(raw, 10, 32)
	if err != nil {
		return 0
	}
	return int32(v)
}
