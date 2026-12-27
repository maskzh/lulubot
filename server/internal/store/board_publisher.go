package store

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

const boardTmpFilePattern = ".board-*.tmp" // boardTmpFilePattern 看板原子发布临时文件模式。

func (s *SQLStore) boardLock(boardKey string) *sync.Mutex {
	s.boardMu.Lock()
	defer s.boardMu.Unlock()
	if s.boardLocks == nil {
		s.boardLocks = make(map[string]*sync.Mutex)
	}
	mu, ok := s.boardLocks[boardKey]
	if !ok {
		mu = &sync.Mutex{}
		s.boardLocks[boardKey] = mu
	}
	return mu
}
func (s *SQLStore) PublishBoard(boardKey string) error { return s.syncBoard(boardKey) }
func (s *SQLStore) SyncAllBoards() error {
	keys, err := queryStrings(s.readDB, `SELECT board_key FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return err
	}
	for _, key := range keys {
		if err := s.syncBoard(key); err != nil {
			return err
		}
	}
	return nil
}
func (s *SQLStore) syncBoard(boardKey string) error {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return err
	}
	mu := s.boardLock(boardKey)
	mu.Lock()
	defer mu.Unlock()
	lines, err := queryStrings(s.readDB, `SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, boardKey)
	if err != nil {
		return err
	}
	var buf bytes.Buffer
	for _, line := range lines {
		// 项目看板的派生副本与读取端共用同一可见性规则，不导出历史用户普通对话条目
		if IsProjectBoardKey(boardKey) {
			var entry BoardEntry
			if err := json.Unmarshal([]byte(line), &entry); err != nil {
				return fmt.Errorf("看板日志损坏：无法解析 board_events 条目: %w", err)
			}
			if !IsProjectBoardEntryVisible(entry) {
				continue
			}
		}
		buf.WriteString(line)
		buf.WriteByte('\n')
	}
	path := s.BoardFilePath(boardKey)
	if path == "" {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, boardKey)
	}
	if existing, err := os.ReadFile(path); err == nil && bytes.Equal(existing, buf.Bytes()) {
		return nil
	} else if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, storeDirPerm); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, boardTmpFilePattern)
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	_, err = func() (int, error) {
		if err := tmp.Chmod(storeFilePerm); err != nil {
			_ = tmp.Close()
			return 0, err
		}
		if _, err := tmp.Write(buf.Bytes()); err != nil {
			_ = tmp.Close()
			return 0, err
		}
		return 0, tmp.Close()
	}()
	if err == nil {
		err = os.Rename(tmpPath, path)
	}
	if err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}
