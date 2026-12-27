package engine

import (
	"context"
	"fmt"
	"log"
	"reflect"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/schedule"
)

// herdr 事件流、阻塞告警与子代理运行时常量。
const (
	// eventStreamReconnectDelay herdr 事件流意外断开后的重连退避时长。
	eventStreamReconnectDelay = time.Second
	// subagentTerminalPrefix 编码子代理终端名前缀。
	subagentTerminalPrefix = "sub-"
	// authBlockedGraceDuration auth 类阻塞先等 Agent 自行完成登录的宽限时长（与 Swift selfResolvingGrace=30s 一致）。
	authBlockedGraceDuration = 30 * time.Second
	// blockedRecheckPadding 宽限期复查定时器附加的微小缓冲，避免触发时仍差几毫秒未到窗尾。
	blockedRecheckPadding = 100 * time.Millisecond
)

// blockedAlertTracker 追踪各终端是否已对当前阻塞态发过提醒，防止状态刷新重复打扰。
type blockedAlertTracker struct {
	alerted map[string]struct{}
}

func newBlockedAlertTracker() *blockedAlertTracker {
	return &blockedAlertTracker{alerted: make(map[string]struct{})}
}

func (t *blockedAlertTracker) shouldAlert(terminal string, status protocol.BotRuntimeStatus, autoConfirming bool, now time.Time) bool {
	if status.State != protocol.BotStateBlocked {
		delete(t.alerted, terminal)
		return false
	}
	if autoConfirming || blockedRecheckDelay(status, now) > 0 {
		return false
	}
	if _, already := t.alerted[terminal]; already {
		return false
	}
	t.alerted[terminal] = struct{}{}
	return true
}

func blockedRecheckDelay(status protocol.BotRuntimeStatus, now time.Time) time.Duration {
	if status.State != protocol.BotStateBlocked || status.Blocked == nil || status.Blocked.Kind != "auth" {
		return 0
	}
	since := now
	if status.StatusSince != nil {
		since = status.StatusSince.Time
	}
	remaining := authBlockedGraceDuration - now.Sub(since)
	if remaining > 0 {
		return remaining
	}
	return 0
}

// scheduleBlockedRecheckLocked 按阻塞宽限期为指定终端去重安排一次性复查定时器。
func (e *Engine) scheduleBlockedRecheckLocked(terminal string, status protocol.BotRuntimeStatus, now time.Time) {
	delay := blockedRecheckDelay(status, now)
	if delay <= 0 {
		e.turnState.cancelBlockedRecheck(terminal)
		return
	}
	if _, exists := e.turnState.blockedRecheckTimers[terminal]; exists {
		return
	}
	var timer *time.Timer
	timer = time.AfterFunc(delay+blockedRecheckPadding, func() {
		matched := false
		if !e.doSync(func() {
			if e.turnState.blockedRecheckTimers[terminal] == timer {
				delete(e.turnState.blockedRecheckTimers, terminal)
				matched = true
			}
		}) {
			return
		}
		if !matched || e.ctx.Err() != nil {
			return
		}
		e.refreshBotStates(e.ctx, terminal)
	})
	e.turnState.blockedRecheckTimers[terminal] = timer
}

// startFollowingEvents 启动后台协程持续消费 `hc events --json`，并在启动及每次重连时执行启动对账与全量状态同步。
func (e *Engine) startFollowingEvents() {
	e.spawn(func(ctx context.Context) {
		e.runtime.EnsureServerCurrent(ctx, "")
		isFirstConnect := true

		for {
			if ctx.Err() != nil {
				return
			}
			evCh, err := e.runtime.FollowEvents(ctx)
			if err == nil {
				if recErr := e.reconcileThreadRuns(ctx); recErr != nil {
					log.Printf("[engine] 启动对账失败：%v", recErr)
				}
				e.refreshBotStates(ctx, "")
				isFirstConnect = false
				for ev := range evCh {
					if ev.Type == "title" && ev.Terminal != "" {
						e.applySessionTitleEvent(ev.Terminal, ev.Title)
						continue
					}
					e.scheduleBotStateRefresh(ev.Terminal)
				}
			} else if isFirstConnect {
				e.refreshBotStates(ctx, "")
				isFirstConnect = false
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(eventStreamReconnectDelay):
			}
		}
	})
}

