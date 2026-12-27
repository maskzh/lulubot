package legacyjson

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 话题存储与数据 schema 常量。
const (
	// ThreadsDirName 非默认话题托管运行目录在数据根目录下的子目录名。
	ThreadsDirName = "threads"
	// SchemaVersionCurrent 当前数据 schema 版本（v2 = 引入 Thread 模型的 Protocol v12 数据布局）。
	SchemaVersionCurrent = 2
	// schemaBackupPrefix state 目录迁移备份前缀（state.bak-<时间戳>）。
	schemaBackupPrefix = "state.bak-"
)

// dataSchema state/schema.json 记录的数据 schema 版本。
type dataSchema struct {
	Version int `json:"version"`
}

// LoadThreads 读取 state/threads.json；读取失败时返回空列表供只读场景兜底，写操作须使用 LoadThreadsChecked。
func (s *FileStore) LoadThreads() []protocol.Thread {
	threads, err := s.loadThreadsStrict()
	if err != nil {
		return []protocol.Thread{}
	}
	return threads
}

// LoadThreadsChecked 严格读取并规范化 state/threads.json，供引擎与写操作区分首次空库与索引缺失/损坏。
func (s *FileStore) LoadThreadsChecked() ([]protocol.Thread, error) {
	return s.loadThreadsStrict()
}

// loadThreadsStrict 读取话题索引：v2 之后缺失或损坏必须报错，禁止回退空数组覆盖磁盘。
func (s *FileStore) loadThreadsStrict() ([]protocol.Thread, error) {
	data, err := os.ReadFile(s.threadsFile)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			if s.schemaVersion() >= SchemaVersionCurrent {
				return nil, fmt.Errorf("读取 %s 失败：%w", s.threadsFile, err)
			}
			return []protocol.Thread{}, nil
		}
		return nil, err
	}
	if strings.TrimSpace(string(data)) == "null" {
		return nil, fmt.Errorf("读取 %s 失败：内容为空", s.threadsFile)
	}
	threads, err := readJSONStrict[[]protocol.Thread](s.threadsFile, []protocol.Thread{})
	if err != nil {
		return nil, err
	}
	if threads == nil {
		threads = []protocol.Thread{}
	}
	for i := range threads {
		threads[i].Normalize()
	}
	return threads, nil
}

// SaveThreads 原子保存全部话题元数据（整份替换写）。
func (s *FileStore) SaveThreads(threads []protocol.Thread) error {
	if threads == nil {
		threads = []protocol.Thread{}
	}
	return s.withLock(func() error {
		return writeJSONAtomic(s.threadsFile, threads, false)
	})
}

// UpsertThread 新增或更新单个话题。
func (s *FileStore) UpsertThread(thread protocol.Thread) error {
	return s.withLock(func() error {
		threads, err := s.loadThreadsStrict()
		if err != nil {
			return err
		}
		found := false
		for i := range threads {
			if threads[i].ID == thread.ID {
				threads[i] = thread
				found = true
				break
			}
		}
		if !found {
			threads = append(threads, thread)
		}
		return writeJSONAtomic(s.threadsFile, threads, false)
	})
}

// loadAgentSessionsUnlocked 读取历史遗留的 state/agent-sessions.json（仅用于迁移与启动清理）。
func (s *FileStore) loadAgentSessionsUnlocked() map[string]string {
	sessions := readJSON[map[string]string](s.agentSessionsFile, map[string]string{})
	if sessions == nil {
		return map[string]string{}
	}
	return sessions
}

// threadHistoryFilePath 返回话题历史归档路径。
func (s *FileStore) threadHistoryFilePath(threadID string) string {
	for _, th := range s.LoadThreads() {
		if th.ID != threadID {
			continue
		}
		if th.RunDir != "" {
			return filepath.Join(th.RunDir, HistoryFileName)
		}
		return ""
	}
	// 兜底：未迁移状态按旧 Bot 目录定位
	for _, b := range s.LoadBots() {
		if b.ID == threadID {
			return filepath.Join(b.WorkspacePath, HistoryFileName)
		}
	}
	return ""
}
