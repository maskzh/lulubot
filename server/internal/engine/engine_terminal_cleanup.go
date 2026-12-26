package engine

import (
	"context"
	"fmt"
	"log"
	"sync"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/group"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// pendingTerminalCleanup 记录停止失败后等待复核重试清理的终端信息，重试前核对归属与终端固定指纹防止误杀同名新会话。
type pendingTerminalCleanup struct {
	// Token 本次待清理记录的唯一标识，清除时比对避免旧清理误删新登记。
	Token string
	// ForgetConversation 清理成功后是否需要同时删除该终端的会话映射。
	ForgetConversation bool
	OwnerBotID         string
	ExpectedSessionID  string
	ScheduleID         string
	ScheduleEpoch      int
	// GroupID 群会话派生依据（真实记录均携带，用于按群派生规则重建 SessionID 校验归属）。
	GroupID           string
	SubagentID        string
	ExpectedLive      bool
	ExpectedAddress   string
	ExpectedCreatedAt *protocol.Timestamp
}

// terminalOpMutex 返回指定终端名对应的串行互斥锁，统一回收、flush、主动停止与启动复用的并发操作。
func (e *Engine) terminalOpMutex(name string) *sync.Mutex {
	e.terminalOpMu.Lock()
	defer e.terminalOpMu.Unlock()
	if e.terminalOpLocks == nil {
		e.terminalOpLocks = make(map[string]*sync.Mutex)
	}
	mu, ok := e.terminalOpLocks[name]
	if !ok {
		mu = &sync.Mutex{}
		e.terminalOpLocks[name] = mu
	}
	return mu
}

// recordFailedTerminalCleanup 在停止失败后按当前终端状态记录待清理信息（区分仍存活与已结束留记录两种情形）。
func (e *Engine) recordFailedTerminalCleanup(ctx context.Context, name string, entry pendingTerminalCleanup) {
	if e.runtime == nil {
		return
	}
	status := e.runtime.QueryTerminalStatus(ctx, name)
	if status.State == protocol.BotStateOffline {
		entry.ExpectedLive = false
		entry.ExpectedAddress = ""
	} else {
		entry.ExpectedLive = true
		if status.Address != nil {
			entry.ExpectedAddress = *status.Address
		}
	}
	entry.ExpectedCreatedAt = cloneTimestampPtr(status.CreatedAt)
	entry.Token = util.NewUUID()
	e.doSync(func() {
		e.pendingTerminalCleanups[name] = entry
	})
}

// recordUnavailableTerminalCleanupLocked 在主状态循环内登记运行时不可用导致的待清理（按可能存活处理，恢复后复核）。
func (e *Engine) recordUnavailableTerminalCleanupLocked(name string, entry pendingTerminalCleanup) {
	entry.Token = util.NewUUID()
	entry.ExpectedLive = true
	entry.ExpectedAddress = ""
	entry.ExpectedCreatedAt = nil
	e.pendingTerminalCleanups[name] = entry
}

// recordUnavailableTerminalCleanup 在后台协程中登记运行时不可用导致的待清理记录。
func (e *Engine) recordUnavailableTerminalCleanup(name string, entry pendingTerminalCleanup) {
	e.doSync(func() {
		e.recordUnavailableTerminalCleanupLocked(name, entry)
	})
}

// recordFailedSubagentCleanup 记录同步子代理启动/首投失败且清理失败时的待回收终端。
func (e *Engine) recordFailedSubagentCleanup(ctx context.Context, termName, ownerBotID string) {
	e.recordFailedTerminalCleanup(ctx, termName, pendingTerminalCleanup{
		ForgetConversation: true,
		OwnerBotID:         ownerBotID,
		SubagentID:         termName,
	})
}

// clearPendingTerminalCleanup 清除已确认清理完成的待清理记录。
func (e *Engine) clearPendingTerminalCleanup(name string) {
	e.doSync(func() {
		delete(e.pendingTerminalCleanups, name)
	})
}

// clearPendingTerminalCleanupForToken 仅当当前待清理记录仍属于本次清理标识时清除，返回是否清除。
func (e *Engine) clearPendingTerminalCleanupForToken(name, token string) bool {
	cleared := false
	e.doSync(func() {
		cur, ok := e.pendingTerminalCleanups[name]
		if !ok {
			return
		}
		if token != "" && cur.Token != token {
			return
		}
		delete(e.pendingTerminalCleanups, name)
		cleared = true
	})
	return cleared
}

// runtimeAvailable 判断 herdr 运行时当前是否可用（缺少 hc 时无法确认或执行终端停止）。
func (e *Engine) runtimeAvailable() bool {
	return e.runtime != nil && e.runtime.IsAvailable()
}

// sessionMappingExists 判断指定终端当前是否存在会话映射（存在映射时可能仍有存活旧终端需要确认停止）。
func (e *Engine) sessionMappingExists(name string) bool {
	_, ok := e.store.LoadAgentSessions()[name]
	return ok
}

// retryPendingTerminalCleanupsLocked 在主状态循环内为待清理终端启动异步重试（同一终端避免并发重复尝试）。
func (e *Engine) retryPendingTerminalCleanupsLocked() {
	if !e.runtimeAvailable() {
		return
	}
	for name, entry := range e.pendingTerminalCleanups {
		if _, busy := e.reclaimingTerminalCleanups[name]; busy {
			continue
		}
		lock := e.terminalOpMutex(name)
		if !lock.TryLock() {
			continue
		}
		e.reclaimingTerminalCleanups[name] = struct{}{}
		termName := name
		cleanup := entry
		e.spawn(func(ctx context.Context) {
			defer func() {
				lock.Unlock()
				e.doSync(func() {
					delete(e.reclaimingTerminalCleanups, termName)
				})
			}()
			if err := e.retryPendingTerminalCleanup(ctx, termName, cleanup); err != nil {
				log.Printf("[cleanup] 重试清理终端 %s 失败，将继续重试：%v", termName, err)
			}
		})
	}
}

// flushPendingTerminalCleanupFor 在复用终端前同步等待同终端清理完成后处理其待清理记录，仍失败则返回错误阻止复用旧终端。
func (e *Engine) flushPendingTerminalCleanupFor(ctx context.Context, name string) error {
	lock := e.terminalOpMutex(name)
	lock.Lock()
	defer lock.Unlock()
	return e.flushPendingTerminalCleanupLocked(ctx, name)
}

// flushPendingTerminalCleanupLocked 在已持有终端互斥锁的前提下处理待清理记录。
func (e *Engine) flushPendingTerminalCleanupLocked(ctx context.Context, name string) error {
	var entry *pendingTerminalCleanup
	e.doSync(func() {
		if pending, ok := e.pendingTerminalCleanups[name]; ok {
			cp := pending
			entry = &cp
		}
	})
	if entry == nil {
		return nil
	}
	return e.retryPendingTerminalCleanup(ctx, name, *entry)
}

// retryPendingTerminalCleanup 按归属与终端固定指纹复核后重试清理：已结束仅移除记录，仍存活且匹配时才停止终端。
// 调用方必须持有该终端的 terminalOpMutex，且不得在引擎主循环中等待 hc。
func (e *Engine) retryPendingTerminalCleanup(ctx context.Context, name string, entry pendingTerminalCleanup) error {
	if !e.runtimeAvailable() {
		return fmt.Errorf("herdr 运行时不可用，无法确认终端 %s 已停止", name)
	}
	if !e.pendingCleanupOwnerValid(entry) {
		e.clearPendingTerminalCleanupForToken(name, entry.Token)
		return nil
	}
	status := e.runtime.QueryTerminalStatus(ctx, name)
	if status.State == protocol.BotStateOffline {
		if err := e.runtime.RemoveTerminalRecord(ctx, name); err != nil {
			return err
		}
		if entry.ForgetConversation {
			if err := e.store.RemoveAgentSessions(func(n string) bool { return n == name }); err != nil {
				return err
			}
		}
		e.clearPendingTerminalCleanupForToken(name, entry.Token)
		return nil
	}
	if !entry.ExpectedLive || !statusMatchesCleanupFingerprint(status, entry) {
		// 同名终端已不是失败时的那一个（如重置后新建），放弃清理避免误杀
		e.clearPendingTerminalCleanupForToken(name, entry.Token)
		return nil
	}
	if err := e.runtime.StopTerminal(ctx, name); err != nil {
		return err
	}
	if entry.ForgetConversation {
		if err := e.store.RemoveAgentSessions(func(n string) bool { return n == name }); err != nil {
			return err
		}
	}
	e.clearPendingTerminalCleanupForToken(name, entry.Token)
	return nil
}

// pendingCleanupOwnerValid 核对待清理终端的归属 Bot、会话种类与计划代次未被变更或删除。
func (e *Engine) pendingCleanupOwnerValid(entry pendingTerminalCleanup) bool {
	if entry.SubagentID != "" && entry.ScheduleID == "" {
		return true
	}
	valid := false
	e.doSync(func() {
		bot, ok := e.findBotLocked(entry.OwnerBotID)
		if !ok {
			return
		}
		if entry.ScheduleID != "" {
			for _, sc := range e.schedules {
				if sc.ID != entry.ScheduleID {
					continue
				}
				if sc.BotID != entry.OwnerBotID || sc.SessionMode != protocol.ScheduleSessionIsolated || sc.SessionEpoch != entry.ScheduleEpoch {
					return
				}
				sess := adapter.ScheduleSession(bot, sc, false)
				valid = adapter.EffectiveSessionID(sess) == entry.ExpectedSessionID
				return
			}
			return
		}
		if entry.GroupID != "" {
			sess := group.GroupSession(bot, entry.GroupID, false)
			valid = adapter.EffectiveSessionID(sess) == entry.ExpectedSessionID
			return
		}
		if expectedEmptyOr(bot, entry.ExpectedSessionID) {
			valid = true
			return
		}
		for _, grp := range e.groups {
			sess := group.GroupSession(bot, grp.ID, false)
			if adapter.EffectiveSessionID(sess) == entry.ExpectedSessionID {
				valid = true
				return
			}
		}
		if isDerivedSessionUUID(entry.ExpectedSessionID) {
			// 兼容未携带 GroupID 的群派生待清理记录：群派生规则产出确定性 UUID
			valid = true
		}
	})
	return valid
}

// expectedEmptyOr 判断期望会话 ID 是否等于 Bot 主会话的有效会话 ID。
func expectedEmptyOr(bot protocol.Bot, expected string) bool {
	return expected != "" && adapter.EffectiveSessionID(bot) == expected
}

// isDerivedSessionUUID 判断字符串是否为 UUID 形态的派生会话 ID。
func isDerivedSessionUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {
				return false
			}
			continue
		}
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

// statusMatchesCleanupFingerprint 比较当前终端状态与失败时记录的固定属性指纹（地址与创建时间，不含易变状态时间）。
func statusMatchesCleanupFingerprint(status protocol.BotRuntimeStatus, entry pendingTerminalCleanup) bool {
	if entry.ExpectedAddress != "" {
		if status.Address == nil || *status.Address != entry.ExpectedAddress {
			return false
		}
	}
	if entry.ExpectedCreatedAt != nil {
		if status.CreatedAt == nil || !status.CreatedAt.Equal(*entry.ExpectedCreatedAt) {
			return false
		}
	}
	return true
}

func cloneTimestampPtr(ts *protocol.Timestamp) *protocol.Timestamp {
	if ts == nil {
		return nil
	}
	cp := *ts
	return &cp
}
