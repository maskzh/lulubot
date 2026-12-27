package store

import "strconv"

const (
	// taskRetryEpochMetaPrefix 任务级重试轮次持久化 meta 键前缀。
	taskRetryEpochMetaPrefix = "task_retry_epoch:"
	// taskAttemptGenerationMetaPrefix 任务当前有效投递代次持久化 meta 键前缀。
	taskAttemptGenerationMetaPrefix = "task_attempt_generation:"
)

func (t *taskTxImpl) TaskRetryEpoch(taskID string) (int, error) {
	v, err := metaInt64(t.tx, taskRetryEpochMetaPrefix+taskID)
	return int(v), err
}

func (t *taskTxImpl) SetTaskRetryEpoch(taskID string, epoch int) error {
	if err := metaSetTx(t.tx, taskRetryEpochMetaPrefix+taskID, strconv.Itoa(epoch)); err != nil {
		return err
	}
	t.changed = true
	return nil
}

func (t *taskTxImpl) TaskAttemptGeneration(taskID string) (int, error) {
	v, err := metaInt64(t.tx, taskAttemptGenerationMetaPrefix+taskID)
	return int(v), err
}

func (t *taskTxImpl) SetTaskAttemptGeneration(taskID string, generation int) error {
	if err := metaSetTx(t.tx, taskAttemptGenerationMetaPrefix+taskID, strconv.Itoa(generation)); err != nil {
		return err
	}
	t.changed = true
	return nil
}

// TaskRetryEpoch 读取任务级重试轮次（只读池，禁止在写事务回调内调用）。
func (s *SQLStore) TaskRetryEpoch(taskID string) (int, error) {
	s.checkReadGuard()
	v, err := metaInt64(s.readDB, taskRetryEpochMetaPrefix+taskID)
	return int(v), err
}
