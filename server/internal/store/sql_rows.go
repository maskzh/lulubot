package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 单实体行结构：列值统一由对应 xxxRow 函数从实体派生，读取一律解码 body。
type botRow struct {
	id        string
	isLead    int
	createdMS int64
	ord       int
	body      string
}

func botRowOf(bot protocol.Bot, ord int) (botRow, error) {
	body, err := json.Marshal(bot)
	if err != nil {
		return botRow{}, err
	}
	isLead := 0
	if bot.IsLead {
		isLead = 1
	}
	return botRow{id: bot.ID, isLead: isLead, createdMS: timestampMillis(bot.CreatedAt), ord: ord, body: string(body)}, nil
}

type projectRow struct {
	id   string
	ord  int
	body string
}

func projectRowOf(project protocol.Project, ord int) (projectRow, error) {
	body, err := json.Marshal(project)
	if err != nil {
		return projectRow{}, err
	}
	return projectRow{id: project.ID, ord: ord, body: string(body)}, nil
}

type threadRow struct {
	id        string
	botID     string
	projectID any
	kind      string
	status    string
	ord       int
	body      string
}

func threadRowOf(thread protocol.Thread, ord int) (threadRow, error) {
	body, err := json.Marshal(thread)
	if err != nil {
		return threadRow{}, err
	}
	return threadRow{
		id:        thread.ID,
		botID:     thread.BotID,
		projectID: nullableTextPtr(thread.ProjectID),
		kind:      thread.Kind,
		status:    thread.Status,
		ord:       ord,
		body:      string(body),
	}, nil
}

type taskRow struct {
	id           string
	seq          int64
	threadID     string
	botID        string
	status       string
	parentTaskID any
	rootTaskID   any
	createdMS    int64
	archived     int
	body         string
}

func taskRowOf(task protocol.DispatchTask, seq int64, archived bool) (taskRow, error) {
	body, err := json.Marshal(task)
	if err != nil {
		return taskRow{}, err
	}
	archivedInt := 0
	if archived {
		archivedInt = 1
	}
	return taskRow{
		id:           task.ID,
		seq:          seq,
		threadID:     task.ConversationID(),
		botID:        task.BotID,
		status:       task.Status,
		parentTaskID: nullableTextPtr(task.ParentTaskID),
		rootTaskID:   nullableTextPtr(task.RootTaskID),
		createdMS:    timestampMillis(task.CreatedAt),
		archived:     archivedInt,
		body:         string(body),
	}, nil
}

type surfaceRow struct {
	id             string
	botID          string
	threadID       any
	taskID         any
	archivedTaskID any
	status         string
	mode           string
	updatedMS      int64
	archived       int
	ord            int
	body           string
}

func surfaceRowOf(sf protocol.BotSurface, ord int, archived bool, archivedTaskID string) (surfaceRow, error) {
	body, err := json.Marshal(sf)
	if err != nil {
		return surfaceRow{}, err
	}
	archivedInt := 0
	if archived {
		archivedInt = 1
	}
	var archivedTask any
	if archivedTaskID != "" {
		archivedTask = archivedTaskID
	}
	return surfaceRow{
		id:             sf.ID,
		botID:          sf.BotID,
		threadID:       nullableText(sf.ThreadID),
		taskID:         nullableTextPtr(sf.TaskID),
		archivedTaskID: archivedTask,
		status:         sf.Status,
		mode:           sf.Mode,
		updatedMS:      timestampMillis(sf.UpdatedAt),
		archived:       archivedInt,
		ord:            ord,
		body:           string(body),
	}, nil
}

type scheduleRow struct {
	id        string
	botID     string
	threadID  any
	createdMS int64
	ord       int
	body      string
}

func scheduleRowOf(sc protocol.BotSchedule, ord int) (scheduleRow, error) {
	body, err := json.Marshal(sc)
	if err != nil {
		return scheduleRow{}, err
	}
	return scheduleRow{
		id:        sc.ID,
		botID:     sc.BotID,
		threadID:  nullableText(sc.ThreadID),
		createdMS: timestampMillis(sc.CreatedAt),
		ord:       ord,
		body:      string(body),
	}, nil
}

