package engine

import (
	"log"
	"reflect"
	"runtime"
	"sort"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// engineTaskStore 引擎依赖的 SQL 任务事务扩展接口（legacyjson 不实现时回退旧全量重载路径）。
type engineTaskStore interface {
	CommitTasks(fn func(store.TaskTx) error) (store.TaskCommitResult, error)
	LoadTasksWithSeq() ([]store.TaskRecord, uint64, error)
	DeleteBotWithResult(id string) (store.DeletedBot, error)
	PublishBoard(boardKey string) error
}

// currentGoroutineID 解析当前协程号，用于识别主循环与跨协程提交路由。
func currentGoroutineID() int64 {
	var buf [64]byte
	n := runtime.Stack(buf[:], false)
	fields := strings.Fields(string(buf[:n]))
	if len(fields) >= 2 {
		if id, err := strconv.ParseInt(fields[1], 10, 64); err == nil {
			return id
		}
	}
	return 0
}

// runOnLoop 把任务写事务与镜像更新路由到单写者主循环执行（主循环未启动或已退出时直接执行）。
func (e *Engine) runOnLoop(fn func()) error {
	loopGID := e.loopGID.Load()
	if loopGID == 0 || loopGID == currentGoroutineID() {
		fn()
		return nil
	}
	if !e.doSync(fn) {
		return errEngineStopped
	}
	return nil
}

// resetTaskSequencerLocked 重置按 CommitSeq 连续应用的任务提交顺序器（仅主循环/启动阶段调用）。
func (e *Engine) resetTaskSequencerLocked(nextSeq uint64) {
	e.commitBroadcast = make(map[uint64]bool)
	e.commitSeq = store.NewCommitSequencer(nextSeq, func(res store.TaskCommitResult) {
		broadcast := true
		if v, ok := e.commitBroadcast[res.CommitSeq]; ok {
			broadcast = v
			delete(e.commitBroadcast, res.CommitSeq)
		}
		e.applyTaskCommitNowLocked(res, broadcast)
	})
}

// applyTaskCommitLocked 按 CommitSeq 严格连续顺序应用一次任务提交结果并广播增量（缺口暂存等待补齐）。
func (e *Engine) applyTaskCommitLocked(res store.TaskCommitResult, broadcast bool) {
	if e.taskStore == nil || e.commitSeq == nil || res.CommitSeq == 0 {
		return
	}
	if res.CommitSeq < e.commitSeq.NextSeq() {
		return
	}
	if e.commitBroadcast == nil {
		e.commitBroadcast = make(map[uint64]bool)
	}
	e.commitBroadcast[res.CommitSeq] = broadcast
	e.commitSeq.Push(res)
}

// applyTaskCommitNowLocked 局部替换/移除内存任务镜像，保留进行中任务内存 Steps，并按 (created_ms DESC, seq DESC) 重排。
func (e *Engine) applyTaskCommitNowLocked(res store.TaskCommitResult, broadcast bool) {
	if len(res.Upserted) == 0 && len(res.Archived) == 0 && len(res.Deleted) == 0 {
		return
	}
	oldWindow := protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation)
	oldByID := make(map[string]protocol.DispatchTask, len(e.tasks))
	for _, tk := range e.tasks {
		oldByID[tk.ID] = tk
	}
	removed := make(map[string]struct{}, len(res.Deleted)+len(res.Archived))
	for _, id := range res.Deleted {
		removed[id] = struct{}{}
		delete(e.taskSeqs, id)
	}
	for _, id := range res.Archived {
		removed[id] = struct{}{}
		delete(e.taskSeqs, id)
	}
	if e.taskSeqs == nil {
		e.taskSeqs = make(map[string]int64)
	}
	upserts := make(map[string]protocol.DispatchTask, len(res.Upserted))
	for _, rec := range res.Upserted {
		task := rec.Task
		if old, exists := oldByID[task.ID]; exists && protocol.IsPendingTaskStatus(task.Status) && len(old.Steps) > 0 {
			task.Steps = append([]protocol.TaskStep(nil), old.Steps...)
		}
		upserts[task.ID] = task
		e.taskSeqs[task.ID] = rec.Seq
	}
	next := make([]protocol.DispatchTask, 0, len(e.tasks)+len(upserts))
	seen := make(map[string]struct{}, len(e.tasks)+len(upserts))
	for _, tk := range e.tasks {
		if _, gone := removed[tk.ID]; gone {
			continue
		}
		if _, done := seen[tk.ID]; done {
			continue
		}
		if upd, exists := upserts[tk.ID]; exists {
			next = append(next, upd)
		} else {
			next = append(next, tk)
		}
		seen[tk.ID] = struct{}{}
	}
	for id, upd := range upserts {
		if _, done := seen[id]; done {
			continue
		}
		next = append(next, upd)
		seen[id] = struct{}{}
	}
	sort.SliceStable(next, func(i, j int) bool {
		im, jm := next[i].CreatedAt.UnixMilli(), next[j].CreatedAt.UnixMilli()
		if im != jm {
			return im > jm
		}
		si, sj := e.taskSeqs[next[i].ID], e.taskSeqs[next[j].ID]
		if si != sj {
			return si > sj
		}
		return next[i].ID < next[j].ID
	})
	e.tasks = next
	if len(res.ArchivedSurfaces) > 0 {
		e.reloadSurfacesLocked(broadcast)
	}
	if !broadcast {
		return
	}
	newWindow := protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation)
	e.broadcastTaskWindowLocked(oldWindow, newWindow)
}

