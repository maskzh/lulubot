package legacyjson

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func sortTasksByCreatedAtDesc(tasks []protocol.DispatchTask) {
	sort.SliceStable(tasks, func(i, j int) bool {
		return tasks[i].CreatedAt.After(tasks[j].CreatedAt.Time)
	})
}

// LoadTasksChecked 严格检查读盘与顶层 JSON 解码错误地读取 state/tasks.json，按创建时间倒序排列。
func (s *FileStore) LoadTasksChecked() ([]protocol.DispatchTask, error) {
	tasks, err := readLossyArrayChecked[protocol.DispatchTask](s.tasksFile)
	if err != nil {
		return nil, err
	}
	sortTasksByCreatedAtDesc(tasks)
	return tasks, nil
}

// LoadTasks 逐条容错读取 state/tasks.json，按创建时间倒序排列（最新在前）。
func (s *FileStore) LoadTasks() []protocol.DispatchTask {
	tasks, err := s.LoadTasksChecked()
	if err != nil {
		return []protocol.DispatchTask{}
	}
	return tasks
}

// FindTaskByID 按任务 ID 查找单条任务：优先检索活跃 tasks.json，未命中时再检索指定会话的 history.jsonl 归档。
func (s *FileStore) FindTaskByID(conversationID, taskID string) (protocol.DispatchTask, bool) {
	if taskID == "" {
		return protocol.DispatchTask{}, false
	}
	for _, tk := range s.LoadTasks() {
		if tk.ID == taskID {
			return tk, true
		}
	}
	if conversationID != "" {
		records := s.loadHistoryRecords(conversationID)
		for i := len(records) - 1; i >= 0; i-- {
			if records[i].Task.ID == taskID {
				return records[i].Task, true
			}
		}
	}
	return protocol.DispatchTask{}, false
}

// UpsertTask 新增或更新任务，并在单会话终态任务超出上限时归档到 history.jsonl。
func (s *FileStore) UpsertTask(task protocol.DispatchTask) error {
	return s.withLock(func() error {
		tasks, err := s.LoadTasksChecked()
		if err != nil {
			return err
		}
		idx := -1
		for i := range tasks {
			if tasks[i].ID == task.ID {
				idx = i
				break
			}
		}
		if idx >= 0 {
			tasks[idx] = task
		} else {
			tasks = append([]protocol.DispatchTask{task}, tasks...)
		}
		return s.persistTasksUnlocked(tasks)
	})
}

