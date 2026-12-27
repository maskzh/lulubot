package engine

import (
	"errors"
	"fmt"
	"log"
	"sort"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// errTxAborted 内层写入失败导致事务必然回滚的哨兵错误。
var errTxAborted = errors.New("事务已中止")

// txSession 一次提交事务的会话：所有写入与副作用延迟到 COMMIT 成功后执行。
type txSession struct {
	e           *Engine
	tx          store.TaskTx
	bootstrap   bool
	aborted     bool
	abortErr    error
	broadcasts  []func()
	afterCommit []func()
	boardKeys   map[string]bool
}

// txSnapshot 事务开始前的内存镜像深拷贝快照，用于回滚时零污染恢复。
type txSnapshot struct {
	tasks         []protocol.DispatchTask
	threads       []protocol.Thread
	surfaces      []protocol.BotSurface
	bots          []protocol.Bot
	schedules     []protocol.BotSchedule
	taskSeqs      map[string]int64
	lastCommitSeq uint64
}

func cloneTaskSnapshot(tk protocol.DispatchTask) protocol.DispatchTask {
	cp := tk
	cp.Steps = append([]protocol.TaskStep(nil), tk.Steps...)
	cp.FollowUps = append([]protocol.TaskFollowUp(nil), tk.FollowUps...)
	cp.PostReplies = append([]protocol.TaskReply(nil), tk.PostReplies...)
	cp.Segments = append([]protocol.MessageSegment(nil), tk.Segments...)
	return cp
}

func cloneSurfaceSnapshot(sf protocol.BotSurface) protocol.BotSurface {
	cp := sf
	if sf.Title != nil {
		v := *sf.Title
		cp.Title = &v
	}
	if sf.IMMessageID != nil {
		v := *sf.IMMessageID
		cp.IMMessageID = &v
	}
	if sf.IMReplyText != nil {
		v := *sf.IMReplyText
		cp.IMReplyText = &v
	}
	if sf.IMSource != nil {
		v := *sf.IMSource
		cp.IMSource = &v
	}
	return cp
}

func cloneBotSnapshot(b protocol.Bot) protocol.Bot {
	cp := b
	cp.EnabledMCPs = append([]string(nil), b.EnabledMCPs...)
	cp.EnabledSkills = append([]string(nil), b.EnabledSkills...)
	cp.DisabledToolGroups = append([]string(nil), b.DisabledToolGroups...)
	cp.IMChannels = append([]protocol.IMChannelConfig(nil), b.IMChannels...)
	return cp
}

func (e *Engine) snapshotTxState() txSnapshot {
	snap := txSnapshot{
		tasks:         make([]protocol.DispatchTask, len(e.tasks)),
		threads:       make([]protocol.Thread, len(e.threads)),
		surfaces:      make([]protocol.BotSurface, len(e.surfaces)),
		bots:          make([]protocol.Bot, len(e.bots)),
		schedules:     append([]protocol.BotSchedule(nil), e.schedules...),
		taskSeqs:      make(map[string]int64, len(e.taskSeqs)),
		lastCommitSeq: e.lastCommitSeq,
	}
	for i, tk := range e.tasks {
		snap.tasks[i] = cloneTaskSnapshot(tk)
	}
	for i, th := range e.threads {
		snap.threads[i] = cloneThread(th)
	}
	for i, sf := range e.surfaces {
		snap.surfaces[i] = cloneSurfaceSnapshot(sf)
	}
	for i, b := range e.bots {
		snap.bots[i] = cloneBotSnapshot(b)
	}
	for k, v := range e.taskSeqs {
		snap.taskSeqs[k] = v
	}
	return snap
}

func (e *Engine) restoreTxState(snap txSnapshot) {
	e.tasks = snap.tasks
	e.threads = snap.threads
	e.surfaces = snap.surfaces
	e.bots = snap.bots
	e.schedules = snap.schedules
	e.taskSeqs = snap.taskSeqs
	e.lastCommitSeq = snap.lastCommitSeq
}

// commitLocked 唯一写事务入口：仅允许在 runLoop 协程内调用，否则 panic。
func (e *Engine) commitLocked(fn func(*txSession) error) error {
	gid := e.loopGID.Load()
	if gid == 0 || gid != currentGoroutineID() {
		panic("commitLocked 只能在 runLoop 协程内调用")
	}
	if e.activeTx != nil {
		panic("commitLocked 不允许嵌套调用")
	}
	return e.runCommit(fn, false)
}

// commitBootstrap 启动期独立事务入口：仅允许 loopGID == 0 的单线程启动期调用。
func (e *Engine) commitBootstrap(fn func(*txSession) error) error {
	if gid := e.loopGID.Load(); gid != 0 {
		panic("commitBootstrap 仅允许启动期调用")
	}
	if e.activeTx != nil {
		panic("commitBootstrap 不允许嵌套调用")
	}
	return e.runCommit(fn, true)
}

// commitOnLoop 将事务路由到 runLoop（已在主循环时直接执行）。
func (e *Engine) commitOnLoop(fn func(*txSession) error) error {
	if e.loopGID.Load() != 0 && e.loopGID.Load() == currentGoroutineID() {
		return e.commitLocked(fn)
	}
	var err error
	if !e.doSync(func() { err = e.commitLocked(fn) }) {
		return errEngineStopped
	}
	return err
}

// commitOffLoop 供主循环退出后的停机落盘使用（要求 loopGID == 0）。
func (e *Engine) commitOffLoop(fn func(*txSession) error) error {
	if e.loopGID.Load() != 0 {
		return fmt.Errorf("引擎主循环已启动")
	}
	return e.commitBootstrap(fn)
}

func (e *Engine) runCommit(fn func(*txSession) error, bootstrap bool) error {
	snap := e.snapshotTxState()
	oldWindow := protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation)
	s := &txSession{e: e, bootstrap: bootstrap}
	var res store.TaskCommitResult
	var err error
	var panicked any
	func() {
		defer func() {
			if r := recover(); r != nil {
				panicked = r
			}
		}()
		res, err = e.store.CommitTasks(func(tx store.TaskTx) error {
			s.tx = tx
			e.activeTx = s
			defer func() { e.activeTx = nil }()
			fnErr := fn(s)
			if fnErr != nil {
				return fnErr
			}
			if s.aborted {
				if s.abortErr != nil {
					return s.abortErr
				}
				return errTxAborted
			}
			return nil
		})
	}()
	e.activeTx = nil
	if panicked != nil {
		e.restoreTxState(snap)
		panic(panicked)
	}
	if err != nil {
		e.restoreTxState(snap)
		return err
	}
	if e.txApplyFailureHook != nil {
		if applyErr := e.txApplyFailureHook(); applyErr != nil {
			e.recordFatalErr(applyErr)
			return applyErr
		}
	}
	if res.CommitSeq != 0 {
		if res.CommitSeq != snap.lastCommitSeq+1 {
			if !e.recoverCommitSeqGapLocked(res.CommitSeq) {
				applyErr := fmt.Errorf("提交序号缺口无法本地恢复：期望 %d 实际 %d", snap.lastCommitSeq+1, res.CommitSeq)
				e.recordFatalErr(applyErr)
				return applyErr
			}
			e.reloadSurfacesLocked(!bootstrap)
		} else {
			e.lastCommitSeq = res.CommitSeq
		}
	}
	for _, rec := range res.Upserted {
		if e.taskSeqs == nil {
			e.taskSeqs = make(map[string]int64)
		}
		e.taskSeqs[rec.Task.ID] = rec.Seq
	}
	e.applyCommitRemovalsLocked(res)
	if !bootstrap {
		newWindow := protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation)
		e.broadcastTaskWindowLocked(oldWindow, newWindow)
	}
	for _, cb := range s.broadcasts {
		cb()
	}
	if len(s.boardKeys) > 0 {
		keys := make([]string, 0, len(s.boardKeys))
		for k := range s.boardKeys {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			e.publishBoardLocked(k)
		}
	}
	for _, cb := range s.afterCommit {
		cb()
	}
	return nil
}

