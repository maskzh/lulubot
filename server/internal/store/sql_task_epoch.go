package store

import (
	"database/sql"
	"errors"
)

func taskRetryEpochQ(q interface {
	QueryRow(query string, args ...any) *sql.Row
}, taskID string) (int, error) {
	var epoch int
	err := q.QueryRow(`SELECT retry_epoch FROM tasks WHERE id=?`, taskID).Scan(&epoch)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return epoch, err
}

func taskAttemptGenerationQ(q interface {
	QueryRow(query string, args ...any) *sql.Row
}, taskID string) (int, error) {
	var gen int
	err := q.QueryRow(`SELECT attempt_generation FROM tasks WHERE id=?`, taskID).Scan(&gen)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return gen, err
}

func (t *taskTxImpl) TaskRetryEpoch(taskID string) (r1 int, retErr error) {
	defer func() { t.latch(retErr) }()
	return taskRetryEpochQ(t.tx, taskID)
}

func (t *taskTxImpl) SetTaskRetryEpoch(taskID string, epoch int) (retErr error) {
	defer func() { t.latch(retErr) }()
	res, err := t.tx.Exec(`UPDATE tasks SET retry_epoch=? WHERE id=?`, epoch, taskID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n > 0 {
		t.changed = true
	}
	return nil
}

func (t *taskTxImpl) TaskAttemptGeneration(taskID string) (r1 int, retErr error) {
	defer func() { t.latch(retErr) }()
	return taskAttemptGenerationQ(t.tx, taskID)
}

func (t *taskTxImpl) SetTaskAttemptGeneration(taskID string, generation int) (retErr error) {
	defer func() { t.latch(retErr) }()
	res, err := t.tx.Exec(`UPDATE tasks SET attempt_generation=? WHERE id=?`, generation, taskID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n > 0 {
		t.changed = true
	}
	return nil
}

// TaskRetryEpoch 读取任务当前重试轮次（只读池，禁止在写事务回调内调用）。
func (s *SQLStore) TaskRetryEpoch(taskID string) (int, error) {
	s.checkReadGuard()
	return taskRetryEpochQ(s.readDB, taskID)
}
