package store

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 项目目录与看板文件常量。
const (
	// ProjectsDirName 项目目录在数据根目录下的子目录名。
	ProjectsDirName = "projects"
	// ProjectDocsDirName 项目无外部目录时存放 AGENTS.md / CONTEXT.md 的子目录名。
	ProjectDocsDirName = "docs"
	// ProjectFilesDirName 项目共享产物与大文件目录名（严禁写入状态或进度文件）。
	ProjectFilesDirName = "files"
	// projectBoardEntriesFileName 项目看板唯一写日志文件名。
	projectBoardEntriesFileName = "board.jsonl"
	// projectBoardStateFileName 项目看板派生状态文件名（可由日志完整重建）。
	projectBoardStateFileName = "board-state.json"
)

// ProjectBoardState 项目看板派生状态（board-state.json），删除后可仅靠重放 board.jsonl 精确重建。
type ProjectBoardState struct {
	ProjectID           string                        `json:"projectId"`
	LastSeq             int                           `json:"lastSeq"`
	Cards               map[string]protocol.BoardCard `json:"cards,omitempty"`
	ReadSeqByThread     map[string]int                `json:"readSeqByThread"`
	WakeCountByTurn     map[string]int                `json:"wakeCountByTurn"`
	CircuitBrokenByTurn map[string]bool               `json:"circuitBrokenByTurn,omitempty"`
	// DedupKeys 记录已写入日志的去重键到 seq 的映射，用于幂等追加与重放去重。
	DedupKeys map[string]int `json:"dedupKeys,omitempty"`
}

func newProjectBoardState(projectID string) ProjectBoardState {
	return ProjectBoardState{
		ProjectID:           projectID,
		Cards:               map[string]protocol.BoardCard{},
		ReadSeqByThread:     map[string]int{},
		WakeCountByTurn:     map[string]int{},
		CircuitBrokenByTurn: map[string]bool{},
		DedupKeys:           map[string]int{},
	}
}

func (st *ProjectBoardState) ensureMaps(projectID string) {
	if st.ProjectID == "" {
		st.ProjectID = projectID
	}
	if st.Cards == nil {
		st.Cards = map[string]protocol.BoardCard{}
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
	if st.DedupKeys == nil {
		st.DedupKeys = map[string]int{}
	}
}

func cloneProjectBoardState(src ProjectBoardState, projectID string) ProjectBoardState {
	out := newProjectBoardState(projectID)
	out.LastSeq = src.LastSeq
	for id, card := range src.Cards {
		cp := card
		cp.Artifacts = append([]string(nil), card.Artifacts...)
		out.Cards[id] = cp
	}
	for k, v := range src.ReadSeqByThread {
		out.ReadSeqByThread[k] = v
	}
	for k, v := range src.WakeCountByTurn {
		out.WakeCountByTurn[k] = v
	}
	for k, v := range src.CircuitBrokenByTurn {
		out.CircuitBrokenByTurn[k] = v
	}
	for k, v := range src.DedupKeys {
		out.DedupKeys[k] = v
	}
	return out
}

// ValidateProjectID 校验项目 ID 仅包含安全字符，防止路径穿越。
func ValidateProjectID(projectID string) error {
	if projectID == "" || projectID == "." || projectID == ".." {
		return ErrInvalidBoardRootTaskID
	}
	if !isSafeBoardName(projectID) {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, projectID)
	}
	return nil
}

// LoadProjects 读取 state/projects.json（缺失或损坏时返回空列表）。
func (s *FileStore) LoadProjects() []protocol.Project {
	projects := readJSON[[]protocol.Project](s.projectsFile, []protocol.Project{})
	if projects == nil {
		return []protocol.Project{}
	}
	for i := range projects {
		projects[i].Normalize()
	}
	return projects
}

// SaveProjects 原子保存全部项目（整份替换写）。
func (s *FileStore) SaveProjects(projects []protocol.Project) error {
	if projects == nil {
		projects = []protocol.Project{}
	}
	for i := range projects {
		projects[i].Normalize()
	}
	return s.withLock(func() error {
		return writeJSONAtomic(s.projectsFile, projects, false)
	})
}