// applyCommitRemovalsLocked 按最终提交结果移除内存镜像中已归档/删除的任务与卡片。
func (e *Engine) applyCommitRemovalsLocked(res store.TaskCommitResult) {
	removed := make(map[string]struct{}, len(res.Deleted)+len(res.Archived))
	for _, id := range res.Deleted {
		removed[id] = struct{}{}
		delete(e.taskSeqs, id)
	}
	for _, id := range res.Archived {
		removed[id] = struct{}{}
		delete(e.taskSeqs, id)
	}
	if len(removed) > 0 {
		kept := make([]protocol.DispatchTask, 0, len(e.tasks))
		for _, tk := range e.tasks {
			if _, gone := removed[tk.ID]; !gone {
				kept = append(kept, tk)
			}
		}
		e.tasks = kept
	}
	if len(res.ArchivedSurfaces) > 0 {
		archived := make(map[string]struct{}, len(res.ArchivedSurfaces))
		for _, id := range res.ArchivedSurfaces {
			archived[id] = struct{}{}
		}
		kept := make([]protocol.BotSurface, 0, len(e.surfaces))
		for _, sf := range e.surfaces {
			if _, gone := archived[sf.ID]; !gone {
				kept = append(kept, sf)
			}
		}
		e.surfaces = kept
	}
}

