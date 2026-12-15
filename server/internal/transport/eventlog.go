package transport

import (
	"crypto/rand"
	"encoding/json"
	"fmt"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 事件环形缓冲区常量。
const (
	// DefaultEventByteBudget 事件环形缓冲区的默认字节预算（8 MiB）。
	DefaultEventByteBudget = 8 << 20
	// uuidByteCount UUID v4 的随机字节长度。
	uuidByteCount = 16
	// shrinkThresholdDivisor 当头部已淘汰数量超过总长度一半时触发切片收缩。
	shrinkThresholdDivisor = 2
)

type eventEntry struct {
	seq  int
	data []byte
}

// EventLog 按字节预算保存最近已编码的事件帧，用于断线重连后的 resume(cursor) 补发。
type EventLog struct {
	epoch      string
	byteBudget int
	seq        int
	entries    []eventEntry
	head       int
	bytes      int
}

// NewEventLog 创建指定字节预算的事件环形缓冲（byteBudget <= 0 时使用默认 8 MiB）。
func NewEventLog(byteBudget int) *EventLog {
	if byteBudget <= 0 {
		byteBudget = DefaultEventByteBudget
	}
	return &EventLog{
		epoch:      newUUIDv4(),
		byteBudget: byteBudget,
	}
}

// Cursor 返回当前最新的事件流游标。
func (l *EventLog) Cursor() protocol.EventCursor {
	return protocol.EventCursor{Epoch: l.epoch, Seq: l.seq}
}

// Append 为事件分配单调递增 seq、编码顶层事件帧并写入环形缓冲。
func (l *EventLog) Append(ev protocol.EngineEvent) ([]byte, protocol.EventCursor, error) {
	l.seq++
	seq := l.seq
	frame := protocol.NewEventFrame(ev, &seq)
	data, err := json.Marshal(frame)
	if err != nil {
		l.seq--
		return nil, l.Cursor(), err
	}
	l.entries = append(l.entries, eventEntry{seq: seq, data: data})
	l.bytes += len(data)
	for l.bytes > l.byteBudget && l.head < len(l.entries)-1 {
		l.bytes -= len(l.entries[l.head].data)
		l.head++
	}
	if l.head > len(l.entries)/shrinkThresholdDivisor {
		remaining := make([]eventEntry, len(l.entries)-l.head)
		copy(remaining, l.entries[l.head:])
		l.entries = remaining
		l.head = 0
	}
	return data, l.Cursor(), nil
}

// EventsAfter 返回 cursor 之后的全部已编码事件帧；若 epoch 不一致或所需事件已被淘汰则返回 false。
func (l *EventLog) EventsAfter(cursor protocol.EventCursor) ([][]byte, bool) {
	if cursor.Epoch != l.epoch || cursor.Seq < 0 || cursor.Seq > l.seq {
		return nil, false
	}
	if cursor.Seq == l.seq {
		return [][]byte{}, true
	}
	live := l.entries[l.head:]
	if len(live) == 0 || live[0].seq > cursor.Seq+1 {
		return nil, false
	}
	out := make([][]byte, 0, len(live))
	for _, entry := range live {
		if entry.seq > cursor.Seq {
			out = append(out, entry.data)
		}
	}
	return out, true
}

func newUUIDv4() string {
	var b [uuidByteCount]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
