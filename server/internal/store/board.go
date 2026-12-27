package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 共享看板文件名与条目类型常量（项目看板与旧按根任务看板共用同一套日志与状态类型）。
const (
	// BoardEntriesFileName 看板 append-only 消息日志文件名。
	BoardEntriesFileName = "board.jsonl"
	// BoardStateFileName 看板状态缓存/元数据文件名（项目看板派生字段可由日志完整重建）。
	BoardStateFileName = "board-state.json"
	// BoardEntryKindRoot 根任务原始请求条目类型。
	BoardEntryKindRoot = "root"
	// BoardEntryKindDispatch Bot 间派单消息条目类型。
	BoardEntryKindDispatch = "dispatch"
	// BoardEntryKindReply Bot 任务回复或补充回复条目类型。
	BoardEntryKindReply = "reply"
	// BoardEntryKindNote 普通说明或拒绝记录条目类型。
	BoardEntryKindNote = "note"
	// BoardEntryKindCard 卡片创建/更新条目类型（唯一改变卡片投影的条目）。
	BoardEntryKindCard = "card"
	// BoardEntryKindFeedback 用户通过引用历史消息追加的反馈条目类型。
	BoardEntryKindFeedback = "feedback"
	// BoardEntryKindSubagent 异步编码子代理汇报（完成/阻塞/退出）条目类型。
	BoardEntryKindSubagent = "subagent"
	// BoardEntryKindRead 话题已读水位推进条目类型。
	BoardEntryKindRead = "read"
	// BoardEntryKindWake 自动唤醒扣次条目类型。
	BoardEntryKindWake = "wake"
	// BoardEntryKindSystem 引擎写入的系统状态/熔断条目类型。
	BoardEntryKindSystem = "system"
	// subagentDeliverableFilePrefix 异步子代理可选交付文件名前缀。
	subagentDeliverableFilePrefix = "subagent-"
	// subagentDeliverableFileSuffix 异步子代理可选交付文件名后缀。
	subagentDeliverableFileSuffix = ".md"
)

// ErrInvalidBoardRootTaskID 表示看板键不合法（存在路径穿越或非法字符风险）。
var ErrInvalidBoardRootTaskID = errors.New("非法的协作板根任务 ID")

