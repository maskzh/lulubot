package store

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// taskTxImpl 任务事务回调实现：所有操作在同一个 *sql.Tx 内完成并收集提交结果。
type taskTxImpl struct {
	s           *SQLStore
	tx          *sql.Tx
	result      *TaskCommitResult
	order       []string
	upserted    map[string]TaskRecord
	changed     bool
	upsertIndex map[string]int
}

func (t *taskTxImpl) ensureMaps() {
	if t.upserted == nil {
		t.upserted = make(map[string]TaskRecord)
	}
	if t.upsertIndex == nil {
		t.upsertIndex = make(map[string]int)
	}
}

func (t *taskTxImpl) recordUpsert(rec TaskRecord) {
	t.ensureMaps()
	if _, exists := t.upserted[rec.Task.ID]; !exists {
		t.upsertIndex[rec.Task.ID] = len(t.order)
		t.order = append(t.order, rec.Task.ID)
	}
	t.upserted[rec.Task.ID] = rec
	// 同一事务内先删后插时从 Deleted 中移除
	filtered := t.result.Deleted[:0]
	for _, id := range t.result.Deleted {
		if id != rec.Task.ID {
			filtered = append(filtered, id)
		}
	}
	t.result.Deleted = filtered
}

func (t *taskTxImpl) removeUpsert(id string) {
	t.ensureMaps()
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

func (t *taskTxImpl) GetTask(id string) (TaskRecord, bool, error) {
	if strings.TrimSpace(id) == "" {
		return TaskRecord{}, false, nil
	}
	var seq int64
	var body string
	err := t.tx.QueryRow(`SELECT seq, body FROM tasks WHERE id=? AND archived=0`, id).Scan(&seq, &body)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return TaskRecord{}, false, nil
		}
		return TaskRecord{}, false, err
	}
	var task protocol.DispatchTask
	if err := decodeJSONBody(body, &task); err != nil {
		return TaskRecord{}, false, err
	}
	return TaskRecord{Task: task, Seq: seq}, true, nil
}

func (t *taskTxImpl) PutTask(task protocol.DispatchTask) (TaskRecord, error) {
	if strings.TrimSpace(task.ID) == "" {
		return TaskRecord{}, fmt.Errorf("%w: 任务 ID 为空", ErrPreconditionFailed)
	}
	if err := validateTaskOwnership(t.tx, task); err != nil {
		return TaskRecord{}, err
	}
	var existingSeq int64
	var existingStatus string
	err := t.tx.QueryRow(`SELECT seq, status FROM tasks WHERE id=?`, task.ID).Scan(&existingSeq, &existingStatus)
	exists := true
	if errors.Is(err, sql.ErrNoRows) {
		exists = false
	} else if err != nil {
		return TaskRecord{}, err
	}
	var seq int64
	if exists {
		seq = existingSeq
		warnIllegalTransition(task.ID, existingStatus, task.Status)
		row, rowErr := taskRowOf(task, seq, false)
		if rowErr != nil {
			return TaskRecord{}, rowErr
		}
		if _, err := t.tx.Exec(`UPDATE tasks SET thread_id=?, bot_id=?, status=?, parent_task_id=?, root_task_id=?, created_ms=?, archived=0, body=? WHERE id=?`,
			row.threadID, row.botID, row.status, row.parentTaskID, row.rootTaskID, row.createdMS, row.body, row.id); err != nil {
			return TaskRecord{}, err
		}
	} else {
		nextSeq, seqErr := nextTaskSeqTx(t.tx)
		if seqErr != nil {
			return TaskRecord{}, seqErr
		}
		seq = nextSeq
		row, rowErr := taskRowOf(task, seq, false)
		if rowErr != nil {
			return TaskRecord{}, rowErr
		}
		if _, err := t.tx.Exec(`INSERT INTO tasks(id, seq, thread_id, bot_id, status, parent_task_id, root_task_id, created_ms, archived, body) VALUES(?,?,?,?,?,?,?,?,?,?)`,
			row.id, row.seq, row.threadID, row.botID, row.status, row.parentTaskID, row.rootTaskID, row.createdMS, row.archived, row.body); err != nil {
			return TaskRecord{}, err
		}
	}
	rec := TaskRecord{Task: task, Seq: seq}
	t.recordUpsert(rec)
	t.changed = true
	return rec, nil
}

func (t *taskTxImpl) DeleteTask(id string) error {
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

func (t *taskTxImpl) LoadSurfaces() ([]protocol.BotSurface, error) {
	return loadActiveSurfacesTx(t.tx)
}

// validateTaskOwnership 弱外键显式归属校验：任务目标 Bot/Thread 必须存在，避免为已删实体复活幽灵行。
func validateTaskOwnership(tx *sql.Tx, task protocol.DispatchTask) error {
	var exists int
	if err := tx.QueryRow(`SELECT 1 FROM bots WHERE id=?`, task.BotID).Scan(&exists); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("%w: Bot %s 不存在", ErrNotFound, task.BotID)
		}
		return err
	}
	if task.ThreadID != "" {
		if err := tx.QueryRow(`SELECT 1 FROM threads WHERE id=?`, task.ThreadID).Scan(&exists); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return fmt.Errorf("%w: 话题 %s 不存在", ErrNotFound, task.ThreadID)
			}
			return err
		}
	}
	return nil
}

