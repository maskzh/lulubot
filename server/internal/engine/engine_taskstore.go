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

// openThreadIDSetLocked 返回当前开放会话 ID 集合；缺失默认会话记录的 Bot 主会话（id == botId）不可关闭，按开放处理。
func (e *Engine) openThreadIDSetLocked() map[string]struct{} {
	open := make(map[string]struct{}, len(e.threads)+len(e.bots))
	known := make(map[string]struct{}, len(e.threads))
	for i := range e.threads {
		known[e.threads[i].ID] = struct{}{}
		if e.threads[i].IsOpen() {
			open[e.threads[i].ID] = struct{}{}
		}
	}
	for _, b := range e.bots {
		if _, ok := known[b.ID]; !ok {
			open[b.ID] = struct{}{}
		}
	}
	return open
}

// threadOpenLocked 判断指定会话当前是否开放；缺失记录的 Bot 主会话按开放处理。
func (e *Engine) threadOpenLocked(threadID string) bool {
	for i := range e.threads {
		if e.threads[i].ID == threadID {
			return e.threads[i].IsOpen()
		}
	}
	_, ok := e.findBotLocked(threadID)
	return ok
}

// taskInHotMemoryLocked 判断任务是否应驻留热内存：所属会话开放，或仍处于待处理态。
func (e *Engine) taskInHotMemoryLocked(tk protocol.DispatchTask) bool {
	if protocol.IsPendingTaskStatus(tk.Status) {
		return true
	}
	return e.threadOpenLocked(tk.ConversationID())
}

// openThreadTaskWindowLocked 返回开放会话的最近任务窗口（快照与全量任务广播统一口径）。
func (e *Engine) openThreadTaskWindowLocked() []protocol.DispatchTask {
	if len(e.tasks) == 0 {
		return []protocol.DispatchTask{}
	}
	open := e.openThreadIDSetLocked()
	openTasks := make([]protocol.DispatchTask, 0, len(e.tasks))
	for _, tk := range e.tasks {
		if _, ok := open[tk.ConversationID()]; ok {
			openTasks = append(openTasks, tk)
		}
	}
	return protocol.RecentTasksPerConversation(openTasks, protocol.HistoryLimitPerConversation)
}

// hotMemoryTaskRecordsLocked 从存储记录中筛选应驻留热内存的任务并返回对应提交序号，保持原顺序。
func (e *Engine) hotMemoryTaskRecordsLocked(records []store.TaskRecord) ([]protocol.DispatchTask, map[string]int64) {
	open := e.openThreadIDSetLocked()
	nextTasks := make([]protocol.DispatchTask, 0, len(records))
	seqs := make(map[string]int64, len(records))
	for _, rec := range records {
		tk := rec.Task
		if !protocol.IsPendingTaskStatus(tk.Status) {
			if _, ok := open[tk.ConversationID()]; !ok {
				continue
			}
		}
		nextTasks = append(nextTasks, tk)
		seqs[tk.ID] = rec.Seq
	}
	return nextTasks, seqs
}

// taskWindowForConversationLocked 在有序内存镜像上按会话过滤最近 limit 条任务（攒够即停，按实际条数分配）。
func (e *Engine) taskWindowForConversationLocked(conversationID string, limit int) []protocol.DispatchTask {
	if limit <= 0 {
		return []protocol.DispatchTask{}
	}
	count := 0
	for _, tk := range e.tasks {
		if tk.ConversationID() != conversationID {
			continue
		}
		count++
		if count >= limit {
			break
		}
	}
	if count == 0 {
		return []protocol.DispatchTask{}
	}
	out := make([]protocol.DispatchTask, 0, count)
	for _, tk := range e.tasks {
		if tk.ConversationID() != conversationID {
			continue
		}
		out = append(out, tk)
		if len(out) >= count {
			break
		}
	}
	return out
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

// applyTaskUpsertMemoryLocked 将任务写入内存镜像（保留进行中任务的内存 Steps，不广播）；
// 已有任务且 (created_ms, seq) 不变时原位替换不排序，新任务按序二分插入。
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
		s.snapshotTaskWindowLocked(task.ConversationID())
		oldSeq, hadSeq := e.taskSeqs[task.ID]
		if oldIdx >= 0 {
			s.snapshotTaskWindowLocked(e.tasks[oldIdx].ConversationID())
			oldTask := cloneTaskSnapshot(e.tasks[oldIdx])
			s.recordUndo(func() { e.restoreTaskMemoryUndo(task.ID, oldTask, true, oldSeq, hadSeq) })
		} else {
			s.recordUndo(func() { e.restoreTaskMemoryUndo(task.ID, protocol.DispatchTask{}, false, oldSeq, hadSeq) })
		}
	}
	if oldIdx >= 0 && protocol.IsPendingTaskStatus(task.Status) && len(e.tasks[oldIdx].Steps) > 0 {
		task.Steps = append([]protocol.TaskStep(nil), e.tasks[oldIdx].Steps...)
	}
	if !e.taskInHotMemoryLocked(task) {
		if oldIdx >= 0 {
			e.tasks = append(e.tasks[:oldIdx], e.tasks[oldIdx+1:]...)
		}
		delete(e.taskSeqs, task.ID)
		return
	}
	if oldIdx >= 0 {
		old := e.tasks[oldIdx]
		oldSeq, hadSeq := e.taskSeqs[task.ID]
		sameKey := hadSeq && old.CreatedAt.UnixMilli() == task.CreatedAt.UnixMilli() && oldSeq == seq
		e.tasks[oldIdx] = task
		e.taskSeqs[task.ID] = seq
		if !sameKey {
			e.tasks = append(e.tasks[:oldIdx], e.tasks[oldIdx+1:]...)
			e.insertTaskMemoryLocked(task, seq)
		}
		return
	}
	e.taskSeqs[task.ID] = seq
	e.insertTaskMemoryLocked(task, seq)
}

// insertTaskMemoryLocked 按 (created_ms DESC, seq DESC, id ASC) 将任务二分插入有序内存镜像。
func (e *Engine) insertTaskMemoryLocked(task protocol.DispatchTask, seq int64) {
	createdMs := task.CreatedAt.UnixMilli()
	idx := sort.Search(len(e.tasks), func(i int) bool {
		cur := e.tasks[i]
		curMs := cur.CreatedAt.UnixMilli()
		if createdMs != curMs {
			return createdMs > curMs
		}
		curSeq := e.taskSeqs[cur.ID]
		if seq != curSeq {
			return seq > curSeq
		}
		return task.ID < cur.ID
	})
	e.tasks = append(e.tasks, protocol.DispatchTask{})
	copy(e.tasks[idx+1:], e.tasks[idx:])
	e.tasks[idx] = task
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