// broadcastTaskWindowLocked 比较新旧最近任务窗口并广播增量或整份窗口事件。
func (e *Engine) broadcastTaskWindowLocked(oldWindow, newWindow []protocol.DispatchTask) {
	if reflect.DeepEqual(oldWindow, newWindow) {
		return
	}
	if delta, ok := computeTaskDelta(oldWindow, newWindow); ok {
		if len(delta.Upserted) > 0 || len(delta.RemovedIDs) > 0 {
			e.broadcastLocked(protocol.EventTasksChanged, delta)
		}
		return
	}
	e.broadcastLocked(protocol.EventTasks, protocol.TasksEventData{Tasks: newWindow})
}

// upsertTaskCommitLocked 通过单事务提交新增/更新任务并应用镜像；legacyjson 回退旧写盘+全量重载。
func (e *Engine) upsertTaskCommitLocked(task protocol.DispatchTask, broadcast bool) (store.TaskCommitResult, error) {
	if e.taskStore == nil {
		if err := e.store.UpsertTask(task); err != nil {
			return store.TaskCommitResult{}, err
		}
		e.reloadTasksLocked(broadcast)
		return store.TaskCommitResult{}, nil
	}
	var res store.TaskCommitResult
	var err error
	if runErr := e.runOnLoop(func() {
		e.taskStoreMu.Lock()
		defer e.taskStoreMu.Unlock()
		res, err = e.taskStore.CommitTasks(func(tx store.TaskTx) error {
			_, putErr := tx.PutTask(task)
			return putErr
		})
		if err == nil && res.CommitSeq != 0 {
			e.applyTaskCommitLocked(res, broadcast)
		}
	}); runErr != nil {
		return store.TaskCommitResult{}, runErr
	}
	return res, err
}

// upsertTaskLocked 提交任务并广播变更。
func (e *Engine) upsertTaskLocked(task protocol.DispatchTask) error {
	_, err := e.upsertTaskCommitLocked(task, true)
	return err
}

// taskLessForDequeueLocked 按 (created_ms ASC, seq ASC) 比较排队任务先后；同值保持扫描顺序不变。
func (e *Engine) taskLessForDequeueLocked(a, b protocol.DispatchTask) bool {
	am, bm := a.CreatedAt.UnixMilli(), b.CreatedAt.UnixMilli()
	if am != bm {
		return am < bm
	}
	as, bs := e.taskSeqs[a.ID], e.taskSeqs[b.ID]
	if as != bs {
		return as < bs
	}
	return false
}

// publishBoardLocked 看板事件提交后串行同步派生副本；失败只记日志，不回滚数据库。
func (e *Engine) publishBoardLocked(boardKey string) {
	storeWithPublisher, ok := e.store.(interface{ PublishBoard(string) error })
	if !ok {
		return
	}
	if err := storeWithPublisher.PublishBoard(boardKey); err != nil {
		log.Printf("[engine] 发布看板派生副本 %s 失败：%v", boardKey, err)
	}
}

// appendBoardEntryRawLocked 写入看板事件并在新增后发布派生副本。
func (e *Engine) appendBoardEntryRawLocked(boardKey string, entry store.BoardEntry) (store.BoardEntry, bool, error) {
	res, inserted, err := e.store.AppendBoardEntry(boardKey, entry)
	if err == nil && inserted {
		e.publishBoardLocked(boardKey)
	}
	return res, inserted, err
}

// deleteBotWithResultLocked 调用 SQL 单事务删除并推进任务提交序号；legacyjson 回退旧实现。
func (e *Engine) deleteBotWithResultLocked(id string, fallbackThreadIDs []string) (store.DeletedBot, error) {
	if e.taskStore == nil {
		if err := e.store.DeleteBot(id); err != nil {
			return store.DeletedBot{}, err
		}
		return store.DeletedBot{ThreadIDs: append([]string(nil), fallbackThreadIDs...)}, nil
	}
	deleted, err := e.taskStore.DeleteBotWithResult(id)
	if err != nil {
		return store.DeletedBot{}, err
	}
	if deleted.CommitSeq != 0 {
		e.applyTaskCommitLocked(store.TaskCommitResult{
			CommitSeq: deleted.CommitSeq,
			Deleted:   deleted.TaskIDs,
		}, true)
	}
	return deleted, nil
}