// 任务状态迁移矩阵（阶段 A 仅告警不拒绝）。
func isKnownTaskStatus(status string) bool {
	switch status {
	case protocol.TaskStatusQueued, protocol.TaskStatusRunning, protocol.TaskStatusCompleted,
		protocol.TaskStatusFailed, protocol.TaskStatusCancelled, protocol.TaskStatusContextReset:
		return true
	default:
		return false
	}
}

func isTerminalTaskStatus(status string) bool {
	switch status {
	case protocol.TaskStatusCompleted, protocol.TaskStatusFailed, protocol.TaskStatusCancelled, protocol.TaskStatusContextReset:
		return true
	default:
		return false
	}
}

func warnIllegalTransition(taskID, prevStatus, nextStatus string) {
	if prevStatus == "" || nextStatus == "" || prevStatus == nextStatus {
		return
	}
	if !isKnownTaskStatus(nextStatus) {
		log.Printf("[store] illegal transition: task=%s %s -> %s（未知状态，原样保留）", taskID, prevStatus, nextStatus)
		return
	}
	if isTerminalTaskStatus(prevStatus) && isTerminalTaskStatus(nextStatus) {
		log.Printf("[store] illegal transition: task=%s %s -> %s（原样保留）", taskID, prevStatus, nextStatus)
	}
}

