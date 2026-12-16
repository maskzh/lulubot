package im

import "sync"

// DefaultDedupCapacity 默认保留最近处理过的消息 ID 上限。
const DefaultDedupCapacity = 512

// Deduplicator 固定容量的线程安全消息去重器，防止 WebSocket 重推或断线重连导致重复投递。
type Deduplicator struct {
	mu       sync.Mutex
	capacity int
	seen     map[string]struct{}
	order    []string
}

// NewDeduplicator 构造指定容量的消息去重器（capacity <= 0 时使用默认值 512）。
func NewDeduplicator(capacity int) *Deduplicator {
	if capacity <= 0 {
		capacity = DefaultDedupCapacity
	}
	return &Deduplicator{
		capacity: capacity,
		seen:     make(map[string]struct{}, capacity),
		order:    make([]string, 0, capacity),
	}
}

// InsertIfNew 首次见到该 key 时记录并返回 true；空 key 或重复 key 返回 false。
func (d *Deduplicator) InsertIfNew(key string) bool {
	if key == "" {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()

	if _, exists := d.seen[key]; exists {
		return false
	}
	d.seen[key] = struct{}{}
	d.order = append(d.order, key)
	if len(d.order) > d.capacity {
		evicted := d.order[0]
		d.order = d.order[1:]
		delete(d.seen, evicted)
	}
	return true
}

// Contains 查询指定 key 当前是否在去重窗口内。
func (d *Deduplicator) Contains(key string) bool {
	if key == "" {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	_, ok := d.seen[key]
	return ok
}
