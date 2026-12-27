package store

import (
	"database/sql"
	"sync"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// StoreTx 通用单事务基础句柄：供存储层组合写入及阶段 B/C 跨表业务事务直接复用。
type StoreTx interface {
	Exec(query string, args ...any) (sql.Result, error)
	Query(query string, args ...any) (*sql.Rows, error)
	QueryRow(query string, args ...any) *sql.Row
}

// TaskTx 任务事务回调句柄：Get/Put/Delete 与 200 条活跃上限归档在同一 BEGIN IMMEDIATE 事务内完成。
type TaskTx interface {
	GetTask(id string) (TaskRecord, bool, error)
	PutTask(task protocol.DispatchTask) (TaskRecord, error)
	DeleteTask(id string) error
	LoadSurfaces() ([]protocol.BotSurface, error)
}

// TaskRecord 带内部单调序号的任务记录（更新严格保号）。
type TaskRecord struct {
	Task protocol.DispatchTask
	Seq  int64
}

// TaskCommitResult 单次任务提交结果：镜像按 CommitSeq 严格连续顺序应用。
type TaskCommitResult struct {
	CommitSeq        uint64
	Upserted         []TaskRecord
	Archived         []string
	ArchivedSurfaces []string
	Deleted          []string
}

// DeletedBot DeleteBot 单事务删除结果（供引擎同步清理项目/看板关联与内存镜像）。
type DeletedBot struct {
	CommitSeq   uint64
	ThreadIDs   []string
	TaskIDs     []string
	SurfaceIDs  []string
	ScheduleIDs []string
}

type sqlStoreTx struct {
	tx *sql.Tx
}

func (t *sqlStoreTx) Exec(query string, args ...any) (sql.Result, error) {
	return t.tx.Exec(query, args...)
}

func (t *sqlStoreTx) Query(query string, args ...any) (*sql.Rows, error) {
	return t.tx.Query(query, args...)
}

func (t *sqlStoreTx) QueryRow(query string, args ...any) *sql.Row {
	return t.tx.QueryRow(query, args...)
}

// RunTx 在单个 BEGIN IMMEDIATE 事务内执行 fn；fn 返回错误或提交失败时整体回滚并原样透传错误。
func (s *SQLStore) RunTx(fn func(tx StoreTx) error) error {
	if fn == nil {
		return nil
	}
	return s.withWriteTx(func(tx *sql.Tx) error {
		return fn(&sqlStoreTx{tx: tx})
	})
}

// CommitTasks 在单个 BEGIN IMMEDIATE 事务内执行任务读写回调、执行 200 条活跃上限归档并分配 CommitSeq。
func (s *SQLStore) CommitTasks(fn func(tx TaskTx) error) (TaskCommitResult, error) {
	var result TaskCommitResult
	var changed bool
	err := s.withWriteTx(func(tx *sql.Tx) error {
		collector := &taskTxImpl{s: s, tx: tx, result: &result, order: make([]string, 0)}
		if fn != nil {
			if err := fn(collector); err != nil {
				return err
			}
		}
		changed = collector.changed
		if !changed {
			return nil
		}
		if err := collector.finalize(); err != nil {
			return err
		}
		commitSeq, err := nextCommitSeqTx(tx)
		if err != nil {
			return err
		}
		result.CommitSeq = commitSeq
		return nil
	})
	if err != nil {
		return TaskCommitResult{}, err
	}
	if !changed {
		return TaskCommitResult{}, nil
	}
	return result, nil
}

// CommitSequencer 按 CommitSeq 严格连续顺序应用任务提交结果的镜像辅助器：
// 遇到缺口时暂存等待补齐，绝不跳过缺口推进水位导致前面提交被丢弃。
type CommitSequencer struct {
	mu      sync.Mutex
	next    uint64
	pending map[uint64]TaskCommitResult
	apply   func(TaskCommitResult)
}

// NewCommitSequencer 创建期望下一个提交序号为 nextExpected 的顺序应用器。
func NewCommitSequencer(nextExpected uint64, apply func(TaskCommitResult)) *CommitSequencer {
	if nextExpected == 0 {
		nextExpected = 1
	}
	return &CommitSequencer{next: nextExpected, pending: make(map[uint64]TaskCommitResult), apply: apply}
}

// Push 接收一个提交结果；若连续则按序应用（连同已暂存的后续结果），返回本次实际应用的提交列表。
func (c *CommitSequencer) Push(res TaskCommitResult) []TaskCommitResult {
	if res.CommitSeq == 0 {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if res.CommitSeq < c.next {
		return nil
	}
	if res.CommitSeq > c.next {
		c.pending[res.CommitSeq] = res
		return nil
	}
	applied := make([]TaskCommitResult, 0, 1)
	cur := res
	for {
		if c.apply != nil {
			c.apply(cur)
		}
		applied = append(applied, cur)
		c.next++
		nextRes, ok := c.pending[c.next]
		if !ok {
			break
		}
		delete(c.pending, c.next)
		cur = nextRes
	}
	return applied
}

// PendingCount 返回当前因缺口暂存未应用的提交数量。
func (c *CommitSequencer) PendingCount() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.pending)
}

// NextSeq 返回当前期望的下一个提交序号。
func (c *CommitSequencer) NextSeq() uint64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.next
}
