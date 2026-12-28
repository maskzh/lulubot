package schedule

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// DeliveryRequest 调度器委托给 engine 执行的一次定时任务投递请求。
type DeliveryRequest struct {
	Schedule protocol.BotSchedule
	Bot      protocol.Bot
	// ThreadID 目标会话 ID（首次创建独立会话时为空，由 engine 创建并回写 Schedule.ThreadID；轮换保持会话 ID 不变）。
	ThreadID string
	Message  string
	Rotated  bool
	Manual   bool
}

// Hooks 由 engine 注入的定时任务运行时回调集合。
type Hooks struct {
	// FindBot 按 botID 查找 Bot 配置。
	FindBot func(botID string) (protocol.Bot, bool)
	// Eligible 判断定时任务当前是否满足执行前置条件（如项目定时任务要求项目 active 且执行 Bot 仍是成员），返回原因。
	Eligible func(schedule protocol.BotSchedule, bot protocol.Bot) (bool, string)
	// IsStillRunning 判断定时任务上一轮是否仍在执行（独立任务看自身会话，主会话任务看主会话占用）。
	IsStillRunning func(schedule protocol.BotSchedule, bot protocol.Bot) bool
	// HasConversation 判断独立定时任务会话是否已记录可恢复的 Agent 会话 ID。
	HasConversation func(schedule protocol.BotSchedule, bot protocol.Bot) bool
	// MarkActive 投递前乐观标记目标会话正在执行该定时任务。
	MarkActive func(schedule protocol.BotSchedule, bot protocol.Bot)
	// ClearActive 投递失败时清除该定时任务在会话中的活跃标记。
	ClearActive func(schedule protocol.BotSchedule, bot protocol.Bot)
	// StopSession 停掉独立定时任务后台会话；forgetConversation 为 true 时同步作废会话记录。
	StopSession func(schedule protocol.BotSchedule, bot protocol.Bot, forgetConversation bool)
	// ClearSessionStatus 当所属 Bot 已被删除时兜底清除残留的独立定时会话状态缓存。
	ClearSessionStatus func(scheduleID string)
	// InterruptMainSession 中断正在执行该主会话定时任务的 Bot 主会话。
	InterruptMainSession func(schedule protocol.BotSchedule, bot protocol.Bot)
	// Deliver 执行实际消息投递（Rotated 为 true 且 PreviousSession 非空时先停旧会话再投递）。
	Deliver func(ctx context.Context, req DeliveryRequest) error
	// OnSchedulesChanged 定时任务持久化变更后触发，用于刷新内存镜像并广播事件。
	OnSchedulesChanged func()
	// OnToast 触发轻提示（如手动执行提示或错误提示）。
	OnToast func(message, conversationID string)
	// OnNotify 触发客户端通知（如自动触发失败去重告警）。
	OnNotify func(bot protocol.Bot, kind protocol.BotNotificationKind)
	// OnRefreshState 投递完成后刷新目标会话运行态。
	OnRefreshState func(threadID string)
}

// Option 调度器可选配置函数。
type Option func(*Scheduler)

// withLocation 指定 Cron 计算使用的时区（默认 time.Local）。
func withLocation(loc *time.Location) Option {
	return func(s *Scheduler) {
		if loc != nil {
			s.loc = loc
		}
	}
}

// WithClock 注入自定义时钟（测试中用于确定性推进时间）。
func WithClock(now func() time.Time) Option {
	return func(s *Scheduler) {
		if now != nil {
			s.now = now
		}
	}
}

// WithCheckInterval 指定后台调度循环的扫描周期（默认 5 秒）。
func WithCheckInterval(d time.Duration) Option {
	return func(s *Scheduler) {
		if d > 0 {
			s.checkInterval = d
		}
	}
}

// Scheduler 原生定时任务调度器：负责到期扫描、防并发重入、投递代次取消、换代清理与告警去重。
type Scheduler struct {
	store         store.Store
	hooks         Hooks
	loc           *time.Location
	now           func() time.Time
	checkInterval time.Duration

	mu          sync.Mutex
	storeMu     sync.Mutex
	firing      map[string]struct{}
	generations map[string]uint64
	alerts      *scheduleAlertTracker
	wg          sync.WaitGroup
}