// BoardEntry 共享协作板中的单条不可变消息记录（board.jsonl 一行一条）。
type BoardEntry struct {
	Seq            int                 `json:"seq"`
	Timestamp      protocol.Timestamp  `json:"ts"`
	Kind           string              `json:"kind"`
	TurnID         string              `json:"turnId,omitempty"`
	TaskID         string              `json:"taskId"`
	ParentTaskID   string              `json:"parentTaskId,omitempty"`
	FromBotID      string              `json:"fromBotId,omitempty"`
	FromName       string              `json:"fromName"`
	FromThreadID   string              `json:"fromThreadId,omitempty"`
	TargetBotID    string              `json:"targetBotId,omitempty"`
	TargetName     string              `json:"targetName,omitempty"`
	TargetThreadID string              `json:"targetThreadId,omitempty"`
	Mentions       []string            `json:"mentions,omitempty"`
	Text           string              `json:"text"`
	Card           *protocol.BoardCard `json:"card,omitempty"`
	Depth          int                 `json:"depth,omitempty"`
	ReadSeq        int                 `json:"readSeq,omitempty"`
	DedupKey       string              `json:"dedupKey,omitempty"`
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
	RootTaskID                   string                        `json:"rootTaskId"`
	CoordinatorBotID             string                        `json:"coordinatorBotId,omitempty"`
	LastSeq                      int                           `json:"lastSeq"`
	WakeCount                    int                           `json:"wakeCount"`
	CircuitBroken                bool                          `json:"circuitBroken,omitempty"`
	WakeCountByTurn              map[string]int                `json:"wakeCountByTurn,omitempty"`
	CircuitBrokenByTurn          map[string]bool               `json:"circuitBrokenByTurn,omitempty"`
	ReadSeqByThread              map[string]int                `json:"readSeqByThread"`
	PendingWakeByThread          map[string]bool               `json:"pendingWakeByThread,omitempty"`
	PendingWakeRequesterByThread map[string]string             `json:"pendingWakeRequesterByThread,omitempty"`
	PendingWakeTaskIDByThread    map[string]string             `json:"pendingWakeTaskIdByThread,omitempty"`
	Subagents                    map[string]SubagentWatch      `json:"subagents,omitempty"`
	Cards                        map[string]protocol.BoardCard `json:"cards,omitempty"`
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

type boardCache struct {
	entries []BoardEntry
	state   BoardState
	dedup   map[string]int
}

func emptyBoardState(boardKey string) BoardState {
	return BoardState{
		RootTaskID:                   boardKey,
		ReadSeqByThread:              map[string]int{},
		WakeCountByTurn:              map[string]int{},
		CircuitBrokenByTurn:          map[string]bool{},
		PendingWakeByThread:          map[string]bool{},
		PendingWakeRequesterByThread: map[string]string{},
		PendingWakeTaskIDByThread:    map[string]string{},
		Cards:                        map[string]protocol.BoardCard{},
	}
}

func initMap[K comparable, V any](m *map[K]V) {
	if *m == nil {
		*m = map[K]V{}
	}
}

func (st *BoardState) ensureMaps(boardKey string) {
	if st.RootTaskID == "" {
		st.RootTaskID = boardKey
	}
	initMap(&st.ReadSeqByThread)
	initMap(&st.WakeCountByTurn)
	initMap(&st.CircuitBrokenByTurn)
	initMap(&st.PendingWakeByThread)
	initMap(&st.PendingWakeRequesterByThread)
	initMap(&st.PendingWakeTaskIDByThread)
	initMap(&st.Cards)
}

func cloneMap[K comparable, V any](in map[K]V) map[K]V {
	out := make(map[K]V, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func cloneBoardState(src BoardState, boardKey string) BoardState {
	out := src
	out.RootTaskID = boardKey
	out.ReadSeqByThread = cloneMap(src.ReadSeqByThread)
	out.WakeCountByTurn = cloneMap(src.WakeCountByTurn)
	out.CircuitBrokenByTurn = cloneMap(src.CircuitBrokenByTurn)
	out.PendingWakeByThread = cloneMap(src.PendingWakeByThread)
	out.PendingWakeRequesterByThread = cloneMap(src.PendingWakeRequesterByThread)
	out.PendingWakeTaskIDByThread = cloneMap(src.PendingWakeTaskIDByThread)
	out.Subagents = cloneMap(src.Subagents)
	out.Cards = make(map[string]protocol.BoardCard, len(src.Cards))
	for k, card := range src.Cards {
		cp := card
		cp.Artifacts = append([]string(nil), card.Artifacts...)
		out.Cards[k] = cp
	}
	return out
}

func cloneBoardEntry(entry BoardEntry) BoardEntry {
	cp := entry
	if entry.Card != nil {
		card := *entry.Card
		card.Artifacts = append([]string(nil), entry.Card.Artifacts...)
		cp.Card = &card
	}
	cp.Mentions = append([]string(nil), entry.Mentions...)
	return cp
}

func isProjectBoardKey(boardKey string) bool {
	return strings.HasPrefix(boardKey, protocol.ProjectIDPrefix)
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

func (s *FileStore) boardDir(boardKey string) string {
	if isProjectBoardKey(boardKey) {
		return filepath.Join(s.projectsDir, boardKey)
	}
	return filepath.Join(s.botsSharedDir, boardKey)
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

func readBoardEntriesStrict(path string) ([]BoardEntry, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []BoardEntry{}, nil
		}
		return nil, err
	}
	if len(data) == 0 {
		return []BoardEntry{}, nil
	}
	lines := bytes.Split(data, []byte{'\n'})
	tailUnterminated := len(data) > 0 && data[len(data)-1] != '\n'
	entries := make([]BoardEntry, 0, len(lines))
	cut := -1
	lastValid := false
	for i, raw := range lines {
		trimmed := bytes.TrimSpace(raw)
		if len(trimmed) == 0 {
			continue
		}
		var entry BoardEntry
		if err := json.Unmarshal(trimmed, &entry); err != nil || entry.Seq <= 0 {
			if tailUnterminated && i == len(lines)-1 {
				cut = len(data) - len(raw)
				break
			}
			return nil, fmt.Errorf("看板日志损坏：%s 第 %d 行无法解析", path, i+1)
		}
		entries = append(entries, entry)
		lastValid = tailUnterminated && i == len(lines)-1
	}
	if tailUnterminated && (cut >= 0 || lastValid) {
		if cut < 0 {
			cut = len(data)
		}
		f, err := os.OpenFile(path, os.O_WRONLY, filePerm)
		if err != nil {
			return nil, err
		}
		if cut < len(data) {
			err = f.Truncate(int64(cut))
		} else {
			_, err = f.WriteAt([]byte{'\n'}, int64(cut))
		}
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return nil, err
		}
	}
	return entries, nil
}

func foldBoardEntry(state *BoardState, entry BoardEntry, boardKey string) {
	state.ensureMaps(boardKey)
	if entry.Seq > state.LastSeq {
		state.LastSeq = entry.Seq
	}
	switch entry.Kind {
	case BoardEntryKindCard:
		if entry.Card != nil && entry.Card.ID != "" {
			cp := *entry.Card
			cp.Artifacts = append([]string(nil), entry.Card.Artifacts...)
			// 说明与更新时间只由卡片日志条目派生，覆盖 Agent 传入值，保证回放可重建
			cp.Note = strings.TrimSpace(entry.Text)
			cp.UpdatedAt = entry.Timestamp.UTC().Format(protocol.WireTimeLayout)
			state.Cards[cp.ID] = cp
		}
	case BoardEntryKindRead:
		threadID := strings.TrimSpace(entry.FromThreadID)
		if threadID != "" && entry.ReadSeq > state.ReadSeqByThread[threadID] {
			state.ReadSeqByThread[threadID] = entry.ReadSeq
		}
	case BoardEntryKindWake:
		if entry.TurnID != "" && isProjectBoardKey(boardKey) {
			state.WakeCountByTurn[entry.TurnID]++
		}
	case BoardEntryKindSystem:
		if isProjectBoardKey(boardKey) && strings.HasPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix) {
			turnID := strings.TrimPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix)
			if turnID != "" {
				state.CircuitBrokenByTurn[turnID] = true
			}
		}
	}
}

