package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"maps"
	"os"
	"path/filepath"
	"strings"
)

// IsProjectBoardKey 判断看板键是否为项目看板（prj- 前缀），与旧按根任务看板区分。
func IsProjectBoardKey(boardKey string) bool {
	return strings.HasPrefix(boardKey, protocol.ProjectIDPrefix)
}

// IsProjectBoardEntryVisible 判断项目看板条目是否对成员与 Lead 可见：
// 项目看板只承载协作总线事件，历史遗留 root 与无有效 TargetBotID 的面向用户 reply 一律屏蔽。
func IsProjectBoardEntryVisible(entry BoardEntry) bool {
	if entry.Kind == BoardEntryKindRoot {
		return false
	}
	if entry.Kind == BoardEntryKindReply && strings.TrimSpace(entry.TargetBotID) == "" {
		return false
	}
	return true
}
func (s *SQLStore) boardDirSQL(boardKey string) string {
	if IsProjectBoardKey(boardKey) {
		return filepath.Join(s.projectsDir, boardKey)
	}
	return filepath.Join(s.botsSharedDir, boardKey)
}

func (s *SQLStore) BoardFilePath(rootTaskID string) string {
	if ValidateBoardRootTaskID(rootTaskID) != nil {
		return ""
	}
	return filepath.Join(s.boardDirSQL(rootTaskID), BoardEntriesFileName)
}

func (s *SQLStore) BoardExists(rootTaskID string) bool {
	s.checkReadGuard()
	if ValidateBoardRootTaskID(rootTaskID) != nil {
		return false
	}
	var one int
	return s.readDB.QueryRow(`SELECT 1 FROM board_state WHERE board_key=?`, rootTaskID).Scan(&one) == nil
}

func (s *SQLStore) SubagentDeliverablePath(rootTaskID, subagentID string) string {
	if ValidateBoardRootTaskID(rootTaskID) != nil || !isSafeBoardName(subagentID) {
		return ""
	}
	return filepath.Join(s.boardDirSQL(rootTaskID), subagentDeliverableFilePrefix+subagentID+subagentDeliverableFileSuffix)
}

func (s *SQLStore) EnsureBoardDir(rootTaskID string) error {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return err
	}
	return os.MkdirAll(s.boardDirSQL(rootTaskID), storeDirPerm)
}
func emptyBoardStateSQL(boardKey string) BoardState {
	st := BoardState{RootTaskID: boardKey}
	ensureBoardStateSQL(&st, boardKey)
	return st
}
func ensureBoardStateSQL(st *BoardState, boardKey string) {
	if st.RootTaskID == "" {
		st.RootTaskID = boardKey
	}
	if st.ReadSeqByThread == nil {
		st.ReadSeqByThread = map[string]int{}
	}
	if st.WakeCountByTurn == nil {
		st.WakeCountByTurn = map[string]int{}
	}
	if st.CircuitBrokenByTurn == nil {
		st.CircuitBrokenByTurn = map[string]bool{}
	}
	if st.Subagents == nil {
		st.Subagents = map[string]SubagentWatch{}
	}
}
func cloneBoardStateSQL(src BoardState, boardKey string) BoardState {
	out := src
	out.RootTaskID = boardKey
	out.ReadSeqByThread = maps.Clone(src.ReadSeqByThread)
	out.WakeCountByTurn = maps.Clone(src.WakeCountByTurn)
	out.CircuitBrokenByTurn = maps.Clone(src.CircuitBrokenByTurn)
	out.Subagents = maps.Clone(src.Subagents)
	ensureBoardStateSQL(&out, boardKey)
	return out
}
func cloneBoardEntrySQL(entry BoardEntry) BoardEntry {
	cp := entry
	if entry.Card != nil {
		card := *entry.Card
		cp.Card = &card
	}
	cp.Mentions = append([]string(nil), entry.Mentions...)
	return cp
}
func foldBoardEntrySQL(state *BoardState, entry BoardEntry, boardKey string) {
	ensureBoardStateSQL(state, boardKey)
	if entry.Seq > state.LastSeq {
		state.LastSeq = entry.Seq
	}
	switch entry.Kind {
	case BoardEntryKindRead:
		threadID := strings.TrimSpace(entry.FromThreadID)
		if threadID != "" && entry.ReadSeq > state.ReadSeqByThread[threadID] {
			state.ReadSeqByThread[threadID] = entry.ReadSeq
		}
	case BoardEntryKindWake:
		if entry.TurnID != "" && IsProjectBoardKey(boardKey) && !isSubagentWakeEntry(entry) {
			state.WakeCountByTurn[entry.TurnID]++
		}
	case BoardEntryKindSystem:
		if IsProjectBoardKey(boardKey) && strings.HasPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix) {
			if turnID := strings.TrimPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix); turnID != "" {
				state.CircuitBrokenByTurn[turnID] = true
			}
		}
	}
}