// scheduleBotStateRefresh 按终端名并发调度并合并突发状态刷新，避免事件消费协程串行阻塞。
func (e *Engine) scheduleBotStateRefresh(terminalName string) {
	key := strings.TrimSpace(terminalName)
	e.refreshMu.Lock()
	if e.refreshInFlight == nil {
		e.refreshInFlight = make(map[string]bool)
	}
	if e.refreshPending == nil {
		e.refreshPending = make(map[string]bool)
	}
	if e.refreshInFlight[key] {
		e.refreshPending[key] = true
		e.refreshMu.Unlock()
		return
	}
	e.refreshInFlight[key] = true
	e.refreshMu.Unlock()

	e.spawn(func(ctx context.Context) {
		released := false
		defer func() {
			if released {
				return
			}
			e.refreshMu.Lock()
			delete(e.refreshInFlight, key)
			delete(e.refreshPending, key)
			e.refreshMu.Unlock()
		}()
		for {
			if ctx.Err() == nil {
				e.refreshBotStates(ctx, key)
			}
			e.refreshMu.Lock()
			if ctx.Err() != nil || !e.refreshPending[key] {
				delete(e.refreshInFlight, key)
				delete(e.refreshPending, key)
				released = true
				e.refreshMu.Unlock()
				return
			}
			delete(e.refreshPending, key)
			e.refreshMu.Unlock()
		}
	})
}

// runtimeAvailable 判断 herdr 运行时是否可用。
func (e *Engine) runtimeAvailable() bool {
	return e.runtime != nil && e.runtime.IsAvailable()
}