func (s *FileStore) loadBoardCacheUnlocked(boardKey string) (*boardCache, error) {
	if cached, ok := s.boardsCache[boardKey]; ok {
		return cached, nil
	}
	entries, err := readBoardEntriesStrict(filepath.Join(s.boardDir(boardKey), BoardEntriesFileName))
	if err != nil {
		return nil, err
	}
	state := emptyBoardState(boardKey)
	if data, readErr := os.ReadFile(s.boardStatePath(boardKey)); readErr == nil {
		var cachedState BoardState
		if json.Unmarshal(data, &cachedState) == nil {
			// 保留旧协作板状态字段（协调者、挂起唤醒、子代理、旧预算），日志派生字段稍后重建
			state.CoordinatorBotID = cachedState.CoordinatorBotID
			state.WakeCount = cachedState.WakeCount
			state.CircuitBroken = cachedState.CircuitBroken
			for k, v := range cachedState.PendingWakeByThread {
				state.PendingWakeByThread[k] = v
			}
			for k, v := range cachedState.PendingWakeRequesterByThread {
				state.PendingWakeRequesterByThread[k] = v
			}
			for k, v := range cachedState.PendingWakeTaskIDByThread {
				state.PendingWakeTaskIDByThread[k] = v
			}
			if len(cachedState.Subagents) > 0 {
				state.Subagents = cachedState.Subagents
			}
			if !isProjectBoardKey(boardKey) {
				for k, v := range cachedState.ReadSeqByThread {
					state.ReadSeqByThread[k] = v
				}
			}
			state.LastSeq = cachedState.LastSeq
		}
	}
	cache := &boardCache{entries: entries, state: state, dedup: map[string]int{}}
	for i, entry := range entries {
		foldBoardEntry(&cache.state, entry, boardKey)
		if entry.DedupKey != "" {
			if _, exists := cache.dedup[entry.DedupKey]; !exists {
				cache.dedup[entry.DedupKey] = i
			}
		}
	}
	if cache.state.CoordinatorBotID == "" {
		for _, entry := range entries {
			if (entry.Kind == BoardEntryKindDispatch || entry.Kind == BoardEntryKindRoot) && entry.FromBotID != "" {
				cache.state.CoordinatorBotID = entry.FromBotID
				break
			}
		}
	}
	s.boardsCache[boardKey] = cache
	return cache, nil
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
		cache, err := s.loadBoardCacheUnlocked(rootTaskID)
		if err != nil {
			return err
		}
		if entry.DedupKey != "" {
			if idx, ok := cache.dedup[entry.DedupKey]; ok {
				result = cloneBoardEntry(cache.entries[idx])
				inserted = false
				return nil
			}
		}
		entry = cloneBoardEntry(entry)
		entry.Seq = cache.state.LastSeq + 1
		if entry.Timestamp.IsZero() {
			entry.Timestamp = protocol.NowTimestamp()
		}
		if err := os.MkdirAll(s.boardDir(rootTaskID), dirPerm); err != nil {
			return err
		}
		line, err := protocol.MarshalDisk(entry, false)
		if err != nil {
			return err
		}
		if err := appendJSONLLine(filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName), line); err != nil {
			return err
		}
		cache.entries = append(cache.entries, entry)
		if entry.DedupKey != "" {
			cache.dedup[entry.DedupKey] = len(cache.entries) - 1
		}
		foldBoardEntry(&cache.state, entry, rootTaskID)
		cache.state.RootTaskID = rootTaskID
		_ = writeJSONAtomic(s.boardStatePath(rootTaskID), cache.state, true)
		result = cloneBoardEntry(entry)
		inserted = true
		return nil
	})
	if err != nil {
		return BoardEntry{}, false, err
	}
	return result, inserted, nil
}

