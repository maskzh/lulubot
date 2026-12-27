package store

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

// boardTmpFilePattern 看板原子重建临时文件命名模式（与 board.jsonl 同目录）。
const boardTmpFilePattern = ".board-*.tmp"

// BoardPublisher board.jsonl 派生副本的单发布者：
// 每板独立串行锁，按 event_tail_seq 顺序追加重放事件；内容不一致时从 board_events 原子完整重建。
type BoardPublisher struct {
	s     *SQLStore
	mu    sync.Mutex
	locks map[string]*sync.Mutex
}

// NewBoardPublisher 创建绑定到指定 SQLStore 的看板发布器（仅常驻 server 进程应调用）。
func NewBoardPublisher(s *SQLStore) *BoardPublisher {
	return &BoardPublisher{s: s, locks: make(map[string]*sync.Mutex)}
}

// ensureBoardPublisher 返回该 Store 绑定的唯一发布器，供 server 启动对账与引擎写入共用同一组 per-board 锁。
func (s *SQLStore) ensureBoardPublisher() *BoardPublisher {
	s.publisherOnce.Do(func() {
		s.publisher = NewBoardPublisher(s)
	})
	return s.publisher
}

// PublishBoard 串行把指定看板的最新事件同步到派生副本 board.jsonl（仅常驻 server 进程调用）。
func (s *SQLStore) PublishBoard(boardKey string) error {
	return s.ensureBoardPublisher().Publish(boardKey)
}

func (p *BoardPublisher) lockFor(boardKey string) *sync.Mutex {
	p.mu.Lock()
	defer p.mu.Unlock()
	mu, ok := p.locks[boardKey]
	if !ok {
		mu = &sync.Mutex{}
		p.locks[boardKey] = mu
	}
	return mu
}

// ReconcileAll 对数据库中所有看板执行一次完整内容校验，不一致或缺失时原子重建。
func (p *BoardPublisher) ReconcileAll() error {
	rows, err := p.s.readDB.Query(`SELECT board_key FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return err
	}
	var keys []string
	for rows.Next() {
		var key string
		if err := rows.Scan(&key); err != nil {
			rows.Close()
			return err
		}
		keys = append(keys, key)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return err
	}
	rows.Close()
	for _, key := range keys {
		if err := p.Reconcile(key); err != nil {
			return err
		}
	}
	return nil
}

// loadBoardLines 按 seq 升序读取看板原始 JSONL 行（不含换行）。
func (p *BoardPublisher) loadBoardLines(boardKey string) ([]string, error) {
	rows, err := p.s.readDB.Query(`SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, boardKey)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	lines := make([]string, 0)
	for rows.Next() {
		var line string
		if err := rows.Scan(&line); err != nil {
			return nil, err
		}
		lines = append(lines, line)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return lines, nil
}

func buildBoardFileContent(lines []string) []byte {
	var buf bytes.Buffer
	for _, line := range lines {
		buf.WriteString(line)
		buf.WriteByte('\n')
	}
	return buf.Bytes()
}

// matchedPrefixLines 判断 content 是否恰好等于 lines 的前 k 条完整行，返回 k。
func matchedPrefixLines(content []byte, lines []string) (int, bool) {
	offset := 0
	for k, line := range lines {
		lineLen := len(line) + 1
		if offset+lineLen > len(content) {
			break
		}
		if !bytes.Equal(content[offset:offset+lineLen], []byte(line+"\n")) {
			return 0, false
		}
		offset += lineLen
		if offset == len(content) {
			return k + 1, true
		}
	}
	if offset == len(content) {
		return len(lines), true
	}
	return 0, false
}

// Reconcile 对单看板做完整内容校验：文件缺失或不一致（含短写、同尾号中段损坏）时原子重建。
func (p *BoardPublisher) Reconcile(boardKey string) error {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return err
	}
	mu := p.lockFor(boardKey)
	mu.Lock()
	defer mu.Unlock()
	return p.reconcileLocked(boardKey)
}

func (p *BoardPublisher) reconcileLocked(boardKey string) error {
	lines, err := p.loadBoardLines(boardKey)
	if err != nil {
		return err
	}
	path := p.s.BoardFilePath(boardKey)
	if path == "" {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, boardKey)
	}
	content, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return p.atomicRebuildLocked(boardKey, lines)
		}
		return err
	}
	if bytes.Equal(content, buildBoardFileContent(lines)) {
		return nil
	}
	return p.atomicRebuildLocked(boardKey, lines)
}

// Publish 串行发布：文件为数据库事件前缀时仅追加缺失事件；否则完整原子重建。
func (p *BoardPublisher) Publish(boardKey string) error {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return err
	}
	mu := p.lockFor(boardKey)
	mu.Lock()
	defer mu.Unlock()
	lines, err := p.loadBoardLines(boardKey)
	if err != nil {
		return err
	}
	path := p.s.BoardFilePath(boardKey)
	if path == "" {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, boardKey)
	}
	content, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return p.atomicRebuildLocked(boardKey, lines)
		}
		return err
	}
	expected := buildBoardFileContent(lines)
	if bytes.Equal(content, expected) {
		return nil
	}
	matched, ok := matchedPrefixLines(content, lines)
	if !ok || matched >= len(lines) {
		return p.atomicRebuildLocked(boardKey, lines)
	}
	remaining := buildBoardFileContent(lines[matched:])
	if err := appendBoardFileBytes(path, remaining); err != nil {
		// 追加短写或失败：回退到完整原子重建，绝不回滚数据库
		if rebuildErr := p.atomicRebuildLocked(boardKey, lines); rebuildErr != nil {
			return fmt.Errorf("追加 board.jsonl 失败(%v)且原子重建失败: %w", err, rebuildErr)
		}
		return nil
	}
	return nil
}

// Rebuild 强制按数据库事件完整原子重建单看板 board.jsonl。
func (p *BoardPublisher) Rebuild(boardKey string) error {
	if err := ValidateBoardRootTaskID(boardKey); err != nil {
		return err
	}
	mu := p.lockFor(boardKey)
	mu.Lock()
	defer mu.Unlock()
	lines, err := p.loadBoardLines(boardKey)
	if err != nil {
		return err
	}
	return p.atomicRebuildLocked(boardKey, lines)
}

func appendBoardFileBytes(path string, data []byte) error {
	if len(data) == 0 {
		return nil
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, storeFilePerm)
	if err != nil {
		return err
	}
	n, writeErr := f.Write(data)
	if writeErr == nil && n != len(data) {
		writeErr = errors.New("board.jsonl 追加短写")
	}
	if writeErr == nil {
		writeErr = f.Sync()
	}
	if closeErr := f.Close(); writeErr == nil {
		writeErr = closeErr
	}
	return writeErr
}

// atomicRebuildLocked 从 board_events 原始行原子重建 board.jsonl：同目录临时文件 → fsync → rename → fsync 父目录。
func (p *BoardPublisher) atomicRebuildLocked(boardKey string, lines []string) error {
	path := p.s.BoardFilePath(boardKey)
	if path == "" {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, boardKey)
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
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(storeFilePerm); err != nil {
		_ = tmp.Close()
		return err
	}
	content := buildBoardFileContent(lines)
	if len(content) > 0 {
		if _, err := tmp.Write(content); err != nil {
			_ = tmp.Close()
			return err
		}
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	if err := syncDir(dir); err != nil {
		return err
	}
	return nil
}
