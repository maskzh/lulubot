package engine

import (
	"sync"
	"time"
)

// blockingSurfaceWaiter 管理 blocking 交互卡片的即时唤醒通道集合（跨协程并发安全）。
type blockingSurfaceWaiter struct {
	mu      sync.Mutex
	waiters map[string]chan struct{}
}

func newBlockingSurfaceWaiter() *blockingSurfaceWaiter {
	return &blockingSurfaceWaiter{
		waiters: make(map[string]chan struct{}),
	}
}

func (w *blockingSurfaceWaiter) register(surfaceID string) chan struct{} {
	w.mu.Lock()
	defer w.mu.Unlock()
	ch := make(chan struct{}, 1)
	w.waiters[surfaceID] = ch
	return ch
}

func (w *blockingSurfaceWaiter) unregister(surfaceID string, ch chan struct{}) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if cur, ok := w.waiters[surfaceID]; ok && cur == ch {
		delete(w.waiters, surfaceID)
	}
}

func (w *blockingSurfaceWaiter) wake(surfaceID string) {
	w.mu.Lock()
	ch, ok := w.waiters[surfaceID]
	w.mu.Unlock()
	if !ok {
		return
	}
	select {
	case ch <- struct{}{}:
	default:
	}
}

func (w *blockingSurfaceWaiter) wakeAll() {
	w.mu.Lock()
	waiters := make([]chan struct{}, 0, len(w.waiters))
	for _, ch := range w.waiters {
		waiters = append(waiters, ch)
	}
	w.mu.Unlock()
	for _, ch := range waiters {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
}

// surfaceSyncState 仅由 runLoop 单写者访问的卡片通知与 IM 卡片同步状态。
type surfaceSyncState struct {
	initialized      bool
	knownBlockingIDs map[string]struct{}
	syncedIMUpdated  map[string]time.Time
	sendingIMIDs     map[string]struct{}
}

func newSurfaceSyncState() *surfaceSyncState {
	return &surfaceSyncState{
		knownBlockingIDs: make(map[string]struct{}),
		syncedIMUpdated:  make(map[string]time.Time),
		sendingIMIDs:     make(map[string]struct{}),
	}
}

// postReplyGrace 记录某 Bot 在 reply 结单后暂时隐藏 loading 的静默窗口。
type postReplyGrace struct {
	turn      *int
	until     time.Time
	lastFgCmd string
	timer     *time.Timer
}

// turnLifecycleState 仅由 runLoop 单写者访问的回合结算定时器与抑制态追踪器。
type turnLifecycleState struct {
	settleChecks         map[string]*time.Timer
	blockedRecheckTimers map[string]*time.Timer
	postReplyGraces      map[string]*postReplyGrace
}

func newTurnLifecycleState() *turnLifecycleState {
	return &turnLifecycleState{
		settleChecks:         make(map[string]*time.Timer),
		blockedRecheckTimers: make(map[string]*time.Timer),
		postReplyGraces:      make(map[string]*postReplyGrace),
	}
}

func (t *turnLifecycleState) cancelSettle(taskID string) {
	if timer, ok := t.settleChecks[taskID]; ok {
		timer.Stop()
		delete(t.settleChecks, taskID)
	}
}

func (t *turnLifecycleState) cancelBlockedRecheck(terminal string) {
	if timer, ok := t.blockedRecheckTimers[terminal]; ok {
		timer.Stop()
		delete(t.blockedRecheckTimers, terminal)
	}
}

func (t *turnLifecycleState) cancelPostReplyGrace(botID string) {
	if grace, ok := t.postReplyGraces[botID]; ok {
		if grace.timer != nil {
			grace.timer.Stop()
		}
		delete(t.postReplyGraces, botID)
	}
}

func (t *turnLifecycleState) stopAllTimers() {
	for id, timer := range t.settleChecks {
		timer.Stop()
		delete(t.settleChecks, id)
	}
	for term, timer := range t.blockedRecheckTimers {
		timer.Stop()
		delete(t.blockedRecheckTimers, term)
	}
	for botID, grace := range t.postReplyGraces {
		if grace.timer != nil {
			grace.timer.Stop()
		}
		delete(t.postReplyGraces, botID)
	}
}