// finalize 执行单会话 200 条活跃上限归档（任务与关联卡片同事务），并整理 Upserted/Archived 结果。
func (t *taskTxImpl) finalize() error {
	rows, err := t.tx.Query(`SELECT id, seq, status, thread_id FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err != nil {
		return err
	}
	type activeTask struct {
		id       string
		seq      int64
		status   string
		threadID string
	}
	var active []activeTask
	for rows.Next() {
		var item activeTask
		if err := rows.Scan(&item.id, &item.seq, &item.status, &item.threadID); err != nil {
			rows.Close()
			return err
		}
		active = append(active, item)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return err
	}
	rows.Close()

	terminalCounts := make(map[string]int)
	var evicted []activeTask
	for _, item := range active {
		if protocol.IsPendingTaskStatus(item.status) {
			continue
		}
		if terminalCounts[item.threadID] < MaxPersistedTasksPerConversation {
			terminalCounts[item.threadID]++
			continue
		}
		evicted = append(evicted, item)
	}
	if len(evicted) == 0 {
		t.result.Upserted = make([]TaskRecord, 0, len(t.order))
		for _, id := range t.order {
			t.result.Upserted = append(t.result.Upserted, t.upserted[id])
		}
		return nil
	}

	type surfaceCandidate struct {
		id       string
		taskID   *string
		archived bool
	}
	srows, err := t.tx.Query(`SELECT id, task_id FROM surfaces WHERE archived=0 ORDER BY ord ASC`)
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

	archivedIDSet := make(map[string]struct{}, len(evicted))
	for _, item := range evicted {
		var body string
		if err := t.tx.QueryRow(`SELECT body FROM tasks WHERE id=?`, item.id).Scan(&body); err != nil {
			return err
		}
		var task protocol.DispatchTask
		if err := decodeJSONBody(body, &task); err != nil {
			return err
		}
		linkedIDs := referencedSurfaceIDsSQL(task)
		for _, sc := range surfaces {
			if sc.archived {
				continue
			}
			if _, linked := linkedIDs[sc.id]; !linked {
				continue
			}
			if sc.taskID != nil && *sc.taskID != task.ID {
				continue
			}
			if _, err := t.tx.Exec(`UPDATE surfaces SET archived=1, archived_task_id=? WHERE id=?`, task.ID, sc.id); err != nil {
				return err
			}
			sc.archived = true
			t.result.ArchivedSurfaces = append(t.result.ArchivedSurfaces, sc.id)
		}
		if _, err := t.tx.Exec(`UPDATE tasks SET archived=1 WHERE id=?`, item.id); err != nil {
			return err
		}
		archivedIDSet[item.id] = struct{}{}
		t.result.Archived = append(t.result.Archived, item.id)
	}

	if len(archivedIDSet) > 0 {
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

// UpsertTask 新增或更新任务（CommitTasks 薄封装）。
func (s *SQLStore) UpsertTask(task protocol.DispatchTask) error {
	_, err := s.CommitTasks(func(tx TaskTx) error {
		_, err := tx.PutTask(task)
		return err
	})
	return err
}

// UpdateTask 原子读取、校验并修改指定活跃任务（CommitTasks 薄封装）。
func (s *SQLStore) UpdateTask(id string, mutate func(*protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error) {
	var result protocol.DispatchTask
	var updated bool
	_, err := s.CommitTasks(func(tx TaskTx) error {
		rec, ok, err := tx.GetTask(id)
		if err != nil || !ok {
			return err
		}
		cand := rec.Task
		if !mutate(&cand) {
			return nil
		}
		if _, err := tx.PutTask(cand); err != nil {
			return err
		}
		result = cand
		updated = true
		return nil
	})
	if err != nil {
		return protocol.DispatchTask{}, false, err
	}
	if !updated {
		return protocol.DispatchTask{}, false, nil
	}
	return result, true, nil
}

// DeleteTask 删除指定活跃任务（CommitTasks 薄封装）。
func (s *SQLStore) DeleteTask(id string) error {
	_, err := s.CommitTasks(func(tx TaskTx) error {
		return tx.DeleteTask(id)
	})
	return err
}

// LoadTasksWithSeq 启动加载带内部单调 seq 的活跃任务列表与当前提交序号（单只读快照）。
func (s *SQLStore) LoadTasksWithSeq() ([]TaskRecord, uint64, error) {
	if err := s.checkTxReentry(); err != nil {
		return nil, 0, err
	}
	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, 0, err
	}
	defer func() { _ = tx.Rollback() }()
	rows, err := tx.Query(`SELECT seq, body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	seqs := make([]int64, 0)
	bodies := make([]string, 0)
	for rows.Next() {
		var seq int64
		var body string
		if err := rows.Scan(&seq, &body); err != nil {
			return nil, 0, err
		}
		seqs = append(seqs, seq)
		bodies = append(bodies, body)
	}
	if err := rows.Err(); err != nil {
		return nil, 0, err
	}
	records := make([]TaskRecord, len(seqs))
	for i := range records {
		records[i].Seq = seqs[i]
	}
	if err := decodeTaskRecordsParallel(bodies, records); err != nil {
		return nil, 0, err
	}
	commitSeq, err := readMetaInt64(tx, metaKeyCommitSeq)
	if err != nil {
		return nil, 0, err
	}
	return records, uint64(commitSeq), nil
}

// decodeTaskRecordsParallel 并发解码启动加载的任务 body 并写回对应下标；小批量为避免调度开销串行解码。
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
	next := make(chan int, len(bodies))
	for i := range bodies {
		next <- i
	}
	close(next)
	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for i := range next {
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

func (s *SQLStore) loadActiveTasks() ([]protocol.DispatchTask, error) {
	rows, err := s.readDB.Query(`SELECT body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	tasks := make([]protocol.DispatchTask, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		var task protocol.DispatchTask
		if err := decodeJSONBody(body, &task); err != nil {
			return nil, err
		}
		tasks = append(tasks, task)
	}
	return tasks, rows.Err()
}

// LoadTasksChecked 严格读取活跃任务并按创建时间倒序、同毫秒按 seq 倒序返回。
func (s *SQLStore) LoadTasksChecked() ([]protocol.DispatchTask, error) {
	return s.loadActiveTasks()
}

// LoadTasks 容错读取活跃任务（错误时返回空列表）。
func (s *SQLStore) LoadTasks() []protocol.DispatchTask {
	tasks, err := s.loadActiveTasks()
	if err != nil {
		return []protocol.DispatchTask{}
	}
	return tasks
}

// FindTaskByID 按任务 ID 查找任务：优先活跃任务，未命中时检索指定话题的归档任务。
func (s *SQLStore) FindTaskByID(conversationID, taskID string) (protocol.DispatchTask, bool) {
	if taskID == "" {
		return protocol.DispatchTask{}, false
	}
	var body string
	err := s.readDB.QueryRow(`SELECT body FROM tasks WHERE id=? AND archived=0`, taskID).Scan(&body)
	if err == nil {
		var task protocol.DispatchTask
		if decodeJSONBody(body, &task) == nil {
			return task, true
		}
	}
	if conversationID != "" {
		err = s.readDB.QueryRow(`SELECT body FROM tasks WHERE id=? AND archived=1 AND thread_id=?`, taskID, conversationID).Scan(&body)
		if err == nil {
			var task protocol.DispatchTask
			if decodeJSONBody(body, &task) == nil {
				return task, true
			}
		}
	}
	return protocol.DispatchTask{}, false
}

// LoadTaskHistory 合并归档与活跃任务，按创建时间正序分页返回更早历史。
func (s *SQLStore) LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage {
	rows, err := s.readDB.Query(`SELECT body FROM tasks WHERE thread_id=? ORDER BY created_ms ASC, id ASC`, conversationID)
	if err != nil {
		return protocol.TaskHistoryPage{Tasks: []protocol.DispatchTask{}, Surfaces: []protocol.BotSurface{}}
	}
	ordered := make([]protocol.DispatchTask, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			_ = rows.Close()
			return protocol.TaskHistoryPage{Tasks: []protocol.DispatchTask{}, Surfaces: []protocol.BotSurface{}}
		}
		var task protocol.DispatchTask
		if decodeJSONBody(body, &task) == nil {
			ordered = append(ordered, task)
		}
	}
	_ = rows.Close()

	end := len(ordered)
	if beforeTaskID != nil {
		for i, task := range ordered {
			if task.ID == *beforeTaskID {
				end = i
				break
			}
		}
	}
	if limit < 0 {
		limit = 0
	}
	start := max(0, end-limit)
	page := ordered[start:end]

	seenSurfaces := make(map[string]struct{})
	pageSurfaces := make([]protocol.BotSurface, 0)
	for _, task := range page {
		srows, err := s.readDB.Query(`SELECT body FROM surfaces WHERE archived=1 AND (archived_task_id=? OR (archived_task_id IS NULL AND task_id=?)) ORDER BY ord ASC`, task.ID, task.ID)
		if err != nil {
			continue
		}
		for srows.Next() {
			var body string
			if err := srows.Scan(&body); err != nil {
				break
			}
			var sf protocol.BotSurface
			if decodeJSONBody(body, &sf) != nil {
				continue
			}
			if _, exists := seenSurfaces[sf.ID]; !exists {
				seenSurfaces[sf.ID] = struct{}{}
				pageSurfaces = append(pageSurfaces, sf)
			}
		}
		_ = srows.Close()
	}
	return protocol.TaskHistoryPage{Tasks: page, Surfaces: pageSurfaces, HasMore: start > 0}
}

// searchTopicEntry 话题 JSONL 归档中用于搜索的字段子集。
type searchTopicEntry struct {
	TS       protocol.Timestamp `json:"ts"`
	Role     string             `json:"role"`
	Kind     string             `json:"kind"`
	Text     string             `json:"text"`
	TaskID   string             `json:"taskId"`
	Bot      string             `json:"bot"`
	ThreadID string             `json:"threadId"`
}

// LoadSearchableMessages 读取活跃任务、归档任务与 topics/*.jsonl 话题归档的可搜索消息。
func (s *SQLStore) LoadSearchableMessages() []SearchableMessage {
	messages := make([]SearchableMessage, 0)
	seen := make(map[string]struct{})
	appendMessage := func(msg SearchableMessage) {
		if strings.TrimSpace(msg.Text) == "" || msg.ConversationID == "" {
			return
		}
		key := searchMessageKeySQL(msg)
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		messages = append(messages, msg)
	}
	appendTask := func(task protocol.DispatchTask) {
		appendTaskMessagesSQL(task, appendMessage)
	}

	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return messages
	}
	defer func() { _ = tx.Rollback() }()

	// 活跃任务
	rows, err := tx.Query(`SELECT body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err == nil {
		for rows.Next() {
			var body string
			if rows.Scan(&body) == nil {
				var task protocol.DispatchTask
				if decodeJSONBody(body, &task) == nil {
					appendTask(task)
				}
			}
		}
		_ = rows.Close()
	}

	// 按话题顺序读取归档任务（保持与原 history.jsonl 扫描顺序一致）
	threads, err := loadThreadsFromQuery(tx)
	if err == nil {
		for _, th := range threads {
			arows, err := tx.Query(`SELECT body FROM tasks WHERE archived=1 AND thread_id=? ORDER BY seq ASC`, th.ID)
			if err != nil {
				continue
			}
			for arows.Next() {
				var body string
				if arows.Scan(&body) == nil {
					var task protocol.DispatchTask
					if decodeJSONBody(body, &task) == nil {
						if task.ThreadID == "" {
							task.ThreadID = th.ID
						}
						appendTask(task)
					}
				}
			}
			_ = arows.Close()
		}
	}

	// topics/*.jsonl
	bots, err := loadBotsFromQuery(tx)
	if err == nil {
		for _, bot := range bots {
			sqlAppendTopicMessages(bot, appendMessage)
		}
	}
	return messages
}

func loadThreadsFromQuery(q interface {
	Query(query string, args ...any) (*sql.Rows, error)
}) ([]protocol.Thread, error) {
	rows, err := q.Query(`SELECT body FROM threads ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	threads := make([]protocol.Thread, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		var th protocol.Thread
		if err := decodeJSONBody(body, &th); err != nil {
			return nil, err
		}
		th.Normalize()
		threads = append(threads, th)
	}
	return threads, rows.Err()
}

func loadBotsFromQuery(q interface {
	Query(query string, args ...any) (*sql.Rows, error)
}) ([]protocol.Bot, error) {
	rows, err := q.Query(`SELECT body FROM bots ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	bots := make([]protocol.Bot, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		var bot protocol.Bot
		if err := decodeJSONBody(body, &bot); err != nil {
			return nil, err
		}
		bots = append(bots, bot)
	}
	return bots, rows.Err()
}

func sqlAppendTopicMessages(bot protocol.Bot, appendMessage func(SearchableMessage)) {
	if strings.TrimSpace(bot.WorkspacePath) == "" {
		return
	}
	dir := filepath.Join(bot.WorkspacePath, "topics")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".jsonl") {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			continue
		}
		for _, line := range bytes.Split(data, []byte{'\n'}) {
			trimmed := bytes.TrimSpace(line)
			if len(trimmed) == 0 {
				continue
			}
			var item searchTopicEntry
			if err := json.Unmarshal(trimmed, &item); err != nil {
				continue
			}
			role := item.Role
			kind := item.Kind
			if role == "" {
				if kind == protocol.MessageKindReply || kind == protocol.MessageKindPost {
					role = protocol.MessageRoleBot
				} else {
					role = protocol.MessageRoleUser
				}
			}
			if kind == "" {
				if role == protocol.MessageRoleBot {
					kind = protocol.MessageKindReply
				} else {
					kind = protocol.MessageKindPrompt
				}
			}
			if role != protocol.MessageRoleUser && role != protocol.MessageRoleBot {
				continue
			}
			sender := ""
			if role == protocol.MessageRoleBot {
				sender = item.Bot
			}
			threadID := item.ThreadID
			if threadID == "" {
				threadID = bot.ID
			}
			appendMessage(SearchableMessage{
				ConversationID: threadID,
				TaskID:         item.TaskID,
				Role:           role,
				Kind:           kind,
				Sender:         sender,
				Text:           item.Text,
				CreatedAt:      item.TS,
			})
		}
	}
}

func appendTaskMessagesSQL(task protocol.DispatchTask, appendMessage func(SearchableMessage)) {
	if task.Status == protocol.TaskStatusContextReset || task.IsSystemMessage() {
		return
	}
	conversationID := task.ConversationID()
	if conversationID == "" {
		return
	}
	if task.Label == nil {
		if prompt := task.UserFacingPrompt(); !task.IsSubagentWake() && strings.TrimSpace(prompt) != "" {
			appendMessage(SearchableMessage{
				ConversationID: conversationID,
				TaskID:         task.ID,
				Role:           protocol.MessageRoleUser,
				Kind:           protocol.MessageKindPrompt,
				Text:           prompt,
				CreatedAt:      task.CreatedAt,
			})
		}
		for _, followUp := range task.FollowUps {
			text := followUp.Prompt
			if followUp.DisplayPrompt != nil {
				text = *followUp.DisplayPrompt
			}
			id := followUp.ID
			appendMessage(SearchableMessage{
				ConversationID: conversationID,
				TaskID:         task.ID,
				FollowUpID:     &id,
				Role:           protocol.MessageRoleUser,
				Kind:           protocol.MessageKindFollowUp,
				Text:           text,
				CreatedAt:      followUp.CreatedAt,
			})
		}
	}
	for index, post := range task.PostReplies {
		postIndex := index
		appendMessage(SearchableMessage{
			ConversationID: conversationID,
			TaskID:         task.ID,
			PostIndex:      &postIndex,
			Role:           protocol.MessageRoleBot,
			Kind:           protocol.MessageKindPost,
			Sender:         task.BotName,
			Text:           post.Text,
			CreatedAt:      post.CreatedAt,
		})
	}
	if task.Reply != nil {
		appendMessage(SearchableMessage{
			ConversationID: conversationID,
			TaskID:         task.ID,
			Role:           protocol.MessageRoleBot,
			Kind:           protocol.MessageKindReply,
			Sender:         task.BotName,
			Text:           task.Reply.Text,
			CreatedAt:      task.Reply.CreatedAt,
		})
	}
}

func searchMessageKeySQL(msg SearchableMessage) string {
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(msg.Text))
	return fmt.Sprintf("%s|%s|%s|%s|%d|%x", msg.ConversationID, msg.TaskID, msg.Role, msg.Kind, msg.CreatedAt.Time.UnixNano(), hash.Sum32())
}

// ===== 卡片（surfaces） =====

func loadActiveSurfacesTx(q interface {
	Query(query string, args ...any) (*sql.Rows, error)
}) ([]protocol.BotSurface, error) {
	rows, err := q.Query(`SELECT body FROM surfaces WHERE archived=0 ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	surfaces := make([]protocol.BotSurface, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		var sf protocol.BotSurface
		if err := decodeJSONBody(body, &sf); err != nil {
			return nil, err
		}
		surfaces = append(surfaces, sf)
	}
	return surfaces, rows.Err()
}

// LoadSurfaces 读取全部活跃卡片（archived=0）。
func (s *SQLStore) LoadSurfaces() []protocol.BotSurface {
	rows, err := s.readDB.Query(`SELECT body FROM surfaces WHERE archived=0 ORDER BY ord ASC`)
	if err != nil {
		return []protocol.BotSurface{}
	}
	defer rows.Close()
	surfaces := make([]protocol.BotSurface, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return []protocol.BotSurface{}
		}
		var sf protocol.BotSurface
		if decodeJSONBody(body, &sf) == nil {
			surfaces = append(surfaces, sf)
		}
	}
	return surfaces
}

// replaceActiveSurfacesTx 仅替换 archived=0 的活跃卡片集合，绝对不触碰已归档卡片。
func replaceActiveSurfacesTx(tx *sql.Tx, surfaces []protocol.BotSurface) error {
	keep := make(map[string]struct{}, len(surfaces))
	for _, sf := range surfaces {
		keep[sf.ID] = struct{}{}
	}
	rows, err := tx.Query(`SELECT id FROM surfaces WHERE archived=0`)
	if err != nil {
		return err
	}
	var toDelete []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		if _, ok := keep[id]; !ok {
			toDelete = append(toDelete, id)
		}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return err
	}
	rows.Close()
	for _, id := range toDelete {
		if _, err := tx.Exec(`DELETE FROM surfaces WHERE id=? AND archived=0`, id); err != nil {
			return err
		}
	}
	for i, sf := range surfaces {
		row, err := surfaceRowOf(sf, i, false, "")
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO surfaces(id, bot_id, thread_id, task_id, archived_task_id, status, mode, updated_ms, archived, ord, body)
			VALUES(?,?,?,?,?,?,?,?,?,?,?)
			ON CONFLICT(id) DO UPDATE SET bot_id=excluded.bot_id, thread_id=excluded.thread_id, task_id=excluded.task_id,
				archived_task_id=NULL, status=excluded.status, mode=excluded.mode, updated_ms=excluded.updated_ms,
				archived=0, ord=excluded.ord, body=excluded.body`,
			row.id, row.botID, row.threadID, row.taskID, row.archivedTaskID, row.status, row.mode, row.updatedMS, row.archived, row.ord, row.body); err != nil {
			return err
		}
	}
	return nil
}

