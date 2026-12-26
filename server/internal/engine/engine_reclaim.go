package engine

import (
	"context"
	"fmt"
	"log"
	"reflect"
	"sort"
	"sync"
	"time"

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
	type subagentTarget struct {
		threadID string
		terminal string
		bot      protocol.Bot
	}
	var (
		targets                []subagentTarget
		prevByName             map[string]protocol.SubagentTerminalInfo
		shouldNotifyTransition bool
	)
	if !e.doSync(func() {
		prevByName = make(map[string]protocol.SubagentTerminalInfo)
		for _, list := range e.subagentsByThread {
			for _, item := range list {
				prevByName[item.Name] = item
			}
		}
		shouldNotifyTransition = e.hasLoadedInitialSubagents
		for _, th := range e.threads {
			if !th.IsOpen() || th.Run == nil || th.Run.TerminalName == "" {
				continue
			}
			bot, ok := e.findBotLocked(th.BotID)
			if !ok {
				continue
			}
			targets = append(targets, subagentTarget{threadID: th.ID, terminal: th.Run.TerminalName, bot: bot})
		}
	}) {
		return
	}

	nextMap := make(map[string][]protocol.SubagentTerminalInfo)
	var mu sync.Mutex
	var wg sync.WaitGroup
	now := e.clock().UTC()

	for _, t := range targets {
		wg.Add(1)
		go func(tgt subagentTarget) {
			defer wg.Done()
			listed := e.runtime.ListSubagents(ctx, tgt.terminal, false)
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
				nextMap[tgt.threadID] = detailed
				mu.Unlock()
			}
		}(t)
	}
	wg.Wait()

	e.doSync(func() {
		if !reflect.DeepEqual(e.subagentsByThread, nextMap) {
			e.subagentsByThread = nextMap
			e.broadcastLocked(protocol.EventSubagents, protocol.SubagentsEventData{SubagentsByThread: copySubagentsMap(e.subagentsByThread)})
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
		for threadID, items := range nextMap {
			th, _, ok := e.findThreadLocked(threadID)
			if !ok {
				continue
			}
			bot, ok := e.findBotLocked(th.BotID)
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
					var convID *string
					if threadID != bot.ID {
						cid := threadID
						convID = &cid
					}
					e.notifyLocked(bot, protocol.BotNotificationKind{
						Kind:         protocol.NotifyKindSubagentBlocked,
						SubagentName: &name,
						Message:      msg,
					}, convID)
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
	// 0. 重试此前停止失败的 stopping 话题，以及已关闭话题的立即回收
	for _, th := range e.threads {
		if th.Run == nil || th.Run.TerminalName == "" {
			continue
		}
		if th.Run.State == protocol.ThreadRunStopping || !th.IsOpen() {
			if _, busy := e.reclaimingThreadIDs[th.ID]; busy {
				continue
			}
			e.stopThreadTerminalAsync(th.ID)
		}
	}

	// 1. 逐话题回收：空闲满时限且无进行中任务、无待触发定时任务时结束终端并保留 Session
	for _, th := range e.threads {
		if !th.IsOpen() || th.Run == nil || th.Run.TerminalName == "" {
			continue
		}
		st, ok := e.threadStatuses[th.ID]
		if !ok {
			continue
		}
		if _, reclaiming := e.reclaimingThreadIDs[th.ID]; reclaiming {
			continue
		}
		if !e.canReclaimThreadLocked(th, st, now) {
			continue
		}
		e.reclaimingThreadIDs[th.ID] = struct{}{}
		since := st.StatusSince
		threadID := th.ID
		termName := th.Run.TerminalName
		gen := th.Run.Generation
		e.spawn(func(ctx context.Context) {
			lock := e.terminalOpMutex("thread:" + threadID)
			lock.Lock()
			latest := e.runtime.QueryTerminalStatus(ctx, termName)
			stillIdle := latest.State == protocol.BotStateIdle && sameTimestampPtr(latest.StatusSince, since)
			if stillIdle {
				var canStop bool
				if e.doSync(func() {
					cur, _, ok := e.findThreadLocked(threadID)
					if !ok || cur.Run == nil || cur.Run.Generation != gen || !cur.IsOpen() {
						return
					}
					if e.isThreadBusyLocked(threadID) {
						return
					}
					canStop = true
					e.markThreadRunStateLocked(threadID, gen, protocol.ThreadRunStopping)
				}) && canStop {
					if err := e.runtime.StopTerminal(ctx, termName); err != nil {
						log.Printf("[reclaim] 回收空闲终端 %s 失败，将在下次检查重试：%v", termName, err)
					} else {
						e.doSync(func() {
							e.clearThreadRunLocked(threadID, gen)
						})
					}
				}
			}
			lock.Unlock()
			e.doSync(func() {
				delete(e.reclaimingThreadIDs, threadID)
			})
			e.refreshBotStates(ctx, termName)
		})
	}
}

func (e *Engine) canReclaimThreadLocked(thread protocol.Thread, status protocol.BotRuntimeStatus, now time.Time) bool {
	nextFire := e.nextScheduleFireForThreadLocked(thread)
	hasSubagents := len(e.subagentsByThread[thread.ID]) > 0
	terminal := ""
	if thread.Run != nil {
		terminal = thread.Run.TerminalName
	}
	return e.shouldReclaimSession(status, now, e.hasPendingThreadTaskLocked(thread.ID), hasSubagents, terminal != "" && e.runtime.IsAutoConfirming(terminal), nextFire)
}

// nextScheduleFireForThreadLocked 返回话题待触发定时任务中最近的下次触发时间。
func (e *Engine) nextScheduleFireForThreadLocked(thread protocol.Thread) *protocol.Timestamp {
	var next *protocol.Timestamp
	for _, sc := range e.schedules {
		if !sc.Enabled || sc.NextFireAt == nil {
			continue
		}
		if sc.BotID != thread.BotID {
			continue
		}
		if sc.SessionMode == protocol.ScheduleSessionIsolated {
			if thread.ID == "" || thread.ID != sc.ThreadID {
				continue
			}
		} else if thread.ID != sc.BotID {
			continue
		}
		if next == nil || sc.NextFireAt.Before(next.Time) {
			cp := *sc.NextFireAt
			next = &cp
		}
	}
	return next
}

func (e *Engine) hasPendingThreadTaskLocked(threadID string) bool {
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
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
