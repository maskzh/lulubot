package store

import (
	"database/sql"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

type TaskTx interface {
	GetTask(id string) (TaskRecord, bool, error)
	PutTask(task protocol.DispatchTask) (TaskRecord, error)
	DeleteTask(id string) error
	LoadSurfaces() ([]protocol.BotSurface, error)
	UpsertBot(bot protocol.Bot) error
	UpsertThread(thread protocol.Thread) error
	PurgeBotStateForOverwrite(botID string) error
	PutSurface(surface protocol.BotSurface, archivedTaskID *string) error
	UpsertSchedule(schedule protocol.BotSchedule) error
}

type TaskRecord struct {
	Task protocol.DispatchTask
	Seq  int64
}

type TaskCommitResult struct {
	CommitSeq        uint64
	Upserted         []TaskRecord
	Archived         []string
	ArchivedSurfaces []string
	Deleted          []string
}

type DeletedBot struct {
	CommitSeq   uint64
	ThreadIDs   []string
	TaskIDs     []string
	SurfaceIDs  []string
	ScheduleIDs []string
}

func (t *taskTxImpl) markChanged(err error) error {
	if err != nil {
		return err
	}
	t.changed = true
	return nil
}
func (t *taskTxImpl) UpsertBot(bot protocol.Bot) error {
	_, err := upsertBotRowTx(t.tx, bot)
	return t.markChanged(err)
}
func (t *taskTxImpl) UpsertThread(thread protocol.Thread) error {
	return t.markChanged(upsertThreadRowTx(t.tx, thread))
}
func (t *taskTxImpl) UpsertSchedule(schedule protocol.BotSchedule) error {
	return t.markChanged(upsertScheduleRowTx(t.tx, schedule))
}
func (t *taskTxImpl) PurgeBotStateForOverwrite(botID string) error {
	return t.markChanged(purgeBotStateForOverwriteTx(t.tx, botID))
}
func (t *taskTxImpl) PutSurface(surface protocol.BotSurface, archivedTaskID *string) error {
	if err := validateBotThreadRefs(t.tx, surface.BotID, surface.ThreadID); err != nil {
		return err
	}
	if err := upsertSurfaceOrdTx(t.tx, surface, archivedTaskID); err != nil {
		return err
	}
	if archivedTaskID == nil {
		if err := pruneActiveSurfacesTx(t.tx); err != nil {
			return err
		}
	}
	t.changed = true
	return nil
}
func (s *SQLStore) CommitTasks(fn func(tx TaskTx) error) (TaskCommitResult, error) {
	var result TaskCommitResult
	err := s.withWriteTx(func(tx *sql.Tx) error {
		collector := &taskTxImpl{s: s, tx: tx, result: &result, order: make([]string, 0)}
		if fn != nil {
			if err := fn(collector); err != nil {
				return err
			}
		}
		if !collector.changed {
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
	return result, nil
}