// SaveSurfaces 裁剪并整体替换活跃卡片集合（不触碰已归档卡片）。
func (s *SQLStore) SaveSurfaces(surfaces []protocol.BotSurface) error {
	pruned := prunedSurfacesForSQL(surfaces)
	return s.withWriteTx(func(tx *sql.Tx) error {
		return replaceActiveSurfacesTx(tx, pruned)
	})
}

// UpsertSurface 新增或更新单张活跃卡片；新增写入校验 Bot/Thread 归属。
func (s *SQLStore) UpsertSurface(surface protocol.BotSurface) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		var exists int
		if err := tx.QueryRow(`SELECT 1 FROM bots WHERE id=?`, surface.BotID).Scan(&exists); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return fmt.Errorf("%w: Bot %s 不存在", ErrNotFound, surface.BotID)
			}
			return err
		}
		if surface.ThreadID != "" {
			if err := tx.QueryRow(`SELECT 1 FROM threads WHERE id=?`, surface.ThreadID).Scan(&exists); err != nil {
				if errors.Is(err, sql.ErrNoRows) {
					return fmt.Errorf("%w: 话题 %s 不存在", ErrNotFound, surface.ThreadID)
				}
				return err
			}
		}
		surfaces, err := loadActiveSurfacesTx(tx)
		if err != nil {
			return err
		}
		found := false
		for i := range surfaces {
			if surfaces[i].ID == surface.ID {
				surfaces[i] = surface
				found = true
				break
			}
		}
		if !found {
			surfaces = append(surfaces, surface)
		}
		return replaceActiveSurfacesTx(tx, prunedSurfacesForSQL(surfaces))
	})
}

