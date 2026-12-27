package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 看板 SQL 实现共用辅助（类型复用 legacyjson 别名，行为与旧 JSON 文件实现保持一致）。

func isProjectBoardKeySQL(boardKey string) bool {
	return strings.HasPrefix(boardKey, protocol.ProjectIDPrefix)
}

func isSafeBoardNameSQL(name string) bool {
	if name == "" || name == "." || name == ".." {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !isAlphaNum && c != '-' && c != '_' {
			return false
		}
	}
	return true
}

func (s *SQLStore) boardDirSQL(boardKey string) string {
	if isProjectBoardKeySQL(boardKey) {
		return filepath.Join(s.projectsDir, boardKey)
	}
	return filepath.Join(s.botsSharedDir, boardKey)
}

// BoardFilePath 返回指定协作板 board.jsonl 的绝对路径（不创建目录）。
func (s *SQLStore) BoardFilePath(rootTaskID string) string {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return ""
	}
	return filepath.Join(s.boardDirSQL(rootTaskID), BoardEntriesFileName)
}

// BoardExists 判断指定协作板在数据库中是否存在状态或事件（不创建目录）。
func (s *SQLStore) BoardExists(rootTaskID string) bool {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return false
	}
	var one int
	err := s.readDB.QueryRow(`SELECT 1 FROM board_state WHERE board_key=?`, rootTaskID).Scan(&one)
	if err == nil {
		return true
	}
	err = s.readDB.QueryRow(`SELECT 1 FROM board_events WHERE board_key=? LIMIT 1`, rootTaskID).Scan(&one)
	return err == nil
}

// SubagentDeliverablePath 返回指定异步子代理可选交付文件的绝对路径。
func (s *SQLStore) SubagentDeliverablePath(rootTaskID, subagentID string) string {
	if ValidateBoardRootTaskID(rootTaskID) != nil || !isSafeBoardNameSQL(subagentID) {
		return ""
	}
	return filepath.Join(s.boardDirSQL(rootTaskID), subagentDeliverableFilePrefix+subagentID+subagentDeliverableFileSuffix)
}

// EnsureBoardDir 确保指定协作板目录存在。
func (s *SQLStore) EnsureBoardDir(rootTaskID string) error {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return err
	}
	return os.MkdirAll(s.boardDirSQL(rootTaskID), storeDirPerm)
}

const (
	// subagentDeliverableFilePrefix 异步子代理可选交付文件名前缀。
	subagentDeliverableFilePrefix = "subagent-"
	// subagentDeliverableFileSuffix 异步子代理可选交付文件名后缀。
	subagentDeliverableFileSuffix = ".md"
)

func emptyBoardStateSQL(boardKey string) BoardState {
	return BoardState{
		RootTaskID:                   boardKey,
		ReadSeqByThread:              map[string]int{},
		PendingWakeByThread:          map[string]bool{},
		PendingWakeRequesterByThread: map[string]string{},
		PendingWakeTaskIDByThread:    map[string]string{},
		WakeCountByTurn:              map[string]int{},
		CircuitBrokenByTurn:          map[string]bool{},
	}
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
	if st.PendingWakeByThread == nil {
		st.PendingWakeByThread = map[string]bool{}
	}
	if st.PendingWakeRequesterByThread == nil {
		st.PendingWakeRequesterByThread = map[string]string{}
	}
	if st.PendingWakeTaskIDByThread == nil {
		st.PendingWakeTaskIDByThread = map[string]string{}
	}
}

func cloneBoardStateSQL(src BoardState, boardKey string) BoardState {
	out := src
	out.RootTaskID = boardKey
	out.ReadSeqByThread = cloneMapSQL(src.ReadSeqByThread)
	out.WakeCountByTurn = cloneMapSQL(src.WakeCountByTurn)
	out.CircuitBrokenByTurn = cloneMapSQL(src.CircuitBrokenByTurn)
	out.PendingWakeByThread = cloneMapSQL(src.PendingWakeByThread)
	out.PendingWakeRequesterByThread = cloneMapSQL(src.PendingWakeRequesterByThread)
	out.PendingWakeTaskIDByThread = cloneMapSQL(src.PendingWakeTaskIDByThread)
	out.Subagents = cloneMapSQL(src.Subagents)
	return out
}

func cloneMapSQL[K comparable, V any](in map[K]V) map[K]V {
	out := make(map[K]V, len(in))
	for k, v := range in {
		out[k] = v
	}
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
		if entry.TurnID != "" && isProjectBoardKeySQL(boardKey) {
			state.WakeCountByTurn[entry.TurnID]++
		}
	case BoardEntryKindSystem:
		if isProjectBoardKeySQL(boardKey) && strings.HasPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix) {
			turnID := strings.TrimPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix)
			if turnID != "" {
				state.CircuitBrokenByTurn[turnID] = true
			}
		}
	}
}