// UpdateTask 在文件锁内原子读取、校验并修改指定任务；mutate 返回 false 时放弃写入并返回 updated=false。
func (s *FileStore) UpdateTask(id string, mutate func(*protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error) {
	var result protocol.DispatchTask
	var updated bool
	err := s.withLock(func() error {
		tasks, loadErr := s.LoadTasksChecked()
		if loadErr != nil {
			return loadErr
		}
		for i := range tasks {
			if tasks[i].ID != id {
				continue
			}
			cand := tasks[i]
			if !mutate(&cand) {
				return nil
			}
			tasks[i] = cand
			if err := s.persistTasksUnlocked(tasks); err != nil {
				return err
			}
			result = cand
			updated = true
			return nil
		}
		return nil
	})
	return result, updated, err
}

// DeleteTask 按 ID 删除任务。
func (s *FileStore) DeleteTask(id string) error {
	return s.withLock(func() error {
		tasks, loadErr := s.LoadTasksChecked()
		if loadErr != nil {
			return loadErr
		}
		kept := make([]protocol.DispatchTask, 0, len(tasks))
		for _, tk := range tasks {
			if tk.ID != id {
				kept = append(kept, tk)
			}
		}
		return writeJSONAtomic(s.tasksFile, kept, true)
	})
}

// partitionTasks 按会话各自保留最近 MaxPersistedTasksPerConversation 条终态任务，进行中任务始终保留。
func partitionTasks(tasks []protocol.DispatchTask) (kept []protocol.DispatchTask, evicted []protocol.DispatchTask) {
	terminalCounts := make(map[string]int)
	kept = make([]protocol.DispatchTask, 0, len(tasks))
	for _, task := range tasks {
		if protocol.IsPendingTaskStatus(task.Status) {
			kept = append(kept, task)
			continue
		}
		key := task.ConversationID()
		if terminalCounts[key] < MaxPersistedTasksPerConversation {
			terminalCounts[key]++
			kept = append(kept, task)
		} else {
			evicted = append(evicted, task)
		}
	}
	return kept, evicted
}

func (s *FileStore) persistTasksUnlocked(tasks []protocol.DispatchTask) error {
	sortTasksByCreatedAtDesc(tasks)
	kept, evicted := partitionTasks(tasks)
	if len(evicted) == 0 {
		return writeJSONAtomic(s.tasksFile, kept, true)
	}

	surfaces := s.LoadSurfaces()
	recordsByPath := make(map[string][]protocol.TaskHistoryRecord)
	archivedSurfaceIDs := make(map[string]struct{})
	for _, task := range evicted {
		historyPath := s.historyFilePath(task.ConversationID())
		if historyPath == "" {
			continue
		}
		linkedIDs := referencedSurfaceIDs(task)
		var linked []protocol.BotSurface
		for _, sf := range surfaces {
			if _, ok := linkedIDs[sf.ID]; !ok {
				continue
			}
			if sf.TaskID == nil || *sf.TaskID == task.ID {
				linked = append(linked, sf)
				archivedSurfaceIDs[sf.ID] = struct{}{}
			}
		}
		recordsByPath[historyPath] = append(recordsByPath[historyPath], protocol.TaskHistoryRecord{
			Task:           task,
			Surfaces:       linked,
			AgentID:        task.AgentID,
			AgentName:      task.AgentName,
			Integration:    task.Integration,
			AgentSessionID: task.AgentSessionID,
			CWD:            task.CWD,
		})
	}

	for path, records := range recordsByPath {
		if err := appendHistoryRecords(path, records); err != nil {
			return err
		}
	}
	if len(archivedSurfaceIDs) > 0 {
		remaining := make([]protocol.BotSurface, 0, len(surfaces))
		for _, sf := range surfaces {
			if _, archived := archivedSurfaceIDs[sf.ID]; !archived {
				remaining = append(remaining, sf)
			}
		}
		if err := writeJSONAtomic(s.surfacesFile, remaining, true); err != nil {
			return err
		}
	}
	return writeJSONAtomic(s.tasksFile, kept, true)
}

func referencedSurfaceIDs(task protocol.DispatchTask) map[string]struct{} {
	ids := make(map[string]struct{})
	if task.Reply != nil {
		for _, id := range task.Reply.SurfaceIDs {
			ids[id] = struct{}{}
		}
	}
	for _, pr := range task.PostReplies {
		for _, id := range pr.SurfaceIDs {
			ids[id] = struct{}{}
		}
	}
	return ids
}

func (s *FileStore) historyFilePath(conversationID string) string {
	return s.threadHistoryFilePath(conversationID)
}

func appendHistoryRecords(path string, records []protocol.TaskHistoryRecord) error {
	if err := os.MkdirAll(filepath.Dir(path), dirPerm); err != nil {
		return err
	}
	var buf bytes.Buffer
	for _, rec := range records {
		line, err := protocol.MarshalDisk(rec, false)
		if err != nil {
			return err
		}
		buf.Write(line)
		buf.WriteByte('\n')
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, filePerm)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.Write(buf.Bytes())
	return err
}

// LoadTaskHistory 合并 history.jsonl 归档与 tasks.json，按创建时间正序分页返回更早历史。
func (s *FileStore) LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage {
	records := s.loadHistoryRecords(conversationID)
	surfacesByTaskID := make(map[string][]protocol.BotSurface)
	byID := make(map[string]protocol.DispatchTask, len(records))
	for _, rec := range records {
		task := rec.Task
		if task.ThreadID == "" {
			task.ThreadID = conversationID
		}
		byID[task.ID] = task
		if len(rec.Surfaces) > 0 {
			surfacesByTaskID[task.ID] = append(surfacesByTaskID[task.ID], rec.Surfaces...)
		}
	}
	// tasks.json 中的记录优先于归档（防止崩溃残留重复行覆盖最新状态）
	for _, task := range s.LoadTasks() {
		if task.ConversationID() == conversationID {
			byID[task.ID] = task
		}
	}

	ordered := make([]protocol.DispatchTask, 0, len(byID))
	for _, task := range byID {
		ordered = append(ordered, task)
	}
	sort.Slice(ordered, func(i, j int) bool {
		if !ordered[i].CreatedAt.Equal(ordered[j].CreatedAt) {
			return ordered[i].CreatedAt.Before(ordered[j].CreatedAt.Time)
		}
		return ordered[i].ID < ordered[j].ID
	})

	end := len(ordered)
	if beforeTaskID != nil {
		for i, task := range ordered {
			if task.ID == *beforeTaskID {
				end = i
				break
			}
		}
	}
	if limit < 0 {
		limit = 0
	}
	start := max(0, end-limit)
	page := ordered[start:end]

	seenSurfaces := make(map[string]struct{})
	pageSurfaces := make([]protocol.BotSurface, 0)
	for _, task := range page {
		for _, sf := range surfacesByTaskID[task.ID] {
			if _, exists := seenSurfaces[sf.ID]; !exists {
				seenSurfaces[sf.ID] = struct{}{}
				pageSurfaces = append(pageSurfaces, sf)
			}
		}
	}
	return protocol.TaskHistoryPage{
		Tasks:    page,
		Surfaces: pageSurfaces,
		HasMore:  start > 0,
	}
}

func (s *FileStore) loadHistoryRecords(conversationID string) []protocol.TaskHistoryRecord {
	path := s.historyFilePath(conversationID)
	if path == "" {
		return nil
	}
	info, err := os.Stat(path)
	if err != nil {
		return nil
	}
	size := info.Size()

	s.historyMu.Lock()
	if cached, ok := s.historyCache[path]; ok && cached.fileSize == size {
		s.historyMu.Unlock()
		return cached.records
	}
	s.historyMu.Unlock()

	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	lines := bytes.Split(data, []byte{'\n'})
	records := make([]protocol.TaskHistoryRecord, 0, len(lines))
	for _, line := range lines {
		trimmed := bytes.TrimSpace(line)
		if len(trimmed) == 0 {
			continue
		}
		// 兼容 {"task":...,"surfaces":[...]}、{"task":...} 与裸 DispatchTask 三种写法
		var rec protocol.TaskHistoryRecord
		if err := json.Unmarshal(trimmed, &rec); err == nil && rec.Task.ID != "" {
			records = append(records, rec)
			continue
		}
		var bare protocol.DispatchTask
		if err := json.Unmarshal(trimmed, &bare); err == nil && bare.ID != "" {
			records = append(records, protocol.TaskHistoryRecord{Task: bare})
		}
	}

	s.historyMu.Lock()
	s.historyCache[path] = historyCacheEntry{fileSize: size, records: records}
	s.historyMu.Unlock()
	return records
}

// LoadSurfaces 逐条容错读取 state/surfaces.json。
func (s *FileStore) LoadSurfaces() []protocol.BotSurface {
	return readLossyArray[protocol.BotSurface](s.surfacesFile)
}

// SaveSurfaces 裁剪并原子保存 state/surfaces.json。
func (s *FileStore) SaveSurfaces(surfaces []protocol.BotSurface) error {
	return s.withLock(func() error {
		return writeJSONAtomic(s.surfacesFile, prunedSurfaces(surfaces), true)
	})
}

// UpsertSurface 新增或更新单张 A2UI 卡片并按上限裁剪。
func (s *FileStore) UpsertSurface(surface protocol.BotSurface) error {
	return s.withLock(func() error {
		surfaces := s.LoadSurfaces()
		found := false
		for i := range surfaces {
			if surfaces[i].ID == surface.ID {
				surfaces[i] = surface
				found = true
				break
			}
		}
		if !found {
			surfaces = append(surfaces, surface)
		}
		return writeJSONAtomic(s.surfacesFile, prunedSurfaces(surfaces), true)
	})
}

// DismissActiveBlockingSurfaces 批量将满足条件的活跃 blocking 卡片标记为已取消。
func (s *FileStore) DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error) {
	changed := false
	err := s.withLock(func() error {
		surfaces := s.LoadSurfaces()
		now := protocol.NowTimestamp()
		for i := range surfaces {
			if surfaces[i].Mode == protocol.SurfaceModeBlocking &&
				surfaces[i].Status == protocol.SurfaceStatusActive &&
				predicate(surfaces[i]) {
				surfaces[i].Status = protocol.SurfaceStatusDismissed
				surfaces[i].UpdatedAt = now
				changed = true
			}
		}
		if !changed {
			return nil
		}
		return writeJSONAtomic(s.surfacesFile, prunedSurfaces(surfaces), true)
	})
	return changed, err
}

func prunedSurfaces(surfaces []protocol.BotSurface) []protocol.BotSurface {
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