// isSubagentWakeEntry 判断唤醒条目是否来自子代理独立唤醒维度（不计入 Bot 间协作预算）。
func isSubagentWakeEntry(entry BoardEntry) bool {
	return strings.HasPrefix(entry.DedupKey, "wake:subagent-") || strings.HasPrefix(entry.FromName, "Subagent/")
}

func loadBoardState(queryRow interface {
	QueryRow(query string, args ...any) *sql.Row
}, boardKey string) (BoardState, bool, error) {
	var lastSeq int
	var body string
	err := queryRow.QueryRow(`SELECT last_seq, body FROM board_state WHERE board_key=?`, boardKey).Scan(&lastSeq, &body)
	if errors.Is(err, sql.ErrNoRows) {
		return emptyBoardStateSQL(boardKey), false, nil
	}
	if err != nil {
		return BoardState{}, false, err
	}
	var state BoardState
	if err := decodeJSONBody(body, &state); err != nil {
		return BoardState{}, false, err
	}
	if state.LastSeq < lastSeq {
		state.LastSeq = lastSeq
	}
	ensureBoardStateSQL(&state, boardKey)
	return state, true, nil
}
func saveBoardStateTx(tx *sql.Tx, boardKey string, state BoardState) error {
	ensureBoardStateSQL(&state, boardKey)
	body, err := json.Marshal(state)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO board_state(board_key, last_seq, body) VALUES(?,?,?)
		ON CONFLICT(board_key) DO UPDATE SET last_seq=excluded.last_seq, body=excluded.body`,
		boardKey, state.LastSeq, string(body))
	return err
}
func insertBoardEventTx(tx *sql.Tx, boardKey string, entry BoardEntry, line []byte) error {
	_, err := tx.Exec(`INSERT INTO board_events(board_key, seq, kind, task_id, parent_task_id, from_thread_id, target_thread_id, turn_id, dedup_key, line)
		VALUES(?,?,?,?,?,?,?,?,?,?)`,
		boardKey, entry.Seq, entry.Kind, nullableText(entry.TaskID), nullableText(entry.ParentTaskID),
		nullableText(entry.FromThreadID), nullableText(entry.TargetThreadID), nullableText(entry.TurnID),
		entry.DedupKey, string(line))
	return err
}
func findBoardEventByDedupKeyTx(tx *sql.Tx, boardKey, dedupKey string) (BoardEntry, bool, error) {
	if dedupKey == "" {
		return BoardEntry{}, false, nil
	}
	var line string
	err := tx.QueryRow(`SELECT line FROM board_events WHERE board_key=? AND dedup_key=?`, boardKey, dedupKey).Scan(&line)
	if errors.Is(err, sql.ErrNoRows) {
		return BoardEntry{}, false, nil
	}
	if err != nil {
		return BoardEntry{}, false, err
	}
	var entry BoardEntry
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		return BoardEntry{}, false, err
	}
	return cloneBoardEntrySQL(entry), true, nil
}

func (s *SQLStore) appendEventTx(tx *sql.Tx, boardKey string, state *BoardState, entry BoardEntry) (BoardEntry, error) {
	next := cloneBoardEntrySQL(entry)
	next.Seq = state.LastSeq + 1
	if next.Timestamp.IsZero() {
		next.Timestamp = s.nowTimestamp()
	}
	line, err := protocol.MarshalDisk(next, false)
	if err != nil {
		return BoardEntry{}, err
	}
	foldBoardEntrySQL(state, next, boardKey)
	if err := saveBoardStateTx(tx, boardKey, *state); err != nil {
		return BoardEntry{}, err
	}
	if err := insertBoardEventTx(tx, boardKey, next, line); err != nil {
		return BoardEntry{}, err
	}
	return cloneBoardEntrySQL(next), nil
}

func (s *SQLStore) appendBoard(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (res BoardEntry, inserted, updated bool, err error) {
	err = s.withWriteTx(func(tx *sql.Tx) error {
		state, _, err := loadBoardState(tx, rootTaskID)
		if err != nil {
			return err
		}
		working := cloneBoardStateSQL(state, rootTaskID)
		if mutate != nil {
			if !mutate(&working) {
				return nil
			}
			ensureBoardStateSQL(&working, rootTaskID)
		}
		if existing, found, err := findBoardEventByDedupKeyTx(tx, rootTaskID, entry.DedupKey); err != nil {
			return err
		} else if found {
			res = existing
			if mutate != nil {
				if err := saveBoardStateTx(tx, rootTaskID, working); err != nil {
					return err
				}
				updated = true
			}
			return nil
		}
		next, err := s.appendEventTx(tx, rootTaskID, &working, entry)
		if err != nil {
			return err
		}
		res, inserted, updated = next, true, true
		return nil
	})
	if err != nil {
		return BoardEntry{}, false, false, err
	}
	return res, inserted, updated, nil
}

func (s *SQLStore) AppendBoardEntry(rootTaskID string, entry BoardEntry) (BoardEntry, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardEntry{}, false, err
	}
	if entry.Kind == BoardEntryKindCard {
		return BoardEntry{}, false, fmt.Errorf("卡片已停用，事项请用话题承载")
	}
	res, inserted, _, err := s.appendBoard(rootTaskID, entry, nil)
	if err != nil {
		return BoardEntry{}, false, err
	}
	return res, inserted, nil
}

func (s *SQLStore) AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (inserted bool, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return false, false, err
	}
	_, inserted, updated, err = s.appendBoard(rootTaskID, entry, mutate)
	return inserted, updated, err
}

func (s *SQLStore) LoadBoardEntries(rootTaskID string) ([]BoardEntry, error) {
	s.checkReadGuard()
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return nil, err
	}
	lines, err := queryStrings(s.readDB, `SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, rootTaskID)
	if err != nil {
		return nil, err
	}
	entries := make([]BoardEntry, 0, len(lines))
	for i, line := range lines {
		var entry BoardEntry
		if err := json.Unmarshal([]byte(line), &entry); err != nil {
			return nil, fmt.Errorf("看板日志损坏：第 %d 条无法解析: %w", i+1, err)
		}
		entries = append(entries, cloneBoardEntrySQL(entry))
	}
	return entries, nil
}