// loadBoardStateTx 读取看板状态与事件尾号；板不存在时返回初始化空状态。
func loadBoardStateTx(tx *sql.Tx, boardKey string) (BoardState, int, bool, error) {
	var lastSeq, tailSeq int
	var body string
	err := tx.QueryRow(`SELECT last_seq, event_tail_seq, body FROM board_state WHERE board_key=?`, boardKey).Scan(&lastSeq, &tailSeq, &body)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return emptyBoardStateSQL(boardKey), 0, false, nil
		}
		return BoardState{}, 0, false, err
	}
	var state BoardState
	if err := decodeJSONBody(body, &state); err != nil {
		return BoardState{}, 0, false, err
	}
	if state.LastSeq < lastSeq {
		state.LastSeq = lastSeq
	}
	ensureBoardStateSQL(&state, boardKey)
	return state, tailSeq, true, nil
}

func saveBoardStateTx(tx *sql.Tx, boardKey string, state BoardState, tailSeq int) error {
	ensureBoardStateSQL(&state, boardKey)
	body, err := json.Marshal(state)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO board_state(board_key, last_seq, event_tail_seq, body) VALUES(?,?,?,?)
		ON CONFLICT(board_key) DO UPDATE SET last_seq=excluded.last_seq, event_tail_seq=excluded.event_tail_seq, body=excluded.body`,
		boardKey, state.LastSeq, tailSeq, string(body))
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
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return BoardEntry{}, false, nil
		}
		return BoardEntry{}, false, err
	}
	var entry BoardEntry
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		return BoardEntry{}, false, err
	}
	return cloneBoardEntrySQL(entry), true, nil
}

// AppendBoardEntry 在单事务内完成去重、分配 seq、写 board_events 与 fold 更新 board_state。
func (s *SQLStore) AppendBoardEntry(rootTaskID string, entry BoardEntry) (BoardEntry, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardEntry{}, false, err
	}
	if entry.Kind == BoardEntryKindCard {
		return BoardEntry{}, false, fmt.Errorf("卡片已停用，事项请用话题承载")
	}
	var result BoardEntry
	var inserted bool
	err := s.withWriteTx(func(tx *sql.Tx) error {
		state, tailSeq, _, err := loadBoardStateTx(tx, rootTaskID)
		if err != nil {
			return err
		}
		if existing, found, err := findBoardEventByDedupKeyTx(tx, rootTaskID, entry.DedupKey); err != nil {
			return err
		} else if found {
			result = existing
			inserted = false
			return nil
		}
		next := cloneBoardEntrySQL(entry)
		maxSeq := state.LastSeq
		if tailSeq > maxSeq {
			maxSeq = tailSeq
		}
		next.Seq = maxSeq + 1
		if next.Timestamp.IsZero() {
			next.Timestamp = s.nowTimestamp()
		}
		line, err := protocol.MarshalDisk(next, false)
		if err != nil {
			return err
		}
		foldBoardEntrySQL(&state, next, rootTaskID)
		newTail := tailSeq
		if next.Seq > newTail {
			newTail = next.Seq
		}
		if err := saveBoardStateTx(tx, rootTaskID, state, newTail); err != nil {
			return err
		}
		if err := insertBoardEventTx(tx, rootTaskID, next, line); err != nil {
			return err
		}
		result = cloneBoardEntrySQL(next)
		inserted = true
		return nil
	})
	if err != nil {
		return BoardEntry{}, false, err
	}
	return result, inserted, nil
}

// AppendSubagentBoardReport 单事务内去重追加子代理汇报条目并推进 watch 状态。
func (s *SQLStore) AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (inserted bool, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return false, false, err
	}
	err = s.withWriteTx(func(tx *sql.Tx) error {
		state, tailSeq, _, err := loadBoardStateTx(tx, rootTaskID)
		if err != nil {
			return err
		}
		working := cloneBoardStateSQL(state, rootTaskID)
		if mutate == nil || !mutate(&working) {
			return nil
		}
		ensureBoardStateSQL(&working, rootTaskID)
		if existing, found, err := findBoardEventByDedupKeyTx(tx, rootTaskID, entry.DedupKey); err != nil {
			return err
		} else if found {
			_ = existing
			if err := saveBoardStateTx(tx, rootTaskID, working, tailSeq); err != nil {
				return err
			}
			updated = true
			return nil
		}
		next := cloneBoardEntrySQL(entry)
		maxSeq := working.LastSeq
		if tailSeq > maxSeq {
			maxSeq = tailSeq
		}
		next.Seq = maxSeq + 1
		if next.Timestamp.IsZero() {
			next.Timestamp = s.nowTimestamp()
		}
		line, err := protocol.MarshalDisk(next, false)
		if err != nil {
			return err
		}
		foldBoardEntrySQL(&working, next, rootTaskID)
		newTail := tailSeq
		if next.Seq > newTail {
			newTail = next.Seq
		}
		if err := saveBoardStateTx(tx, rootTaskID, working, newTail); err != nil {
			return err
		}
		if err := insertBoardEventTx(tx, rootTaskID, next, line); err != nil {
			return err
		}
		inserted = true
		updated = true
		return nil
	})
	if err != nil {
		return false, false, err
	}
	return inserted, updated, nil
}

// LoadBoardEntries 读取指定协作板全部合法条目（按 seq 升序）。
func (s *SQLStore) LoadBoardEntries(rootTaskID string) ([]BoardEntry, error) {
	if err := s.checkTxReentry(); err != nil {
		return nil, err
	}
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return nil, err
	}
	rows, err := s.readDB.Query(`SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, rootTaskID)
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
			return nil, fmt.Errorf("看板日志损坏：第 %d 条无法解析: %w", len(entries)+1, err)
		}
		entries = append(entries, cloneBoardEntrySQL(entry))
	}
	return entries, rows.Err()
}