// timestampMillis 将时间戳按线协议毫秒四舍五入规则转为 Unix 毫秒。
func timestampMillis(ts protocol.Timestamp) int64 {
	return ts.Time.UTC().Round(time.Millisecond).UnixMilli()
}

// nullableText 空串存 NULL，便于部分索引（WHERE col IS NOT NULL）准确生效。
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

func decodeJSONBody[T any](body string, out *T) error {
	if err := json.Unmarshal([]byte(body), out); err != nil {
		return fmt.Errorf("解码实体 body 失败: %w", err)
	}
	return nil
}

// 事务内 meta 辅助函数。

func metaGetTx(tx *sql.Tx, key string) (string, bool, error) {
	var value string
	err := tx.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&value)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", false, nil
		}
		return "", false, err
	}
	return value, true, nil
}

func metaSetTx(tx *sql.Tx, key, value string) error {
	_, err := tx.Exec(`INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`, key, value)
	return err
}

func metaGetInt64Tx(tx *sql.Tx, key string) (int64, error) {
	raw, ok, err := metaGetTx(tx, key)
	if err != nil {
		return 0, err
	}
	if !ok || strings.TrimSpace(raw) == "" {
		return 0, nil
	}
	n, err := strconv.ParseInt(raw, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("meta.%s 非法整数 %q: %w", key, raw, err)
	}
	return n, nil
}

// nextTaskSeqTx 分配全局单调递增的任务内部序号（删除最大 seq 后绝不复用）。
func nextTaskSeqTx(tx *sql.Tx) (int64, error) {
	current, err := metaGetInt64Tx(tx, metaKeyNextTaskSeq)
	if err != nil {
		return 0, err
	}
	next := current + 1
	if err := metaSetTx(tx, metaKeyNextTaskSeq, strconv.FormatInt(next, 10)); err != nil {
		return 0, err
	}
	return next, nil
}

// nextCommitSeqTx 分配严格递增的任务提交序号。
func nextCommitSeqTx(tx *sql.Tx) (uint64, error) {
	current, err := metaGetInt64Tx(tx, metaKeyCommitSeq)
	if err != nil {
		return 0, err
	}
	next := current + 1
	if err := metaSetTx(tx, metaKeyCommitSeq, strconv.FormatInt(next, 10)); err != nil {
		return 0, err
	}
	return uint64(next), nil
}

// readMetaInt64 通过读/写连接查询 meta 整数值（读连接用于只读 API）。
func readMetaInt64(q interface {
	QueryRow(query string, args ...any) *sql.Row
}, key string) (int64, error) {
	var raw string
	err := q.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&raw)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return 0, nil
		}
		return 0, err
	}
	if strings.TrimSpace(raw) == "" {
		return 0, nil
	}
	return strconv.ParseInt(raw, 10, 64)
}

// 兼容辅助：保留旧版搜索与裁剪逻辑所需的工具函数。

func prunedSurfacesForSQL(surfaces []protocol.BotSurface) []protocol.BotSurface {
	if len(surfaces) <= MaxPersistedSurfaces {
		return surfaces
	}
	activeIDs := make(map[string]struct{})
	var finished []protocol.BotSurface
	for _, sf := range surfaces {
		if sf.Status == protocol.SurfaceStatusActive {
			activeIDs[sf.ID] = struct{}{}
		} else {
			finished = append(finished, sf)
		}
	}
	sort.Slice(finished, func(i, j int) bool {
		return finished[i].UpdatedAt.After(finished[j].UpdatedAt.Time)
	})
	keepFinished := max(0, MaxPersistedSurfaces-len(activeIDs))
	keepIDs := make(map[string]struct{}, len(activeIDs)+keepFinished)
	for id := range activeIDs {
		keepIDs[id] = struct{}{}
	}
	for i := 0; i < len(finished) && i < keepFinished; i++ {
		keepIDs[finished[i].ID] = struct{}{}
	}
	out := make([]protocol.BotSurface, 0, len(keepIDs))
	for _, sf := range surfaces {
		if _, ok := keepIDs[sf.ID]; ok {
			out = append(out, sf)
		}
	}
	return out
}
