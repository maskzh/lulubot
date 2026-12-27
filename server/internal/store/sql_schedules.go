package store

import (
	"database/sql"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"time"
)

func (s *SQLStore) LoadSchedules() []protocol.BotSchedule {
	s.checkReadGuard()
	return orEmpty(queryBodies[protocol.BotSchedule](s.readDB, `SELECT body FROM schedules ORDER BY created_ms ASC, ord ASC`))
}
func createScheduleRowTx(tx *sql.Tx, schedule protocol.BotSchedule) error {
	if err := validateBotThreadRefs(tx, schedule.BotID, schedule.ThreadID); err != nil {
		return err
	}
	id, botID, body, threadID, createdMS, err := scheduleRowOf(schedule)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO schedules(id, bot_id, thread_id, created_ms, ord, body)
		VALUES(?,?,?,?, (SELECT IFNULL(MAX(ord)+1, 0) FROM schedules), ?)`,
		id, botID, threadID, createdMS, body)
	return err
}
func (s *SQLStore) CreateSchedule(schedule protocol.BotSchedule) error {
	return s.withWriteTx(func(tx *sql.Tx) error { return createScheduleRowTx(tx, schedule) })
}
func (s *SQLStore) UpdateSchedule(schedule protocol.BotSchedule) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		id, botID, body, threadID, createdMS, err := scheduleRowOf(schedule)
		if err != nil {
			return err
		}
		res, err := tx.Exec(`UPDATE schedules SET bot_id=?, thread_id=?, created_ms=?, body=? WHERE id=?`, botID, threadID, createdMS, body, id)
		if err != nil {
			return err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if affected == 0 {
			return fmt.Errorf("%w: 定时任务 %s 不存在", ErrNotFound, id)
		}
		return nil
	})
}
func upsertScheduleRowTx(tx *sql.Tx, schedule protocol.BotSchedule) error {
	if err := validateBotThreadRefs(tx, schedule.BotID, schedule.ThreadID); err != nil {
		return err
	}
	id, botID, body, threadID, createdMS, err := scheduleRowOf(schedule)
	if err != nil {
		return err
	}
	if err := ensureRowOwnerTx(tx, "schedules", id, botID); err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO schedules(id, bot_id, thread_id, created_ms, ord, body)
		VALUES(?,?,?,?, COALESCE((SELECT ord FROM schedules WHERE id=?), (SELECT IFNULL(MAX(ord)+1, 0) FROM schedules)), ?)
		ON CONFLICT(id) DO UPDATE SET bot_id=excluded.bot_id, thread_id=excluded.thread_id,
			created_ms=excluded.created_ms, body=excluded.body`,
		id, botID, threadID, createdMS, id, body)
	return err
}
func (s *SQLStore) UpsertSchedule(schedule protocol.BotSchedule) error {
	return s.withWriteTx(func(tx *sql.Tx) error { return upsertScheduleRowTx(tx, schedule) })
}
func deleteScheduleTx(tx *sql.Tx, id string) (bool, error) {
	res, err := tx.Exec(`DELETE FROM schedules WHERE id=?`, id)
	if err != nil {
		return false, err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	return affected > 0, nil
}
func (s *SQLStore) DeleteSchedule(id string) (bool, error) {
	deleted := false
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		deleted, err = deleteScheduleTx(tx, id)
		return err
	})
	return deleted, err
}
func (s *SQLStore) LoadReadCursors() (map[string]time.Time, bool) {
	s.checkReadGuard()
	initialized, err := metaInt64(s.readDB, metaKeyReadCursorsInitialized)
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