// AppendSubagentBoardReport 在同一 store 锁内按 DedupKey 先去重追加子代理汇报条目，再推进 watch 状态。
// mutate 返回 false 时不追加也不推进；条目已存在（上次追加后状态写失败）时跳过追加并继续推进，
// 返回 inserted 表示本次是否首次写入日志，updated 表示状态是否已成功写盘。
func (s *FileStore) AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (inserted bool, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return false, false, err
	}
	err = s.withLock(func() error {
		cache, err := s.loadBoardCacheUnlocked(rootTaskID)
		if err != nil {
			return err
		}
		working := cloneBoardState(cache.state, rootTaskID)
		if mutate == nil || !mutate(&working) {
			return nil
		}
		existsIdx := -1
		if entry.DedupKey != "" {
			if idx, ok := cache.dedup[entry.DedupKey]; ok {
				existsIdx = idx
			}
		}
		if existsIdx < 0 {
			entry = cloneBoardEntry(entry)
			entry.Seq = working.LastSeq + 1
			if entry.Timestamp.IsZero() {
				entry.Timestamp = protocol.NowTimestamp()
			}
			if err := os.MkdirAll(s.boardDir(rootTaskID), dirPerm); err != nil {
				return err
			}
			line, err := protocol.MarshalDisk(entry, false)
			if err != nil {
				return err
			}
			if err := appendJSONLLine(filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName), line); err != nil {
				return err
			}
			cache.entries = append(cache.entries, entry)
			if entry.DedupKey != "" {
				cache.dedup[entry.DedupKey] = len(cache.entries) - 1
			}
			cache.state.LastSeq = entry.Seq
			foldBoardEntry(&working, entry, rootTaskID)
			inserted = true
		} else if working.LastSeq > cache.state.LastSeq {
			cache.state.LastSeq = working.LastSeq
		}
		working.RootTaskID = rootTaskID
		working.ensureMaps(rootTaskID)
		if err := writeJSONAtomic(s.boardStatePath(rootTaskID), working, true); err != nil {
			return err
		}
		cache.state = working
		updated = true
		return nil
	})
	if err != nil {
		return inserted, false, err
	}
	return inserted, updated, nil
}

// LoadBoardEntries 读取指定协作板的全部合法条目；文件不存在时返回空切片且不创建目录。
func (s *FileStore) LoadBoardEntries(rootTaskID string) ([]BoardEntry, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return nil, err
	}
	var result []BoardEntry
	err := s.withLock(func() error {
		cache, err := s.loadBoardCacheUnlocked(rootTaskID)
		if err != nil {
			return err
		}
		result = make([]BoardEntry, 0, len(cache.entries))
		for _, entry := range cache.entries {
			result = append(result, cloneBoardEntry(entry))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

func (s *FileStore) FindBoardEntryByDedupKey(rootTaskID, dedupKey string) (BoardEntry, bool, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardEntry{}, false, err
	}
	if dedupKey == "" {
		return BoardEntry{}, false, nil
	}
	var result BoardEntry
	var found bool
	err := s.withLock(func() error {
		cache, err := s.loadBoardCacheUnlocked(rootTaskID)
		if err != nil {
			return err
		}
		if idx, ok := cache.dedup[dedupKey]; ok {
			result = cloneBoardEntry(cache.entries[idx])
			found = true
		}
		return nil
	})
	return result, found, err
}

// LoadBoardState 读取指定协作板的状态；文件不存在时返回初始化好的空状态且不创建目录。
func (s *FileStore) LoadBoardState(rootTaskID string) (BoardState, error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, err
	}
	var result BoardState
	err := s.withLock(func() error {
		cache, err := s.loadBoardCacheUnlocked(rootTaskID)
		if err != nil {
			return err
		}
		result = cloneBoardState(cache.state, rootTaskID)
		return nil
	})
	return result, err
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
	return s.mutateBoardState(rootTaskID, false, mutate)
}

func (s *FileStore) UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error) {
	return s.mutateBoardState(rootTaskID, true, mutate)
}

