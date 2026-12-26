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
					if ev.Terminal != "" {
						e.refreshBotStates(ctx, ev.Terminal)
					} else {
						e.refreshBotStates(ctx, "")
					}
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

// runtimeAvailable 判断 herdr 运行时是否可用。
func (e *Engine) runtimeAvailable() bool {
	return e.runtime != nil && e.runtime.IsAvailable()
}

// reconcileThreadRuns 启动/重连对账：恢复跟随存活终端、续停 stopping 话题、清孤儿与旧代次 th- 终端。
func (e *Engine) reconcileThreadRuns(ctx context.Context) error {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return nil
	}
	states, err := e.runtime.ListTerminalStates(ctx)
	if err != nil {
		return err
	}
	var snapshot []protocol.Thread
	e.doSync(func() {
		snapshot = append([]protocol.Thread(nil), e.threads...)
	})
	liveNames := make(map[string]struct{}, len(snapshot))
	for _, th := range snapshot {
		if th.Run == nil || th.Run.TerminalName == "" {
			continue
		}
		name := th.Run.TerminalName
		liveNames[name] = struct{}{}
		_, exists := states[name]
		switch th.Run.State {
		case protocol.ThreadRunStopping:
			if exists {
				if err := e.runtime.StopTerminal(ctx, name); err != nil {
					log.Printf("[engine] 对账续停话题 %s 终端 %s 失败：%v", th.ID, name, err)
					continue
				}
			}
			e.doSync(func() {
				e.clearThreadRunLocked(th.ID, th.Run.Generation)
			})
		case protocol.ThreadRunStarting, protocol.ThreadRunRunning:
			if exists {
				if th.Run.State == protocol.ThreadRunStarting {
					e.doSync(func() {
						e.markThreadRunStateLocked(th.ID, th.Run.Generation, protocol.ThreadRunRunning)
					})
				}
				continue
			}
			e.doSync(func() {
				e.clearThreadRunLocked(th.ID, th.Run.Generation)
			})
		}
	}
	// 清理新命名空间（th-）中无归属、已关闭或代次落后的终端；未知归属旧终端保留并报告
	prefix := protocol.ThreadTerminalPrefix()
	for name := range states {
		if !strings.HasPrefix(name, prefix) {
			if _, known := liveNames[name]; known {
				continue
			}
			if strings.HasPrefix(name, subagentTerminalPrefix) {
				continue
			}
			log.Printf("[engine] 启动对账发现无法判定归属的终端，予以保留：%s", name)
			e.doSync(func() {
				if lead, ok := e.leadBotLocked(); ok {
					reason := fmt.Sprintf("发现无法判定归属的终端：%s", name)
					e.notifyLocked(lead, protocol.BotNotificationKind{
						Kind:   protocol.NotifyKindTaskFailed,
						Reason: &reason,
					}, nil)
				}
			})
			continue
		}
		owned := false
		for _, th := range snapshot {
			if th.Run != nil && th.Run.TerminalName == name {
				owned = true
				break
			}
		}
		if owned {
			continue
		}
		th, gen, ok := protocol.FindThreadByTerminalName(snapshot, name)
		if ok {
			log.Printf("[engine] 回收旧代次或已关闭话题 %s 的终端 %s（代次 %d）", th.ID, name, gen)
		} else {
			log.Printf("[engine] 回收无归属话题终端 %s", name)
		}
		if err := e.runtime.StopTerminal(ctx, name); err != nil {
			log.Printf("[engine] 回收终端 %s 失败：%v", name, err)
		}
	}
	return nil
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
			if th.Run == nil || th.Run.TerminalName != terminal {
				continue
			}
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
		shouldRefreshSubagents bool
		shouldNotifyTransition bool
	)
	if !e.doSync(func() {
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
				if th.IsOpen() {
					targets = append(targets, th)
				}
			}
			shouldRefreshSubagents = true
			return
		}
		for _, th := range e.threads {
			if !th.IsOpen() {
				continue
			}
			st := e.threadStatuses[th.ID]
			addrMatch := st.Address != nil && *st.Address == terminalName
			if (th.Run != nil && th.Run.TerminalName == terminalName) || addrMatch {
				targets = append(targets, th)
			}
		}
		if len(targets) == 0 {
			// 未知终端：刷新子代理与全量话题状态
			for _, th := range e.threads {
				if th.IsOpen() {
					targets = append(targets, th)
				}
			}
			shouldRefreshSubagents = true
		}
	}) {
		return
	}

	type threadResult struct {
		thread protocol.Thread
		status protocol.BotRuntimeStatus
	}
	results := make([]threadResult, len(targets))
	var wg sync.WaitGroup
	for i, th := range targets {
		wg.Add(1)
		go func(idx int, t protocol.Thread) {
			defer wg.Done()
			st := protocol.BotRuntimeStatus{State: protocol.BotStateOffline}
			if t.Run != nil && t.Run.TerminalName != "" {
				st = e.runtime.QueryTerminalStatus(ctx, t.Run.TerminalName)
			}
			results[idx] = threadResult{thread: t, status: st}
		}(i, th)
	}
	wg.Wait()

	e.doSync(func() {
		statusesChanged := false
		titlesChanged := false
		activitiesChanged := false
		for _, r := range results {
			th := r.thread
			bot, botOK := e.findBotLocked(th.BotID)
			if !botOK {
				continue
			}
			threadID := th.ID
			st := r.status
			if st.Title != nil && *st.Title != "" {
				if e.sessionTitles[threadID] != *st.Title {
					e.sessionTitles[threadID] = *st.Title
					titlesChanged = true
				}
			} else if _, existed := e.sessionTitles[threadID]; existed {
				delete(e.sessionTitles, threadID)
				titlesChanged = true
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

	if shouldRefreshSubagents {
		e.refreshSubagents(ctx)
	}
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
