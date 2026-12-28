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
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 连接队列与读写缓冲区常量。
const (
	// outboundQueueCapacity 单条连接待发送帧队列容量。
	outboundQueueCapacity = 256
	// unixReaderBufferSize Unix Socket 读缓冲初始大小（64 KiB）。
	unixReaderBufferSize = 64 * 1024
	// writeTimeoutBase 单帧写入基础超时下限（小帧与控制帧）。
	writeTimeoutBase = 10 * time.Second
	// writeMinBytesPerSec 计算大帧写入超时所假设的保守最低吞吐（64 KiB/s ≈ 0.5 Mbps，兼容低带宽中继）。
	writeMinBytesPerSec = 64 * 1024
	// writeTimeoutMax 单帧写入超时上限，防止半开僵死连接无限挂起写协程。
	writeTimeoutMax = 180 * time.Second
	// writeTimeoutMaxExtraBytes 触发写超时上限所需的最小字节数，防止超大值乘法溢出。
	writeTimeoutMaxExtraBytes = int((writeTimeoutMax - writeTimeoutBase) / time.Second * writeMinBytesPerSec)
	// wsCloseGrace WebSocket 发送关闭帧后等待对端回执的最短宽限时长。
	wsCloseGrace = 200 * time.Millisecond
)

// ErrFrameTooLarge 帧大小超出协议上限（64 MiB）。
var ErrFrameTooLarge = errors.New("帧大小超出 64 MiB 上限")

type outboundItem struct {
	data []byte
	done chan error
}

// Conn 抽象一条已建立的客户端帧连接（本机 Unix Socket NDJSON 或远程 WebSocket）。
type Conn struct {
	id        uint64
	isRemote  bool
	peer      string
	ctx       context.Context
	cancel    context.CancelFunc
	sendCh    chan outboundItem
	closeOnce sync.Once
	closedCh  chan struct{}
	closeFn   func()
}

// frameWriteTimeout 按帧字节数计算写入超时：小帧保底 writeTimeoutBase，大帧按保守最低吞吐线性延长并封顶。
func frameWriteTimeout(payloadBytes int) time.Duration {
	if payloadBytes <= 0 {
		return writeTimeoutBase
	}
	if payloadBytes >= writeTimeoutMaxExtraBytes {
		return writeTimeoutMax
	}
	return writeTimeoutBase + time.Duration(payloadBytes)*time.Second/writeMinBytesPerSec
}

func newConn(id uint64, isRemote bool, peer string, writeFn func([]byte) error, closeFn func(), onWriteErr func(payloadBytes int, err error)) *Conn {
	ctx, cancel := context.WithCancel(context.Background())
	c := &Conn{
		id:       id,
		isRemote: isRemote,
		peer:     peer,
		ctx:      ctx,
		cancel:   cancel,
		sendCh:   make(chan outboundItem, outboundQueueCapacity),
		closedCh: make(chan struct{}),
		closeFn:  closeFn,
	}
	go func() {
		for {
			select {
			case <-c.closedCh:
				return
			case item := <-c.sendCh:
				err := writeFn(item.data)
				if item.done != nil {
					item.done <- err
				}
				if err != nil {
					if onWriteErr != nil && c.ctx.Err() == nil {
						onWriteErr(len(item.data), err)
					}
					c.Close()
					return
				}
			}
		}
	}()
	return c
}

// ID 返回连接在当前服务端实例内的唯一编号。
func (c *Conn) ID() uint64 { return c.id }

// IsRemote 返回该连接是否为远程 WebSocket 连接。
func (c *Conn) IsRemote() bool { return c.isRemote }

// Peer 返回对端地址描述（用于日志）。
func (c *Conn) Peer() string { return c.peer }

// AvailableSendCapacity 返回出站发送队列当前剩余槽位数，供批量补发前判断是否应回退全量快照。
func (c *Conn) AvailableSendCapacity() int {
	if c == nil || c.sendCh == nil {
		return 0
	}
	avail := cap(c.sendCh) - len(c.sendCh)
	if avail < 0 {
		return 0
	}
	return avail
}

// Context 返回随该连接生命周期取消的上下文（连接断开时取消，供长阻塞 RPC 感知断连）。
func (c *Conn) Context() context.Context {
	if c == nil || c.ctx == nil {
		return context.Background()
	}
	return c.ctx
}

// SendRaw 异步发送已编码的原始 JSON 帧字节（队列满时关闭慢客户端，避免阻塞引擎主循环）。
func (c *Conn) SendRaw(data []byte) {
	select {
	case <-c.closedCh:
		return
	case c.sendCh <- outboundItem{data: data}:
	default:
		c.Close()
	}
}