// recoverCommitSeqGapLocked 提交序号缺口时尝试本地重载任务镜像；失败返回 false 触发 fail-closed。
func (e *Engine) recoverCommitSeqGapLocked(target uint64) bool {
	records, commitSeq, err := e.store.LoadTasksWithSeq()
	if err != nil {
		log.Printf("[engine] 事务恢复重载任务失败：%v", err)
		return false
	}
	if commitSeq != target {
		log.Printf("[engine] 事务恢复后提交序号不一致：期望 %d 实际 %d", target, commitSeq)
		return false
	}
	nextTasks := make([]protocol.DispatchTask, len(records))
	memSteps := make(map[string][]protocol.TaskStep)
	for _, cur := range e.tasks {
		if protocol.IsPendingTaskStatus(cur.Status) && len(cur.Steps) > 0 {
			memSteps[cur.ID] = append([]protocol.TaskStep(nil), cur.Steps...)
		}
	}
	seqs := make(map[string]int64, len(records))
	for i, rec := range records {
		task := rec.Task
		if steps, ok := memSteps[task.ID]; ok && protocol.IsPendingTaskStatus(task.Status) {
			task.Steps = steps
		}
		nextTasks[i] = task
		seqs[task.ID] = rec.Seq
	}
	e.tasks = nextTasks
	e.taskSeqs = seqs
	e.lastCommitSeq = commitSeq
	return true
}

// recordFatalErr 提交成功但本地恢复不可恢复时 fail-closed 停服。
func (e *Engine) recordFatalErr(err error) {
	e.metaMu.Lock()
	e.fatalErr = err
	e.metaMu.Unlock()
	log.Printf("[engine] 不可恢复状态不一致，执行 fail-closed 停机：%v", err)
	e.cancel()
	e.stopChOnce.Do(func() { close(e.stopCh) })
}

// FatalErr 返回 fail-closed 停机原因（未触发时为 nil）。
func (e *Engine) FatalErr() error {
	e.metaMu.RLock()
	defer e.metaMu.RUnlock()
	return e.fatalErr
}

func (s *txSession) abort(err error) error {
	if err != nil && !s.aborted {
		s.aborted = true
		s.abortErr = err
	}
	return err
}

// activeTxOnLoop 仅在当前协程正是 runLoop 时返回活动事务，避免跨协程读取。
func (e *Engine) activeTxOnLoop() *txSession {
	if gid := e.loopGID.Load(); gid != 0 && gid == currentGoroutineID() {
		return e.activeTx
	}
	return nil
}

// AfterCommit 注册提交成功后顺序执行的外部副作用。
func (s *txSession) AfterCommit(fn func()) {
	if fn != nil {
		s.afterCommit = append(s.afterCommit, fn)
	}
}

// Broadcast 注册提交成功后的内存镜像广播。
func (s *txSession) Broadcast(fn func()) {
	if fn != nil {
		s.broadcasts = append(s.broadcasts, fn)
	}
}

func (s *txSession) PutTask(task protocol.DispatchTask) (store.TaskRecord, error) {
	rec, err := s.tx.PutTask(task)
	return rec, s.abort(err)
}

func (s *txSession) TaskRetryEpoch(taskID string) (int, error) {
	v, err := s.tx.TaskRetryEpoch(taskID)
	return v, s.abort(err)
}

func (s *txSession) SetTaskRetryEpoch(taskID string, epoch int) error {
	return s.abort(s.tx.SetTaskRetryEpoch(taskID, epoch))
}

func (s *txSession) TaskAttemptGeneration(taskID string) (int, error) {
	v, err := s.tx.TaskAttemptGeneration(taskID)
	return v, s.abort(err)
}

