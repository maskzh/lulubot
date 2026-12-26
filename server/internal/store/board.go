package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 共享协作板文件名与条目类型常量。
const (
	// BoardEntriesFileName 共享协作板 append-only 消息日志文件名。
	BoardEntriesFileName = "board.jsonl"
	// BoardStateFileName 共享协作板状态文件名（记录最新 seq、唤醒计数与各 Bot 已读水位）。
	BoardStateFileName = "board-state.json"
	// BoardEntryKindRoot 根任务原始请求条目类型。
	BoardEntryKindRoot = "root"
	// BoardEntryKindDispatch Bot 间派单消息条目类型。
	BoardEntryKindDispatch = "dispatch"
	// BoardEntryKindReply Bot 任务回复或补充回复条目类型。
	BoardEntryKindReply = "reply"
	// BoardEntryKindFeedback 用户通过引用历史消息追加的反馈条目类型。
	BoardEntryKindFeedback = "feedback"
	// BoardEntryKindSubagent 异步编码子代理汇报（完成/阻塞/退出）条目类型。
	BoardEntryKindSubagent = "subagent"
	// BoardEntryKindSystem 引擎写入的系统状态/熔断条目类型。
	BoardEntryKindSystem = "system"
	// subagentDeliverableFilePrefix 异步子代理可选交付文件名前缀。
	subagentDeliverableFilePrefix = "subagent-"
	// subagentDeliverableFileSuffix 异步子代理可选交付文件名后缀。
	subagentDeliverableFileSuffix = ".md"
)

// ErrInvalidBoardRootTaskID 表示共享协作板的根任务 ID 不合法（存在路径穿越或非法字符风险）。
var ErrInvalidBoardRootTaskID = errors.New("非法的协作板根任务 ID")

// BoardEntry 共享协作板中的单条不可变消息记录（board.jsonl 一行一条）。
type BoardEntry struct {
	Seq          int                `json:"seq"`
	Timestamp    protocol.Timestamp `json:"ts"`
	Kind         string             `json:"kind"`
	TaskID       string             `json:"taskId"`
	ParentTaskID string             `json:"parentTaskId,omitempty"`
	FromBotID    string             `json:"fromBotId,omitempty"`
	FromName     string             `json:"fromName"`
	TargetBotID  string             `json:"targetBotId,omitempty"`
	TargetName   string             `json:"targetName,omitempty"`
	Mentions     []string           `json:"mentions,omitempty"`
	Text         string             `json:"text"`
	Depth        int                `json:"depth,omitempty"`
	DedupKey     string             `json:"dedupKey,omitempty"`
}

// SubagentWatch 绑定到共享协作板的异步编码子代理追踪记录。
type SubagentWatch struct {
	SubagentID          string `json:"subagentId"`
	OwnerBotID          string `json:"ownerBotId"`
	ParentThreadID      string `json:"parentThreadId,omitempty"`
	AgentID             string `json:"agentId"`
	CWD                 string `json:"cwd"`
	ParentTaskID        string `json:"parentTaskId,omitempty"`
	AwaitTurnAfter      int    `json:"awaitTurnAfter"`
	LastReportedTurn    int    `json:"lastReportedTurn,omitempty"`
	LastBlockedNotified bool   `json:"lastBlockedNotified,omitempty"`
	Completed           bool   `json:"completed,omitempty"`
	// DeliverablePath 可选交付文件绝对路径（子代理可将精简最终结论写入共享板目录）。
	DeliverablePath string `json:"deliverablePath,omitempty"`
	// LastReportedFileModNano 上次汇报采用的交付文件修改时间（UnixNano，防止多轮重复读取旧内容）。
	LastReportedFileModNano int64 `json:"lastReportedFileModNano,omitempty"`
	// Starting 表示已持久化登记启动意图但尚未完成首条任务投递。
	Starting bool `json:"starting,omitempty"`
	// StartedAt 登记启动意图的时间，用于判定启动中途崩溃后的残留登记。
	StartedAt *protocol.Timestamp `json:"startedAt,omitempty"`
	// LaunchID 本次启动的唯一标识，用于回滚与转正时防止旧快照误删或误改新登记。
	LaunchID string `json:"launchId,omitempty"`
	// Stopping 表示已记录停止意图，后台扫描不再发自然退出通知，等待确认终端停止后注销。
	Stopping bool `json:"stopping,omitempty"`
}

