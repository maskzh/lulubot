package engine

import (
	"fmt"
	"log"
	"sort"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// txSession 一次提交事务的会话：所有写入与副作用延迟到 COMMIT 成功后执行。
type txSession struct {
	store.TaskTx
	e              *Engine
	bootstrap      bool
	broadcasts     []func()
	afterCommit    []func()
	boardKeys      map[string]bool
	touchedWindows map[string][]protocol.DispatchTask
	// undo 内存镜像修改的逆操作栈，回滚/panic 时倒序恢复，避免每笔事务全量深拷贝。
	undo []func()
}

// snapshotTaskWindowLocked 在会话首次被事务改动前记录其旧任务窗口（bootstrap 不记录）。
func (s *txSession) snapshotTaskWindowLocked(conversationID string) {
	if s == nil || s.bootstrap {
		return
	}
	if _, exists := s.touchedWindows[conversationID]; exists {
		return
	}
	if s.touchedWindows == nil {
		s.touchedWindows = make(map[string][]protocol.DispatchTask)
	}
	s.touchedWindows[conversationID] = s.e.taskWindowForConversationLocked(conversationID, protocol.HistoryLimitPerConversation)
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
	oldCommitSeq := e.lastCommitSeq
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
			s.TaskTx = tx
			e.activeTx = s
			defer func() { e.activeTx = nil }()
			return fn(s)
		})
	}()
	e.activeTx = nil
	if panicked != nil {
		s.rollbackMemory()
		panic(panicked)
	}
	if err != nil {
		s.rollbackMemory()
		return err
	}
	if e.txApplyFailureHook != nil {
		if applyErr := e.txApplyFailureHook(); applyErr != nil {
			e.recordFatalErr(applyErr)
			return applyErr
		}
	}
	gapRecovered := false
	if res.CommitSeq != 0 {
		if res.CommitSeq != oldCommitSeq+1 {
			if !e.recoverCommitSeqGapLocked(res.CommitSeq) {
				applyErr := fmt.Errorf("提交序号缺口无法本地恢复：期望 %d 实际 %d", oldCommitSeq+1, res.CommitSeq)
				e.recordFatalErr(applyErr)
				return applyErr
			}
			e.reloadSurfacesLocked(!bootstrap)
			gapRecovered = true
		} else {
			e.lastCommitSeq = res.CommitSeq
		}
	}
	for _, rec := range res.Upserted {
		if !e.taskInHotMemoryLocked(rec.Task) {
			continue
		}
		if e.taskSeqs == nil {
			e.taskSeqs = make(map[string]int64)
		}
		e.taskSeqs[rec.Task.ID] = rec.Seq
	}
	e.applyCommitRemovalsLocked(s, res)
	if !bootstrap {
		e.broadcastCommittedTaskWindowsLocked(s, gapRecovered)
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

// broadcastCommittedTaskWindowsLocked 只对事务改动过的会话计算增量并合并广播；
// 序号缺口恢复或任一会话顺序校验失败时退回整份窗口推送。
func (e *Engine) broadcastCommittedTaskWindowsLocked(s *txSession, gapRecovered bool) {
	if gapRecovered {
		e.broadcastLocked(protocol.EventTasks, protocol.TasksEventData{Tasks: e.openThreadTaskWindowLocked()})
		return
	}
	if len(s.touchedWindows) == 0 {
		return
	}
	conversations := make([]string, 0, len(s.touchedWindows))
	for cid := range s.touchedWindows {
		conversations = append(conversations, cid)
	}
	sort.Strings(conversations)
	merged := protocol.TaskDelta{Upserted: []protocol.DispatchTask{}, RemovedIDs: []string{}}
	for _, cid := range conversations {
		newWindow := e.taskWindowForConversationLocked(cid, protocol.HistoryLimitPerConversation)
		delta, ok := computeTaskDelta(s.touchedWindows[cid], newWindow)
		if !ok {
			e.broadcastLocked(protocol.EventTasks, protocol.TasksEventData{Tasks: e.openThreadTaskWindowLocked()})
			return
		}
		merged.Upserted = append(merged.Upserted, delta.Upserted...)
		merged.RemovedIDs = append(merged.RemovedIDs, delta.RemovedIDs...)
	}
	if len(merged.Upserted) == 0 && len(merged.RemovedIDs) == 0 {
		return
	}
	e.broadcastLocked(protocol.EventTasksChanged, merged)
}

// applyCommitRemovalsLocked 按最终提交结果移除内存镜像中已归档/删除的任务与卡片。
func (e *Engine) applyCommitRemovalsLocked(s *txSession, res store.TaskCommitResult) {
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
		for _, tk := range e.tasks {
			if _, gone := removed[tk.ID]; gone {
				s.snapshotTaskWindowLocked(tk.ConversationID())
			}
		}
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
	nextTasks, seqs := e.hotMemoryTaskRecordsLocked(records)
	memSteps := make(map[string][]protocol.TaskStep)
	for _, cur := range e.tasks {
		if protocol.IsPendingTaskStatus(cur.Status) && len(cur.Steps) > 0 {
			memSteps[cur.ID] = append([]protocol.TaskStep(nil), cur.Steps...)
		}
	}
	for i := range nextTasks {
		if steps, ok := memSteps[nextTasks[i].ID]; ok && protocol.IsPendingTaskStatus(nextTasks[i].Status) {
			nextTasks[i].Steps = steps
		}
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

// recordUndo 记录一条内存镜像逆操作，事务失败时倒序回放恢复旧值。
func (s *txSession) recordUndo(fn func()) {
	if fn != nil {
		s.undo = append(s.undo, fn)
	}
}

func (s *txSession) rollbackMemory() {
	for i := len(s.undo) - 1; i >= 0; i-- {
		s.undo[i]()
	}
	s.undo = nil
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

func (s *txSession) PutThread(thread protocol.Thread) error {
	if err := s.TaskTx.UpsertThread(thread); err != nil {
		return err
	}
	s.applyThreadMemory(thread)
	return nil
}

func (s *txSession) PutSurface(surface protocol.BotSurface, archivedTaskID *string) error {
	if err := s.TaskTx.PutSurface(surface, archivedTaskID); err != nil {
		return err
	}
	s.applySurfaceMemory(surface)
	return nil
}

func (s *txSession) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, []protocol.BotSurface, error) {
	surfaces, loadErr := s.TaskTx.LoadSurfaces()
	if loadErr != nil {
		return false, nil, loadErr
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
	changed, err := s.TaskTx.DismissActiveBlockingSurfaces(predicate)
	if err != nil {
		return false, nil, err
	}
	if !changed {
		return false, nil, nil
	}
	for _, sf := range dismissed {
		s.applySurfaceMemory(sf)
	}
	return true, dismissed, nil
}

func (s *txSession) applyThreadMemory(thread protocol.Thread) {
	next := cloneThread(thread)
	idx := -1
	var oldThread protocol.Thread
	for i := range s.e.threads {
		if s.e.threads[i].ID == next.ID {
			idx = i
			oldThread = cloneThread(s.e.threads[i])
			break
		}
	}
	threadID := next.ID
	existed := idx >= 0
	s.recordUndo(func() {
		restoreIdx := -1
		for i := range s.e.threads {
			if s.e.threads[i].ID == threadID {
				restoreIdx = i
				break
			}
		}
		if existed {
			if restoreIdx >= 0 {
				s.e.threads[restoreIdx] = oldThread
			} else {
				s.e.threads = append(s.e.threads, oldThread)
			}
		} else if restoreIdx >= 0 {
			s.e.threads = append(s.e.threads[:restoreIdx], s.e.threads[restoreIdx+1:]...)
		}
	})
	if idx >= 0 {
		s.e.threads[idx] = next
	} else {
		s.e.threads = append(s.e.threads, next)
	}
	if !next.IsOpen() {
		s.evictClosedThreadTerminalTasksTx(next.ID)
	}
	s.Broadcast(func() { s.e.broadcastThreadLocked(next) })
}

// evictClosedThreadTerminalTasksTx 会话关闭时逐出其终态任务并记入广播窗口；待处理任务留给取消/结算流程处理。
func (s *txSession) evictClosedThreadTerminalTasksTx(threadID string) {
	e := s.e
	type evictedTask struct {
		task   protocol.DispatchTask
		seq    int64
		hadSeq bool
	}
	var evicted []evictedTask
	kept := make([]protocol.DispatchTask, 0, len(e.tasks))
	for _, tk := range e.tasks {
		if tk.ConversationID() == threadID && !protocol.IsPendingTaskStatus(tk.Status) {
			seq, hadSeq := e.taskSeqs[tk.ID]
			evicted = append(evicted, evictedTask{task: cloneTaskSnapshot(tk), seq: seq, hadSeq: hadSeq})
			continue
		}
		kept = append(kept, tk)
	}
	if len(evicted) == 0 {
		return
	}
	s.snapshotTaskWindowLocked(threadID)
	s.recordUndo(func() {
		for _, item := range evicted {
			e.tasks = append(e.tasks, item.task)
			if item.hadSeq {
				if e.taskSeqs == nil {
					e.taskSeqs = make(map[string]int64)
				}
				e.taskSeqs[item.task.ID] = item.seq
			} else if e.taskSeqs != nil {
				delete(e.taskSeqs, item.task.ID)
			}
		}
		e.sortTasksMemoryLocked()
	})
	e.tasks = kept
	for _, item := range evicted {
		delete(e.taskSeqs, item.task.ID)
	}
}

func (s *txSession) applySurfaceMemory(surface protocol.BotSurface) {
	idx := -1
	var oldSurface protocol.BotSurface
	for i := range s.e.surfaces {
		if s.e.surfaces[i].ID == surface.ID {
			idx = i
			oldSurface = cloneSurfaceSnapshot(s.e.surfaces[i])
			break
		}
	}
	surfaceID := surface.ID
	existed := idx >= 0
	s.recordUndo(func() {
		restoreIdx := -1
		for i := range s.e.surfaces {
			if s.e.surfaces[i].ID == surfaceID {
				restoreIdx = i
				break
			}
		}
		if existed {
			if restoreIdx >= 0 {
				s.e.surfaces[restoreIdx] = oldSurface
			} else {
				s.e.surfaces = append(s.e.surfaces, oldSurface)
			}
		} else if restoreIdx >= 0 {
			s.e.surfaces = append(s.e.surfaces[:restoreIdx], s.e.surfaces[restoreIdx+1:]...)
		}
	})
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

func (s *txSession) touchBoard(boardKey string) {
	if s.boardKeys == nil {
		s.boardKeys = make(map[string]bool)
	}
	s.boardKeys[boardKey] = true
}

func (s *txSession) AppendBoardEntry(boardKey string, entry store.BoardEntry) (store.BoardEntry, bool, error) {
	res, inserted, err := s.TaskTx.AppendBoardEntry(boardKey, entry)
	if err != nil {
		return store.BoardEntry{}, false, err
	}
	if inserted {
		s.touchBoard(boardKey)
	}
	return res, inserted, nil
}

func (s *txSession) AppendSubagentBoardReport(boardKey string, entry store.BoardEntry, mutate func(*store.BoardState) bool) (store.BoardEntry, bool, bool, error) {
	res, inserted, updated, err := s.TaskTx.AppendSubagentBoardReport(boardKey, entry, mutate)
	if err != nil {
		return store.BoardEntry{}, false, false, err
	}
	if inserted || updated {
		s.touchBoard(boardKey)
	}
	return res, inserted, updated, nil
}

func (s *txSession) UpdateBoardState(boardKey string, mutate func(*store.BoardState) bool) (store.BoardState, bool, error) {
	st, updated, err := s.TaskTx.UpdateBoardState(boardKey, mutate)
	if err != nil {
		return store.BoardState{}, false, err
	}
	if updated {
		s.touchBoard(boardKey)
	}
	return st, updated, nil
}

func (s *txSession) SetBoardDeliveryState(boardKey string, eventSeq int, targetThreadID string, fromStates []string, toState string, wakeTaskID *string, nowMs int64) (bool, error) {
	ok, err := s.TaskTx.SetBoardDeliveryState(boardKey, eventSeq, targetThreadID, fromStates, toState, wakeTaskID, nowMs)
	if err != nil {
		return false, err
	}
	if ok {
		s.touchBoard(boardKey)
	}
	return ok, nil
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
