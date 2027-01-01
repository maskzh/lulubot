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
	UpsertProject(project protocol.Project) error
	DeleteBotWithResult(id string) (DeletedBot, error)
	DeleteProjectWithResult(projectID string) (DeletedBot, error)
	UpsertThread(thread protocol.Thread) error
	PurgeBotStateForOverwrite(botID string) error
	PutSurface(surface protocol.BotSurface, archivedTaskID *string) error
	DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error)
	UpsertSchedule(schedule protocol.BotSchedule) error
	CreateSchedule(schedule protocol.BotSchedule) error
	DeleteSchedule(id string) (bool, error)
	InsertDelivery(d Delivery) (Delivery, error)
	GetDelivery(id string) (Delivery, bool, error)
	ListOpenDeliveries(threadID string) ([]Delivery, error)
	ListDeliveriesForThread(threadID string) ([]Delivery, error)
	MarkDeliverySending(id string, generation int, turnBefore *int, nowMs int64) (Delivery, bool, error)
	AckDelivery(id string, attempt int, state, result string, nowMs int64) (bool, error)
	SetDeliveryState(id string, fromStates []string, toState, result string, nowMs int64) (bool, error)
	SchedulePauseVersion(scheduleID string) (int64, error)
	BumpSchedulePauseVersion(scheduleID string, nowMs int64) (int64, error)
	ListDeliveriesForTask(taskID string) ([]Delivery, error)
	UpdateDeliveryPayload(id, payload string, nowMs int64) error
	GetSchedule(id string) (protocol.BotSchedule, bool, error)
	LoadBoardEntries(boardKey string) ([]BoardEntry, error)
	LoadBoardState(boardKey string) (BoardState, bool, error)
	AppendBoardEntry(boardKey string, entry BoardEntry) (BoardEntry, bool, error)
	AppendSubagentBoardReport(boardKey string, entry BoardEntry, mutate func(*BoardState) bool) (BoardEntry, bool, bool, error)
	UpdateBoardState(boardKey string, mutate func(*BoardState) bool) (BoardState, bool, error)
	InsertBoardDelivery(d BoardDelivery) (bool, error)
	ListBoardDeliveries(boardKey, threadID string, states []string) ([]BoardDelivery, error)
	ListAllBoardDeliveries(states []string) ([]BoardDelivery, error)
	SetBoardDeliveryState(boardKey string, eventSeq int, targetThreadID string, fromStates []string, toState string, wakeTaskID *string, nowMs int64) (bool, error)
	TaskRetryEpoch(taskID string) (int, error)
	SetTaskRetryEpoch(taskID string, epoch int) error
	TaskAttemptGeneration(taskID string) (int, error)
	SetTaskAttemptGeneration(taskID string, generation int) error
}

type TaskRecord struct {
	Task protocol.DispatchTask
	Seq  int64
}

type TaskCommitResult struct {
	CommitSeq         uint64
	Upserted          []TaskRecord
	Archived          []string
	ArchivedSurfaces  []string
	Deleted           []string
	UpsertedThreads   []protocol.Thread
	UpsertedSurfaces  []protocol.BotSurface
	UpsertedBots      []protocol.Bot
	UpsertedSchedules []protocol.BotSchedule
	DeletedSchedules  []string
	DeletedBot        *DeletedBot
}

// DeletedBot 级联删除（Bot 或项目）移除的实体 ID 集合。
type DeletedBot struct {
	CommitSeq   uint64
	ThreadIDs   []string
	TaskIDs     []string
	SurfaceIDs  []string
	ScheduleIDs []string
}

func (t *taskTxImpl) markChanged(err error) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err != nil {
		return err
	}
	t.changed = true
	return nil
}
func (t *taskTxImpl) UpsertProject(project protocol.Project) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("upsert_project"); err != nil {
		return err
	}
	if err := upsertProjectTx(t.tx, project); err != nil {
		return err
	}
	return t.markChanged(nil)
}
func (t *taskTxImpl) UpsertBot(bot protocol.Bot) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("upsert_bot"); err != nil {
		return err
	}
	_, err := upsertBotRowTx(t.tx, bot)
	if err != nil {
		return err
	}
	t.result.UpsertedBots = append(t.result.UpsertedBots, bot)
	return t.markChanged(nil)
}
func (t *taskTxImpl) UpsertThread(thread protocol.Thread) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("upsert_thread"); err != nil {
		return err
	}
	if err := upsertThreadRowTx(t.tx, thread); err != nil {
		return err
	}
	t.result.UpsertedThreads = append(t.result.UpsertedThreads, thread)
	return t.markChanged(nil)
}
func (t *taskTxImpl) UpsertSchedule(schedule protocol.BotSchedule) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("upsert_schedule"); err != nil {
		return err
	}
	if err := upsertScheduleRowTx(t.tx, schedule); err != nil {
		return err
	}
	t.result.UpsertedSchedules = append(t.result.UpsertedSchedules, schedule)
	return t.markChanged(nil)
}
func (t *taskTxImpl) CreateSchedule(schedule protocol.BotSchedule) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("upsert_schedule"); err != nil {
		return err
	}
	if err := createScheduleRowTx(t.tx, schedule); err != nil {
		return err
	}
	t.result.UpsertedSchedules = append(t.result.UpsertedSchedules, schedule)
	return t.markChanged(nil)
}
func (t *taskTxImpl) DeleteSchedule(id string) (r1 bool, retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("delete_schedule"); err != nil {
		return false, err
	}
	deleted, err := deleteScheduleTx(t.tx, id)
	if err != nil {
		return false, err
	}
	if deleted {
		t.result.DeletedSchedules = append(t.result.DeletedSchedules, id)
		t.changed = true
	}
	return deleted, nil
}
func (t *taskTxImpl) PurgeBotStateForOverwrite(botID string) (retErr error) {
	defer func() { t.latch(retErr) }()
	return t.markChanged(purgeBotStateForOverwriteTx(t.tx, botID))
}
func (t *taskTxImpl) PutSurface(surface protocol.BotSurface, archivedTaskID *string) (retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("upsert_surface"); err != nil {
		return err
	}
	if err := validateBotThreadRefs(t.tx, surface.BotID, surface.ThreadID); err != nil {
		return err
	}
	if err := upsertSurfaceOrdTx(t.tx, surface, archivedTaskID); err != nil {
		return err
	}
	t.result.UpsertedSurfaces = append(t.result.UpsertedSurfaces, surface)
	t.changed = true
	return nil
}
func (t *taskTxImpl) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (r1 bool, retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("dismiss_surfaces"); err != nil {
		return false, err
	}
	changed, updated, err := dismissActiveBlockingSurfacesTx(t.tx, t.s.nowTimestamp(), predicate)
	if err != nil {
		return false, err
	}
	for _, sf := range updated {
		t.result.UpsertedSurfaces = append(t.result.UpsertedSurfaces, sf)
	}
	if changed {
		t.changed = true
	}
	return changed, nil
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
		if collector.firstErr != nil {
			return collector.firstErr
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