// DismissActiveBlockingSurfaces 批量将满足条件的活跃 blocking 卡片标记为已取消。
func (s *SQLStore) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error) {
	changed := false
	err := s.withWriteTx(func(tx *sql.Tx) error {
		surfaces, err := loadActiveSurfacesTx(tx)
		if err != nil {
			return err
		}
		now := s.nowTimestamp()
		for i := range surfaces {
			if surfaces[i].Mode == protocol.SurfaceModeBlocking &&
				surfaces[i].Status == protocol.SurfaceStatusActive &&
				predicate(surfaces[i]) {
				surfaces[i].Status = protocol.SurfaceStatusDismissed
				surfaces[i].UpdatedAt = now
				changed = true
			}
		}
		if !changed {
			return nil
		}
		return replaceActiveSurfacesTx(tx, prunedSurfacesForSQL(surfaces))
	})
	if err != nil {
		return false, err
	}
	return changed, nil
}

// ===== 定时任务（schedules） =====

// LoadSchedules 按创建时间升序（同时间按 ord）读取定时任务。
func (s *SQLStore) LoadSchedules() []protocol.BotSchedule {
	rows, err := s.readDB.Query(`SELECT body FROM schedules ORDER BY created_ms ASC, ord ASC`)
	if err != nil {
		return []protocol.BotSchedule{}
	}
	defer rows.Close()
	items := make([]protocol.BotSchedule, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return []protocol.BotSchedule{}
		}
		var sc protocol.BotSchedule
		if decodeJSONBody(body, &sc) == nil {
			items = append(items, sc)
		}
	}
	return items
}