func (s *txSession) SetTaskAttemptGeneration(taskID string, generation int) error {
	return s.abort(s.tx.SetTaskAttemptGeneration(taskID, generation))
}

func (s *txSession) ListDeliveriesForTask(taskID string) ([]store.Delivery, error) {
	rows, err := s.tx.ListDeliveriesForTask(taskID)
	return rows, s.abort(err)
}

func (s *txSession) PutThread(thread protocol.Thread) error {
	if err := s.tx.UpsertThread(thread); err != nil {
		return s.abort(err)
	}
	s.applyThreadMemory(thread)
	return nil
}

func (s *txSession) PutSurface(surface protocol.BotSurface, archivedTaskID *string) error {
	if err := s.tx.PutSurface(surface, archivedTaskID); err != nil {
		return s.abort(err)
	}
	s.applySurfaceMemory(surface)
	return nil
}

func (s *txSession) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, []protocol.BotSurface, error) {
	surfaces, loadErr := s.tx.LoadSurfaces()
	if loadErr != nil {
		return false, nil, s.abort(loadErr)
	}
	var dismissed []protocol.BotSurface
	for _, sf := range surfaces {
		if sf.Mode == protocol.SurfaceModeBlocking && sf.Status == protocol.SurfaceStatusActive && predicate(sf) {
			cp := cloneSurfaceSnapshot(sf)
			cp.Status = protocol.SurfaceStatusDismissed
			cp.UpdatedAt = protocol.NowTimestamp()
			dismissed = append(dismissed, cp)
		}
	}
	changed, err := s.tx.DismissActiveBlockingSurfaces(predicate)
	if err != nil {
		return false, nil, s.abort(err)
	}
	if !changed {
		return false, nil, nil
	}
	for _, sf := range dismissed {
		s.applySurfaceMemory(sf)
	}
	return true, dismissed, nil
}

func (s *txSession) InsertDelivery(d store.Delivery) (store.Delivery, error) {
	inserted, err := s.tx.InsertDelivery(d)
	return inserted, s.abort(err)
}

func (s *txSession) MarkDeliverySending(id string, generation int, turnBefore *int, nowMs int64) (store.Delivery, bool, error) {
	d, ok, err := s.tx.MarkDeliverySending(id, generation, turnBefore, nowMs)
	return d, ok, s.abort(err)
}

func (s *txSession) AckDelivery(id string, attempt int, state, result string, nowMs int64) (bool, error) {
	ok, err := s.tx.AckDelivery(id, attempt, state, result, nowMs)
	return ok, s.abort(err)
}

func (s *txSession) SetDeliveryState(id string, fromStates []string, toState, result string, nowMs int64) (bool, error) {
	ok, err := s.tx.SetDeliveryState(id, fromStates, toState, result, nowMs)
	return ok, s.abort(err)
}

func (s *txSession) ListOpenDeliveries(threadID string) ([]store.Delivery, error) {
	items, err := s.tx.ListOpenDeliveries(threadID)
	return items, s.abort(err)
}

func (s *txSession) GetDelivery(id string) (store.Delivery, bool, error) {
	d, ok, err := s.tx.GetDelivery(id)
	return d, ok, s.abort(err)
}

func (s *txSession) touchBoard(boardKey string) {
	if s.boardKeys == nil {
		s.boardKeys = make(map[string]bool)
	}
	s.boardKeys[boardKey] = true
}

func (s *txSession) LoadBoardEntries(boardKey string) ([]store.BoardEntry, error) {
	entries, err := s.tx.LoadBoardEntries(boardKey)
	return entries, s.abort(err)
}

func (s *txSession) LoadBoardState(boardKey string) (store.BoardState, bool, error) {
	st, exists, err := s.tx.LoadBoardState(boardKey)
	return st, exists, s.abort(err)
}

func (s *txSession) AppendBoardEntry(boardKey string, entry store.BoardEntry) (store.BoardEntry, bool, error) {
	res, inserted, err := s.tx.AppendBoardEntry(boardKey, entry)
	if err != nil {
		return store.BoardEntry{}, false, s.abort(err)
	}
	if inserted {
		s.touchBoard(boardKey)
	}
	return res, inserted, nil
}