// NewScheduler 创建定时任务调度器实例。
func NewScheduler(st store.Store, hooks Hooks, opts ...Option) *Scheduler {
	s := &Scheduler{
		store:         st,
		hooks:         hooks,
		loc:           time.Local,
		now:           time.Now,
		checkInterval: DefaultCheckInterval,
		firing:        make(map[string]struct{}),
		generations:   make(map[string]uint64),
		alerts:        newAlertTracker(),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	return s
}

// isFiring 查询指定定时任务当前是否处于在途投递状态。
func (s *Scheduler) isFiring(scheduleID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, ok := s.firing[scheduleID]
	return ok
}

// generation 返回指定定时任务当前的投递代次（暂停或删除时递增）。
func (s *Scheduler) generation(scheduleID string) uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.generations[scheduleID]
}

// Wait 等待所有在途异步投递协程完成。
func (s *Scheduler) Wait() {
	s.wg.Wait()
}

// Run 启动周期调度循环，直到 ctx 取消并等待在途投递收尾。
func (s *Scheduler) Run(ctx context.Context) {
	s.CheckDue(ctx)
	ticker := time.NewTicker(s.checkInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.CheckDue(ctx)
		}
	}
}

// CheckDue 扫描所有到期定时任务并触发投递（使用 firing 防重入、锁内复核防与暂停/删除竞态）。
func (s *Scheduler) CheckDue(ctx context.Context) {
	now := s.now()
	items := s.store.LoadSchedules()

	for _, item := range items {
		if !isDue(item, now) || s.isFiring(item.ID) {
			continue
		}

		bot, ok := s.findBot(item.BotID)
		if !ok {
			msg := targetBotNotFoundMessage
			_, _ = s.updateSchedule(item.ID, func(cur *protocol.BotSchedule) {
				cur.Enabled = false
				cur.NextFireAt = nil
				cur.LastStatus = &protocol.ScheduleRunStatus{Type: protocol.ScheduleRunFailed, Message: &msg}
			})
			s.emitSchedulesChanged()
			continue
		}
		if s.hooks.Eligible != nil {
			if eligible, reason := s.hooks.Eligible(item, bot); !eligible {
				s.pauseIneligible(item, reason)
				continue
			}
		}

		if s.hooks.IsStillRunning != nil && s.hooks.IsStillRunning(item, bot) {
			if item.Kind.Type == protocol.ScheduleKindCron {
				// 上一轮尚未结束：跳过本次重叠周期并顺延下次触发时间，不累加执行次数
				_, _ = s.updateSchedule(item.ID, func(cur *protocol.BotSchedule) {
					if !isDue(*cur, now) {
						return
					}
					skipOverlappedTick(cur, now, s.loc)
				})
				s.emitSchedulesChanged()
			}
			// 一次性任务暂缓到会话空闲后再触发，不丢任务
			continue
		}

		gen, acquired := s.tryAcquireFiring(item.ID)
		if !acquired {
			continue
		}

		shouldDeliver := false
		rotated := false
		updated, found := s.updateSchedule(item.ID, func(cur *protocol.BotSchedule) {
			if !isDue(*cur, now) {
				return
			}
			advanceOnFire(cur, now, s.loc)
			rotated = beginSessionRound(cur)
			shouldDeliver = true
		})
		s.emitSchedulesChanged()
		if !found || !shouldDeliver {
			s.releaseFiring(item.ID, gen)
			continue
		}

		s.deliverTrigger(ctx, updated, bot, gen, rotated, false)
	}
}

// RunNow 手动立即执行指定定时任务（不影响原有 Cron 周期，firing 中则直接忽略防重入）。
func (s *Scheduler) RunNow(ctx context.Context, scheduleID string) error {
	current, ok := s.findSchedule(scheduleID)
	if !ok {
		return ErrScheduleNotFound
	}
	bot, ok := s.findBot(current.BotID)
	if !ok {
		s.emitToast(targetBotNotFoundMessage, "")
		return ErrBotNotFound
	}
	if s.hooks.Eligible != nil {
		if eligible, reason := s.hooks.Eligible(current, bot); !eligible {
			s.pauseIneligible(current, reason)
			return fmt.Errorf("定时任务不可执行：%s", reason)
		}
	}
	gen, acquired := s.tryAcquireFiring(current.ID)
	if !acquired {
		return nil
	}

	now := s.now()
	rotated := false
	updated, found := s.updateSchedule(current.ID, func(cur *protocol.BotSchedule) {
		recordManualRun(cur, now)
		rotated = beginSessionRound(cur)
	})
	if !found {
		s.releaseFiring(current.ID, gen)
		return ErrScheduleNotFound
	}
	s.emitSchedulesChanged()
	s.emitToast(fmt.Sprintf("已触发定时任务「%s」", updated.Name), bot.ID)
	s.deliverTrigger(ctx, updated, bot, gen, rotated, true)
	return nil
}