func loadDeletedScheduleIDSetTx(tx *sql.Tx) (map[string]struct{}, error) {
	raw, ok, err := metaGetTx(tx, metaKeyDeletedScheduleIDs)
	if err != nil {
		return nil, err
	}
	set := make(map[string]struct{})
	if !ok || strings.TrimSpace(raw) == "" {
		return set, nil
	}
	var ids []string
	if err := json.Unmarshal([]byte(raw), &ids); err != nil {
		return nil, fmt.Errorf("解析已删定时任务墓碑失败: %w", err)
	}
	for _, id := range ids {
		set[id] = struct{}{}
	}
	return set, nil
}

func saveDeletedScheduleIDSetTx(tx *sql.Tx, set map[string]struct{}) error {
	ids := make([]string, 0, len(set))
	for id := range set {
		ids = append(ids, id)
	}
	// 固定按字典序落盘，避免墓碑集合顺序漂移
	sortStrings(ids)
	raw, err := json.Marshal(ids)
	if err != nil {
		return err
	}
	return metaSetTx(tx, metaKeyDeletedScheduleIDs, string(raw))
}

func sortStrings(items []string) {
	for i := 1; i < len(items); i++ {
		for j := i; j > 0 && items[j] < items[j-1]; j-- {
			items[j], items[j-1] = items[j-1], items[j]
		}
	}
}