// reconcileThreadRuns 启动/重连对账：对每个话题走同一串行入口，区分 live / finished / 查询失败，续停 stopping、回收旧代次 th- 终端。
func (e *Engine) reconcileThreadRuns(ctx context.Context) error {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return nil
	}
	states, err := e.runtime.ListTerminalStates(ctx)
	if err != nil {
		return err
	}
	var threadIDs []string
	if !e.doSync(func() {
		for _, th := range e.threads {
			threadIDs = append(threadIDs, th.ID)
		}
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	for _, threadID := range threadIDs {
		e.reconcileThreadRun(ctx, threadID)
	}
	var owned map[string]struct{}
	if !e.doSync(func() {
		owned = make(map[string]struct{}, len(e.threads))
		for _, th := range e.threads {
			if th.Run != nil && th.Run.TerminalName != "" {
				owned[th.Run.TerminalName] = struct{}{}
			} else if th.Run == nil {
				// 话题已无当前 Run，其旧终端进入孤儿清理
			}
		}
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	prefix := protocol.ThreadTerminalPrefix()
	for name, state := range states {
		if state != rt.TerminalStateLive {
			continue
		}
		if _, ok := owned[name]; ok {
			continue
		}
		if strings.HasPrefix(name, prefix) {
			if err := e.runtime.StopTerminal(ctx, name); err != nil {
				log.Printf("[engine] 回收旧代次或已关闭话题终端 %s 失败：%v", name, err)
			}
			continue
		}
		if strings.HasPrefix(name, subagentTerminalPrefix) {
			continue
		}
		log.Printf("[engine] 启动对账发现无法判定归属的存活终端，予以保留：%s", name)
	}
	return nil
}

// reconcileThreadRun 在话题串行锁内对账单个话题的执行意图。
func (e *Engine) reconcileThreadRun(ctx context.Context, threadID string) {
	lock := e.threadOpMutex(threadID)
	lock.Lock()
	defer lock.Unlock()
	var (
		run    *protocol.ThreadRun
		closed bool
		found  bool
	)
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.Run == nil {
			return
		}
		cp := *th.Run
		run = &cp
		closed = !th.IsOpen()
		found = true
	}) || !found || run == nil {
		return
	}
	switch run.State {
	case protocol.ThreadRunStopping:
		if err := e.stopThreadRunLocked(ctx, threadID, run.Generation); err != nil {
			log.Printf("[engine] 对账续停话题 %s 终端 %s 失败：%v", threadID, run.TerminalName, err)
		}
	case protocol.ThreadRunStarting, protocol.ThreadRunRunning:
		if closed {
			if err := e.stopThreadRunLocked(ctx, threadID, run.Generation); err != nil {
				log.Printf("[engine] 对账停止已关闭话题 %s 失败：%v", threadID, err)
			}
			return
		}
		st, queryErr := e.runtime.QueryTerminalStatusChecked(ctx, run.TerminalName)
		if queryErr != nil {
			log.Printf("[engine] 对账查询话题 %s 终端状态失败，保留原状：%v", threadID, queryErr)
			return
		}
		if st.State != protocol.BotStateOffline {
			if run.State == protocol.ThreadRunStarting {
				var marked bool
				var markErr error
				e.doSync(func() {
					_, marked, markErr = e.markThreadRunRunningLocked(threadID, run.Generation)
				})
				if markErr != nil {
					log.Printf("[engine] 对账推进话题 %s running 失败：%v", threadID, markErr)
				} else if !marked {
					log.Printf("[engine] 对账发现话题 %s 第 %d 代状态已变化，跳过推进", threadID, run.Generation)
				}
			}
			return
		}
		var clearErr error
		e.doSync(func() {
			_, clearErr = e.clearThreadRunLocked(threadID, run.Generation)
		})
		if clearErr != nil {
			log.Printf("[engine] 对账清理失联话题 %s Run 失败：%v", threadID, clearErr)
		}
	}
}

func (e *Engine) leadBotLocked() (protocol.Bot, bool) {
	for _, b := range e.bots {
		if b.IsLead {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func (e *Engine) applySessionTitleEvent(terminal, title string) {
	e.doAsync(func() {
		for _, th := range e.threads {
			st := e.threadStatuses[th.ID]
			addrMatch := st.Address != nil && *st.Address == terminal
			if (th.Run == nil || th.Run.TerminalName != terminal) && !addrMatch {
				continue
			}
			e.threadRefreshSeq++
			if e.threadTitleSeq == nil {
				e.threadTitleSeq = make(map[string]uint64)
			}
			e.threadTitleSeq[th.ID] = e.threadRefreshSeq
			if title == "" {
				if _, exists := e.sessionTitles[th.ID]; exists {
					delete(e.sessionTitles, th.ID)
					e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
				}
			} else if e.sessionTitles[th.ID] != title {
				e.sessionTitles[th.ID] = title
				e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
			}
			return
		}
	})
}

// refreshThreadStateByTerminal 按终端名刷新对应话题状态。
func (e *Engine) refreshThreadStateByTerminal(ctx context.Context, terminalName string) {
	e.refreshBotStates(ctx, terminalName)
}

// refreshThreadStateByID 按话题 ID 刷新对应话题状态。
func (e *Engine) refreshThreadStateByID(ctx context.Context, threadID string) {
	var terminal string
	e.doSync(func() {
		if th, _, ok := e.findThreadLocked(threadID); ok && th.Run != nil {
			terminal = th.Run.TerminalName
		}
	})
	if terminal == "" {
		e.refreshBotStates(ctx, "")
		return
	}
	e.refreshBotStates(ctx, terminal)
}

// threadNeedsRuntimeTrackingLocked 判断话题是否需要跟随终端运行态：开放话题，以及已关闭但非 stopping 的残留 Run 话题。
func (e *Engine) threadNeedsRuntimeTrackingLocked(th protocol.Thread) bool {
	if th.IsOpen() {
		return true
	}
	return th.Run != nil && th.Run.TerminalName != "" && th.Run.State != protocol.ThreadRunStopping
}

// refreshBotStates 并发查询话题终端与子代理状态，推进任务结束判定与阻塞通知（terminalName 为空时刷新全部）。
func (e *Engine) refreshBotStates(ctx context.Context, terminalName string) {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return
	}
	if ctx == nil {
		ctx = e.ctx
	}
	if ctx.Err() != nil {
		return
	}

	var (
		targets                []protocol.Thread
		reqSeq                 uint64
		shouldRefreshSubagents bool
		shouldNotifyTransition bool
	)
	if !e.doSync(func() {
		e.threadRefreshSeq++
		reqSeq = e.threadRefreshSeq
		isSubagent := false
		if terminalName != "" {
			if strings.HasPrefix(terminalName, subagentTerminalPrefix) {
				isSubagent = true
			} else {
				for _, list := range e.subagentsByThread {
					for _, item := range list {
						if item.Address != nil && *item.Address == terminalName {
							isSubagent = true
							break
						}
					}
				}
			}
		}
		shouldNotifyTransition = e.hasLoadedInitialRuntimeStates
		if isSubagent {
			shouldRefreshSubagents = true
			return
		}
		if terminalName == "" {
			for _, th := range e.threads {
				if e.threadNeedsRuntimeTrackingLocked(th) {
					targets = append(targets, cloneThread(th))
				}
			}
			shouldRefreshSubagents = true
		} else {
			for _, th := range e.threads {
				if !e.threadNeedsRuntimeTrackingLocked(th) {
					continue
				}
				st := e.threadStatuses[th.ID]
				addrMatch := st.Address != nil && *st.Address == terminalName
				if (th.Run != nil && th.Run.TerminalName == terminalName) || addrMatch {
					targets = append(targets, cloneThread(th))
				}
			}
			if len(targets) == 0 {
				// 未知终端：刷新子代理与全量话题状态
				for _, th := range e.threads {
					if e.threadNeedsRuntimeTrackingLocked(th) {
						targets = append(targets, cloneThread(th))
					}
				}
				shouldRefreshSubagents = true
			}
		}
		// 发起查询时立即记录各目标话题最新请求序号，确保新请求尚在途时旧响应也不能抢先触发不可逆结算。
		if e.threadLatestRequestedSeq == nil {
			e.threadLatestRequestedSeq = make(map[string]uint64)
		}
		for _, th := range targets {
			e.threadLatestRequestedSeq[th.ID] = reqSeq
		}
	}) {
		return
	}

	type threadResult struct {
		thread   protocol.Thread
		status   protocol.BotRuntimeStatus
		queryErr error
	}
	results := make([]threadResult, len(targets))
	var wg sync.WaitGroup
	for i, th := range targets {
		wg.Add(1)
		go func(idx int, t protocol.Thread) {
			defer wg.Done()
			st := protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
			var qErr error
			if t.Run != nil && t.Run.TerminalName != "" {
				st, qErr = e.runtime.QueryTerminalStatusChecked(ctx, t.Run.TerminalName)
			}
			results[idx] = threadResult{thread: t, status: st, queryErr: qErr}
		}(i, th)
	}
	wg.Wait()

	var stopClosed []projectThreadStop
	e.doSync(func() {
		statusesChanged := false
		titlesChanged := false
		activitiesChanged := false
		for _, r := range results {
			if r.queryErr != nil {
				continue
			}
			th := r.thread
			curTh, _, curOK := e.findThreadLocked(th.ID)
			if !curOK || !sameThreadRunIdentity(curTh.Run, th.Run) {
				continue
			}
			if reqSeq < e.threadLatestRequestedSeq[th.ID] {
				continue
			}

			bot, botOK := e.findBotLocked(curTh.BotID)
			if !botOK {
				continue
			}
			threadID := curTh.ID
			st := r.status
			if !curTh.IsOpen() {
				// 已关闭但仍运行的话题：只跟踪本轮是否结束，结束后交由回收流程停止终端
				if _, ok := e.threadActivities[threadID]; ok {
					delete(e.threadActivities, threadID)
					activitiesChanged = true
				}
				if curTh.Run != nil && curTh.Run.Generation > 0 && (st.State == protocol.BotStateIdle || st.State == protocol.BotStateOffline) {
					stopClosed = append(stopClosed, projectThreadStop{threadID: threadID, generation: curTh.Run.Generation})
				}
				continue
			}
			if e.threadTitleSeq == nil {
				e.threadTitleSeq = make(map[string]uint64)
			}
			if reqSeq >= e.threadTitleSeq[threadID] {
				e.threadTitleSeq[threadID] = reqSeq
				if st.Title != nil && *st.Title != "" {
					if e.sessionTitles[threadID] != *st.Title {
						e.sessionTitles[threadID] = *st.Title
						titlesChanged = true
					}
				} else if _, existed := e.sessionTitles[threadID]; existed {
					delete(e.sessionTitles, threadID)
					titlesChanged = true
				}
			}
			st.Title = nil

			hasPending := false
			for _, tk := range e.tasks {
				if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
					hasPending = true
					break
				}
			}
			if hasPending || !schedule.HasActiveScheduleStatus(st) {
				delete(e.activeMainScheduleIDs, threadID)
				st.ActiveScheduleID = nil
			} else if sid := e.activeMainScheduleIDs[threadID]; sid != "" {
				s := sid
				st.ActiveScheduleID = &s
			}

			now := e.clock().UTC()
			if grace, ok := e.turnState.postReplyGraces[threadID]; ok {
				fgCmd := ""
				if st.ForegroundCommand != nil {
					fgCmd = strings.TrimSpace(*st.ForegroundCommand)
				}
				sameTurn := grace.turn == nil || st.Turn == nil || *st.Turn == *grace.turn
				newForegroundCmd := fgCmd != "" && fgCmd != grace.lastFgCmd
				if !hasPending &&
					e.activeMainScheduleIDs[threadID] == "" &&
					st.State == protocol.BotStateWorking &&
					sameTurn &&
					!newForegroundCmd &&
					now.Before(grace.until) {
					st.State = protocol.BotStateIdle
				} else {
					e.turnState.cancelPostReplyGrace(threadID)
				}
			}
			if !hasPending && st.State != protocol.BotStateWorking {
				if _, ok := e.threadActivities[threadID]; ok {
					delete(e.threadActivities, threadID)
					activitiesChanged = true
				}
			}

			if prev, exists := e.threadStatuses[threadID]; !exists || !reflect.DeepEqual(prev, st) {
				e.threadStatuses[threadID] = st
				statusesChanged = true
			}
			e.recordProcessStepLocked(threadID)
			e.settlePendingTasksLocked(threadID, st)

			if th.Run != nil && th.Run.TerminalName != "" {
				terminal := th.Run.TerminalName
				e.scheduleBlockedRecheckLocked(terminal, st, now)
				if e.blockedAlerts.shouldAlert(terminal, st, e.runtime.IsAutoConfirming(terminal), now) && shouldNotifyTransition {
					var convID *string
					if threadID != bot.ID {
						cid := threadID
						convID = &cid
					}
					e.notifyLocked(bot, protocol.BotNotificationKind{
						Kind:   protocol.NotifyKindBlocked,
						Prompt: st.Blocked,
					}, convID)
				}
			}
		}
		if titlesChanged {
			e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
		}
		if activitiesChanged {
			e.broadcastLocked(protocol.EventThreadActivities, protocol.ThreadActivitiesEventData{ThreadActivities: copyMap(e.threadActivities)})
		}
		if statusesChanged {
			e.broadcastLocked(protocol.EventThreadStatuses, protocol.ThreadStatusesEventData{ThreadStatuses: copyMap(e.threadStatuses)})
		}
		if terminalName == "" {
			e.hasLoadedInitialRuntimeStates = true
		}
	})
	for _, stop := range stopClosed {
		e.spawnStopThreadRun(stop.threadID, stop.generation)
	}

	if shouldRefreshSubagents {
		e.refreshSubagents(ctx)
	}
}

func sameThreadRunIdentity(a, b *protocol.ThreadRun) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return a.Generation == b.Generation && a.TerminalName == b.TerminalName
}

func (e *Engine) answerBlocked(threadID, text string) {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return
	}
	thread, bot, agent, found := e.threadRuntimeTarget(threadID)
	if !found || thread.Run == nil || thread.Run.TerminalName == "" {
		return
	}
	var err error
	if e.runtime != nil {
		cwd := adapter.ThreadCWD(thread, agent.Integration)
		err = e.runtime.Answer(e.ctx, thread.Run.TerminalName, cwd, trimmed)
	}
	e.doSync(func() {
		if err != nil {
			e.toastLocked(fmt.Sprintf("发送失败：%v", err), threadID)
			return
		}
		e.markConversationReadToLatestLocked(threadID)
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: threadID})
	})
	termName := thread.Run.TerminalName
	e.spawn(func(ctx context.Context) {
		e.refreshBotStates(ctx, termName)
	})
	_ = bot
}

func (e *Engine) respondToPermission(threadID string, allow bool) {
	thread, _, agent, found := e.threadRuntimeTarget(threadID)
	if !found || thread.Run == nil || thread.Run.TerminalName == "" {
		return
	}
	key := "esc"
	if allow {
		key = "enter"
	}
	cwd := adapter.ThreadCWD(thread, agent.Integration)
	if e.runtime != nil {
		_ = e.runtime.PressKeys(e.ctx, thread.Run.TerminalName, cwd, []string{key})
	}
	e.doSync(func() {
		e.markConversationReadToLatestLocked(threadID)
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: threadID})
	})
	termName := thread.Run.TerminalName
	e.spawn(func(ctx context.Context) {
		e.refreshBotStates(ctx, termName)
	})
}