// WatchedSubagentRef 聚合扫描得到的活跃异步子代理及其所属协作板 ID。
type WatchedSubagentRef struct {
	RootTaskID string
	Watch      SubagentWatch
}

// BoardState 共享协作板的持久化元数据（board-state.json）。
type BoardState struct {
	RootTaskID                   string                   `json:"rootTaskId"`
	CoordinatorBotID             string                   `json:"coordinatorBotId,omitempty"`
	LastSeq                      int                      `json:"lastSeq"`
	WakeCount                    int                      `json:"wakeCount"`
	CircuitBroken                bool                     `json:"circuitBroken,omitempty"`
	ReadSeqByThread              map[string]int           `json:"readSeqByThread"`
	PendingWakeByThread          map[string]bool          `json:"pendingWakeByThread,omitempty"`
	PendingWakeRequesterByThread map[string]string        `json:"pendingWakeRequesterByThread,omitempty"`
	Subagents                    map[string]SubagentWatch `json:"subagents,omitempty"`
}

// UnmarshalJSON 兼容读取旧版按 Bot 命名的协作板水位字段（默认话题 ID 与 Bot ID 相同，语义直接沿用）。
func (b *BoardState) UnmarshalJSON(data []byte) error {
	type alias BoardState
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	var legacy struct {
		ReadSeqByThread              map[string]int    `json:"readSeqByBot"`
		PendingWakeByThread          map[string]bool   `json:"pendingWakeByBot"`
		PendingWakeRequesterByThread map[string]string `json:"pendingWakeRequesterByBot"`
	}
	if err := json.Unmarshal(data, &legacy); err == nil {
		if len(a.ReadSeqByThread) == 0 && len(legacy.ReadSeqByThread) > 0 {
			a.ReadSeqByThread = legacy.ReadSeqByThread
		}
		if len(a.PendingWakeByThread) == 0 && len(legacy.PendingWakeByThread) > 0 {
			a.PendingWakeByThread = legacy.PendingWakeByThread
		}
		if len(a.PendingWakeRequesterByThread) == 0 && len(legacy.PendingWakeRequesterByThread) > 0 {
			a.PendingWakeRequesterByThread = legacy.PendingWakeRequesterByThread
		}
	}
	*b = BoardState(a)
	return nil
}

// isSafeBoardName 判断名称是否仅包含字母、数字、-、_，用于防止路径穿越。
func isSafeBoardName(name string) bool {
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

// ValidateBoardRootTaskID 校验共享板根任务 ID 仅包含安全字符（字母、数字、-、_），防止路径穿越。
func ValidateBoardRootTaskID(rootTaskID string) error {
	if rootTaskID == "" || rootTaskID == "." || rootTaskID == ".." {
		return ErrInvalidBoardRootTaskID
	}
	if !isSafeBoardName(rootTaskID) {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, rootTaskID)
	}
	return nil
}

func (s *FileStore) boardDir(rootTaskID string) string {
	return filepath.Join(s.botsSharedDir, rootTaskID)
}

// BoardFilePath 返回指定协作板 board.jsonl 的绝对路径（不创建目录）。
func (s *FileStore) BoardFilePath(rootTaskID string) string {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return ""
	}
	return filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName)
}

// BoardExists 判断指定 rootTaskID 对应的共享协作板文件是否已存在（不创建目录）。
func (s *FileStore) BoardExists(rootTaskID string) bool {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return false
	}
	return fileExists(filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName)) ||
		fileExists(s.boardStatePath(rootTaskID))
}

