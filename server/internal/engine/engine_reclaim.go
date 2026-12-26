package engine

import (
	"context"
	"fmt"
	"log"
	"reflect"
	"sort"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// --- 编码子代理状态刷新与停止 ---

func (e *Engine) refreshSubagents(ctx context.Context) {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	var shouldRun bool
	e.doSync(func() {
		if e.refreshingSubagents {
			e.needsSubagentRefresh = true
			return
		}
		e.refreshingSubagents = true
		shouldRun = true
	})
	if !shouldRun {
		return
	}

	for {
		e.loadSubagentsOnce(ctx)
		var again bool
		e.doSync(func() {
			if e.needsSubagentRefresh {
				e.needsSubagentRefresh = false
				again = true
			} else {
				e.refreshingSubagents = false
			}
		})
		if !again {
			return
		}
	}
}

func (e *Engine) loadSubagentsOnce(ctx context.Context) {
	var (
		botsSnapshot           []protocol.Bot
		prevByName             map[string]protocol.SubagentTerminalInfo
		shouldNotifyTransition bool
	)
	if !e.doSync(func() {
		botsSnapshot = append([]protocol.Bot(nil), e.bots...)
		prevByName = make(map[string]protocol.SubagentTerminalInfo)
		for _, list := range e.subagentsByBot {
			for _, item := range list {
				prevByName[item.Name] = item
			}
		}
		shouldNotifyTransition = e.hasLoadedInitialSubagents
	}) {
		return
	}

	nextMap := make(map[string][]protocol.SubagentTerminalInfo)
	var mu sync.Mutex
	var wg sync.WaitGroup
	now := e.clock().UTC()

	for _, b := range botsSnapshot {
		wg.Add(1)
		go func(bot protocol.Bot) {
			defer wg.Done()
			listed := e.runtime.ListSubagents(ctx, bot.HerdrSessionName, false)
			if len(listed) == 0 {
				return
			}
			detailed := make([]protocol.SubagentTerminalInfo, 0, len(listed))
			for _, item := range listed {
				snap := item
				if full := e.runtime.GetSubagentInfo(ctx, item.Name); full != nil {
					snap = *full
				}
				snap.Status.Title = nil
				if !snap.IsLive {
					continue
				}
				var prev *protocol.SubagentTerminalInfo
				if p, ok := prevByName[snap.Name]; ok {
					cp := p
					prev = &cp
				}
				snap.Elapsed = computeSubagentElapsed(snap, prev, now)
				detailed = append(detailed, snap)
			}
			if len(detailed) > 0 {
				sort.Slice(detailed, func(i, j int) bool { return detailed[i].Name < detailed[j].Name })
				mu.Lock()
				nextMap[bot.ID] = detailed
				mu.Unlock()
			}
		}(b)
	}
	wg.Wait()

	e.doSync(func() {
		if !reflect.DeepEqual(e.subagentsByBot, nextMap) {
			e.subagentsByBot = nextMap
			e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByBot: copySubagentsMap(e.subagentsByBot)})
		}
		liveNames := make(map[string]struct{})
		for _, list := range nextMap {
			for _, item := range list {
				liveNames[item.Name] = struct{}{}
			}
		}
		nowCheck := e.clock().UTC()
		for oldName := range prevByName {
			if _, ok := liveNames[oldName]; !ok {
				e.scheduleBlockedRecheckLocked(oldName, protocol.BotRuntimeStatus{State: protocol.BotStateOffline}, nowCheck)
				e.blockedAlerts.shouldAlert(oldName, protocol.BotRuntimeStatus{State: protocol.BotStateOffline}, false, nowCheck)
			}
		}
		for botID, items := range nextMap {
			bot, ok := e.findBotLocked(botID)
			if !ok {
				continue
			}
			for _, item := range items {
				e.scheduleBlockedRecheckLocked(item.Name, item.Status, nowCheck)
				if e.blockedAlerts.shouldAlert(item.Name, item.Status, e.runtime.IsAutoConfirming(item.Name), nowCheck) && shouldNotifyTransition {
					name := item.Name
					var msg *string
					if item.Status.Blocked != nil && item.Status.Blocked.Message != nil {
						msg = item.Status.Blocked.Message
					} else if item.Status.Message != nil {
						msg = item.Status.Message
					}
					e.notifyLocked(bot, protocol.BotNotificationKind{
						Kind:         protocol.NotifyKindSubagentBlocked,
						SubagentName: &name,
						Message:      msg,
					}, nil)
				}
			}
		}
		e.hasLoadedInitialSubagents = true
	})

	e.reconcileWatchedSubagents(ctx, nextMap)
}

