package engine

import (
	"context"
	"fmt"
	"log"
	"reflect"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 子代理并发详情查询常量。
const (
	// maxConcurrentSubagentGets 单次子代理刷新中并发调用 hc get 的最大协程数上限。
	maxConcurrentSubagentGets = 8
)

// --- 子代理状态刷新与停止 ---

// pendingSubagentStart 记录 subagent_start 已成功但尚未被后续 refreshSubagents 观测覆盖的子代理登记。
type pendingSubagentStart struct {
	threadID    string
	requiredSeq int
}

// registerStartedSubagent 在 subagent_start 返回前同步登记启动结果，消除到下一次 refreshSubagents 观测之间的判活窗口。
func (e *Engine) registerStartedSubagent(threadID, name string) {
	if strings.TrimSpace(threadID) == "" || strings.TrimSpace(name) == "" {
		return
	}
	e.doSync(func() {
		if e.subagentStartPending == nil {
			e.subagentStartPending = map[string]pendingSubagentStart{}
		}
		e.subagentStartPending[name] = pendingSubagentStart{threadID: threadID, requiredSeq: e.subagentRefreshSeq + 1}
	})
}

// clearObservedSubagentStartsLocked 清除已被本次刷新（起始序号 refreshSeq）观测覆盖的同步启动登记。
func (e *Engine) clearObservedSubagentStartsLocked(refreshSeq int) {
	for name, pending := range e.subagentStartPending {
		if pending.requiredSeq <= refreshSeq {
			delete(e.subagentStartPending, name)
		}
	}
}

// threadHasLiveSubagentLocked 判断会话是否仍有运行中的子代理（含刚启动尚未被 refreshSubagents 观测到的）。
func (e *Engine) threadHasLiveSubagentLocked(threadID string) bool {
	if len(e.subagentsByThread[threadID]) > 0 {
		return true
	}
	for _, pending := range e.subagentStartPending {
		if pending.threadID == threadID {
			return true
		}
	}
	return false
}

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
		run      *protocol.ThreadRun
		address  string
	}
	var (
		targets                []subagentTarget
		prevByName             map[string]protocol.SubagentTerminalInfo
		shouldNotifyTransition bool
		refreshSeq             int
	)
	if !e.doSync(func() {
		e.subagentRefreshSeq++
		refreshSeq = e.subagentRefreshSeq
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
			if _, ok := e.findBotLocked(th.BotID); !ok {
				continue
			}
			addr := ""
			if st, ok := e.threadStatuses[th.ID]; ok && st.Address != nil {
				addr = *st.Address
			}
			runCopy := *th.Run
			targets = append(targets, subagentTarget{threadID: th.ID, run: &runCopy, address: addr})
		}
	}) {
		return
	}

	nextMap := make(map[string][]protocol.SubagentTerminalInfo)
	targetByThread := make(map[string]subagentTarget, len(targets))
	if len(targets) > 0 {
		targetByParent := make(map[string]subagentTarget, len(targets)*2)
		for _, t := range targets {
			targetByThread[t.threadID] = t
			targetByParent[t.run.TerminalName] = t
			if t.address != "" {
				targetByParent[t.address] = t
			}
		}
		listed, listErr := e.runtime.ListSubagentsChecked(ctx, "", false)
		if listErr != nil {
			// 全局 ls 失败时保留上次 UI 状态并跳过本轮对账，避免用旧快照误停子代理
			return
		}
		if len(listed) > 0 {
			now := e.clock().UTC()
			detailed := make([]*protocol.SubagentTerminalInfo, len(listed))
			sem := make(chan struct{}, maxConcurrentSubagentGets)
			var wg sync.WaitGroup
			for i, item := range listed {
				wg.Add(1)
				go func(idx int, base protocol.SubagentTerminalInfo) {
					defer wg.Done()
					sem <- struct{}{}
					defer func() { <-sem }()

					snap := base
					if full := e.runtime.GetSubagentInfo(ctx, base.Name); full != nil {
						snap = *full
					}
					if (snap.ParentSessionName == nil || *snap.ParentSessionName == "") &&
						base.ParentSessionName != nil && *base.ParentSessionName != "" {
						p := *base.ParentSessionName
						snap.ParentSessionName = &p
					}
					snap.Status.Title = nil
					if !snap.IsLive {
						return
					}
					var prev *protocol.SubagentTerminalInfo
					if p, ok := prevByName[snap.Name]; ok {
						cp := p
						prev = &cp
					}
					snap.Elapsed = computeSubagentElapsed(snap, prev, now)
					detailed[idx] = &snap
				}(i, item)
			}
			wg.Wait()

			for _, snap := range detailed {
				if snap == nil || snap.ParentSessionName == nil || *snap.ParentSessionName == "" {
					continue
				}
				tgt, matched := targetByParent[*snap.ParentSessionName]
				if !matched {
					continue
				}
				nextMap[tgt.threadID] = append(nextMap[tgt.threadID], *snap)
			}
			for threadID := range nextMap {
				sort.Slice(nextMap[threadID], func(i, j int) bool {
					return nextMap[threadID][i].Name < nextMap[threadID][j].Name
				})
			}
		}
	}

	e.doSync(func() {
		filtered := make(map[string][]protocol.SubagentTerminalInfo, len(nextMap))
		for threadID, items := range nextMap {
			tgt, ok := targetByThread[threadID]
			if !ok {
				continue
			}
			curTh, _, found := e.findThreadLocked(threadID)
			if !found || !curTh.IsOpen() || !sameThreadRunIdentity(curTh.Run, tgt.run) {
				continue
			}
			filtered[threadID] = items
		}
		nextMap = filtered
		// 本次刷新列表开始于这些登记之后，已完整观测其结果，清除同步登记占位
		e.clearObservedSubagentStartsLocked(refreshSeq)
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
	// 0. 重试此前停止失败的 stopping 会话；已关闭但仍运行的会话等本轮结束（idle / 离线）后再回收，避免打断当前轮
	for _, th := range e.threads {
		if th.Run == nil || th.Run.TerminalName == "" {
			continue
		}
		if th.Run.State == protocol.ThreadRunStopping {
			e.requestStopThread(th.ID, th.Run.Generation, "reclaim-stopping")
			continue
		}
		if !th.IsOpen() {
			threadID, gen, termName := th.ID, th.Run.Generation, th.Run.TerminalName
			e.spawn(func(ctx context.Context) { e.stopClosedThreadWhenIdle(ctx, threadID, gen, termName) })
		}
	}

	// 1. 逐会话回收：空闲满时限且无进行中任务、无待触发定时任务时结束终端并保留 Session
	for _, th := range e.threads {
		if !th.IsOpen() || th.Run == nil || th.Run.TerminalName == "" || th.Run.State == protocol.ThreadRunStopping {
			continue
		}
		st, ok := e.threadStatuses[th.ID]
		if !ok {
			continue
		}
		if !e.canReclaimThreadLocked(th, st, now) {
			continue
		}
		since := st.StatusSince
		threadID := th.ID
		termName := th.Run.TerminalName
		gen := th.Run.Generation
		e.spawn(func(ctx context.Context) {
			latest, queryErr := e.runtime.QueryTerminalStatusChecked(ctx, termName)
			stillIdle := queryErr == nil && latest.State == protocol.BotStateIdle && sameTimestampPtr(latest.StatusSince, since)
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
				}) && canStop {
					if err := e.enqueueStopThread(threadID, gen, false, "reclaim-idle"); err != nil {
						log.Printf("[reclaim] 回收空闲终端 %s 失败，将在下次检查重试：%v", termName, err)
					} else {
						// 仅非项目派单会话在空闲回收后顺带关闭；项目派单会话只停终端，保持 open 等 reply（默认回传即关，显式 close=false 时保持开放）或用户关闭
						e.doSync(func() {
							cur, _, ok := e.findThreadLocked(threadID)
							if !ok || !cur.IsOpen() || cur.Kind != protocol.ThreadKindDispatch || ptrValue(cur.ProjectID) != "" || e.isThreadBusyLocked(threadID) || len(e.subagentsByThread[threadID]) > 0 || !e.projectThreadActiveLocked(cur) {
								return
							}
							if _, stopGen, err := e.closeThreadLocked(threadID); err != nil {
								log.Printf("[reclaim] 关闭空闲派单会话 %s 失败：%v", threadID, err)
							} else if stopGen > 0 {
								e.requestStopThread(threadID, stopGen, "reclaim-close")
							}
						})
					}
				}
			}
			e.refreshBotStates(ctx, termName)
		})
	}
	e.reclaimOrphanDispatchThreadsLocked(now)
}

