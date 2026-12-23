package engine

import (
	"context"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/group"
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

// startFollowingEvents 启动后台协程持续消费 `hc events --json`，并在启动时执行一次全量状态同步。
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
				// 首次启动及每次断线重连后都执行一次全量状态同步，补回断连窗口内漏掉的终态迁移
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

func (e *Engine) applySessionTitleEvent(terminal, title string) {
	e.doAsync(func() {
		for _, bot := range e.bots {
			st := e.botStatuses[bot.ID]
			addrMatch := st.Address != nil && *st.Address == terminal
			if bot.HerdrSessionName != terminal && !addrMatch {
				continue
			}
			if title == "" {
				if _, exists := e.sessionTitles[bot.ID]; exists {
					delete(e.sessionTitles, bot.ID)
					e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
				}
			} else if e.sessionTitles[bot.ID] != title {
				e.sessionTitles[bot.ID] = title
				e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
			}
			return
		}
	})
}

// refreshBotStates 并发查询 Bot 主会话、独立定时会话、群会话与子代理状态，推进任务结束判定与阻塞通知。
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

	type schedTarget struct {
		sched   protocol.BotSchedule
		bot     protocol.Bot
		session protocol.Bot
	}
	type groupTarget struct {
		session protocol.Bot
		groupID string
	}

	var (
		botTargets             []protocol.Bot
		scheduleTargets        []schedTarget
		groupTargets           []groupTarget
		shouldRefreshBots      bool
		shouldRefreshSubagents bool
		shouldNotifyTransition bool
	)

	if !e.doSync(func() {
		isSubagent := false
		if terminalName != "" {
			if strings.HasPrefix(terminalName, subagentTerminalPrefix) {
				isSubagent = true
			} else {
				for _, list := range e.subagentsByBot {
					for _, item := range list {
						if item.Address != nil && *item.Address == terminalName {
							isSubagent = true
							break
						}
					}
				}
			}
		}

		var matchedBots []protocol.Bot
		if terminalName != "" {
			for _, b := range e.bots {
				st := e.botStatuses[b.ID]
				if b.HerdrSessionName == terminalName || (st.Address != nil && *st.Address == terminalName) {
					matchedBots = append(matchedBots, b)
				}
			}
		}

		allIsolated := e.isolatedScheduleSessionsLocked()
		var matchedSched []schedTarget
		if terminalName != "" {
			for _, item := range allIsolated {
				st := e.scheduleSessionStatuses[item.sched.ID]
				if item.session.HerdrSessionName == terminalName || (st.Address != nil && *st.Address == terminalName) {
					matchedSched = append(matchedSched, schedTarget{sched: item.sched, bot: item.bot, session: item.session})
				}
			}
		}
		isSched := terminalName != "" && len(matchedSched) > 0

		runningGroups := e.runningGroupSessionsLocked()
		for _, g := range runningGroups {
			if terminalName == "" || g.session.HerdrSessionName == terminalName {
				groupTargets = append(groupTargets, groupTarget{session: g.session, groupID: g.groupID})
			}
		}
		isGroup := terminalName != "" && len(groupTargets) > 0

		shouldRefreshBots = !isSubagent && !isGroup && !isSched
		shouldRefreshSubagents = terminalName == "" || isSubagent || (len(matchedBots) == 0 && !isGroup && !isSched)
		shouldNotifyTransition = e.hasLoadedInitialRuntimeStates

		if isSched {
			scheduleTargets = matchedSched
		} else if terminalName == "" {
			for _, item := range allIsolated {
				scheduleTargets = append(scheduleTargets, schedTarget{sched: item.sched, bot: item.bot, session: item.session})
			}
		}
		if shouldRefreshBots {
			if len(matchedBots) > 0 {
				botTargets = matchedBots
			} else {
				botTargets = append([]protocol.Bot(nil), e.bots...)
			}
		}
	}) {
		return
	}

	// 1. 并发刷新独立定时任务后台会话
	if len(scheduleTargets) > 0 {
		type schedResult struct {
			target schedTarget
			status protocol.BotRuntimeStatus
		}
		results := make([]schedResult, len(scheduleTargets))
		var wg sync.WaitGroup
		for i, t := range scheduleTargets {
			wg.Add(1)
			go func(idx int, tgt schedTarget) {
				defer wg.Done()
				results[idx] = schedResult{target: tgt, status: e.runtime.QueryTerminalStatus(ctx, tgt.session.HerdrSessionName)}
			}(i, t)
		}
		wg.Wait()
		e.doSync(func() {
			for _, r := range results {
				e.applyScheduleSessionStatusLocked(r.status, r.target.sched, r.target.bot, shouldNotifyTransition)
			}
		})
	}

	// 2. 并发刷新活跃群会话以判定群任务是否结束
	if len(groupTargets) > 0 {
		type groupResult struct {
			botID   string
			groupID string
			status  protocol.BotRuntimeStatus
		}
		results := make([]groupResult, len(groupTargets))
		var wg sync.WaitGroup
		for i, g := range groupTargets {
			wg.Add(1)
			go func(idx int, tgt groupTarget) {
				defer wg.Done()
				results[idx] = groupResult{
					botID:   tgt.session.ID,
					groupID: tgt.groupID,
					status:  e.runtime.QueryTerminalStatus(ctx, tgt.session.HerdrSessionName),
				}
			}(i, g)
		}
		wg.Wait()
		e.doSync(func() {
			for _, r := range results {
				gid := r.groupID
				e.settlePendingTasksLocked(r.botID, &gid, r.status)
			}
		})
	}

	// 3. 并发刷新 Bot 主会话状态
	if shouldRefreshBots {
		type botResult struct {
			bot    protocol.Bot
			status protocol.BotRuntimeStatus
		}
		results := make([]botResult, len(botTargets))
		var wg sync.WaitGroup
		for i, b := range botTargets {
			wg.Add(1)
			go func(idx int, tgt protocol.Bot) {
				defer wg.Done()
				results[idx] = botResult{bot: tgt, status: e.runtime.QueryTerminalStatus(ctx, tgt.HerdrSessionName)}
			}(i, b)
		}
		wg.Wait()

		e.doSync(func() {
			statusesChanged := false
			titlesChanged := false
			for _, r := range results {
				botID := r.bot.ID
				st := r.status
				if st.Title != nil && *st.Title != "" {
					if e.sessionTitles[botID] != *st.Title {
						e.sessionTitles[botID] = *st.Title
						titlesChanged = true
					}
				} else if _, existed := e.sessionTitles[botID]; existed {
					delete(e.sessionTitles, botID)
					titlesChanged = true
				}
				st.Title = nil

				hasPendingSingle := false
				for _, tk := range e.tasks {
					if tk.BotID == botID && tk.GroupID == nil && protocol.IsPendingTaskStatus(tk.Status) {
						hasPendingSingle = true
						break
					}
				}
				if hasPendingSingle || !schedule.HasActiveScheduleStatus(st) {
					delete(e.activeMainScheduleIDs, botID)
					st.ActiveScheduleID = nil
				} else if sid := e.activeMainScheduleIDs[botID]; sid != "" {
					s := sid
					st.ActiveScheduleID = &s
				}

				now := e.clock().UTC()
				if grace, ok := e.turnState.postReplyGraces[botID]; ok {
					fgCmd := ""
					if st.ForegroundCommand != nil {
						fgCmd = strings.TrimSpace(*st.ForegroundCommand)
					}
					sameTurn := grace.turn == nil || st.Turn == nil || *st.Turn == *grace.turn
					newForegroundCmd := fgCmd != "" && fgCmd != grace.lastFgCmd
					if !hasPendingSingle &&
						e.activeMainScheduleIDs[botID] == "" &&
						st.State == protocol.BotStateWorking &&
						sameTurn &&
						!newForegroundCmd &&
						now.Before(grace.until) {
						st.State = protocol.BotStateIdle
					} else {
						e.turnState.cancelPostReplyGrace(botID)
					}
				}
				if !hasPendingSingle && st.State != protocol.BotStateWorking {
					if _, ok := e.botActivities[botID]; ok {
						delete(e.botActivities, botID)
						e.broadcastLocked(protocol.EventBotActivities, protocol.BotActivitiesEventData{BotActivities: copyMap(e.botActivities)})
					}
				}

				if prev, exists := e.botStatuses[botID]; !exists || !reflect.DeepEqual(prev, st) {
					e.botStatuses[botID] = st
					statusesChanged = true
				}
				e.recordProcessStepLocked(botID)
				e.settlePendingTasksLocked(botID, nil, st)

				e.scheduleBlockedRecheckLocked(r.bot.HerdrSessionName, st, now)
				if e.blockedAlerts.shouldAlert(r.bot.HerdrSessionName, st, e.runtime.IsAutoConfirming(r.bot.HerdrSessionName), now) && shouldNotifyTransition {
					e.notifyLocked(r.bot, protocol.BotNotificationKind{
						Kind:   protocol.NotifyKindBlocked,
						Prompt: st.Blocked,
					}, nil)
				}
			}
			if titlesChanged {
				e.broadcastLocked(protocol.EventSessionTitles, protocol.SessionTitlesEventData{SessionTitles: copyMap(e.sessionTitles)})
			}
			if statusesChanged {
				e.broadcastLocked(protocol.EventBotStatuses, protocol.BotStatusesEventData{BotStatuses: copyMap(e.botStatuses)})
			}
			if terminalName == "" || len(botTargets) == len(e.bots) {
				e.hasLoadedInitialRuntimeStates = true
			}
		})
	}

	// 4. 刷新编码子代理列表
	if shouldRefreshSubagents {
		e.refreshSubagents(ctx)
	}
}