// UpsertProject 新增或更新单个项目。
func (s *FileStore) UpsertProject(project protocol.Project) error {
	project.Normalize()
	return s.withLock(func() error {
		projects := readJSON[[]protocol.Project](s.projectsFile, []protocol.Project{})
		if projects == nil {
			projects = []protocol.Project{}
		}
		found := false
		for i := range projects {
			if projects[i].ID == project.ID {
				projects[i] = project
				found = true
				break
			}
		}
		if !found {
			projects = append(projects, project)
		}
		return writeJSONAtomic(s.projectsFile, projects, false)
	})
}

// ProjectDir 返回项目数据目录 ~/.lulubot/projects/<id>。
func (s *FileStore) ProjectDir(projectID string) string {
	if ValidateProjectID(projectID) != nil {
		return ""
	}
	return filepath.Join(s.projectsDir, projectID)
}

// ProjectDocsDir 返回项目文档目录 projects/<id>/docs。
func (s *FileStore) ProjectDocsDir(projectID string) string {
	dir := s.ProjectDir(projectID)
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, ProjectDocsDirName)
}

// ProjectFilesDir 返回项目共享文件目录 projects/<id>/files。
func (s *FileStore) ProjectFilesDir(projectID string) string {
	dir := s.ProjectDir(projectID)
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, ProjectFilesDirName)
}

// ProjectBoardPath 返回项目看板日志 board.jsonl 的绝对路径。
func (s *FileStore) ProjectBoardPath(projectID string) string {
	dir := s.ProjectDir(projectID)
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, projectBoardEntriesFileName)
}

func (s *FileStore) projectBoardStatePath(projectID string) string {
	dir := s.ProjectDir(projectID)
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, projectBoardStateFileName)
}

// EnsureProjectDirs 创建项目目录、docs / files 子目录以及空的看板日志与派生状态；绝不向 files 写入任何文件。
func (s *FileStore) EnsureProjectDirs(project protocol.Project) error {
	if err := ValidateProjectID(project.ID); err != nil {
		return err
	}
	for _, dir := range []string{s.ProjectDir(project.ID), s.ProjectDocsDir(project.ID), s.ProjectFilesDir(project.ID)} {
		if err := os.MkdirAll(dir, dirPerm); err != nil {
			return err
		}
	}
	entriesPath := s.ProjectBoardPath(project.ID)
	if !fileExists(entriesPath) {
		f, err := os.OpenFile(entriesPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, filePerm)
		if err != nil {
			return err
		}
		_ = f.Close()
	}
	statePath := s.projectBoardStatePath(project.ID)
	if !fileExists(statePath) {
		if err := writeJSONAtomic(statePath, newProjectBoardState(project.ID), true); err != nil {
			return err
		}
	}
	return nil
}

// LoadProjectBoardEntries 读取项目看板全部日志条目（容忍尾部损坏行）。
func (s *FileStore) LoadProjectBoardEntries(projectID string) ([]protocol.BoardEntry, error) {
	if err := ValidateProjectID(projectID); err != nil {
		return nil, err
	}
	return readProjectBoardEntries(filepath.Join(s.ProjectDir(projectID), projectBoardEntriesFileName)), nil
}

func readProjectBoardEntries(path string) []protocol.BoardEntry {
	data, err := os.ReadFile(path)
	if err != nil {
		return []protocol.BoardEntry{}
	}
	lines := strings.Split(string(data), "\n")
	entries := make([]protocol.BoardEntry, 0, len(lines))
	for _, raw := range lines {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		var entry protocol.BoardEntry
		if err := json.Unmarshal([]byte(trimmed), &entry); err != nil || entry.Seq <= 0 {
			continue
		}
		entries = append(entries, entry)
	}
	return entries
}