// ToggleEnabled 切换定时任务的启用 / 暂停状态；暂停时递增代次并停掉会话。
func (s *Scheduler) ToggleEnabled(scheduleID string) (protocol.BotSchedule, error) {
	current, ok := s.findSchedule(scheduleID)
	if !ok {
		return protocol.BotSchedule{}, ErrScheduleNotFound
	}
	targetEnabled := !current.Enabled
	now := s.now()
	if targetEnabled && s.hooks.Eligible != nil {
		bot, ok := s.findBot(current.BotID)
		if ok {
			if eligible, reason := s.hooks.Eligible(current, bot); !eligible {
				return protocol.BotSchedule{}, fmt.Errorf("无法启用定时任务：%s", reason)
			}
		}
	}

	var nextFireAt *protocol.Timestamp
	if targetEnabled {
		ts, err := computeNextFireTimestamp(current.Kind, now, s.loc)
		if err != nil {
			if current.Kind.Type == protocol.ScheduleKindCron {
				s.emitToast("Cron 表达式无效，无法启用", current.BotID)
			} else {
				s.emitToast("一次性任务时间已过，无法重新启用", current.BotID)
			}
			return protocol.BotSchedule{}, err
		}
		nextFireAt = &ts
	}

	updated, found := s.updateSchedule(current.ID, func(cur *protocol.BotSchedule) {
		cur.Enabled = targetEnabled
		cur.NextFireAt = nextFireAt
	})
	if !found {
		return protocol.BotSchedule{}, ErrScheduleNotFound
	}
	s.emitSchedulesChanged()
	if !targetEnabled {
		s.deactivate(current, false)
	}
	return updated, nil
}

// Update 在串行写锁下读取并更新指定定时任务；若从启用变为暂停则同步执行 Deactivate 停会话。
func (s *Scheduler) Update(scheduleID string, mutate func(protocol.BotSchedule) (protocol.BotSchedule, error)) (protocol.BotSchedule, error) {
	prev, updated, err := s.UpdateWithoutNotify(scheduleID, mutate)
	if err != nil {
		return protocol.BotSchedule{}, err
	}
	s.NotifyUpdated(prev, updated)
	return updated, nil
}

// UpdateWithoutNotify 在 storeMu 保护下读取最新记录、应用 mutate 并写盘，不触发回调与副作用（供引擎主循环内调用）。
func (s *Scheduler) UpdateWithoutNotify(scheduleID string, mutate func(protocol.BotSchedule) (protocol.BotSchedule, error)) (protocol.BotSchedule, protocol.BotSchedule, error) {
	s.storeMu.Lock()
	defer s.storeMu.Unlock()
	for _, item := range s.store.LoadSchedules() {
		if item.ID != scheduleID {
			continue
		}
		updated, err := mutate(item)
		if err != nil {
			return protocol.BotSchedule{}, protocol.BotSchedule{}, err
		}
		if err := s.store.UpdateSchedule(updated); err != nil {
			return protocol.BotSchedule{}, protocol.BotSchedule{}, err
		}
		return item, updated, nil
	}
	return protocol.BotSchedule{}, protocol.BotSchedule{}, ErrScheduleNotFound
}

// NotifyUpdated 写盘完成后在主循环外刷新镜像并处理启用转暂停副作用。
func (s *Scheduler) NotifyUpdated(prev, updated protocol.BotSchedule) {
	s.emitSchedulesChanged()
	if prev.Enabled && !updated.Enabled {
		s.deactivate(updated, false)
	}
}

// UpdateThreadID 在 storeMu 保护下仅更新最新记录的 ThreadID，不触发回调（供轮换写回避免覆盖并发变更）。
func (s *Scheduler) UpdateThreadID(scheduleID, threadID string) (protocol.BotSchedule, error) {
	_, updated, err := s.UpdateWithoutNotify(scheduleID, func(cur protocol.BotSchedule) (protocol.BotSchedule, error) {
		cur.ThreadID = threadID
		return cur, nil
	})
	return updated, err
}

// Delete 删除定时任务、清理告警去重状态并停掉对应会话（作废会话记录）。
func (s *Scheduler) Delete(scheduleID string) (bool, error) {
	s.storeMu.Lock()
	var current protocol.BotSchedule
	existed := false
	for _, item := range s.store.LoadSchedules() {
		if item.ID == scheduleID {
			current = item
			existed = true
			break
		}
	}
	s.alerts.Remove(scheduleID)
	deleted, err := s.store.DeleteSchedule(scheduleID)
	s.storeMu.Unlock()
	if err != nil {
		return false, err
	}
	s.emitSchedulesChanged()
	if existed {
		s.deactivate(current, true)
	}
	return deleted, nil
}

