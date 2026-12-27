package legacyjson

import "github.com/maskzh/lulubot/server/internal/protocol"

// LoadArchivedTasksForThread 读取指定话题 history.jsonl 归档任务与关联卡片（供 Bot 归档包兼容导出）。
func (s *FileStore) LoadArchivedTasksForThread(threadID string) ([]protocol.DispatchTask, []protocol.BotSurface, error) {
	records := s.loadHistoryRecords(threadID)
	if len(records) == 0 {
		return nil, nil, nil
	}
	tasks := make([]protocol.DispatchTask, 0, len(records))
	surfaces := make([]protocol.BotSurface, 0)
	for _, rec := range records {
		task := rec.Task
		if task.ThreadID == "" {
			task.ThreadID = threadID
		}
		tasks = append(tasks, task)
		if len(rec.Surfaces) > 0 {
			surfaces = append(surfaces, rec.Surfaces...)
		}
	}
	return tasks, surfaces, nil
}
