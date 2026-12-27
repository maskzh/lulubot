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

// runOnLoop 把任务写事务与镜像更新路由到单写者主循环执行。
func (e *Engine) runOnLoop(fn func()) error {
	if loopGID := e.loopGID.Load(); loopGID != 0 && loopGID == currentGoroutineID() {
		fn()
		return nil
	}
	if !e.doSync(fn) {
		return errEngineStopped
	}
	return nil
}

// applyTaskCommitLocked 按 CommitSeq 连续应用提交结果；遇到序号缺口直接全量重载恢复镜像。
func (e *Engine) applyTaskCommitLocked(res store.TaskCommitResult, broadcast bool) {
	if res.CommitSeq == 0 {
		return
	}
	if res.CommitSeq != e.lastCommitSeq+1 {
		e.reloadTasksLocked(broadcast)
		e.reloadSurfacesLocked(broadcast)
		return
	}
	e.lastCommitSeq = res.CommitSeq
	e.applyTaskCommitNowLocked(res, broadcast)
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

// upsertTaskCommitLocked 通过单事务提交新增/更新任务并应用镜像。
func (e *Engine) upsertTaskCommitLocked(task protocol.DispatchTask, broadcast bool) (store.TaskCommitResult, error) {
	if s := e.activeTxOnLoop(); s != nil {
		rec, err := s.PutTask(task)
		if err != nil {
			return store.TaskCommitResult{}, err
		}
		e.applyTaskUpsertMemoryLocked(task, rec.Seq)
		return store.TaskCommitResult{CommitSeq: e.lastCommitSeq, Upserted: []store.TaskRecord{rec}}, nil
	}
	var res store.TaskCommitResult
	var err error
	if runErr := e.runOnLoop(func() {
		err = e.commitLocked(func(s *txSession) error {
			rec, putErr := s.PutTask(task)
			if putErr != nil {
				return putErr
			}
			e.applyTaskUpsertMemoryLocked(task, rec.Seq)
			res = store.TaskCommitResult{CommitSeq: e.lastCommitSeq + 1, Upserted: []store.TaskRecord{rec}}
			return nil
		})
	}); runErr != nil {
		return store.TaskCommitResult{}, runErr
	}
	if err != nil {
		return store.TaskCommitResult{}, err
	}
	return res, nil
}

// applyTaskUpsertMemoryLocked 将任务写入内存镜像并重排（保留进行中任务的内存 Steps，不广播）。
func (e *Engine) applyTaskUpsertMemoryLocked(task protocol.DispatchTask, seq int64) {
	if e.taskSeqs == nil {
		e.taskSeqs = make(map[string]int64)
	}
	oldIdx := -1
	for i := range e.tasks {
		if e.tasks[i].ID == task.ID {
			oldIdx = i
			break
		}
	}
	if s := e.activeTx; s != nil {
		existed := oldIdx >= 0
		var oldTask protocol.DispatchTask
		if existed {
			oldTask = cloneTaskSnapshot(e.tasks[oldIdx])
		}
		oldSeq, hadSeq := e.taskSeqs[task.ID]
		s.recordUndo(func() { e.restoreTaskMemoryUndo(task.ID, oldTask, existed, oldSeq, hadSeq) })
	}
	if oldIdx >= 0 && protocol.IsPendingTaskStatus(task.Status) && len(e.tasks[oldIdx].Steps) > 0 {
		task.Steps = append([]protocol.TaskStep(nil), e.tasks[oldIdx].Steps...)
	}
	if oldIdx >= 0 {
		e.tasks[oldIdx] = task
	} else {
		e.tasks = append(e.tasks, task)
	}
	e.taskSeqs[task.ID] = seq
	e.sortTasksMemoryLocked()
}

// restoreTaskMemoryUndo 回滚单条任务的内存镜像与 seq 记录。
func (e *Engine) restoreTaskMemoryUndo(taskID string, oldTask protocol.DispatchTask, existed bool, oldSeq int64, hadSeq bool) {
	idx := -1
	for i := range e.tasks {
		if e.tasks[i].ID == taskID {
			idx = i
			break
		}
	}
	if existed {
		if idx >= 0 {
			e.tasks[idx] = oldTask
		} else {
			e.tasks = append(e.tasks, oldTask)
		}
	} else if idx >= 0 {
		e.tasks = append(e.tasks[:idx], e.tasks[idx+1:]...)
	}
	if hadSeq {
		if e.taskSeqs == nil {
			e.taskSeqs = make(map[string]int64)
		}
		e.taskSeqs[taskID] = oldSeq
	} else if e.taskSeqs != nil {
		delete(e.taskSeqs, taskID)
	}
	e.sortTasksMemoryLocked()
}

func (e *Engine) sortTasksMemoryLocked() {
	sort.SliceStable(e.tasks, func(i, j int) bool {
		im, jm := e.tasks[i].CreatedAt.UnixMilli(), e.tasks[j].CreatedAt.UnixMilli()
		if im != jm {
			return im > jm
		}
		si, sj := e.taskSeqs[e.tasks[i].ID], e.taskSeqs[e.tasks[j].ID]
		if si != sj {
			return si > sj
		}
		return e.tasks[i].ID < e.tasks[j].ID
	})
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
	if err := e.store.PublishBoard(boardKey); err != nil {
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