// Pause 统一暂停指定定时任务：写入暂停状态与原因，广播变更并停掉关联会话；
// 引擎通过定时任务变更事件在独立事务中递增暂停版本并作废未决投递。
func (s *Scheduler) Pause(ids []string, reason string) error {
	if len(ids) == 0 {
		return nil
	}
	msg := strings.TrimSpace(reason)
	if msg == "" {
		msg = defaultPauseReason
	}
	idSet := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		idSet[id] = struct{}{}
	}
	s.storeMu.Lock()
	var updated []protocol.BotSchedule
	var firstErr error
	for _, item := range s.store.LoadSchedules() {
		if _, ok := idSet[item.ID]; !ok {
			continue
		}
		item.Enabled = false
		item.NextFireAt = nil
		item.LastStatus = &protocol.ScheduleRunStatus{Type: protocol.ScheduleRunFailed, Message: &msg}
		if err := s.store.UpdateSchedule(item); err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		updated = append(updated, item)
	}
	s.storeMu.Unlock()
	if len(updated) == 0 {
		return firstErr
	}
	s.emitSchedulesChanged()
	for _, item := range updated {
		s.deactivate(item, false)
	}
	return firstErr
}

// pauseIneligible 定时任务不满足前置条件时自动暂停并写明原因，不触发失败告警。
func (s *Scheduler) pauseIneligible(sched protocol.BotSchedule, reason string) {
	_ = s.Pause([]string{sched.ID}, reason)
}

// deactivate 暂停或删除定时任务后清理在途状态：移出 firing、递增投递代次并清理关联会话。
func (s *Scheduler) deactivate(sched protocol.BotSchedule, deleted bool) {
	s.mu.Lock()
	delete(s.firing, sched.ID)
	s.generations[sched.ID]++
	s.mu.Unlock()

	bot, ok := s.findBot(sched.BotID)
	if !ok {
		if s.hooks.ClearSessionStatus != nil {
			s.hooks.ClearSessionStatus(sched.ID)
		}
		return
	}
	switch sched.SessionMode {
	case protocol.ScheduleSessionIsolated:
		if s.hooks.StopSession != nil {
			s.hooks.StopSession(sched, bot, deleted)
		}
	case protocol.ScheduleSessionMain:
		if s.hooks.InterruptMainSession != nil {
			s.hooks.InterruptMainSession(sched, bot)
		}
	}
}

// ReconcileExternalDeactivations 对比外部变更前后的任务列表，对被外部删除或显式暂停的任务同步清理在途状态与会话。
func (s *Scheduler) ReconcileExternalDeactivations(previous, current []protocol.BotSchedule) {
	currentByID := make(map[string]protocol.BotSchedule, len(current))
	for _, item := range current {
		currentByID[item.ID] = item
	}
	for _, old := range previous {
		updated, exists := currentByID[old.ID]
		if !exists {
			s.alerts.Remove(old.ID)
			s.deactivate(old, true)
			continue
		}
		// fireCount 未递增却由启用变为暂停，说明是外部显式暂停而非到期自动停用
		if old.Enabled && !updated.Enabled && old.FireCount == updated.FireCount {
			s.deactivate(updated, false)
		}
	}
}