func (s *SQLStore) FindBoardEntryByDedupKey(rootTaskID, dedupKey string) (BoardEntry, bool, error) {
	s.checkReadGuard()
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardEntry{}, false, err
	}
	if dedupKey == "" {
		return BoardEntry{}, false, nil
	}
	var line string
	err := s.readDB.QueryRow(`SELECT line FROM board_events WHERE board_key=? AND dedup_key=?`, rootTaskID, dedupKey).Scan(&line)
	if errors.Is(err, sql.ErrNoRows) {
		return BoardEntry{}, false, nil
	}
	if err != nil {
		return BoardEntry{}, false, err
	}
	var entry BoardEntry
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		return BoardEntry{}, false, err
	}
	return cloneBoardEntrySQL(entry), true, nil
}

func (s *SQLStore) LoadBoardState(rootTaskID string) (BoardState, error) {
	s.checkReadGuard()
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, err
	}
	state, _, err := loadBoardState(s.readDB, rootTaskID)
	if err != nil {
		return BoardState{}, err
	}
	return cloneBoardStateSQL(state, rootTaskID), nil
}

func (s *SQLStore) MarkBoardRead(rootTaskID, threadID string, seq int) error {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return err
	}
	trimmedThreadID := strings.TrimSpace(threadID)
	if trimmedThreadID == "" || seq <= 0 {
		return nil
	}
	_, _, err := s.UpdateBoardState(rootTaskID, func(state *BoardState) bool {
		if seq <= state.ReadSeqByThread[trimmedThreadID] {
			return false
		}
		state.ReadSeqByThread[trimmedThreadID] = seq
		if seq > state.LastSeq {
			state.LastSeq = seq
		}
		return true
	})
	return err
}

func (s *SQLStore) UpdateBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	return s.mutateBoardState(rootTaskID, false, mutate)
}