// UpsertSchedule 新增或更新定时任务；对已删 Bot/Thread/已删 Schedule 的迟到回写返回 ErrNotFound。
func (s *SQLStore) UpsertSchedule(schedule protocol.BotSchedule) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		var existingOrd int
		err := tx.QueryRow(`SELECT ord FROM schedules WHERE id=?`, schedule.ID).Scan(&existingOrd)
		exists := true
		if errors.Is(err, sql.ErrNoRows) {
			exists = false
		} else if err != nil {
			return err
		}
		if !exists {
			tombstones, err := loadDeletedScheduleIDSetTx(tx)
			if err != nil {
				return err
			}
			if _, deleted := tombstones[schedule.ID]; deleted {
				return fmt.Errorf("%w: 定时任务 %s 已删除", ErrNotFound, schedule.ID)
			}
		}
		var one int
		if err := tx.QueryRow(`SELECT 1 FROM bots WHERE id=?`, schedule.BotID).Scan(&one); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return fmt.Errorf("%w: Bot %s 不存在", ErrNotFound, schedule.BotID)
			}
			return err
		}
		if schedule.ThreadID != "" {
			if err := tx.QueryRow(`SELECT 1 FROM threads WHERE id=?`, schedule.ThreadID).Scan(&one); err != nil {
				if errors.Is(err, sql.ErrNoRows) {
					return fmt.Errorf("%w: 话题 %s 不存在", ErrNotFound, schedule.ThreadID)
				}
				return err
			}
		}
		ord := existingOrd
		if !exists {
			var maxOrd sql.NullInt64
			if err := tx.QueryRow(`SELECT MAX(ord) FROM schedules`).Scan(&maxOrd); err != nil {
				return err
			}
			ord = 0
			if maxOrd.Valid {
				ord = int(maxOrd.Int64) + 1
			}
		}
		row, err := scheduleRowOf(schedule, ord)
		if err != nil {
			return err
		}
		if exists {
			_, err = tx.Exec(`UPDATE schedules SET bot_id=?, thread_id=?, created_ms=?, ord=?, body=? WHERE id=?`,
				row.botID, row.threadID, row.createdMS, row.ord, row.body, row.id)
		} else {
			_, err = tx.Exec(`INSERT INTO schedules(id, bot_id, thread_id, created_ms, ord, body) VALUES(?,?,?,?,?,?)`,
				row.id, row.botID, row.threadID, row.createdMS, row.ord, row.body)
		}
		return err
	})
}

// DeleteSchedule 删除指定定时任务并记录墓碑，防止迟到回写复活幽灵行。
func (s *SQLStore) DeleteSchedule(id string) (bool, error) {
	deleted := false
	err := s.withWriteTx(func(tx *sql.Tx) error {
		res, err := tx.Exec(`DELETE FROM schedules WHERE id=?`, id)
		if err != nil {
			return err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if affected == 0 {
			return nil
		}
		deleted = true
		tombstones, err := loadDeletedScheduleIDSetTx(tx)
		if err != nil {
			return err
		}
		tombstones[id] = struct{}{}
		return saveDeletedScheduleIDSetTx(tx, tombstones)
	})
	if err != nil {
		return false, err
	}
	return deleted, nil
}

// ===== 已读游标（read_cursors） =====

// LoadReadCursors 读取已读游标；meta.read_cursors_initialized 驱动 exists 返回值。
func (s *SQLStore) LoadReadCursors() (map[string]time.Time, bool) {
	initialized, err := readMetaInt64(s.readDB, metaKeyReadCursorsInitialized)
	if err != nil || initialized != 1 {
		return nil, false
	}
	rows, err := s.readDB.Query(`SELECT thread_id, read_at_us FROM read_cursors`)
	if err != nil {
		return nil, false
	}
	defer rows.Close()
	out := make(map[string]time.Time)
	for rows.Next() {
		var threadID string
		var us int64
		if err := rows.Scan(&threadID, &us); err != nil {
			return nil, false
		}
		out[threadID] = time.UnixMicro(us).UTC()
	}
	if err := rows.Err(); err != nil {
		return nil, false
	}
	return out, true
}

// SaveReadCursors 整体替换已读游标并标记已初始化（按微秒精度存储）。
func (s *SQLStore) SaveReadCursors(cursors map[string]time.Time) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec(`DELETE FROM read_cursors`); err != nil {
			return err
		}
		for threadID, t := range cursors {
			normalized := protocol.UnixSecondsToTime(protocol.TimeToUnixSeconds(t))
			if _, err := tx.Exec(`INSERT INTO read_cursors(thread_id, read_at_us) VALUES(?, ?)`, threadID, normalized.UnixMicro()); err != nil {
				return err
			}
		}
		return metaSetTx(tx, metaKeyReadCursorsInitialized, "1")
	})
}

