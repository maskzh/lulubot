package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"strconv"
	"strings"
	"time"
)

type queryer interface {
	Query(query string, args ...any) (*sql.Rows, error)
}

func orEmpty[T any](items []T, err error) []T {
	if err != nil {
		return []T{}
	}
	return items
}
func queryBodies[T any](q queryer, query string, args ...any) ([]T, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]T, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		var v T
		if err := decodeJSONBody(body, &v); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}
func queryStrings(q queryer, query string, args ...any) ([]string, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]string, 0)
	for rows.Next() {
		var v string
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}
func encodeBody(v any) (string, error) {
	body, err := json.Marshal(v)
	return string(body), err
}
func TimestampMillis(ts protocol.Timestamp) int64 {
	return ts.Time.UTC().Round(time.Millisecond).UnixMilli()
}
func nullableText(v string) any {
	if v == "" {
		return nil
	}
	return v
}
func nullableTextPtr(v *string) any {
	if v == nil {
		return nil
	}
	return *v
}
func decodeJSONBody(body string, out any) error {
	if err := json.Unmarshal([]byte(body), out); err != nil {
		return fmt.Errorf("解码实体 body 失败: %w", err)
	}
	return nil
}
func metaSetTx(tx *sql.Tx, key, value string) error {
	_, err := tx.Exec(`INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`, key, value)
	return err
}
func metaInt64(q interface {
	QueryRow(query string, args ...any) *sql.Row
}, key string) (int64, error) {
	var raw string
	err := q.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) || err == nil && strings.TrimSpace(raw) == "" {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	n, err := strconv.ParseInt(raw, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("meta.%s 非法整数 %q: %w", key, raw, err)
	}
	return n, nil
}
func nextMetaSeqTx(tx *sql.Tx, key string) (int64, error) {
	current, err := metaInt64(tx, key)
	if err != nil {
		return 0, err
	}
	next := current + 1
	return next, metaSetTx(tx, key, strconv.FormatInt(next, 10))
}
func nextTaskSeqTx(tx *sql.Tx) (int64, error) { return nextMetaSeqTx(tx, metaKeyNextTaskSeq) }
func nextCommitSeqTx(tx *sql.Tx) (uint64, error) {
	next, err := nextMetaSeqTx(tx, metaKeyCommitSeq)
	return uint64(next), err
}

type taskRow struct {
	id, threadID, botID, status, body string
	seq, createdMS                    int64
	parentTaskID, rootTaskID          any
	archived                          int
}

func taskRowOf(task protocol.DispatchTask, seq int64, archived bool) (taskRow, error) {
	body, err := encodeBody(task)
	if err != nil {
		return taskRow{}, err
	}
	archivedInt := 0
	if archived {
		archivedInt = 1
	}
	return taskRow{
		id: task.ID, seq: seq, threadID: task.ConversationID(), botID: task.BotID, status: task.Status,
		parentTaskID: nullableTextPtr(task.ParentTaskID), rootTaskID: nullableTextPtr(task.RootTaskID),
		createdMS: TimestampMillis(task.CreatedAt), archived: archivedInt, body: body,
	}, nil
}
func scheduleRowOf(sc protocol.BotSchedule) (id, botID, body string, threadID any, createdMS int64, err error) {
	body, err = encodeBody(sc)
	if err != nil {
		return
	}
	return sc.ID, sc.BotID, body, nullableText(sc.ThreadID), TimestampMillis(sc.CreatedAt), nil
}

func ensureRowOwnerTx(tx *sql.Tx, table, id, botID string) error {
	var existingBot string
	err := tx.QueryRow(`SELECT bot_id FROM `+table+` WHERE id=?`, id).Scan(&existingBot)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if existingBot != botID {
		return fmt.Errorf("%w: %s %s 已归属其他 Bot %s", ErrPreconditionFailed, table, id, existingBot)
	}
	return nil
}
func validateBotThreadRefs(tx *sql.Tx, botID, threadID string) error {
	checks := []struct{ table, id, label string }{{"bots", botID, "Bot"}, {"threads", threadID, "会话"}}
	for _, c := range checks {
		if c.table == "threads" && c.id == "" {
			continue
		}
		var one int
		err := tx.QueryRow(`SELECT 1 FROM `+c.table+` WHERE id=?`, c.id).Scan(&one)
		if errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("%w: %s %s 不存在", ErrNotFound, c.label, c.id)
		}
		if err != nil {
			return err
		}
	}
	return nil
}