func (s *FileStore) mutateBoardState(rootTaskID string, create bool, mutate func(*BoardState) bool) (result BoardState, updated bool, err error) {
	if err := ValidateBoardRootTaskID(rootTaskID); err != nil {
		return BoardState{}, false, err
	}
	err = s.withLock(func() error {
		statePath := s.boardStatePath(rootTaskID)
		if !create && !fileExists(filepath.Join(s.boardDir(rootTaskID), BoardEntriesFileName)) && !fileExists(statePath) {
			return nil
		}
		cache, err := s.loadBoardCacheUnlocked(rootTaskID)
		if err != nil {
			return err
		}
		next := cloneBoardState(cache.state, rootTaskID)
		if mutate == nil || !mutate(&next) {
			result = next
			return nil
		}
		next.RootTaskID = rootTaskID
		next.ensureMaps(rootTaskID)
		if create {
			if err := os.MkdirAll(s.boardDir(rootTaskID), dirPerm); err != nil {
				return err
			}
		}
		if err := writeJSONAtomic(statePath, next, true); err != nil {
			return err
		}
		cache.state = next
		result, updated = cloneBoardState(next, rootTaskID), true
		return nil
	})
	return result, updated, err
}

func (s *FileStore) trackedBoardKeysUnlocked() ([]string, error) {
	seen := map[string]struct{}{}
	for _, root := range []string{s.botsSharedDir, s.projectsDir} {
		dirEntries, err := os.ReadDir(root)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return nil, err
		}
		for _, de := range dirEntries {
			if !de.IsDir() {
				continue
			}
			key := de.Name()
			if ValidateBoardRootTaskID(key) != nil {
				continue
			}
			seen[key] = struct{}{}
		}
	}
	keys := make([]string, 0, len(seen))
	for key := range seen {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys, nil
}

// ListPendingBoardsForThread 按目录名有序扫描 bots/shared 下待唤醒指定话题的协作板 rootTaskID 列表。
func (s *FileStore) ListPendingBoardsForThread(threadID string) ([]string, error) {
	trimmedThreadID := strings.TrimSpace(threadID)
	if trimmedThreadID == "" {
		return nil, nil
	}
	var pending []string
	err := s.withLock(func() error {
		keys, err := s.trackedBoardKeysUnlocked()
		if err != nil {
			return err
		}
		for _, key := range keys {
			cache, err := s.loadBoardCacheUnlocked(key)
			if err != nil {
				return err
			}
			if cache.state.PendingWakeByThread[trimmedThreadID] {
				pending = append(pending, key)
			}
		}
		return nil
	})
	return pending, err
}

// ListWatchedSubagents 扫描 bots/shared 下所有尚未完成清理的异步编码子代理追踪记录。
func (s *FileStore) ListWatchedSubagents() (map[string]WatchedSubagentRef, error) {
	result := make(map[string]WatchedSubagentRef)
	err := s.withLock(func() error {
		keys, err := s.trackedBoardKeysUnlocked()
		if err != nil {
			return err
		}
		for _, key := range keys {
			cache, err := s.loadBoardCacheUnlocked(key)
			if err != nil {
				return err
			}
			for id, watch := range cache.state.Subagents {
				if watch.Completed {
					continue
				}
				if watch.SubagentID == "" {
					watch.SubagentID = id
				}
				result[watch.SubagentID] = WatchedSubagentRef{
					RootTaskID: key,
					Watch:      watch,
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

func appendJSONLLine(path string, line []byte) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, filePerm)
	if err != nil {
		return err
	}
	defer f.Close()
	buf := make([]byte, 0, len(line)+1)
	buf = append(buf, line...)
	buf = append(buf, '\n')
	_, err = f.Write(buf)
	return err
}