// SubagentDeliverablePath 返回指定异步子代理可选交付文件的绝对路径（位于共享板目录内），参数非法时返回空串。
func (s *FileStore) SubagentDeliverablePath(rootTaskID, subagentID string) string {
	if ValidateBoardRootTaskID(rootTaskID) != nil || !isSafeBoardName(subagentID) {
		return ""
	}
	return filepath.Join(s.boardDir(rootTaskID), subagentDeliverableFilePrefix+subagentID+subagentDeliverableFileSuffix)
}

// EnsureBoardDir 确保指定协作板目录存在，便于子代理在汇报前写入交付文件。
func (s *FileStore) EnsureBoardDir(rootTaskID string) error {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return err
	}
	return os.MkdirAll(s.boardDir(rootTaskID), dirPerm)
}

func (s *FileStore) boardStatePath(rootTaskID string) string {
	return filepath.Join(s.boardDir(rootTaskID), BoardStateFileName)
}

// AppendBoardEntry 在 store 锁内向共享板追加一条记录：
// 首次写入时懒创建目录；若 DedupKey 非空且已存在则幂等返回原条目；否则单调分配 seq 并同步更新状态文件。
func (s *FileStore) AppendBoardEntry(rootTaskID string, entry BoardEntry) (BoardEntry, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardEntry{}, false, err
	}
	var result BoardEntry
	var inserted bool
	err := s.withLock(func() error {
		entries, maxSeq := readBoardEntriesUnlocked(filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName))
		if entry.DedupKey != "" {
			for _, existing := range entries {
				if existing.DedupKey == entry.DedupKey {
					result = existing
					inserted = false
					return nil
				}
			}
		}

		state := readBoardStateUnlocked(s.boardStatePath(rootTaskID), rootTaskID)
		baseSeq := state.LastSeq
		if maxSeq > baseSeq {
			baseSeq = maxSeq
		}
		entry.Seq = baseSeq + 1
		if entry.Timestamp.IsZero() {
			entry.Timestamp = protocol.NowTimestamp()
		}

		dir := s.boardDir(rootTaskID)
		if err := os.MkdirAll(dir, dirPerm); err != nil {
			return err
		}
		line, err := protocol.MarshalDisk(entry, false)
		if err != nil {
			return err
		}
		entriesPath := filepath.Join(dir, BoardEntriesFileName)
		if err := appendJSONLLine(entriesPath, line); err != nil {
			return err
		}

		state.RootTaskID = rootTaskID
		state.LastSeq = entry.Seq
		if state.ReadSeqByThread == nil {
			state.ReadSeqByThread = map[string]int{}
		}
		if err := writeJSONAtomic(s.boardStatePath(rootTaskID), state, true); err != nil {
			return err
		}
		result = entry
		inserted = true
		return nil
	})
	return result, inserted, err
}

// AppendSubagentBoardReport 在同一 store 锁内按 DedupKey 先去重追加子代理汇报条目，再推进 watch 状态。
// mutate 返回 false 时不追加也不推进；条目已存在（上次追加后状态写失败）时跳过追加并继续推进，
// 返回 inserted 表示本次是否首次写入日志，updated 表示状态是否已成功写盘。
func (s *FileStore) AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (inserted bool, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return false, false, err
	}
	err = s.withLock(func() error {
		entriesPath := filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName)
		entries, maxSeq := readBoardEntriesUnlocked(entriesPath)
		state := readBoardStateUnlocked(s.boardStatePath(rootTaskID), rootTaskID)
		if state.ReadSeqByThread == nil {
			state.ReadSeqByThread = map[string]int{}
		}
		if mutate == nil || !mutate(&state) {
			return nil
		}
		exists := false
		if entry.DedupKey != "" {
			for _, existing := range entries {
				if existing.DedupKey == entry.DedupKey {
					exists = true
					break
				}
			}
		}
		if !exists {
			baseSeq := state.LastSeq
			if maxSeq > baseSeq {
				baseSeq = maxSeq
			}
			entry.Seq = baseSeq + 1
			if entry.Timestamp.IsZero() {
				entry.Timestamp = protocol.NowTimestamp()
			}
			dir := s.boardDir(rootTaskID)
			if err := os.MkdirAll(dir, dirPerm); err != nil {
				return err
			}
			line, err := protocol.MarshalDisk(entry, false)
			if err != nil {
				return err
			}
			if err := appendJSONLLine(entriesPath, line); err != nil {
				return err
			}
			state.LastSeq = entry.Seq
		} else if maxSeq > state.LastSeq {
			state.LastSeq = maxSeq
		}
		state.RootTaskID = rootTaskID
		if err := writeJSONAtomic(s.boardStatePath(rootTaskID), state, true); err != nil {
			return err
		}
		inserted = !exists
		updated = true
		return nil
	})
	if err != nil {
		return false, false, err
	}
	return inserted, updated, nil
}

