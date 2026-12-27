package store

import (
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Delivery 发件箱持久行（与 deliveries 表一一对应）。
type Delivery struct {
	Seq        int64
	ID         string
	ThreadID   string
	Kind       string
	Priority   int
	TaskID     string
	RefID      string
	DedupKey   string
	Generation int
	State      string
	Attempt    int
	TurnBefore *int
	SendToken  string
	Payload    string
	Result     string
	CreatedMs  int64
	UpdatedMs  int64
}

// BoardDelivery 看板事件消费台账行。
type BoardDelivery struct {
	BoardKey       string
	EventSeq       int
	TargetThreadID string
	WakeTaskID     *string
	State          string
	CreatedMs      int64
	UpdatedMs      int64
}

const (
	// deliveryColumns 发件箱表查询列清单。
	deliveryColumns = `seq,id,thread_id,kind,priority,task_id,ref_id,dedup_key,generation,state,attempt,turn_before,send_token,payload,result,created_ms,updated_ms`
	// schedulePauseVersionMetaPrefix 定时任务用户暂停版本持久化 meta 键前缀。
	schedulePauseVersionMetaPrefix = "schedule_pause_version:"
)

type rowScanner interface {
	Scan(dest ...any) error
}

func scanDelivery(sc rowScanner) (Delivery, error) {
	var d Delivery
	var taskID, refID, sendToken, result sql.NullString
	var turnBefore sql.NullInt64
	err := sc.Scan(&d.Seq, &d.ID, &d.ThreadID, &d.Kind, &d.Priority, &taskID, &refID, &d.DedupKey,
		&d.Generation, &d.State, &d.Attempt, &turnBefore, &sendToken, &d.Payload, &result, &d.CreatedMs, &d.UpdatedMs)
	if err != nil {
		return Delivery{}, err
	}
	d.TaskID, d.RefID, d.SendToken, d.Result = taskID.String, refID.String, sendToken.String, result.String
	if turnBefore.Valid {
		v := int(turnBefore.Int64)
		d.TurnBefore = &v
	}
	return d, nil
}

func insertDeliveryTx(tx *sql.Tx, d Delivery) (Delivery, error) {
	if strings.TrimSpace(d.ID) == "" || strings.TrimSpace(d.ThreadID) == "" || strings.TrimSpace(d.Kind) == "" || strings.TrimSpace(d.DedupKey) == "" {
		return Delivery{}, fmt.Errorf("%w: 发件箱必填字段缺失", ErrPreconditionFailed)
	}
	if d.State == "" {
		d.State = "pending"
	}
	now := time.Now().UTC().UnixMilli()
	if d.CreatedMs == 0 {
		d.CreatedMs = now
	}
	if d.UpdatedMs == 0 {
		d.UpdatedMs = d.CreatedMs
	}
	var turnBefore any
	if d.TurnBefore != nil {
		turnBefore = *d.TurnBefore
	}
	res, err := tx.Exec(`INSERT INTO deliveries(id,thread_id,kind,priority,task_id,ref_id,dedup_key,generation,state,attempt,turn_before,send_token,payload,result,created_ms,updated_ms)
		VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		d.ID, d.ThreadID, d.Kind, d.Priority, nullableText(d.TaskID), nullableText(d.RefID), d.DedupKey, d.Generation,
		d.State, d.Attempt, turnBefore, nullableText(d.SendToken), d.Payload, nullableText(d.Result), d.CreatedMs, d.UpdatedMs)
	if err != nil {
		return Delivery{}, err
	}
	seq, err := res.LastInsertId()
	if err != nil {
		return Delivery{}, err
	}
	d.Seq = seq
	return d, nil
}

func getDeliveryQ(q interface {
	QueryRow(query string, args ...any) *sql.Row
}, id string) (Delivery, bool, error) {
	d, err := scanDelivery(q.QueryRow(`SELECT `+deliveryColumns+` FROM deliveries WHERE id=?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return Delivery{}, false, nil
	}
	if err != nil {
		return Delivery{}, false, err
	}
	return d, true, nil
}

func listOpenDeliveriesQ(q queryer, threadID string) ([]Delivery, error) {
	query := `SELECT ` + deliveryColumns + ` FROM deliveries WHERE state IN ('pending','sending')`
	args := []any{}
	if threadID != "" {
		query += ` AND thread_id=?`
		args = append(args, threadID)
	}
	query += ` ORDER BY priority DESC, seq ASC`
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Delivery, 0)
	for rows.Next() {
		d, err := scanDelivery(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

func markDeliverySendingTx(tx *sql.Tx, id string, generation int, turnBefore *int, nowMs int64) (Delivery, bool, error) {
	var tb any
	if turnBefore != nil {
		tb = *turnBefore
	}
	res, err := tx.Exec(`UPDATE deliveries SET state='sending', attempt=attempt+1, generation=?, turn_before=?, updated_ms=?
		WHERE id=? AND state='pending'`, generation, tb, nowMs, id)
	if err != nil {
		return Delivery{}, false, err
	}
	affected, err := res.RowsAffected()
	if err != nil || affected == 0 {
		return Delivery{}, false, err
	}
	d, ok, err := getDeliveryQ(tx, id)
	if err != nil {
		return Delivery{}, false, err
	}
	return d, ok, nil
}

func ackDeliveryTx(tx *sql.Tx, id string, attempt int, state, result string, nowMs int64) (bool, error) {
	res, err := tx.Exec(`UPDATE deliveries SET state=?, result=?, updated_ms=? WHERE id=? AND attempt=? AND state='sending'`,
		state, nullableText(result), nowMs, id, attempt)
	if err != nil {
		return false, err
	}
	affected, err := res.RowsAffected()
	return affected > 0, err
}

func setDeliveryStateTx(tx *sql.Tx, id string, fromStates []string, toState, result string, nowMs int64) (bool, error) {
	if len(fromStates) == 0 {
		return false, fmt.Errorf("%w: SetDeliveryState 缺少来源状态", ErrPreconditionFailed)
	}
	placeholders := make([]string, len(fromStates))
	args := make([]any, 0, len(fromStates)+4)
	args = append(args, toState, nullableText(result), nowMs, id)
	for i, st := range fromStates {
		placeholders[i] = "?"
		args = append(args, st)
	}
	res, err := tx.Exec(`UPDATE deliveries SET state=?, result=?, updated_ms=? WHERE id=? AND state IN (`+strings.Join(placeholders, ",")+`)`, args...)
	if err != nil {
		return false, err
	}
	affected, err := res.RowsAffected()
	return affected > 0, err
}

func (t *taskTxImpl) InsertDelivery(d Delivery) (Delivery, error) {
	if err := t.s.runTxOpHook("insert_delivery"); err != nil {
		return Delivery{}, err
	}
	inserted, err := insertDeliveryTx(t.tx, d)
	if err != nil {
		return Delivery{}, err
	}
	t.changed = true
	return inserted, nil
}

func (t *taskTxImpl) GetDelivery(id string) (Delivery, bool, error) {
	return getDeliveryQ(t.tx, id)
}

func (t *taskTxImpl) ListOpenDeliveries(threadID string) ([]Delivery, error) {
	return listOpenDeliveriesQ(t.tx, threadID)
}

func (t *taskTxImpl) MarkDeliverySending(id string, generation int, turnBefore *int, nowMs int64) (Delivery, bool, error) {
	if err := t.s.runTxOpHook("mark_delivery_sending"); err != nil {
		return Delivery{}, false, err
	}
	d, ok, err := markDeliverySendingTx(t.tx, id, generation, turnBefore, nowMs)
	if err != nil || !ok {
		return d, ok, err
	}
	t.changed = true
	return d, true, nil
}

func (t *taskTxImpl) AckDelivery(id string, attempt int, state, result string, nowMs int64) (bool, error) {
	if err := t.s.runTxOpHook("ack_delivery"); err != nil {
		return false, err
	}
	ok, err := ackDeliveryTx(t.tx, id, attempt, state, result, nowMs)
	if err != nil || !ok {
		return ok, err
	}
	t.changed = true
	return true, nil
}

func (t *taskTxImpl) SetDeliveryState(id string, fromStates []string, toState, result string, nowMs int64) (bool, error) {
	if err := t.s.runTxOpHook("set_delivery_state"); err != nil {
		return false, err
	}
	ok, err := setDeliveryStateTx(t.tx, id, fromStates, toState, result, nowMs)
	if err != nil || !ok {
		return ok, err
	}
	t.changed = true
	return true, nil
}

func (t *taskTxImpl) SchedulePauseVersion(scheduleID string) (int64, error) {
	return metaInt64(t.tx, schedulePauseVersionMetaPrefix+scheduleID)
}

func (t *taskTxImpl) BumpSchedulePauseVersion(scheduleID string, nowMs int64) (int64, error) {
	cur, err := t.SchedulePauseVersion(scheduleID)
	if err != nil {
		return 0, err
	}
	next := cur + 1
	if err := metaSetTx(t.tx, schedulePauseVersionMetaPrefix+scheduleID, strconv.FormatInt(next, 10)); err != nil {
		return 0, err
	}
	t.changed = true
	return next, nil
}

func listDeliveriesForTaskQ(q queryer, taskID string) ([]Delivery, error) {
	rows, err := q.Query(`SELECT `+deliveryColumns+` FROM deliveries WHERE task_id=? ORDER BY seq ASC`, taskID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Delivery, 0)
	for rows.Next() {
		d, err := scanDelivery(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

func (t *taskTxImpl) ListDeliveriesForTask(taskID string) ([]Delivery, error) {
	return listDeliveriesForTaskQ(t.tx, taskID)
}

func (t *taskTxImpl) UpdateDeliveryPayload(id, payload string, nowMs int64) error {
	_, err := t.tx.Exec(`UPDATE deliveries SET payload=?, updated_ms=? WHERE id=?`, payload, nowMs, id)
	if err != nil {
		return err
	}
	t.changed = true
	return nil
}

func (t *taskTxImpl) GetSchedule(id string) (protocol.BotSchedule, bool, error) {
	var body string
	err := t.tx.QueryRow(`SELECT body FROM schedules WHERE id=?`, id).Scan(&body)
	if errors.Is(err, sql.ErrNoRows) {
		return protocol.BotSchedule{}, false, nil
	}
	if err != nil {
		return protocol.BotSchedule{}, false, err
	}
	var sc protocol.BotSchedule
	if err := decodeJSONBody(body, &sc); err != nil {
		return protocol.BotSchedule{}, false, err
	}
	return sc, true, nil
}

// EnqueueDelivery 直接写入一条发件箱记录（非事务入口，供启动对账与单测使用）。
func (s *SQLStore) EnqueueDelivery(d Delivery) (Delivery, error) {
	s.checkReadGuard()
	var out Delivery
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		out, err = insertDeliveryTx(tx, d)
		return err
	})
	return out, err
}

// GetDelivery 按 ID 读取发件箱记录。
func (s *SQLStore) GetDelivery(id string) (Delivery, bool, error) {
	s.checkReadGuard()
	return getDeliveryQ(s.readDB, id)
}

// ListOpenDeliveries 读取全部或指定话题的未决发件箱记录（按优先级与序号排序）。
func (s *SQLStore) ListOpenDeliveries(threadID string) ([]Delivery, error) {
	s.checkReadGuard()
	return listOpenDeliveriesQ(s.readDB, threadID)
}

// ListDeliveriesForTask 读取某任务全部发件箱记录（按 seq 升序）。
func (s *SQLStore) ListDeliveriesForTask(taskID string) ([]Delivery, error) {
	s.checkReadGuard()
	return listDeliveriesForTaskQ(s.readDB, taskID)
}

// ClaimDelivery 以 CAS 将 pending 行推进为 sending 并递增 attempt。
func (s *SQLStore) ClaimDelivery(id string, generation int, turnBefore *int) (bool, error) {
	s.checkReadGuard()
	ok := false
	now := TimestampMillis(s.nowTimestamp())
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		_, ok, err = markDeliverySendingTx(tx, id, generation, turnBefore, now)
		return err
	})
	return ok, err
}

// AckDelivery 以 (id, attempt) CAS 写入终态。
func (s *SQLStore) AckDelivery(id string, attempt int, state, result string) (bool, error) {
	s.checkReadGuard()
	ok := false
	now := TimestampMillis(s.nowTimestamp())
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		ok, err = ackDeliveryTx(tx, id, attempt, state, result, now)
		return err
	})
	return ok, err
}