func computeSubagentElapsed(cur protocol.SubagentTerminalInfo, prev *protocol.SubagentTerminalInfo, observedAt time.Time) *protocol.SubagentElapsed {
	if !cur.IsLive {
		return nil
	}
	var prior *protocol.SubagentTerminalInfo
	if prev != nil {
		same := true
		if prev.Status.CreatedAt != nil && cur.Status.CreatedAt != nil && !prev.Status.CreatedAt.Equal(*cur.Status.CreatedAt) {
			same = false
		}
		if prev.Address != nil && cur.Address != nil && *prev.Address != *cur.Address {
			same = false
		}
		if same {
			prior = prev
		}
	}

	var prevTurn, curTurn *int
	if prior != nil {
		prevTurn = prior.Status.Turn
		if prevTurn == nil {
			prevTurn = prior.Turn
		}
	}
	curTurn = cur.Status.Turn
	if curTurn == nil {
		curTurn = cur.Turn
	}
	sameTurn := prevTurn == nil || curTurn == nil || *prevTurn == *curTurn

	transition := observedAt
	if cur.Status.StatusSince != nil {
		transition = cur.Status.StatusSince.Time
	}

	switch cur.Status.State {
	case protocol.BotStateWorking:
		if sameTurn && prior != nil && prior.Elapsed != nil && prior.Elapsed.Type == protocol.SubagentElapsedWorking {
			return prior.Elapsed
		}
		ts := protocol.NewTimestamp(transition)
		return &protocol.SubagentElapsed{Type: protocol.SubagentElapsedWorking, Since: &ts}
	case protocol.BotStateBlocked, protocol.BotStateIdle:
		if prior == nil || prior.Elapsed == nil {
			return nil
		}
		if prior.Elapsed.Type == protocol.SubagentElapsedWorking && prior.Elapsed.Since != nil {
			if prevTurn != nil && curTurn != nil && !sameTurn && !(*curTurn > *prevTurn && *curTurn-1 == *prevTurn) {
				return nil
			}
			sec := max(0, int(transition.Sub(prior.Elapsed.Since.Time).Seconds()))
			return &protocol.SubagentElapsed{Type: protocol.SubagentElapsedStopped, Seconds: &sec}
		}
		if prior.Elapsed.Type == protocol.SubagentElapsedStopped && sameTurn {
			return prior.Elapsed
		}
		return nil
	default:
		return nil
	}
}

// stopSubagent 客户端停止子代理入口：与 MCP subagent_stop 共用主动停止流程，失败向调用方返回并保留重试状态。
func (e *Engine) stopSubagent(ctx context.Context, name string) error {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return fmt.Errorf("未配置可用的 herdr 运行时")
	}
	if err := e.stopSubagentTerminal(ctx, name); err != nil {
		return err
	}
	e.spawn(func(ctx context.Context) {
		e.refreshSubagents(ctx)
	})
	return nil
}

// --- 空闲会话回收 ---

func (e *Engine) reclaimIdleSessionsIfDueLocked(now time.Time) {
	if !e.lastIdleReclaimCheckAt.IsZero() && now.Sub(e.lastIdleReclaimCheckAt) < e.idleReclaimCheckEvery {
		return
	}
	e.lastIdleReclaimCheckAt = now
	e.reclaimIdleSessionsLocked(now)
}