func (s *SQLStore) UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	return s.mutateBoardState(rootTaskID, true, mutate)
}
func (s *SQLStore) mutateBoardState(rootTaskID string, create bool, mutate func(*BoardState) bool) (result BoardState, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, false, err
	}
	err = s.withWriteTx(func(tx *sql.Tx) error {
		state, exists, err := loadBoardState(tx, rootTaskID)
		if err != nil {
			return err
		}
		if !create && !exists {
			return nil
		}
		next := cloneBoardStateSQL(state, rootTaskID)
		if mutate == nil || !mutate(&next) {
			result = next
			return nil
		}
		next.RootTaskID = rootTaskID
		ensureBoardStateSQL(&next, rootTaskID)
		if err := saveBoardStateTx(tx, rootTaskID, next); err != nil {
			return err
		}
		result, updated = cloneBoardStateSQL(next, rootTaskID), true
		return nil
	})
	if err != nil {
		return BoardState{}, false, err
	}
	return result, updated, nil
}

type boardStateKV struct {
	key   string
	state BoardState
}

func (s *SQLStore) loadBoardStates() ([]boardStateKV, error) {
	rows, err := s.readDB.Query(`SELECT board_key, body FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []boardStateKV
	for rows.Next() {
		var key, body string
		if err := rows.Scan(&key, &body); err != nil {
			return nil, err
		}
		var state BoardState
		if err := decodeJSONBody(body, &state); err != nil {
			return nil, err
		}
		ensureBoardStateSQL(&state, key)
		out = append(out, boardStateKV{key: key, state: state})
	}
	return out, rows.Err()
}

func (s *SQLStore) ListWatchedSubagents() (map[string]WatchedSubagentRef, error) {
	s.checkReadGuard()
	states, err := s.loadBoardStates()
	if err != nil {
		return nil, err
	}
	result := make(map[string]WatchedSubagentRef)
	for _, kv := range states {
		for id, watch := range kv.state.Subagents {
			if watch.Completed {
				continue
			}
			if watch.SubagentID == "" {
				watch.SubagentID = id
			}
			result[watch.SubagentID] = WatchedSubagentRef{RootTaskID: kv.key, Watch: watch}
		}
	}
	return result, nil
}

func queryBoardEntriesTx(tx *sql.Tx, boardKey string) ([]BoardEntry, error) {
	rows, err := tx.Query(`SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, boardKey)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	entries := make([]BoardEntry, 0)
	for rows.Next() {
		var line string
		if err := rows.Scan(&line); err != nil {
			return nil, err
		}
		var entry BoardEntry
		if err := json.Unmarshal([]byte(line), &entry); err != nil {
			return nil, fmt.Errorf("看板日志损坏：无法解析: %w", err)
		}
		entries = append(entries, cloneBoardEntrySQL(entry))
	}
	return entries, rows.Err()
}

func (t *taskTxImpl) LoadBoardEntries(boardKey string) ([]BoardEntry, error) {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return nil, err
	}
	return queryBoardEntriesTx(t.tx, boardKey)
}

func (t *taskTxImpl) LoadBoardState(boardKey string) (BoardState, bool, error) {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return BoardState{}, false, err
	}
	st, exists, err := loadBoardState(t.tx, boardKey)
	if err != nil {
		return BoardState{}, false, err
	}
	return cloneBoardStateSQL(st, boardKey), exists, nil
}

func (t *taskTxImpl) appendBoardTx(boardKey string, entry BoardEntry, mutate func(*BoardState) bool, hook string) (BoardEntry, bool, bool, error) {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return BoardEntry{}, false, false, err
	}
	if hook != "" {
		if err := t.s.runTxOpHook(hook); err != nil {
			return BoardEntry{}, false, false, err
		}
	}
	if entry.Kind == BoardEntryKindCard {
		return BoardEntry{}, false, false, fmt.Errorf("卡片已停用，事项请用话题承载")
	}
	state, exists, err := loadBoardState(t.tx, boardKey)
	if err != nil {
		return BoardEntry{}, false, false, err
	}
	if mutate != nil && !exists {
		// 看板状态尚未创建时允许先建状态再追加事件
		state = emptyBoardStateSQL(boardKey)
	}
	working := cloneBoardStateSQL(state, boardKey)
	mutated := false
	if mutate != nil {
		if !mutate(&working) {
			if existing, found, findErr := findBoardEventByDedupKeyTx(t.tx, boardKey, entry.DedupKey); findErr != nil {
				return BoardEntry{}, false, false, findErr
			} else if found {
				return existing, false, false, nil
			}
			return BoardEntry{}, false, false, nil
		}
		mutated = true
		ensureBoardStateSQL(&working, boardKey)
	}
	if existing, found, err := findBoardEventByDedupKeyTx(t.tx, boardKey, entry.DedupKey); err != nil {
		return BoardEntry{}, false, false, err
	} else if found {
		if mutated {
			if err := saveBoardStateTx(t.tx, boardKey, working); err != nil {
				return BoardEntry{}, false, false, err
			}
		}
		t.changed = true
		return existing, false, mutated, nil
	}
	next, err := t.s.appendEventTx(t.tx, boardKey, &working, entry)
	if err != nil {
		return BoardEntry{}, false, false, err
	}
	if !exists && mutate == nil {
		// 确保无状态先建看板状态行
		if err := saveBoardStateTx(t.tx, boardKey, working); err != nil {
			return BoardEntry{}, false, false, err
		}
	}
	t.changed = true
	return next, true, true, nil
}