type runningGroupSession struct {
	session protocol.Bot
	groupID string
}

func (e *Engine) runningGroupSessionsLocked() []runningGroupSession {
	byTerm := make(map[string]runningGroupSession)
	for _, tk := range e.tasks {
		if tk.Status != protocol.TaskStatusRunning || !group.IsGroupMemberTask(tk) || tk.GroupID == nil {
			continue
		}
		bot, ok := e.findBotLocked(tk.BotID)
		if !ok {
			continue
		}
		sess := group.GroupSession(bot, *tk.GroupID, false)
		byTerm[sess.HerdrSessionName] = runningGroupSession{session: sess, groupID: *tk.GroupID}
	}
	out := make([]runningGroupSession, 0, len(byTerm))
	for _, item := range byTerm {
		out = append(out, item)
	}
	return out
}

func (e *Engine) answerBlocked(bot protocol.Bot, text string) {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return
	}
	var err error
	if e.runtime != nil {
		err = e.runtime.Answer(e.ctx, bot, trimmed)
	}
	e.doSync(func() {
		if err != nil {
			e.toastLocked(fmt.Sprintf("发送失败：%v", err), bot.ID)
			return
		}
		e.markConversationReadToLatestLocked(bot.ID)
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: bot.ID})
	})
	termName := bot.HerdrSessionName
	e.spawn(func(ctx context.Context) {
		e.refreshBotStates(ctx, termName)
	})
}

func (e *Engine) respondToPermission(bot protocol.Bot, allow bool) {
	key := "esc"
	if allow {
		key = "enter"
	}
	if e.runtime != nil {
		_ = e.runtime.PressKeys(e.ctx, bot, []string{key})
	}
	e.doSync(func() {
		e.markConversationReadToLatestLocked(bot.ID)
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: bot.ID})
	})
	termName := bot.HerdrSessionName
	e.spawn(func(ctx context.Context) {
		e.refreshBotStates(ctx, termName)
	})
}