// FindBoardEntryByDedupKey 按去重键查找看板条目。
func (s *SQLStore) FindBoardEntryByDedupKey(rootTaskID, dedupKey string) (BoardEntry, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardEntry{}, false, err
	}
	if dedupKey == "" {
		return BoardEntry{}, false, nil
	}
	var line string
	err := s.readDB.QueryRow(`SELECT line FROM board_events WHERE board_key=? AND dedup_key=?`, rootTaskID, dedupKey).Scan(&line)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return BoardEntry{}, false, nil
		}
		return BoardEntry{}, false, err
	}
	var entry BoardEntry
	if err := json.Unmarshal([]byte(line), &entry); err != nil {
		return BoardEntry{}, false, err
	}
	return cloneBoardEntrySQL(entry), true, nil
}

// LoadBoardState 读取指定协作板状态；不存在时返回初始化空状态。
func (s *SQLStore) LoadBoardState(rootTaskID string) (BoardState, error) {
	if err := s.checkTxReentry(); err != nil {
		return BoardState{}, err
	}
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, err
	}
	var lastSeq, tailSeq int
	var body string
	err := s.readDB.QueryRow(`SELECT last_seq, event_tail_seq, body FROM board_state WHERE board_key=?`, rootTaskID).Scan(&lastSeq, &tailSeq, &body)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return emptyBoardStateSQL(rootTaskID), nil
		}
		return BoardState{}, err
	}
	var state BoardState
	if err := decodeJSONBody(body, &state); err != nil {
		return BoardState{}, err
	}
	if state.LastSeq < lastSeq {
		state.LastSeq = lastSeq
	}
	ensureBoardStateSQL(&state, rootTaskID)
	return cloneBoardStateSQL(state, rootTaskID), nil
}

// MarkBoardRead 单调推进话题在指定协作板上的已读水位（板不存在时静默跳过）。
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

// UpdateBoardState 原子修改已存在协作板的元数据（板不存在或 mutate 返回 false 时放弃写入）。
func (s *SQLStore) UpdateBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	return s.mutateBoardState(rootTaskID, false, mutate)
}

// UpsertBoardState 原子修改元数据，板不存在时可创建。
func (s *SQLStore) UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	return s.mutateBoardState(rootTaskID, true, mutate)
}

func (s *SQLStore) mutateBoardState(rootTaskID string, create bool, mutate func(*BoardState) bool) (result BoardState, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, false, err
	}
	err = s.withWriteTx(func(tx *sql.Tx) error {
		state, tailSeq, exists, err := loadBoardStateTx(tx, rootTaskID)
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
		if err := saveBoardStateTx(tx, rootTaskID, next, tailSeq); err != nil {
			return err
		}
		result = cloneBoardStateSQL(next, rootTaskID)
		updated = true
		return nil
	})
	if err != nil {
		return BoardState{}, false, err
	}
	return result, updated, nil
}

// ListPendingBoardsForThread 返回待唤醒指定话题的协作板 board_key 列表（按字典序）。
func (s *SQLStore) ListPendingBoardsForThread(threadID string) ([]string, error) {
	trimmedThreadID := strings.TrimSpace(threadID)
	if trimmedThreadID == "" {
		return nil, nil
	}
	rows, err := s.readDB.Query(`SELECT board_key, body FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var pending []string
	for rows.Next() {
		var key, body string
		if err := rows.Scan(&key, &body); err != nil {
			return nil, err
		}
		var state BoardState
		if err := decodeJSONBody(body, &state); err != nil {
			return nil, err
		}
		if state.PendingWakeByThread[trimmedThreadID] {
			pending = append(pending, key)
		}
	}
	return pending, rows.Err()
}

// ListWatchedSubagents 返回所有尚未完成清理的异步编码子代理追踪记录。
func (s *SQLStore) ListWatchedSubagents() (map[string]WatchedSubagentRef, error) {
	rows, err := s.readDB.Query(`SELECT board_key, body FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make(map[string]WatchedSubagentRef)
	for rows.Next() {
		var key, body string
		if err := rows.Scan(&key, &body); err != nil {
			return nil, err
		}
		var state BoardState
		if err := decodeJSONBody(body, &state); err != nil {
			return nil, err
		}
		for id, watch := range state.Subagents {
			if watch.Completed {
				continue
			}
			if watch.SubagentID == "" {
				watch.SubagentID = id
			}
			result[watch.SubagentID] = WatchedSubagentRef{RootTaskID: key, Watch: watch}
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return result, nil
}
