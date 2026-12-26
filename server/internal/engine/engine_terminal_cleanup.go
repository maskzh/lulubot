package engine

import (
	"context"
	"log"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// pendingTerminalCleanup 记录停止失败后等待复核重试清理的终端信息，重试前核对归属与终端指纹防止误杀同名新会话。
type pendingTerminalCleanup struct {
	OwnerBotID          string
	ExpectedSessionID   string
	ScheduleID          string
	ScheduleEpoch       int
	SubagentID          string
	ExpectedLive        bool
	ExpectedAddress     string
	ExpectedCreatedAt   *protocol.Timestamp
	ExpectedStatusSince *protocol.Timestamp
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
	entry.ExpectedStatusSince = cloneTimestampPtr(status.StatusSince)
	e.doSync(func() {
		e.pendingTerminalCleanups[name] = entry
	})
}

// recordFailedSubagentCleanup 记录同步子代理启动/首投失败且清理失败时的待回收终端。
func (e *Engine) recordFailedSubagentCleanup(ctx context.Context, termName, ownerBotID string) {
	e.recordFailedTerminalCleanup(ctx, termName, pendingTerminalCleanup{
		OwnerBotID: ownerBotID,
		SubagentID: termName,
	})
}

// clearPendingTerminalCleanup 清除已确认清理完成的待清理记录。
func (e *Engine) clearPendingTerminalCleanup(name string) {
	e.doSync(func() {
		delete(e.pendingTerminalCleanups, name)
	})
}

// retryPendingTerminalCleanupsLocked 在主状态循环内为待清理终端启动异步重试（同一终端避免并发重复尝试）。
func (e *Engine) retryPendingTerminalCleanupsLocked() {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	for name, entry := range e.pendingTerminalCleanups {
		if _, busy := e.reclaimingTerminalCleanups[name]; busy {
			continue
		}
		e.reclaimingTerminalCleanups[name] = struct{}{}
		termName := name
		cleanup := entry
		e.spawn(func(ctx context.Context) {
			defer e.doSync(func() {
				delete(e.reclaimingTerminalCleanups, termName)
			})
			if err := e.retryPendingTerminalCleanup(ctx, termName, cleanup); err != nil {
				log.Printf("[cleanup] 重试清理终端 %s 失败，将继续重试：%v", termName, err)
			}
		})
	}
}

// flushPendingTerminalCleanupFor 在复用终端前同步处理其待清理记录，仍失败则返回错误阻止复用旧终端。
func (e *Engine) flushPendingTerminalCleanupFor(ctx context.Context, name string) error {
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

// retryPendingTerminalCleanup 按归属与终端指纹复核后重试清理：已结束仅移除记录，仍存活且匹配时才停止终端。
func (e *Engine) retryPendingTerminalCleanup(ctx context.Context, name string, entry pendingTerminalCleanup) error {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return nil
	}
	if !e.pendingCleanupOwnerValid(entry) {
		e.clearPendingTerminalCleanup(name)
		return nil
	}
	status := e.runtime.QueryTerminalStatus(ctx, name)
	if status.State == protocol.BotStateOffline {
		if err := e.runtime.RemoveTerminalRecord(ctx, name); err != nil {
			return err
		}
		e.clearPendingTerminalCleanup(name)
		return nil
	}
	if !entry.ExpectedLive || !statusMatchesCleanupFingerprint(status, entry) {
		// 同名终端已不是失败时的那一个（如重置后新建），放弃清理避免误杀
		e.clearPendingTerminalCleanup(name)
		return nil
	}
	if err := e.runtime.StopTerminal(ctx, name); err != nil {
		return err
	}
	e.clearPendingTerminalCleanup(name)
	return nil
}

// pendingCleanupOwnerValid 核对待清理终端的归属 Bot、会话代次或计划代次未被变更或删除。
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
		if entry.ExpectedSessionID != "" && adapter.EffectiveSessionID(bot) != entry.ExpectedSessionID {
			return
		}
		if entry.ScheduleID != "" {
			for _, sc := range e.schedules {
				if sc.ID == entry.ScheduleID {
					valid = sc.BotID == entry.OwnerBotID &&
						sc.SessionMode == protocol.ScheduleSessionIsolated &&
						sc.SessionEpoch == entry.ScheduleEpoch
					return
				}
			}
			return
		}
		valid = true
	})
	return valid
}

// statusMatchesCleanupFingerprint 比较当前终端状态与失败时记录的终端指纹。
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
	if entry.ExpectedStatusSince != nil {
		if status.StatusSince == nil || !status.StatusSince.Equal(*entry.ExpectedStatusSince) {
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