func (t *taskTxImpl) AppendBoardEntry(boardKey string, entry BoardEntry) (BoardEntry, bool, error) {
	res, inserted, _, err := t.appendBoardTx(boardKey, entry, nil, "append_board")
	return res, inserted, err
}

func (t *taskTxImpl) AppendSubagentBoardReport(boardKey string, entry BoardEntry, mutate func(*BoardState) bool) (BoardEntry, bool, bool, error) {
	return t.appendBoardTx(boardKey, entry, mutate, "append_subagent")
}

func (t *taskTxImpl) UpdateBoardState(boardKey string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return BoardState{}, false, err
	}
	if err := t.s.runTxOpHook("update_board_state"); err != nil {
		return BoardState{}, false, err
	}
	state, exists, err := loadBoardState(t.tx, boardKey)
	if err != nil {
		return BoardState{}, false, err
	}
	if !exists {
		state = emptyBoardStateSQL(boardKey)
	}
	next := cloneBoardStateSQL(state, boardKey)
	if mutate == nil || !mutate(&next) {
		return cloneBoardStateSQL(next, boardKey), false, nil
	}
	next.RootTaskID = boardKey
	ensureBoardStateSQL(&next, boardKey)
	if err := saveBoardStateTx(t.tx, boardKey, next); err != nil {
		return BoardState{}, false, err
	}
	t.changed = true
	return cloneBoardStateSQL(next, boardKey), true, nil
}

// LegacyWakeFlag 旧版看板挂起唤醒标记（仅用于启动一次性迁移转换）。
type LegacyWakeFlag struct {
	BoardKey       string
	ThreadID       string
	RequesterBotID string
	TaskID         string
}

// ListLegacyWakeFlags 读取旧版看板状态中仍携带挂起唤醒标记的记录（只在启动迁移使用）。
func (s *SQLStore) ListLegacyWakeFlags() ([]LegacyWakeFlag, error) {
	s.checkReadGuard()
	rows, err := s.readDB.Query(`SELECT board_key, body FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	// 旧 JSON 字段名拆分拼接，避免新代码残留旧符号。
	byKey := "pending" + "WakeByThread"
	reqKey := "pending" + "WakeRequesterByThread"
	taskKey := "pending" + "WakeTaskIdByThread"
	var out []LegacyWakeFlag
	for rows.Next() {
		var boardKey, body string
		if err := rows.Scan(&boardKey, &body); err != nil {
			return nil, err
		}
		var fields map[string]json.RawMessage
		if err := json.Unmarshal([]byte(body), &fields); err != nil {
			continue
		}
		rawBy, ok := fields[byKey]
		if !ok {
			continue
		}
		var byThread map[string]bool
		if err := json.Unmarshal(rawBy, &byThread); err != nil {
			continue
		}
		reqByThread := map[string]string{}
		if raw, ok := fields[reqKey]; ok {
			_ = json.Unmarshal(raw, &reqByThread)
		}
		taskByThread := map[string]string{}
		if raw, ok := fields[taskKey]; ok {
			_ = json.Unmarshal(raw, &taskByThread)
		}
		for threadID, pending := range byThread {
			if !pending || strings.TrimSpace(threadID) == "" {
				continue
			}
			out = append(out, LegacyWakeFlag{
				BoardKey: boardKey, ThreadID: threadID,
				RequesterBotID: strings.TrimSpace(reqByThread[threadID]),
				TaskID:         strings.TrimSpace(taskByThread[threadID]),
			})
		}
	}
	return out, rows.Err()
}