// LoadBoardEntries 读取指定协作板的全部合法条目；文件不存在时返回空切片且不创建目录。
func (s *FileStore) LoadBoardEntries(rootTaskID string) ([]BoardEntry, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return nil, err
	}
	entries, _ := readBoardEntriesUnlocked(filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName))
	return entries, nil
}

// LoadBoardState 读取指定协作板的状态；文件不存在时返回初始化好的空状态且不创建目录。
func (s *FileStore) LoadBoardState(rootTaskID string) (BoardState, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, err
	}
	return readBoardStateUnlocked(s.boardStatePath(rootTaskID), rootTaskID), nil
}

// MarkBoardRead 在 store 锁内单调推进指定话题在该协作板上的已读水位（只增不减；若板目录尚不存在则静默跳过）。
func (s *FileStore) MarkBoardRead(rootTaskID, threadID string, seq int) error {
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

// UpdateBoardState 在 store 锁内原子修改已存在协作板的元数据；板不存在或 mutate 返回 false 时放弃写入。
func (s *FileStore) UpdateBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, false, err
	}
	var result BoardState
	var updated bool
	err := s.withLock(func() error {
		entriesPath := filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName)
		statePath := s.boardStatePath(rootTaskID)
		if !fileExists(entriesPath) && !fileExists(statePath) {
			return nil
		}
		state := readBoardStateUnlocked(statePath, rootTaskID)
		if state.ReadSeqByThread == nil {
			state.ReadSeqByThread = map[string]int{}
		}
		if !mutate(&state) {
			result = state
			return nil
		}
		state.RootTaskID = rootTaskID
		if state.ReadSeqByThread == nil {
			state.ReadSeqByThread = map[string]int{}
		}
		if err := writeJSONAtomic(statePath, state, true); err != nil {
			return err
		}
		result = state
		updated = true
		return nil
	})
	return result, updated, err
}

// UpsertBoardState 在 store 锁内加载或创建协作板状态并原子写盘；板文件尚不存在时会先建目录再写入。
func (s *FileStore) UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, false, err
	}
	var result BoardState
	var updated bool
	err := s.withLock(func() error {
		statePath := s.boardStatePath(rootTaskID)
		state := readBoardStateUnlocked(statePath, rootTaskID)
		if state.ReadSeqByThread == nil {
			state.ReadSeqByThread = map[string]int{}
		}
		if mutate != nil && !mutate(&state) {
			result = state
			return nil
		}
		state.RootTaskID = rootTaskID
		if state.ReadSeqByThread == nil {
			state.ReadSeqByThread = map[string]int{}
		}
		if err := os.MkdirAll(s.boardDir(rootTaskID), dirPerm); err != nil {
			return err
		}
		if err := writeJSONAtomic(statePath, state, true); err != nil {
			return err
		}
		result = state
		updated = true
		return nil
	})
	return result, updated, err
}