// LoadArchivedTasksForThread 读取指定话题已归档任务（archived=1）及其关联归档卡片，供 Bot 归档包兼容导出。
func (s *SQLStore) LoadArchivedTasksForThread(threadID string) ([]protocol.DispatchTask, []protocol.BotSurface, error) {
	if err := s.checkTxReentry(); err != nil {
		return nil, nil, err
	}
	if strings.TrimSpace(threadID) == "" {
		return nil, nil, nil
	}
	tx, err := s.readDB.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = tx.Rollback() }()
	rows, err := tx.Query(`SELECT body FROM tasks WHERE archived=1 AND thread_id=? ORDER BY created_ms ASC, seq ASC`, threadID)
	if err != nil {
		return nil, nil, err
	}
	tasks := make([]protocol.DispatchTask, 0)
	taskIDs := make(map[string]struct{})
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			rows.Close()
			return nil, nil, err
		}
		var task protocol.DispatchTask
		if err := decodeJSONBody(body, &task); err != nil {
			rows.Close()
			return nil, nil, err
		}
		tasks = append(tasks, task)
		taskIDs[task.ID] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, nil, err
	}
	rows.Close()
	surfaces := make([]protocol.BotSurface, 0)
	if len(taskIDs) == 0 {
		return tasks, surfaces, nil
	}
	srows, err := tx.Query(`SELECT body, archived_task_id FROM surfaces WHERE archived=1 ORDER BY ord ASC`)
	if err != nil {
		return nil, nil, err
	}
	for srows.Next() {
		var body string
		var archivedTaskID sql.NullString
		if err := srows.Scan(&body, &archivedTaskID); err != nil {
			srows.Close()
			return nil, nil, err
		}
		var sf protocol.BotSurface
		if err := decodeJSONBody(body, &sf); err != nil {
			srows.Close()
			return nil, nil, err
		}
		linked := false
		if sf.TaskID != nil {
			_, linked = taskIDs[*sf.TaskID]
		}
		if !linked && archivedTaskID.Valid {
			_, linked = taskIDs[archivedTaskID.String]
		}
		if linked {
			surfaces = append(surfaces, sf)
		}
	}
	if err := srows.Err(); err != nil {
		srows.Close()
		return nil, nil, err
	}
	srows.Close()
	return tasks, surfaces, nil
}

// PurgeBotStateForOverwrite 覆盖导入专用单事务清理：仅清除该 Bot 原有任务、卡片、定时任务与已读游标，保留 Bot 与话题行。
func (s *SQLStore) PurgeBotStateForOverwrite(botID string) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		threadIDs, err := queryIDsTx(tx, `SELECT id FROM threads WHERE bot_id=? ORDER BY ord ASC`, botID)
		if err != nil {
			return err
		}
		taskIDs, err := queryIDsTx(tx, `SELECT id FROM tasks WHERE bot_id=? ORDER BY seq ASC`, botID)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM surfaces WHERE bot_id=?`, botID); err != nil {
			return err
		}
		if err := deleteByIDSet(tx, "surfaces", "archived_task_id", taskIDs); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM tasks WHERE bot_id=?`, botID); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM schedules WHERE bot_id=?`, botID); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM read_cursors WHERE thread_id=?`, botID); err != nil {
			return err
		}
		if len(threadIDs) > 0 {
			placeholders, args := inClauseArgs(threadIDs)
			if _, err := tx.Exec(`DELETE FROM read_cursors WHERE thread_id IN (`+placeholders+`)`, args...); err != nil {
				return err
			}
		}
		return nil
	})
}

// ListBoardKeys 返回全部已有看板 key（供引擎删除 Bot 时清理关联 PendingWake 引用）。
func (s *SQLStore) ListBoardKeys() ([]string, error) {
	if err := s.checkTxReentry(); err != nil {
		return nil, err
	}
	rows, err := s.readDB.Query(`SELECT board_key FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	keys := make([]string, 0)
	for rows.Next() {
		var key string
		if err := rows.Scan(&key); err != nil {
			return nil, err
		}
		keys = append(keys, key)
	}
	return keys, rows.Err()
}