func (s *Scheduler) deliverTrigger(ctx context.Context, sched protocol.BotSchedule, bot protocol.Bot, gen uint64, rotated, manual bool) {
	s.mu.Lock()
	if s.generations[sched.ID] != gen {
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()

	threadID := sched.ThreadID
	if sched.SessionMode != protocol.ScheduleSessionIsolated && threadID == "" {
		threadID = bot.ID
	}

	hasConv := false
	switch sched.SessionMode {
	case protocol.ScheduleSessionMain:
		hasConv = true
	case protocol.ScheduleSessionIsolated:
		if rotated {
			hasConv = false
		} else if s.hooks.HasConversation != nil {
			hasConv = s.hooks.HasConversation(sched, bot)
		}
	}
	includePrompt := shouldSendFullPrompt(sched, hasConv)
	message := formatTriggerMessage(sched, includePrompt)
	req := DeliveryRequest{
		Schedule: sched,
		Bot:      bot,
		ThreadID: threadID,
		Message:  message,
		Rotated:  rotated,
		Manual:   manual,
	}

	s.mu.Lock()
	if s.generations[sched.ID] != gen {
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()

	if s.hooks.MarkActive != nil {
		s.hooks.MarkActive(sched, bot)
	}

	s.wg.Add(1)
	go func() {
		defer s.wg.Done()

		var deliverErr error
		if s.hooks.Deliver != nil {
			deliverErr = s.hooks.Deliver(ctx, req)
		}

		s.mu.Lock()
		stale := s.generations[sched.ID] != gen
		if !stale {
			delete(s.firing, sched.ID)
		}
		s.mu.Unlock()

		// 投递期间任务被暂停或删除：丢弃本次结果；仅在任务仍不存在或仍处于暂停态时才停掉独立会话
		if stale {
			if deliverErr == nil && sched.SessionMode == protocol.ScheduleSessionIsolated && s.hooks.StopSession != nil {
				cur, stillExists := s.findSchedule(sched.ID)
				if !stillExists || !cur.Enabled {
					s.hooks.StopSession(curOr(sched, cur), bot, !stillExists)
				}
			}
			return
		}

		if deliverErr != nil {
			errMsg := deliverErr.Error()
			if s.hooks.ClearActive != nil {
				s.hooks.ClearActive(sched, bot)
			}
			_, _ = s.updateSchedule(sched.ID, func(cur *protocol.BotSchedule) {
				msg := errMsg
				cur.LastStatus = &protocol.ScheduleRunStatus{Type: protocol.ScheduleRunFailed, Message: &msg}
				if sched.SessionMode == protocol.ScheduleSessionIsolated && rotated {
					// 换代失败：下一轮继续重试换代并下发完整指令
					cur.SessionRuns = EffectiveSessionRotateRuns(*cur)
				} else {
					// 指令可能未送达：下一轮重新下发完整指令
					cur.SessionRuns = 0
				}
			})
			s.emitSchedulesChanged()
			if manual {
				s.emitToast(fmt.Sprintf("触发定时任务「%s」失败：%s", sched.Name, errMsg), bot.ID)
			} else if s.alerts.RecordDeliveryFailure(sched.ID, errMsg) && s.hooks.OnNotify != nil {
				sid := sched.ID
				sname := sched.Name
				reason := errMsg
				s.hooks.OnNotify(bot, protocol.BotNotificationKind{
					Kind:         protocol.NotifyKindScheduleFailed,
					ScheduleID:   &sid,
					ScheduleName: &sname,
					Reason:       &reason,
				})
			}
		} else {
			s.alerts.RecordDeliverySuccess(sched.ID)
		}

		if s.hooks.OnRefreshState != nil {
			targetID := req.ThreadID
			if updated, ok := s.findSchedule(sched.ID); ok && updated.ThreadID != "" {
				targetID = updated.ThreadID
			}
			s.hooks.OnRefreshState(targetID)
		}
	}()
}

func curOr(fallback, current protocol.BotSchedule) protocol.BotSchedule {
	if current.ID != "" {
		return current
	}
	return fallback
}

func (s *Scheduler) tryAcquireFiring(scheduleID string) (uint64, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, exists := s.firing[scheduleID]; exists {
		return 0, false
	}
	s.firing[scheduleID] = struct{}{}
	return s.generations[scheduleID], true
}

func (s *Scheduler) releaseFiring(scheduleID string, gen uint64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.generations[scheduleID] == gen {
		delete(s.firing, scheduleID)
	}
}

func (s *Scheduler) findBot(botID string) (protocol.Bot, bool) {
	if s.hooks.FindBot != nil {
		return s.hooks.FindBot(botID)
	}
	for _, b := range s.store.LoadBots() {
		if b.ID == botID {
			return b, true
		}
	}
	return protocol.Bot{}, false
}

func (s *Scheduler) findSchedule(scheduleID string) (protocol.BotSchedule, bool) {
	for _, item := range s.store.LoadSchedules() {
		if item.ID == scheduleID {
			return item, true
		}
	}
	return protocol.BotSchedule{}, false
}

func (s *Scheduler) updateSchedule(scheduleID string, mutate func(*protocol.BotSchedule)) (protocol.BotSchedule, bool) {
	s.storeMu.Lock()
	defer s.storeMu.Unlock()

	for _, item := range s.store.LoadSchedules() {
		if item.ID != scheduleID {
			continue
		}
		mutate(&item)
		if err := s.store.UpdateSchedule(item); err != nil {
			return protocol.BotSchedule{}, false
		}
		return item, true
	}
	return protocol.BotSchedule{}, false
}

func (s *Scheduler) emitSchedulesChanged() {
	if s.hooks.OnSchedulesChanged != nil {
		s.hooks.OnSchedulesChanged()
	}
}

func (s *Scheduler) emitToast(message, conversationID string) {
	if s.hooks.OnToast != nil {
		s.hooks.OnToast(message, conversationID)
	}
}