func (s *txSession) AppendSubagentBoardReport(boardKey string, entry store.BoardEntry, mutate func(*store.BoardState) bool) (store.BoardEntry, bool, bool, error) {
	res, inserted, updated, err := s.tx.AppendSubagentBoardReport(boardKey, entry, mutate)
	if err != nil {
		return store.BoardEntry{}, false, false, s.abort(err)
	}
	if inserted || updated {
		s.touchBoard(boardKey)
	}
	return res, inserted, updated, nil
}

func (s *txSession) UpdateBoardState(boardKey string, mutate func(*store.BoardState) bool) (store.BoardState, bool, error) {
	st, updated, err := s.tx.UpdateBoardState(boardKey, mutate)
	if err != nil {
		return store.BoardState{}, false, s.abort(err)
	}
	if updated {
		s.touchBoard(boardKey)
	}
	return st, updated, nil
}

func (s *txSession) InsertBoardDelivery(d store.BoardDelivery) (bool, error) {
	inserted, err := s.tx.InsertBoardDelivery(d)
	return inserted, s.abort(err)
}

func (s *txSession) ListBoardDeliveries(boardKey, threadID string, states []string) ([]store.BoardDelivery, error) {
	items, err := s.tx.ListBoardDeliveries(boardKey, threadID, states)
	return items, s.abort(err)
}

func (s *txSession) ListAllBoardDeliveries(states []string) ([]store.BoardDelivery, error) {
	items, err := s.tx.ListAllBoardDeliveries(states)
	return items, s.abort(err)
}

func (s *txSession) SetBoardDeliveryState(boardKey string, eventSeq int, targetThreadID string, fromStates []string, toState string, wakeTaskID *string, nowMs int64) (bool, error) {
	ok, err := s.tx.SetBoardDeliveryState(boardKey, eventSeq, targetThreadID, fromStates, toState, wakeTaskID, nowMs)
	if err != nil {
		return false, s.abort(err)
	}
	if ok {
		s.touchBoard(boardKey)
	}
	return ok, nil
}

func (s *txSession) applyThreadMemory(thread protocol.Thread) {
	next := cloneThread(thread)
	idx := -1
	for i := range s.e.threads {
		if s.e.threads[i].ID == next.ID {
			idx = i
			break
		}
	}
	if idx >= 0 {
		s.e.threads[idx] = next
	} else {
		s.e.threads = append(s.e.threads, next)
	}
	s.Broadcast(func() { s.e.broadcastThreadLocked(next) })
}

func (s *txSession) applySurfaceMemory(surface protocol.BotSurface) {
	idx := -1
	for i := range s.e.surfaces {
		if s.e.surfaces[i].ID == surface.ID {
			idx = i
			break
		}
	}
	cp := cloneSurfaceSnapshot(surface)
	if idx >= 0 {
		s.e.surfaces[idx] = cp
	} else {
		s.e.surfaces = append(s.e.surfaces, cp)
	}
	s.Broadcast(func() {
		s.e.broadcastLocked(protocol.EventSurfaces, protocol.SurfacesEventData{Surfaces: s.e.surfaces})
	})
}

func (s *txSession) UpsertProject(project protocol.Project) error {
	return s.abort(s.tx.UpsertProject(project))
}

func (s *txSession) UpsertSchedule(sc protocol.BotSchedule) error {
	return s.abort(s.tx.UpsertSchedule(sc))
}

func (s *txSession) CreateSchedule(sc protocol.BotSchedule) error {
	return s.abort(s.tx.CreateSchedule(sc))
}

func (s *txSession) DeleteSchedule(id string) (bool, error) {
	deleted, err := s.tx.DeleteSchedule(id)
	if err != nil {
		return false, s.abort(err)
	}
	return deleted, nil
}

// engineSchedulerStore 将调度器写库路由到引擎 runLoop 事务的存储门面。
type engineSchedulerStore struct {
	store.Store
	e *Engine
}

func (s engineSchedulerStore) UpdateSchedule(item protocol.BotSchedule) error {
	return s.e.commitOnLoop(func(tx *txSession) error { return tx.UpsertSchedule(item) })
}

func (s engineSchedulerStore) CreateSchedule(item protocol.BotSchedule) error {
	return s.e.commitOnLoop(func(tx *txSession) error { return tx.CreateSchedule(item) })
}

func (s engineSchedulerStore) DeleteSchedule(id string) (bool, error) {
	var deleted bool
	err := s.e.commitOnLoop(func(tx *txSession) error {
		var txErr error
		deleted, txErr = tx.DeleteSchedule(id)
		return txErr
	})
	return deleted, err
}