func (e *Engine) reclaimIdleSessionsLocked(now time.Time) {
	if !e.hasLoadedInitialRuntimeStates || e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	// 0. 重试此前停止失败的终端清理（含 kill 成功但 rm 失败留下的 finished 记录）
	e.retryPendingTerminalCleanupsLocked()
	// 1. 回收空闲的独立定时任务后台会话
	for _, item := range e.isolatedScheduleSessionsLocked() {
		st, ok := e.scheduleSessionStatuses[item.sched.ID]
		if !ok {
			continue
		}
		if e.shouldReclaimSession(st, now, false, false, e.runtime.IsAutoConfirming(item.session.HerdrSessionName), item.sched.NextFireAt) {
			e.stopScheduleSessionLocked(item.sched, item.bot, false)
		}
	}

	// 2. 回收空闲的 Bot 单聊主会话
	for _, bot := range e.bots {
		st, ok := e.botStatuses[bot.ID]
		if !ok {
			continue
		}
		if _, reclaiming := e.reclaimingBotIDs[bot.ID]; reclaiming {
			continue
		}
		if !e.canReclaimMainSessionLocked(bot, st, now) {
			continue
		}
		e.reclaimingBotIDs[bot.ID] = struct{}{}
		since := st.StatusSince
		target := bot
		e.spawn(func(ctx context.Context) {
			lock := e.terminalOpMutex(target.HerdrSessionName)
			lock.Lock()
			latest := e.runtime.QueryTerminalStatus(ctx, target.HerdrSessionName)
			stillIdle := latest.State == protocol.BotStateIdle && sameTimestampPtr(latest.StatusSince, since)
			if stillIdle {
				var hasPending bool
				if e.doSync(func() {
					hasPending = e.hasPendingMainTaskLocked(target.ID)
				}) && !hasPending {
					if err := e.runtime.StopTerminal(ctx, target.HerdrSessionName); err != nil {
						// 停止失败时保留状态并登记待清理，下一次回收检查会再次尝试（含 finished 残留记录）
						log.Printf("[reclaim] 回收空闲终端 %s 失败，将在下次检查重试：%v", target.HerdrSessionName, err)
						e.recordFailedTerminalCleanup(ctx, target.HerdrSessionName, pendingTerminalCleanup{
							OwnerBotID:        target.ID,
							ExpectedSessionID: adapter.EffectiveSessionID(target),
						})
					} else {
						e.clearPendingTerminalCleanup(target.HerdrSessionName)
					}
				}
			}
			lock.Unlock()
			e.doSync(func() {
				delete(e.reclaimingBotIDs, target.ID)
			})
			e.refreshBotStates(ctx, target.HerdrSessionName)
		})
	}
}

func (e *Engine) canReclaimMainSessionLocked(bot protocol.Bot, status protocol.BotRuntimeStatus, now time.Time) bool {
	var nextMain *protocol.Timestamp
	for _, sc := range e.schedules {
		if sc.BotID != bot.ID || !sc.Enabled || sc.SessionMode != protocol.ScheduleSessionMain || sc.NextFireAt == nil {
			continue
		}
		if nextMain == nil || sc.NextFireAt.Before(nextMain.Time) {
			cp := *sc.NextFireAt
			nextMain = &cp
		}
	}
	hasSubagents := len(e.subagentsByBot[bot.ID]) > 0
	return e.shouldReclaimSession(status, now, e.hasPendingMainTaskLocked(bot.ID), hasSubagents, e.runtime.IsAutoConfirming(bot.HerdrSessionName), nextMain)
}

func (e *Engine) hasPendingMainTaskLocked(botID string) bool {
	for _, tk := range e.tasks {
		if tk.BotID == botID && tk.GroupID == nil && protocol.IsPendingTaskStatus(tk.Status) {
			return true
		}
	}
	return false
}

func (e *Engine) shouldReclaimSession(
	status protocol.BotRuntimeStatus,
	now time.Time,
	hasPendingTasks bool,
	hasLiveSubagents bool,
	isAutoConfirming bool,
	nextScheduleAt *protocol.Timestamp,
) bool {
	if status.State != protocol.BotStateIdle || status.StatusSince == nil {
		return false
	}
	if now.Sub(status.StatusSince.Time) < e.idleReclaimDuration {
		return false
	}
	if hasPendingTasks || hasLiveSubagents || isAutoConfirming || status.ActiveScheduleID != nil {
		return false
	}
	if nextScheduleAt != nil && nextScheduleAt.Time.Sub(now) < e.idleReclaimDuration {
		return false
	}
	return true
}

func sameTimestampPtr(a, b *protocol.Timestamp) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return a.Equal(*b)
}
