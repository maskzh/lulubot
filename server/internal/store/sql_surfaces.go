package store

import (
	"database/sql"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func loadActiveSurfacesTx(q queryer) ([]protocol.BotSurface, error) {
	return queryBodies[protocol.BotSurface](q, `SELECT body FROM surfaces WHERE archived=0 ORDER BY ord ASC`)
}
func (s *SQLStore) LoadSurfaces() []protocol.BotSurface {
	s.checkReadGuard()
	return orEmpty(loadActiveSurfacesTx(s.readDB))
}
func surfaceArgs(sf protocol.BotSurface) (body string, threadID, taskID any, updatedMS int64, err error) {
	body, err = encodeBody(sf)
	if err != nil {
		return
	}
	return body, nullableText(sf.ThreadID), nullableTextPtr(sf.TaskID), TimestampMillis(sf.UpdatedAt), nil
}
func upsertSurfaceOrdTx(tx *sql.Tx, sf protocol.BotSurface, archivedTaskID *string) error {
	if err := ensureRowOwnerTx(tx, "surfaces", sf.ID, sf.BotID); err != nil {
		return err
	}
	body, threadID, taskID, updatedMS, err := surfaceArgs(sf)
	if err != nil {
		return err
	}
	var owner any
	archived := 0
	if archivedTaskID != nil {
		owner, archived = *archivedTaskID, 1
	}
	_, err = tx.Exec(`INSERT INTO surfaces(id, bot_id, thread_id, task_id, archived_task_id, status, mode, updated_ms, archived, ord, body)
		VALUES(?,?,?,?,?,?,?,?,?, COALESCE((SELECT ord FROM surfaces WHERE id=?), (SELECT IFNULL(MAX(ord)+1, 0) FROM surfaces)), ?)
		ON CONFLICT(id) DO UPDATE SET bot_id=excluded.bot_id, thread_id=excluded.thread_id, task_id=excluded.task_id,
			archived_task_id=excluded.archived_task_id, status=excluded.status, mode=excluded.mode, updated_ms=excluded.updated_ms,
			archived=excluded.archived, body=excluded.body`,
		sf.ID, sf.BotID, threadID, taskID, owner, sf.Status, sf.Mode, updatedMS, archived, sf.ID, body)
	return err
}
func pruneActiveSurfacesTx(tx *sql.Tx) error {
	var count int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM surfaces WHERE archived=0`).Scan(&count); err != nil || count <= MaxPersistedSurfaces {
		return err
	}
	var activeCount int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM surfaces WHERE archived=0 AND status=?`, protocol.SurfaceStatusActive).Scan(&activeCount); err != nil {
		return err
	}
	_, err := tx.Exec(`DELETE FROM surfaces WHERE archived=0 AND status<>? AND id NOT IN (
		SELECT id FROM surfaces WHERE archived=0 AND status<>? ORDER BY updated_ms DESC, ord DESC LIMIT ?)`,
		protocol.SurfaceStatusActive, protocol.SurfaceStatusActive, max(0, MaxPersistedSurfaces-activeCount))
	return err
}
func (s *SQLStore) UpsertSurface(surface protocol.BotSurface) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		if err := validateBotThreadRefs(tx, surface.BotID, surface.ThreadID); err != nil {
			return err
		}
		if err := upsertSurfaceOrdTx(tx, surface, nil); err != nil {
			return err
		}
		return pruneActiveSurfacesTx(tx)
	})
}
func dismissActiveBlockingSurfacesTx(tx *sql.Tx, now protocol.Timestamp, predicate func(protocol.BotSurface) bool) (bool, []protocol.BotSurface, error) {
	surfaces, err := loadActiveSurfacesTx(tx)
	if err != nil {
		return false, nil, err
	}
	var updated []protocol.BotSurface
	for i := range surfaces {
		if surfaces[i].Mode == protocol.SurfaceModeBlocking &&
			surfaces[i].Status == protocol.SurfaceStatusActive && predicate(surfaces[i]) {
			surfaces[i].Status = protocol.SurfaceStatusDismissed
			surfaces[i].UpdatedAt = now
			if err := upsertSurfaceOrdTx(tx, surfaces[i], nil); err != nil {
				return false, nil, err
			}
			updated = append(updated, surfaces[i])
		}
	}
	if len(updated) == 0 {
		return false, nil, nil
	}
	if err := pruneActiveSurfacesTx(tx); err != nil {
		return false, nil, err
	}
	return true, updated, nil
}
func (s *SQLStore) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error) {
	changed := false
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		changed, _, err = dismissActiveBlockingSurfacesTx(tx, s.nowTimestamp(), predicate)
		return err
	})
	return changed, err
}