func (e *Engine) reclaimOrphanDispatchThreadsLocked(now time.Time) {
	if e.idleReclaimDuration <= 0 {
		return
	}
	var stale []string
	for _, th := range e.threads {
		if !th.IsOpen() || th.Run != nil || th.Kind != protocol.ThreadKindDispatch || ptrValue(th.ProjectID) != "" || !e.projectThreadActiveLocked(th) {
			continue
		}
		if e.hasPendingThreadTaskLocked(th.ID) || len(e.subagentsByThread[th.ID]) > 0 {
			continue
		}
		last := th.LastActiveAt
		if last.IsZero() {
			last = th.UpdatedAt
		}
		if last.IsZero() || now.Sub(last.Time) < e.idleReclaimDuration {
			continue
		}
		stale = append(stale, th.ID)
	}
	for _, thID := range stale {
		if _, stopGen, err := e.closeThreadLocked(thID); err != nil {
			log.Printf("[reclaim] 关闭空闲残留派单会话 %s 失败：%v", thID, err)
		} else if stopGen > 0 {
			e.requestStopThread(thID, stopGen, "reclaim-orphan")
		}
	}
}

// stopClosedThreadWhenIdle 兜底回收已关闭但仍有 Run 的会话：仅当终端实际处于 idle / 离线（本轮结束）时强停，不打断进行中的回合。
func (e *Engine) stopClosedThreadWhenIdle(ctx context.Context, threadID string, generation int, terminalName string) {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	latest, err := e.runtime.QueryTerminalStatusChecked(ctx, terminalName)
	if err != nil {
		return
	}
	if latest.State != protocol.BotStateIdle && latest.State != protocol.BotStateOffline {
		return
	}
	shouldStop := false
	if e.doSync(func() {
		cur, _, ok := e.findThreadLocked(threadID)
		shouldStop = ok && !cur.IsOpen() && cur.Run != nil && cur.Run.Generation == generation && cur.Run.State != protocol.ThreadRunStopping
	}) && shouldStop {
		if stopErr := e.enqueueStopThread(threadID, generation, false, "closed-idle"); stopErr != nil {
			log.Printf("[reclaim] 回收已关闭会话 %s 终端 %s 失败，将在下次检查重试：%v", threadID, terminalName, stopErr)
		}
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

// nextScheduleFireForThreadLocked 返回会话待触发定时任务中最近的下次触发时间。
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