// SendFrame 异步编码并发送一个 ServerFrame。
func (c *Conn) SendFrame(frame protocol.ServerFrame) {
	data, err := json.Marshal(frame)
	if err != nil {
		return
	}
	c.SendRaw(data)
}

// SendFrameSync 同步刷出一个 ServerFrame（用于错误应答后立即断连、stopServer/shutdown 应答落网）。
func (c *Conn) SendFrameSync(frame protocol.ServerFrame) error {
	data, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	done := make(chan error, 1)
	select {
	case <-c.closedCh:
		return io.ErrClosedPipe
	case c.sendCh <- outboundItem{data: data, done: done}:
	}
	select {
	case err := <-done:
		return err
	case <-c.closedCh:
		return io.ErrClosedPipe
	case <-time.After(frameWriteTimeout(len(data))):
		return context.DeadlineExceeded
	}
}

// Close 关闭底层传输连接并停止写协程。
func (c *Conn) Close() {
	c.closeOnce.Do(func() {
		if c.cancel != nil {
			c.cancel()
		}
		close(c.closedCh)
		if c.closeFn != nil {
			c.closeFn()
		}
	})
}

// readNDJSONFrame 从 bufio.Reader 读取一行不超过 maxBytes 的 NDJSON 帧（自动跳过空行）。
func readNDJSONFrame(r *bufio.Reader, maxBytes int) ([]byte, error) {
	for {
		var buf []byte
		for {
			part, err := r.ReadSlice('\n')
			if len(part) > 0 {
				if len(buf)+len(part) > maxBytes+1 {
					return nil, ErrFrameTooLarge
				}
				buf = append(buf, part...)
			}
			if err == nil {
				break
			}
			if errors.Is(err, bufio.ErrBufferFull) {
				continue
			}
			if errors.Is(err, io.EOF) && len(buf) > 0 {
				break
			}
			return nil, err
		}
		trimmed := bytes.TrimSpace(buf)
		if len(trimmed) == 0 {
			continue
		}
		if len(trimmed) > maxBytes {
			return nil, ErrFrameTooLarge
		}
		return trimmed, nil
	}
}

func newUnixConn(id uint64, nc net.Conn) *Conn {
	writeFn := func(data []byte) error {
		line := make([]byte, len(data)+1)
		copy(line, data)
		line[len(data)] = '\n'
		_ = nc.SetWriteDeadline(time.Now().Add(frameWriteTimeout(len(line))))
		_, err := nc.Write(line)
		return err
	}
	return newConn(id, false, "unix", writeFn, func() { _ = nc.Close() }, nil)
}

func newWebSocketConn(id uint64, ws *websocket.Conn, peer string, onWriteErr func(payloadBytes int, err error)) *Conn {
	writeFn := func(data []byte) error {
		ctx, cancel := context.WithTimeout(context.Background(), frameWriteTimeout(len(data)))
		defer cancel()
		return ws.Write(ctx, websocket.MessageText, data)
	}
	return newConn(id, true, peer, writeFn, func() {
		go func() {
			timer := time.AfterFunc(wsCloseGrace, func() {
				_ = ws.CloseNow()
			})
			_ = ws.Close(websocket.StatusNormalClosure, "")
			timer.Stop()
		}()
	}, onWriteErr)
}

// DialUnixFrame 发送单个请求并读取服务端回复（供 CLI 工具与测试使用）。
func DialUnixFrame(socketPath string, timeout time.Duration, frames ...protocol.ClientFrame) ([]protocol.InboundServerFrame, error) {
	nc, err := net.DialTimeout("unix", socketPath, timeout)
	if err != nil {
		return nil, err
	}
	defer nc.Close()
	_ = nc.SetDeadline(time.Now().Add(timeout))
	reader := bufio.NewReaderSize(nc, unixReaderBufferSize)
	replies := make([]protocol.InboundServerFrame, 0, len(frames))
	for _, f := range frames {
		raw, err := json.Marshal(f)
		if err != nil {
			return nil, err
		}
		if _, err := nc.Write(append(raw, '\n')); err != nil {
			return nil, err
		}
		line, err := readNDJSONFrame(reader, protocol.MaxFrameSize)
		if err != nil {
			return nil, err
		}
		inbound, err := protocol.DecodeServerFrame(line)
		if err != nil {
			return nil, fmt.Errorf("解码服务端应答失败: %w", err)
		}
		replies = append(replies, inbound)
	}
	return replies, nil
}
