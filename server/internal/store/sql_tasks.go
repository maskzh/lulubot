package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"strings"
	"sync"
)

type taskTxImpl struct {
	s             *SQLStore
	tx            *sql.Tx
	result        *TaskCommitResult
	order         []string
	upserted      map[string]TaskRecord
	upsertIndex   map[string]int
	touchedThread map[string]struct{}
	changed       bool
	// firstErr 记录本事务中首个失败错误，CommitTasks 会拒绝提交并回滚
	firstErr error
}

// latch 记住事务中的首个错误，保证被忽略的调用失败也能让整个事务回滚
func (t *taskTxImpl) latch(err error) {
	if err != nil && t.firstErr == nil {
		t.firstErr = err
	}
}

func (t *taskTxImpl) recordUpsert(rec TaskRecord) {
	if t.upserted == nil {
		t.upserted = make(map[string]TaskRecord)
		t.upsertIndex = make(map[string]int)
	}
	if _, exists := t.upserted[rec.Task.ID]; !exists {
		t.upsertIndex[rec.Task.ID] = len(t.order)
		t.order = append(t.order, rec.Task.ID)
	}
	t.upserted[rec.Task.ID] = rec
	filtered := t.result.Deleted[:0]
	for _, id := range t.result.Deleted {
		if id != rec.Task.ID {
			filtered = append(filtered, id)
		}
	}
	t.result.Deleted = filtered
}
func (t *taskTxImpl) removeUpsert(id string) {
	if _, exists := t.upserted[id]; !exists {
		return
	}
	delete(t.upserted, id)
	idx := t.upsertIndex[id]
	t.order = append(t.order[:idx], t.order[idx+1:]...)
	delete(t.upsertIndex, id)
	for i := idx; i < len(t.order); i++ {
		t.upsertIndex[t.order[i]] = i
	}
}
func (t *taskTxImpl) recordDelete(id string) {
	t.removeUpsert(id)
	for _, existing := range t.result.Deleted {
		if existing == id {
			return
		}
	}
	t.result.Deleted = append(t.result.Deleted, id)
}
func (t *taskTxImpl) GetTask(id string) (r1 TaskRecord, r2 bool, retErr error) {
	defer func() { t.latch(retErr) }()
	if strings.TrimSpace(id) == "" {
		return TaskRecord{}, false, nil
	}
	var seq int64
	var body string
	err := t.tx.QueryRow(`SELECT seq, body FROM tasks WHERE id=? AND archived=0`, id).Scan(&seq, &body)
	if errors.Is(err, sql.ErrNoRows) {
		return TaskRecord{}, false, nil
	}
	if err != nil {
		return TaskRecord{}, false, err
	}
	var task protocol.DispatchTask
	if err := decodeJSONBody(body, &task); err != nil {
		return TaskRecord{}, false, err
	}
	return TaskRecord{Task: task, Seq: seq}, true, nil
}
func (t *taskTxImpl) PutTask(task protocol.DispatchTask) (r1 TaskRecord, retErr error) {
	defer func() { t.latch(retErr) }()
	if strings.TrimSpace(task.ID) == "" {
		return TaskRecord{}, fmt.Errorf("%w: 任务 ID 为空", ErrPreconditionFailed)
	}
	if err := validateTaskOwnership(t.tx, task); err != nil {
		return TaskRecord{}, err
	}
	var existingSeq int64
	var existingStatus, existingBotID string
	err := t.tx.QueryRow(`SELECT seq, status, bot_id FROM tasks WHERE id=?`, task.ID).Scan(&existingSeq, &existingStatus, &existingBotID)
	exists := true
	if errors.Is(err, sql.ErrNoRows) {
		exists = false
	} else if err != nil {
		return TaskRecord{}, err
	}
	seq := existingSeq
	if exists {
		if existingBotID != task.BotID {
			return TaskRecord{}, fmt.Errorf("%w: tasks %s 已归属其他 Bot %s", ErrPreconditionFailed, task.ID, existingBotID)
		}
		if !isLegalTaskTransition(existingStatus, task.Status) {
			return TaskRecord{}, fmt.Errorf("%w：task=%s %s -> %s", ErrIllegalTransition, task.ID, existingStatus, task.Status)
		}
	} else if seq, err = nextTaskSeqTx(t.tx); err != nil {
		return TaskRecord{}, err
	}
	row, err := taskRowOf(task, seq, false)
	if err != nil {
		return TaskRecord{}, err
	}
	if exists {
		_, err = t.tx.Exec(`UPDATE tasks SET thread_id=?, bot_id=?, status=?, parent_task_id=?, root_task_id=?, created_ms=?, archived=0, body=? WHERE id=?`,
			row.threadID, row.botID, row.status, row.parentTaskID, row.rootTaskID, row.createdMS, row.body, row.id)
	} else {
		_, err = t.tx.Exec(`INSERT INTO tasks(id, seq, thread_id, bot_id, status, parent_task_id, root_task_id, created_ms, archived, body) VALUES(?,?,?,?,?,?,?,?,?,?)`,
			row.id, row.seq, row.threadID, row.botID, row.status, row.parentTaskID, row.rootTaskID, row.createdMS, row.archived, row.body)
	}
	if err != nil {
		return TaskRecord{}, err
	}
	rec := TaskRecord{Task: task, Seq: seq}
	t.recordUpsert(rec)
	if t.touchedThread == nil {
		t.touchedThread = make(map[string]struct{})
	}
	t.touchedThread[row.threadID] = struct{}{}
	t.changed = true
	return rec, nil
}
func (t *taskTxImpl) DeleteTask(id string) (retErr error) {
	defer func() { t.latch(retErr) }()
	res, err := t.tx.Exec(`DELETE FROM tasks WHERE id=? AND archived=0`, id)
	if err != nil {
		return err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if affected > 0 {
		t.recordDelete(id)
		t.changed = true
	}
	return nil
}
func (t *taskTxImpl) LoadSurfaces() (r1 []protocol.BotSurface, retErr error) {
	defer func() { t.latch(retErr) }()
	return loadActiveSurfacesTx(t.tx)
}
func validateTaskOwnership(tx *sql.Tx, task protocol.DispatchTask) error {
	return validateBotThreadRefs(tx, task.BotID, task.ThreadID)
}
func isKnownTaskStatus(status string) bool {
	switch status {
	case protocol.TaskStatusQueued, protocol.TaskStatusRunning, protocol.TaskStatusCompleted,
		protocol.TaskStatusFailed, protocol.TaskStatusCancelled, protocol.TaskStatusContextReset:
		return true
	}
	return false
}

// isLegalTaskTransition 校验任务状态迁移矩阵；同状态数据更新与历史中间态 running+Reply 放行。
func isLegalTaskTransition(from, to string) bool {
	if from == to {
		return isKnownTaskStatus(to)
	}
	if !isKnownTaskStatus(from) || !isKnownTaskStatus(to) {
		return false
	}
	switch from {
	case protocol.TaskStatusQueued:
		return to == protocol.TaskStatusRunning || to == protocol.TaskStatusCompleted ||
			to == protocol.TaskStatusFailed || to == protocol.TaskStatusCancelled
	case protocol.TaskStatusRunning:
		return to == protocol.TaskStatusCompleted || to == protocol.TaskStatusFailed || to == protocol.TaskStatusCancelled
	case protocol.TaskStatusFailed, protocol.TaskStatusCancelled:
		return to == protocol.TaskStatusQueued
	default:
		return false
	}
}
func (t *taskTxImpl) finalize() (retErr error) {
	defer func() { t.latch(retErr) }()
	var evictedIDs []string
	if len(t.touchedThread) > 0 {
		ids := make([]string, 0, len(t.touchedThread))
		for id := range t.touchedThread {
			ids = append(ids, id)
		}
		ph, args := inClauseArgs(ids)
		var err error
		evictedIDs, err = queryStrings(t.tx, `SELECT id FROM (
			SELECT id, created_ms, seq, ROW_NUMBER() OVER (PARTITION BY thread_id ORDER BY created_ms DESC, seq DESC) AS rn
			FROM tasks WHERE archived=0 AND thread_id IN (`+ph+`) AND status NOT IN ('queued','running')
		) WHERE rn > ? ORDER BY created_ms DESC, seq DESC`, append(args, MaxPersistedTasksPerConversation)...)
		if err != nil {
			return err
		}
	}
	if len(evictedIDs) > 0 {
		ph, args := inClauseArgs(evictedIDs)
		bodies := make(map[string]string, len(evictedIDs))
		brows, err := t.tx.Query(`SELECT id, body FROM tasks WHERE id IN (`+ph+`)`, args...)
		if err != nil {
			return err
		}
		for brows.Next() {
			var id, body string
			if err := brows.Scan(&id, &body); err != nil {
				brows.Close()
				return err
			}
			bodies[id] = body
		}
		if err := brows.Err(); err != nil {
			brows.Close()
			return err
		}
		brows.Close()
		type surfaceCandidate struct {
			id       string
			taskID   *string
			archived bool
		}
		srows, err := t.tx.Query(`SELECT id, task_id FROM surfaces WHERE archived=0 AND (task_id IS NULL OR task_id IN (`+ph+`)) ORDER BY ord ASC`, args...)
		if err != nil {
			return err
		}
		var surfaces []*surfaceCandidate
		for srows.Next() {
			var sc surfaceCandidate
			var tid sql.NullString
			if err := srows.Scan(&sc.id, &tid); err != nil {
				srows.Close()
				return err
			}
			if tid.Valid {
				value := tid.String
				sc.taskID = &value
			}
			surfaces = append(surfaces, &sc)
		}
		if err := srows.Err(); err != nil {
			srows.Close()
			return err
		}
		srows.Close()
		archivedIDSet := make(map[string]struct{}, len(evictedIDs))
		for _, id := range evictedIDs {
			var task protocol.DispatchTask
			if err := decodeJSONBody(bodies[id], &task); err != nil {
				return err
			}
			linkedIDs := referencedSurfaceIDsSQL(task)
			for _, sc := range surfaces {
				matched := sc.taskID != nil && *sc.taskID == task.ID
				if sc.taskID == nil {
					_, matched = linkedIDs[sc.id]
				}
				if sc.archived || !matched {
					continue
				}
				if _, err := t.tx.Exec(`UPDATE surfaces SET archived=1, archived_task_id=? WHERE id=?`, task.ID, sc.id); err != nil {
					return err
				}
				sc.archived = true
				t.result.ArchivedSurfaces = append(t.result.ArchivedSurfaces, sc.id)
			}
			if _, err := t.tx.Exec(`UPDATE tasks SET archived=1 WHERE id=?`, id); err != nil {
				return err
			}
			archivedIDSet[id] = struct{}{}
			t.result.Archived = append(t.result.Archived, id)
		}
		kept := make([]string, 0, len(t.order))
		for _, id := range t.order {
			if _, archived := archivedIDSet[id]; archived {
				delete(t.upserted, id)
				delete(t.upsertIndex, id)
				continue
			}
			kept = append(kept, id)
		}
		t.order = kept
	}
	t.result.Upserted = make([]TaskRecord, 0, len(t.order))
	for _, id := range t.order {
		t.result.Upserted = append(t.result.Upserted, t.upserted[id])
	}
	if err := pruneActiveSurfacesTx(t.tx); err != nil {
		return err
	}
	return nil
}

func referencedSurfaceIDsSQL(task protocol.DispatchTask) map[string]struct{} {
	ids := make(map[string]struct{})
	if task.Reply != nil {
		for _, id := range task.Reply.SurfaceIDs {
			ids[id] = struct{}{}
		}
	}
	for _, pr := range task.PostReplies {
		for _, id := range pr.SurfaceIDs {
			ids[id] = struct{}{}
		}
	}
	return ids
}
func (s *SQLStore) UpsertTask(task protocol.DispatchTask) error {
	_, err := s.CommitTasks(func(tx TaskTx) error { _, err := tx.PutTask(task); return err })
	return err
}
func (s *SQLStore) LoadTasksWithSeq() ([]TaskRecord, uint64, error) {
	s.checkReadGuard()
	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, 0, err
	}
	defer func() { _ = tx.Rollback() }()
	rows, err := tx.Query(`SELECT seq, body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err != nil {
		return nil, 0, err
	}
	seqs := make([]int64, 0)
	bodies := make([]string, 0)
	for rows.Next() {
		var seq int64
		var body string
		if err := rows.Scan(&seq, &body); err != nil {
			rows.Close()
			return nil, 0, err
		}
		seqs, bodies = append(seqs, seq), append(bodies, body)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, 0, err
	}
	rows.Close()
	records := make([]TaskRecord, len(seqs))
	for i := range records {
		records[i].Seq = seqs[i]
	}
	if err := decodeTaskRecordsParallel(bodies, records); err != nil {
		return nil, 0, err
	}
	commitSeq, err := metaInt64(tx, metaKeyCommitSeq)
	if err != nil {
		return nil, 0, err
	}
	return records, uint64(commitSeq), nil
}

// LoadThreadTasksWithSeq 读取指定会话未归档（含已关闭会话）任务及提交序号，按 (created_ms DESC, seq DESC) 返回。
func (s *SQLStore) LoadThreadTasksWithSeq(threadID string) ([]TaskRecord, error) {
	s.checkReadGuard()
	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback() }()
	rows, err := tx.Query(`SELECT seq, body FROM tasks WHERE archived=0 AND thread_id=? ORDER BY created_ms DESC, seq DESC`, threadID)
	if err != nil {
		return nil, err
	}
	seqs := make([]int64, 0)
	bodies := make([]string, 0)
	for rows.Next() {
		var seq int64
		var body string
		if err := rows.Scan(&seq, &body); err != nil {
			rows.Close()
			return nil, err
		}
		seqs, bodies = append(seqs, seq), append(bodies, body)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()
	records := make([]TaskRecord, len(seqs))
	for i := range records {
		records[i].Seq = seqs[i]
	}
	if err := decodeTaskRecordsParallel(bodies, records); err != nil {
		return nil, err
	}
	return records, nil
}

func decodeTaskRecordsParallel(bodies []string, records []TaskRecord) error {
	if len(bodies) <= 1 || len(bodies) < sqliteTaskLoadDecodeWorkers*4 {
		for i := range bodies {
			if err := decodeJSONBody(bodies[i], &records[i].Task); err != nil {
				return err
			}
		}
		return nil
	}
	workers := sqliteTaskLoadDecodeWorkers
	if workers > len(bodies) {
		workers = len(bodies)
	}
	errs := make([]error, len(bodies))
	jobs := make(chan int, len(bodies))
	for i := range bodies {
		jobs <- i
	}
	close(jobs)
	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for i := range jobs {
				if err := decodeJSONBody(bodies[i], &records[i].Task); err != nil {
					errs[i] = err
				}
			}
		}()
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}
func (s *SQLStore) LoadTasks() []protocol.DispatchTask {
	s.checkReadGuard()
	return orEmpty(queryBodies[protocol.DispatchTask](s.readDB, `SELECT body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`))
}
func (s *SQLStore) FindTaskByID(conversationID, taskID string) (protocol.DispatchTask, bool) {
	s.checkReadGuard()
	if taskID == "" {
		return protocol.DispatchTask{}, false
	}
	load := func(query string, args ...any) (protocol.DispatchTask, bool) {
		var body string
		if err := s.readDB.QueryRow(query, args...).Scan(&body); err != nil {
			return protocol.DispatchTask{}, false
		}
		var task protocol.DispatchTask
		if decodeJSONBody(body, &task) != nil {
			return protocol.DispatchTask{}, false
		}
		return task, true
	}
	if task, ok := load(`SELECT body FROM tasks WHERE id=? AND archived=0`, taskID); ok {
		return task, true
	}
	if conversationID != "" {
		return load(`SELECT body FROM tasks WHERE id=? AND archived=1 AND thread_id=?`, taskID, conversationID)
	}
	return protocol.DispatchTask{}, false
}
func (s *SQLStore) LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage {
	s.checkReadGuard()
	empty := protocol.TaskHistoryPage{Tasks: []protocol.DispatchTask{}, Surfaces: []protocol.BotSurface{}}
	if limit < 0 {
		limit = 0
	}
	query := `SELECT seq, body FROM tasks WHERE thread_id=?`
	args := []any{conversationID}
	if beforeTaskID != nil {
		var createdMS, seq int64
		if err := s.readDB.QueryRow(`SELECT created_ms, seq FROM tasks WHERE thread_id=? AND id=?`, conversationID, *beforeTaskID).Scan(&createdMS, &seq); err == nil {
			query += ` AND (created_ms < ? OR (created_ms = ? AND seq < ?))`
			args = append(args, createdMS, createdMS, seq)
		}
	}
	query += ` ORDER BY created_ms DESC, seq DESC LIMIT ?`
	args = append(args, limit+1)
	rows, err := s.readDB.Query(query, args...)
	if err != nil {
		return empty
	}
	defer rows.Close()
	tasks := make([]protocol.DispatchTask, 0, limit+1)
	for rows.Next() {
		var seq int64
		var body string
		if err := rows.Scan(&seq, &body); err != nil {
			return empty
		}
		var task protocol.DispatchTask
		if decodeJSONBody(body, &task) == nil {
			tasks = append(tasks, task)
		}
	}
	if err := rows.Err(); err != nil {
		return empty
	}
	hasMore := len(tasks) > limit
	if hasMore {
		tasks = tasks[:limit]
	}
	for i, j := 0, len(tasks)-1; i < j; i, j = i+1, j-1 {
		tasks[i], tasks[j] = tasks[j], tasks[i]
	}
	surfaces := make([]protocol.BotSurface, 0)
	if len(tasks) > 0 {
		taskIDs := make([]string, len(tasks))
		for i, tk := range tasks {
			taskIDs[i] = tk.ID
		}
		ph, idArgs := inClauseArgs(taskIDs)
		srows, err := s.readDB.Query(`SELECT body FROM surfaces WHERE archived=1 AND (archived_task_id IN (`+ph+`) OR (archived_task_id IS NULL AND task_id IN (`+ph+`))) ORDER BY ord ASC`, append(idArgs, idArgs...)...)
		if err == nil {
			seen := make(map[string]struct{})
			for srows.Next() {
				var body string
				if srows.Scan(&body) != nil {
					break
				}
				var sf protocol.BotSurface
				if decodeJSONBody(body, &sf) != nil {
					continue
				}
				if _, exists := seen[sf.ID]; !exists {
					seen[sf.ID] = struct{}{}
					surfaces = append(surfaces, sf)
				}
			}
			srows.Close()
		}
	}
	return protocol.TaskHistoryPage{Tasks: tasks, Surfaces: surfaces, HasMore: hasMore}
}
func (s *SQLStore) LoadArchivedTaskRecordsForThread(threadID string) ([]TaskRecord, []protocol.BotSurface, error) {
	s.checkReadGuard()
	if strings.TrimSpace(threadID) == "" {
		return nil, nil, nil
	}
	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = tx.Rollback() }()
	rows, err := tx.Query(`SELECT seq, body FROM tasks WHERE archived=1 AND thread_id=? ORDER BY created_ms ASC, seq ASC`, threadID)
	if err != nil {
		return nil, nil, err
	}
	records := make([]TaskRecord, 0)
	for rows.Next() {
		var body string
		var rec TaskRecord
		if err := rows.Scan(&rec.Seq, &body); err != nil {
			rows.Close()
			return nil, nil, err
		}
		if err := decodeJSONBody(body, &rec.Task); err != nil {
			rows.Close()
			return nil, nil, err
		}
		records = append(records, rec)
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, nil, err
	}
	if len(records) == 0 {
		return records, []protocol.BotSurface{}, nil
	}
	taskIDs := make([]string, len(records))
	for i := range records {
		taskIDs[i] = records[i].Task.ID
	}
	ph, args := inClauseArgs(taskIDs)
	surfaces, err := queryBodies[protocol.BotSurface](tx, `SELECT body FROM surfaces WHERE archived=1 AND (archived_task_id IN (`+ph+`) OR task_id IN (`+ph+`)) ORDER BY ord ASC`, append(args, args...)...)
	return records, surfaces, err
}
func (s *SQLStore) LoadArchivedTasksForThread(threadID string) ([]protocol.DispatchTask, []protocol.BotSurface, error) {
	s.checkReadGuard()
	records, surfaces, err := s.LoadArchivedTaskRecordsForThread(threadID)
	tasks := make([]protocol.DispatchTask, len(records))
	for i := range records {
		tasks[i] = records[i].Task
	}
	return tasks, surfaces, err
}
func purgeBotStateForOverwriteTx(tx *sql.Tx, botID string) error {
	stmts := []struct {
		query string
		args  []any
	}{
		{`DELETE FROM surfaces WHERE archived=0 AND bot_id=?`, []any{botID}},
		{`DELETE FROM surfaces WHERE archived=1 AND archived_task_id IN (SELECT id FROM tasks WHERE bot_id=? AND (archived=0 OR thread_id=?))`, []any{botID, botID}},
		{`DELETE FROM tasks WHERE bot_id=? AND (archived=0 OR thread_id=?)`, []any{botID, botID}},
		{`DELETE FROM schedules WHERE bot_id=?`, []any{botID}},
		{`DELETE FROM read_cursors WHERE thread_id=? OR thread_id IN (SELECT id FROM threads WHERE bot_id=?)`, []any{botID, botID}},
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt.query, stmt.args...); err != nil {
			return err
		}
	}
	return nil
}
func (s *SQLStore) PurgeBotStateForOverwrite(botID string) error {
	return s.withWriteTx(func(tx *sql.Tx) error { return purgeBotStateForOverwriteTx(tx, botID) })
}

// taskLineageMaxDepth 任务血缘向上回溯的最大层数（同时作为递归环保护上限）。
const taskLineageMaxDepth = 64

// TaskLineage 沿 parent_task_id 向上查询任务及其祖先链（含已归档行，最多 taskLineageMaxDepth 层，带环保护）。
func (s *SQLStore) TaskLineage(taskID string) []TaskNode {
	s.checkReadGuard()
	if strings.TrimSpace(taskID) == "" {
		return nil
	}
	rows, err := s.readDB.Query(`WITH RECURSIVE lineage(id, depth, path) AS (
		SELECT id, 0, '/' || id || '/' FROM tasks WHERE id=?
		UNION ALL
		SELECT p.parent_task_id, l.depth + 1, l.path || p.parent_task_id || '/'
		FROM lineage l JOIN tasks p ON p.id = l.id
		WHERE p.parent_task_id IS NOT NULL AND p.parent_task_id <> '' AND l.depth + 1 < ?
			AND instr(l.path, '/' || p.parent_task_id || '/') = 0
	)
	SELECT t.id, COALESCE(t.parent_task_id, ''), t.bot_id, t.thread_id, t.status,
		COALESCE(json_extract(t.body, '$.senderBotId'), '')
	FROM lineage l JOIN tasks t ON t.id = l.id ORDER BY l.depth ASC`, taskID, taskLineageMaxDepth)
	if err != nil {
		return nil
	}
	defer rows.Close()
	return scanTaskNodes(rows)
}

// TaskSubtree 沿 parent_task_id 向下递归查询 rootID 及其全部后代（含已归档行，UNION 去重防环）。
func (s *SQLStore) TaskSubtree(rootID string) []TaskNode {
	s.checkReadGuard()
	if strings.TrimSpace(rootID) == "" {
		return nil
	}
	rows, err := s.readDB.Query(`WITH RECURSIVE sub(id) AS (
		SELECT id FROM tasks WHERE id=?
		UNION
		SELECT t.id FROM tasks t JOIN sub s ON t.parent_task_id = s.id
	)
	SELECT t.id, COALESCE(t.parent_task_id, ''), t.bot_id, t.thread_id, t.status,
		COALESCE(json_extract(t.body, '$.senderBotId'), '')
	FROM sub JOIN tasks t ON t.id = sub.id`, rootID)
	if err != nil {
		return nil
	}
	defer rows.Close()
	return scanTaskNodes(rows)
}

func scanTaskNodes(rows *sql.Rows) []TaskNode {
	out := make([]TaskNode, 0)
	for rows.Next() {
		var n TaskNode
		if err := rows.Scan(&n.ID, &n.ParentID, &n.BotID, &n.ConversationID, &n.Status, &n.SenderBotID); err != nil {
			return out
		}
		out = append(out, n)
	}
	return out
}

func (s *SQLStore) ListBoardKeys() ([]string, error) {
	s.checkReadGuard()
	return queryStrings(s.readDB, `SELECT board_key FROM board_state ORDER BY board_key ASC`)
}