// SetDeliveryState 按来源状态集合 CAS 更新状态。
func (s *SQLStore) SetDeliveryState(id string, fromStates []string, toState, result string) (bool, error) {
	s.checkReadGuard()
	ok := false
	now := TimestampMillis(s.nowTimestamp())
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		ok, err = setDeliveryStateTx(tx, id, fromStates, toState, result, now)
		return err
	})
	return ok, err
}

// ListDeliveriesForThread 返回指定话题全部投递行（按 seq 升序）。
func (s *SQLStore) ListDeliveriesForThread(threadID string) ([]Delivery, error) {
	s.checkReadGuard()
	rows, err := s.readDB.Query(`SELECT `+deliveryColumns+` FROM deliveries WHERE thread_id=? ORDER BY seq ASC`, threadID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Delivery, 0)
	for rows.Next() {
		d, err := scanDelivery(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// CleanupTerminalDeliveries 清理超过保留期的终态发件箱与看板消费台账行。
func (s *SQLStore) CleanupTerminalDeliveries(nowMs, retentionMs int64) (int64, error) {
	cutoff := nowMs - retentionMs
	var total int64
	err := s.withWriteTx(func(tx *sql.Tx) error {
		res, err := tx.Exec(`DELETE FROM deliveries WHERE state NOT IN ('pending','sending') AND updated_ms < ?`, cutoff)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		total += n
		res, err = tx.Exec(`DELETE FROM board_deliveries WHERE state IN ('delivered','dropped') AND updated_ms < ?`, cutoff)
		if err != nil {
			return err
		}
		n, _ = res.RowsAffected()
		total += n
		return nil
	})
	return total, err
}

// LoadSchedulePauseVersion 读取定时任务的用户暂停版本号。
func (s *SQLStore) LoadSchedulePauseVersion(scheduleID string) int64 {
	s.checkReadGuard()
	v, err := metaInt64(s.readDB, schedulePauseVersionMetaPrefix+scheduleID)
	if err != nil {
		return 0
	}
	return v
}

// BumpSchedulePauseVersion 递增并持久化定时任务的用户暂停版本号。
func (s *SQLStore) BumpSchedulePauseVersion(scheduleID string) (int64, error) {
	s.checkReadGuard()
	var next int64
	err := s.withWriteTx(func(tx *sql.Tx) error {
		cur, err := metaInt64(tx, schedulePauseVersionMetaPrefix+scheduleID)
		if err != nil {
			return err
		}
		next = cur + 1
		return metaSetTx(tx, schedulePauseVersionMetaPrefix+scheduleID, strconv.FormatInt(next, 10))
	})
	return next, err
}

const boardDeliveryColumns = `board_key,event_seq,target_thread_id,wake_task_id,state,created_ms,updated_ms`

func scanBoardDeliveries(rows *sql.Rows) ([]BoardDelivery, error) {
	defer rows.Close()
	out := make([]BoardDelivery, 0)
	for rows.Next() {
		var b BoardDelivery
		var wake sql.NullString
		if err := rows.Scan(&b.BoardKey, &b.EventSeq, &b.TargetThreadID, &wake, &b.State, &b.CreatedMs, &b.UpdatedMs); err != nil {
			return nil, err
		}
		if wake.Valid {
			v := wake.String
			b.WakeTaskID = &v
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

func placeholdersN(n int) string {
	if n <= 0 {
		return "''"
	}
	parts := make([]string, n)
	for i := range parts {
		parts[i] = "?"
	}
	return strings.Join(parts, ",")
}

func listBoardDeliveriesQ(q queryer, boardKey, threadID string, states []string) ([]BoardDelivery, error) {
	query := `SELECT ` + boardDeliveryColumns + ` FROM board_deliveries WHERE 1=1`
	args := make([]any, 0, len(states)+4)
	if boardKey != "" {
		query += ` AND board_key=?`
		args = append(args, boardKey)
	}
	if threadID != "" {
		query += ` AND target_thread_id=?`
		args = append(args, threadID)
	}
	if len(states) > 0 {
		query += ` AND state IN (` + placeholdersN(len(states)) + `)`
		for _, st := range states {
			args = append(args, st)
		}
	}
	query += ` ORDER BY board_key ASC, event_seq ASC`
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	return scanBoardDeliveries(rows)
}

func insertBoardDeliveryTx(tx *sql.Tx, d BoardDelivery) (bool, error) {
	if d.State == "" {
		d.State = "pending"
	}
	now := time.Now().UTC().UnixMilli()
	if d.CreatedMs == 0 {
		d.CreatedMs = now
	}
	if d.UpdatedMs == 0 {
		d.UpdatedMs = d.CreatedMs
	}
	res, err := tx.Exec(`INSERT OR IGNORE INTO board_deliveries(board_key,event_seq,target_thread_id,wake_task_id,state,created_ms,updated_ms)
		VALUES(?,?,?,?,?,?,?)`, d.BoardKey, d.EventSeq, d.TargetThreadID, nullableTextPtr(d.WakeTaskID), d.State, d.CreatedMs, d.UpdatedMs)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

func setBoardDeliveryStateTx(tx *sql.Tx, boardKey string, eventSeq int, targetThreadID string, fromStates []string, toState string, wakeTaskID *string, nowMs int64) (bool, error) {
	if len(fromStates) == 0 {
		return false, fmt.Errorf("%w: SetBoardDeliveryState 缺少来源状态", ErrPreconditionFailed)
	}
	query := `UPDATE board_deliveries SET state=?, updated_ms=?`
	args := []any{toState, nowMs}
	if wakeTaskID != nil {
		query += `, wake_task_id=?`
		args = append(args, nullableTextPtr(wakeTaskID))
	}
	query += ` WHERE board_key=? AND event_seq=? AND target_thread_id=? AND state IN (` + placeholdersN(len(fromStates)) + `)`
	args = append(args, boardKey, eventSeq, targetThreadID)
	for _, st := range fromStates {
		args = append(args, st)
	}
	res, err := tx.Exec(query, args...)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

func (t *taskTxImpl) InsertBoardDelivery(d BoardDelivery) (bool, error) {
	if err := t.s.runTxOpHook("insert_board_delivery"); err != nil {
		return false, err
	}
	inserted, err := insertBoardDeliveryTx(t.tx, d)
	if err != nil {
		return false, err
	}
	if inserted {
		t.changed = true
	}
	return inserted, nil
}

func (t *taskTxImpl) ListBoardDeliveries(boardKey, threadID string, states []string) ([]BoardDelivery, error) {
	return listBoardDeliveriesQ(t.tx, boardKey, threadID, states)
}

func (t *taskTxImpl) ListAllBoardDeliveries(states []string) ([]BoardDelivery, error) {
	return listBoardDeliveriesQ(t.tx, "", "", states)
}

func (t *taskTxImpl) SetBoardDeliveryState(boardKey string, eventSeq int, targetThreadID string, fromStates []string, toState string, wakeTaskID *string, nowMs int64) (bool, error) {
	if err := t.s.runTxOpHook("set_board_delivery_state"); err != nil {
		return false, err
	}
	ok, err := setBoardDeliveryStateTx(t.tx, boardKey, eventSeq, targetThreadID, fromStates, toState, wakeTaskID, nowMs)
	if err != nil {
		return false, err
	}
	if ok {
		t.changed = true
	}
	return ok, nil
}

// InsertBoardDelivery 写入一条看板事件消费台账行（同 event_id 幂等去重）。
func (s *SQLStore) InsertBoardDelivery(d BoardDelivery) error {
	s.checkReadGuard()
	return s.withWriteTx(func(tx *sql.Tx) error {
		_, err := insertBoardDeliveryTx(tx, d)
		return err
	})
}

// ListPendingBoardDeliveries 按 (话题, 看板, seq) 读取未完成消费的看板事件台账。
func (s *SQLStore) ListPendingBoardDeliveries(threadID string) ([]BoardDelivery, error) {
	s.checkReadGuard()
	return listBoardDeliveriesQ(s.readDB, "", threadID, []string{"pending", "enqueued"})
}

// ListBoardDeliveriesByWakeTask 读取绑定到指定唤醒任务的看板事件台账行。
func (s *SQLStore) ListBoardDeliveriesByWakeTask(wakeTaskID string) ([]BoardDelivery, error) {
	s.checkReadGuard()
	rows, err := s.readDB.Query(`SELECT `+boardDeliveryColumns+` FROM board_deliveries WHERE wake_task_id=? ORDER BY board_key ASC, event_seq ASC`, wakeTaskID)
	if err != nil {
		return nil, err
	}
	return scanBoardDeliveries(rows)
}