// foldProjectBoardEntry 将一条日志按顺序折叠进派生状态；重复 dedupKey 返回 false。
func foldProjectBoardEntry(state *ProjectBoardState, entry protocol.BoardEntry) bool {
	state.ensureMaps(state.ProjectID)
	if entry.Seq > state.LastSeq {
		state.LastSeq = entry.Seq
	}
	if entry.DedupKey != "" {
		if _, seen := state.DedupKeys[entry.DedupKey]; seen {
			return false
		}
		state.DedupKeys[entry.DedupKey] = entry.Seq
	}
	switch entry.Kind {
	case protocol.BoardEntryKindCard:
		if entry.Card != nil && entry.Card.ID != "" {
			cp := *entry.Card
			cp.Artifacts = append([]string(nil), entry.Card.Artifacts...)
			state.Cards[cp.ID] = cp
		}
	case protocol.BoardEntryKindRead:
		threadID := ""
		if entry.From != nil {
			threadID = strings.TrimSpace(entry.From.ThreadID)
		}
		if threadID != "" && entry.ReadSeq > state.ReadSeqByThread[threadID] {
			state.ReadSeqByThread[threadID] = entry.ReadSeq
		}
	case protocol.BoardEntryKindWake:
		if entry.TurnID != "" {
			state.WakeCountByTurn[entry.TurnID]++
		}
	case protocol.BoardEntryKindSystem:
		if strings.HasPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix) {
			turnID := strings.TrimPrefix(entry.DedupKey, protocol.BoardCircuitBreakDedupPrefix)
			if turnID != "" {
				state.CircuitBrokenByTurn[turnID] = true
			}
		}
	}
	return true
}

func (s *FileStore) loadProjectBoardStateUnlocked(projectID string) ProjectBoardState {
	statePath := s.projectBoardStatePath(projectID)
	if fileExists(statePath) {
		if cached, ok := s.projectBoards[projectID]; ok {
			return cloneProjectBoardState(cached, projectID)
		}
		data, err := os.ReadFile(statePath)
		if err == nil {
			var state ProjectBoardState
			if json.Unmarshal(data, &state) == nil {
				state.ensureMaps(projectID)
				s.projectBoards[projectID] = cloneProjectBoardState(state, projectID)
				return cloneProjectBoardState(state, projectID)
			}
		}
	}
	// 状态文件缺失或损坏：仅靠重放 board.jsonl 精确重建并写回
	entriesPath := filepath.Join(s.ProjectDir(projectID), projectBoardEntriesFileName)
	state := newProjectBoardState(projectID)
	for _, entry := range readProjectBoardEntries(entriesPath) {
		foldProjectBoardEntry(&state, entry)
	}
	if entriesPath != "" {
		_ = os.MkdirAll(s.ProjectDir(projectID), dirPerm)
		_ = writeJSONAtomic(statePath, state, true)
	}
	s.projectBoards[projectID] = cloneProjectBoardState(state, projectID)
	return state
}

// LoadProjectBoardState 读取项目看板派生状态；状态文件缺失时自动由 board.jsonl 重放重建。
func (s *FileStore) LoadProjectBoardState(projectID string) (ProjectBoardState, error) {
	if err := ValidateProjectID(projectID); err != nil {
		return ProjectBoardState{}, err
	}
	var result ProjectBoardState
	err := s.withLock(func() error {
		result = s.loadProjectBoardStateUnlocked(projectID)
		return nil
	})
	return result, err
}

// AppendProjectBoardEntry 在 store 锁内幂等追加一条项目看板日志并同步派生状态。
func (s *FileStore) AppendProjectBoardEntry(projectID string, entry protocol.BoardEntry) (protocol.BoardEntry, bool, error) {
	if err := ValidateProjectID(projectID); err != nil {
		return protocol.BoardEntry{}, false, err
	}
	var result protocol.BoardEntry
	var inserted bool
	err := s.withLock(func() error {
		state := s.loadProjectBoardStateUnlocked(projectID)
		if entry.DedupKey != "" {
			if seq, exists := state.DedupKeys[entry.DedupKey]; exists {
				cp := entry
				cp.Seq = seq
				result = cp
				inserted = false
				return nil
			}
		}
		entry.Seq = state.LastSeq + 1
		if entry.Timestamp.IsZero() {
			entry.Timestamp = protocol.NowTimestamp()
		}
		dir := s.ProjectDir(projectID)
		if err := os.MkdirAll(dir, dirPerm); err != nil {
			return err
		}
		line, err := protocol.MarshalDisk(entry, false)
		if err != nil {
			return err
		}
		if err := appendJSONLLine(filepath.Join(dir, projectBoardEntriesFileName), line); err != nil {
			return err
		}
		foldProjectBoardEntry(&state, entry)
		if err := writeJSONAtomic(s.projectBoardStatePath(projectID), state, true); err != nil {
			return err
		}
		s.projectBoards[projectID] = cloneProjectBoardState(state, projectID)
		result = entry
		inserted = true
		return nil
	})
	if err != nil {
		return protocol.BoardEntry{}, false, err
	}
	return result, inserted, nil
}