// ListPendingBoardsForThread 按目录名有序扫描 bots/shared 下待唤醒指定话题的协作板 rootTaskID 列表。
func (s *FileStore) ListPendingBoardsForThread(threadID string) ([]string, error) {
	trimmedThreadID := strings.TrimSpace(threadID)
	if trimmedThreadID == "" {
		return nil, nil
	}
	dirEntries, err := os.ReadDir(s.botsSharedDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	pending := make([]string, 0)
	for _, de := range dirEntries {
		if !de.IsDir() {
			continue
		}
		rootID := de.Name()
		if ValidateBoardRootTaskID(rootID) != nil {
			continue
		}
		state := readBoardStateUnlocked(s.boardStatePath(rootID), rootID)
		if state.PendingWakeByThread[trimmedThreadID] {
			pending = append(pending, rootID)
		}
	}
	return pending, nil
}

// ListWatchedSubagents 扫描 bots/shared 下所有尚未完成清理的异步编码子代理追踪记录。
func (s *FileStore) ListWatchedSubagents() (map[string]WatchedSubagentRef, error) {
	dirEntries, err := os.ReadDir(s.botsSharedDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return map[string]WatchedSubagentRef{}, nil
		}
		return nil, err
	}
	result := make(map[string]WatchedSubagentRef)
	for _, de := range dirEntries {
		if !de.IsDir() {
			continue
		}
		rootID := de.Name()
		if ValidateBoardRootTaskID(rootID) != nil {
			continue
		}
		state := readBoardStateUnlocked(s.boardStatePath(rootID), rootID)
		for id, watch := range state.Subagents {
			if watch.Completed {
				continue
			}
			if watch.SubagentID == "" {
				watch.SubagentID = id
			}
			result[watch.SubagentID] = WatchedSubagentRef{
				RootTaskID: rootID,
				Watch:      watch,
			}
		}
	}
	return result, nil
}

func readBoardEntriesUnlocked(path string) ([]BoardEntry, int) {
	data, err := os.ReadFile(path)
	if err != nil {
		return []BoardEntry{}, 0
	}
	lines := bytes.Split(data, []byte{'\n'})
	entries := make([]BoardEntry, 0, len(lines))
	maxSeq := 0
	for _, raw := range lines {
		trimmed := bytes.TrimSpace(raw)
		if len(trimmed) == 0 {
			continue
		}
		var entry BoardEntry
		// 容忍尾部半行损坏或单行畸形 JSON，跳过损坏行继续恢复
		if err := json.Unmarshal(trimmed, &entry); err != nil || entry.Seq <= 0 {
			continue
		}
		entries = append(entries, entry)
		if entry.Seq > maxSeq {
			maxSeq = entry.Seq
		}
	}
	return entries, maxSeq
}

func readBoardStateUnlocked(path, rootTaskID string) BoardState {
	empty := BoardState{
		RootTaskID:      rootTaskID,
		ReadSeqByThread: map[string]int{},
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return empty
	}
	var state BoardState
	if err := json.Unmarshal(data, &state); err != nil {
		return empty
	}
	if state.RootTaskID == "" {
		state.RootTaskID = rootTaskID
	}
	if state.ReadSeqByThread == nil {
		state.ReadSeqByThread = map[string]int{}
	}
	return state
}

func appendJSONLLine(path string, line []byte) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, filePerm)
	if err != nil {
		return err
	}
	defer f.Close()

	// 若现有文件末尾存在未换行残片（如崩溃写入半行），先补一个换行再写新条目，避免破坏新行 JSON
	if info, statErr := f.Stat(); statErr == nil && info.Size() > 0 {
		if existing, readErr := os.ReadFile(path); readErr == nil && len(existing) > 0 && existing[len(existing)-1] != '\n' {
			if _, err := f.Write([]byte{'\n'}); err != nil {
				return err
			}
		}
	}
	buf := make([]byte, 0, len(line)+1)
	buf = append(buf, line...)
	buf = append(buf, '\n')
	_, err = f.Write(buf)
	return err
}
