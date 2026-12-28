package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"log"
	_ "modernc.org/sqlite"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	stateDirName                = "state"            // stateDirName 状态子目录名。
	SQLiteDBFileName            = "lulubot.db"       // SQLiteDBFileName 单库 SQLite 文件名（位于 <LULUBOT_HOME>/state/）。
	schemaFileName              = "schema.json"      // schemaFileName 存储格式标记文件名。
	sqliteFilePerm              = os.FileMode(0o600) // sqliteFilePerm SQLite 数据库文件权限。
	sqliteWritePoolMaxConns     = 1                  // sqliteWritePoolMaxConns 写连接池最大连接数（单写串行）。
	sqliteReadPoolMaxConns      = 4                  // sqliteReadPoolMaxConns 读连接池最大连接数。
	sqliteBusyTimeoutMs         = 5000               // sqliteBusyTimeoutMs SQLite 锁等待超时（毫秒）。
	sqliteJournalSizeLimitBytes = 67108864           // sqliteJournalSizeLimitBytes WAL 日志文件大小上限（64 MiB）。
	sqliteMmapSizeBytes         = 268435456          // sqliteMmapSizeBytes 读连接 mmap 窗口大小（256 MiB）。
	sqliteTaskLoadDecodeWorkers = 4                  // sqliteTaskLoadDecodeWorkers 并行解码任务记录的 worker 数。
	currentSQLiteSchemaVersion  = 4                  // currentSQLiteSchemaVersion 当前 SQLite schema 版本号。
	sqliteDriverName            = "sqlite"           // sqliteDriverName database/sql 注册的 SQLite 驱动名。
	storeDirPerm                = os.FileMode(0o755) // storeDirPerm 存储目录默认权限。
	storeFilePerm               = os.FileMode(0o644) // storeFilePerm 存储文件默认权限。
)

const (
	metaKeyNextTaskSeq            = "next_task_seq"            // metaKeyNextTaskSeq 下一个任务序号 meta 键。
	metaKeyCommitSeq              = "commit_seq"               // metaKeyCommitSeq 引擎提交序号 meta 键。
	metaKeyReadCursorsInitialized = "read_cursors_initialized" // metaKeyReadCursorsInitialized 已读游标初始化标记 meta 键。
)

type SQLStore struct {
	sqlStorePaths
	writeDB           *sql.DB
	readDB            *sql.DB
	now               func() protocol.Timestamp
	txMu              sync.Mutex
	txOwner           atomic.Int64
	configMu          sync.Mutex
	closeMu           sync.Mutex
	closed            bool
	checkpointOnClose bool
	boardMu           sync.Mutex
	boardLocks        map[string]*sync.Mutex
	txOpHook          func(op string) error
}

// SetTxOpHook 安装事务写操作故障注入钩子（测试用）。
func (s *SQLStore) SetTxOpHook(fn func(op string) error) { s.txOpHook = fn }

func (s *SQLStore) runTxOpHook(op string) error {
	if s.txOpHook != nil {
		return s.txOpHook(op)
	}
	return nil
}

type sqlStorePaths struct {
	rootDir, configDir, stateDir, dbPath, runDir, logsDir, uploadsDir string
	sharedDir, sharedSkillsDir, botsDir, botsSharedDir                string
	threadsDir, projectsDir, avatarsDir                               string
	agentsFile, serverSettings, sharedMCPsFile                        string
}

func deriveSQLStorePaths(rootDir string) sqlStorePaths {
	if strings.TrimSpace(rootDir) == "" {
		rootDir = ResolveHomeDir()
	}
	configDir := filepath.Join(rootDir, ConfigDirName)
	stateDir := filepath.Join(rootDir, stateDirName)
	sharedDir := filepath.Join(rootDir, "shared")
	botsDir := filepath.Join(rootDir, "bots")
	return sqlStorePaths{
		rootDir: rootDir, configDir: configDir, stateDir: stateDir, dbPath: filepath.Join(stateDir, SQLiteDBFileName),
		runDir: filepath.Join(rootDir, "run"), logsDir: filepath.Join(rootDir, "logs"), uploadsDir: filepath.Join(rootDir, "uploads"),
		sharedDir: sharedDir, sharedSkillsDir: filepath.Join(sharedDir, "skills"), botsDir: botsDir,
		botsSharedDir: filepath.Join(botsDir, BotsSharedDirName), threadsDir: filepath.Join(rootDir, ThreadsDirName),
		projectsDir: filepath.Join(rootDir, ProjectsDirName), avatarsDir: filepath.Join(rootDir, "avatars"),
		agentsFile: filepath.Join(configDir, "agents.json"), serverSettings: filepath.Join(configDir, "server.json"),
		sharedMCPsFile: filepath.Join(configDir, "mcps.json"),
	}
}
func newSQLStoreFromPaths(p sqlStorePaths, now func() protocol.Timestamp) *SQLStore {
	if now == nil {
		now = protocol.NowTimestamp
	}
	return &SQLStore{sqlStorePaths: p, now: now}
}
func sqliteWriteDSN(dbPath string) string {
	q := url.Values{}
	q.Set("_txlock", "immediate")
	q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", sqliteBusyTimeoutMs))
	q.Add("_pragma", "synchronous(FULL)")
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "temp_store(MEMORY)")
	q.Add("_pragma", fmt.Sprintf("journal_size_limit(%d)", sqliteJournalSizeLimitBytes))
	return "file:" + dbPath + "?" + q.Encode()
}
func sqliteReadDSN(dbPath string) string {
	q := url.Values{}
	q.Set("mode", "ro")
	q.Add("_pragma", fmt.Sprintf("mmap_size(%d)", sqliteMmapSizeBytes))
	q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", sqliteBusyTimeoutMs))
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "temp_store(MEMORY)")
	return "file:" + dbPath + "?" + q.Encode()
}
func openSQLiteWriteDB(dbPath string) (*sql.DB, error) {
	db, err := sql.Open(sqliteDriverName, sqliteWriteDSN(dbPath))
	if err != nil {
		return nil, fmt.Errorf("打开写连接失败: %w", err)
	}
	db.SetMaxOpenConns(sqliteWritePoolMaxConns)
	if err := db.Ping(); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("连接 SQLite 写连接失败: %w", err)
	}
	if err := enableSQLiteWriteWAL(db); err != nil {
		_ = db.Close()
		return nil, err
	}
	if err := migrateSQLiteSchema(db); err != nil {
		_ = db.Close()
		return nil, err
	}
	return db, nil
}
func enableSQLiteWriteWAL(db *sql.DB) error {
	deadline := time.Now().Add(time.Duration(sqliteBusyTimeoutMs) * time.Millisecond)
	for {
		var mode string
		err := db.QueryRow("PRAGMA journal_mode=WAL").Scan(&mode)
		if err == nil {
			if !strings.EqualFold(strings.TrimSpace(mode), "wal") {
				return fmt.Errorf("启用 SQLite WAL 失败：返回模式 %q", mode)
			}
			return nil
		}
		msg := strings.ToLower(err.Error())
		busy := strings.Contains(msg, "locked") || strings.Contains(msg, "busy")
		if !busy || time.Now().After(deadline) {
			return fmt.Errorf("启用 SQLite WAL 失败: %w", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
}
func openSQLiteReadDB(dbPath string) (*sql.DB, error) {
	db, err := sql.Open(sqliteDriverName, sqliteReadDSN(dbPath))
	if err != nil {
		return nil, fmt.Errorf("打开读连接失败: %w", err)
	}
	db.SetMaxOpenConns(sqliteReadPoolMaxConns)
	var mode string
	if err := db.QueryRow("PRAGMA journal_mode").Scan(&mode); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("校验读连接 journal_mode 失败: %w", err)
	}
	if !strings.EqualFold(strings.TrimSpace(mode), "wal") {
		_ = db.Close()
		return nil, fmt.Errorf("读连接 journal_mode 必须为 wal，实际为 %q", mode)
	}
	return db, nil
}
func ensureSQLiteFile(dbPath string) error {
	if err := os.MkdirAll(filepath.Dir(dbPath), storeDirPerm); err != nil {
		return err
	}
	if _, err := os.Stat(dbPath); err == nil {
		return nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	f, err := os.OpenFile(dbPath, os.O_CREATE|os.O_RDWR|os.O_EXCL, sqliteFilePerm)
	if errors.Is(err, os.ErrExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return f.Close()
}

type schemaMigration func(tx *sql.Tx) error

var sqliteMigrations = []schemaMigration{migrateSQLiteV1, migrateSQLiteV2, migrateSQLiteV3, migrateSQLiteV4}

func migrateSQLiteSchema(db *sql.DB) error {
	tx, err := db.BeginTx(context.Background(), nil)
	if err != nil {
		return fmt.Errorf("开启 schema 迁移事务失败: %w", err)
	}
	var version int
	if err := tx.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		_ = tx.Rollback()
		return fmt.Errorf("读取 user_version 失败: %w", err)
	}
	if version < 0 {
		_ = tx.Rollback()
		return fmt.Errorf("数据库 schema 版本 %d 非法", version)
	}
	if version > currentSQLiteSchemaVersion {
		_ = tx.Rollback()
		return fmt.Errorf("数据库 schema 版本 %d 高于当前支持版本 %d", version, currentSQLiteSchemaVersion)
	}
	if version == 0 {
		var tables int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'`).Scan(&tables); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("检查数据库表失败: %w", err)
		}
		if tables > 0 {
			_ = tx.Rollback()
			return errors.New("数据库 user_version=0 但已存在表，视为未初始化或损坏，拒绝启动")
		}
	}
	for version < currentSQLiteSchemaVersion {
		next := version + 1
		if err := sqliteMigrations[version](tx); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("执行迁移 v%d 失败: %w", next, err)
		}
		if _, err := tx.Exec("PRAGMA user_version = " + strconv.Itoa(next)); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("写入 user_version=%d 失败: %w", next, err)
		}
		version = next
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("提交 schema 迁移事务失败: %w", err)
	}
	return nil
}
func migrateSQLiteV1(tx *sql.Tx) error {
	stmts := []string{
		`CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`, `CREATE TABLE bots (id TEXT PRIMARY KEY, is_lead INTEGER NOT NULL DEFAULT 0, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL)`,
		`CREATE TABLE projects (id TEXT PRIMARY KEY, ord INTEGER NOT NULL, body TEXT NOT NULL)`, `CREATE TABLE threads (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE, project_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL)`,
		`CREATE INDEX threads_bot ON threads(bot_id)`, `CREATE INDEX threads_project ON threads(project_id) WHERE project_id IS NOT NULL`,
		`CREATE TABLE tasks (id TEXT PRIMARY KEY, seq INTEGER NOT NULL UNIQUE, thread_id TEXT NOT NULL, bot_id TEXT NOT NULL, status TEXT NOT NULL, parent_task_id TEXT, root_task_id TEXT, created_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL)`, `CREATE INDEX tasks_active ON tasks(archived, created_ms DESC, seq DESC)`,
		`CREATE INDEX tasks_thread ON tasks(thread_id, created_ms, seq)`, `CREATE INDEX tasks_bot ON tasks(bot_id)`,
		`CREATE INDEX tasks_pending ON tasks(status) WHERE status IN ('queued','running')`, `CREATE INDEX tasks_parent ON tasks(parent_task_id) WHERE parent_task_id IS NOT NULL`,
		`CREATE INDEX tasks_root ON tasks(root_task_id) WHERE root_task_id IS NOT NULL`, `CREATE TABLE surfaces (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT, task_id TEXT, archived_task_id TEXT, status TEXT NOT NULL, mode TEXT NOT NULL, updated_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, ord INTEGER NOT NULL, body TEXT NOT NULL)`,
		`CREATE INDEX surfaces_live ON surfaces(archived, status, updated_ms DESC)`, `CREATE INDEX surfaces_task ON surfaces(task_id)`,
		`CREATE INDEX surfaces_archived_task ON surfaces(archived_task_id) WHERE archived_task_id IS NOT NULL`, `CREATE INDEX surfaces_bot ON surfaces(bot_id)`,
		`CREATE TABLE schedules (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL)`, `CREATE INDEX schedules_bot ON schedules(bot_id)`,
		`CREATE TABLE read_cursors (thread_id TEXT PRIMARY KEY, read_at_us INTEGER NOT NULL)`, `CREATE TABLE board_state (board_key TEXT PRIMARY KEY, last_seq INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL)`,
		`CREATE TABLE board_events (board_key TEXT NOT NULL REFERENCES board_state(board_key) ON DELETE CASCADE, seq INTEGER NOT NULL, kind TEXT NOT NULL, task_id TEXT, parent_task_id TEXT, from_thread_id TEXT, target_thread_id TEXT, turn_id TEXT, dedup_key TEXT, line TEXT NOT NULL, PRIMARY KEY (board_key, seq)) WITHOUT ROWID`, `CREATE UNIQUE INDEX board_events_dedup ON board_events(board_key, dedup_key) WHERE dedup_key <> ''`,
		`CREATE INDEX board_events_task ON board_events(task_id)`, `CREATE INDEX board_events_parent ON board_events(parent_task_id) WHERE parent_task_id IS NOT NULL`,
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt); err != nil {
			return err
		}
	}
	for _, kv := range [][2]string{{metaKeyNextTaskSeq, "0"}, {metaKeyCommitSeq, "0"}, {metaKeyReadCursorsInitialized, "0"}} {
		if _, err := tx.Exec(`INSERT OR IGNORE INTO meta(key, value) VALUES(?, ?)`, kv[0], kv[1]); err != nil {
			return err
		}
	}
	return nil
}

// legacyToolGroupRenames 旧工具组名到新制品工具组名的一次性映射（v2 迁移使用，目标名在 v4 中再剥离）。
var legacyToolGroupRenames = map[string]string{
	"magpieImage": "artifactImage",
	"magpieVideo": "artifactVideo",
}

// removedArtifactMediaToolGroups v4 迁移需要从 disabledToolGroups 剥离的已合并或废弃制品工具组名。
var removedArtifactMediaToolGroups = map[string]struct{}{
	"artifactImage": {},
	"artifactVideo": {},
	"magpieImage":   {},
	"magpieVideo":   {},
}

// migrateSQLiteV2 将 Bot disabledToolGroups 中的旧生图/生视频工具组名迁移为新名，防止升级后 fail-open。
// 此一次性迁移按 ADR §7.1 约定，于所有 server 升级后的下个版本删除。
func migrateSQLiteV2(tx *sql.Tx) error {
	return migrateBotBodies(tx, migrateLegacyToolGroupsBody)
}

// migrateBotBodies 扫描 bots 表并对每条原始 body 执行迁移函数，有变化时写回。
func migrateBotBodies(tx *sql.Tx, migrate func(string) (string, bool, error)) error {
	rows, err := tx.Query(`SELECT id, body FROM bots`)
	if err != nil {
		return err
	}
	type botRow struct{ id, body string }
	var bots []botRow
	for rows.Next() {
		var row botRow
		if err := rows.Scan(&row.id, &row.body); err != nil {
			_ = rows.Close()
			return err
		}
		bots = append(bots, row)
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, bot := range bots {
		updated, changed, err := migrate(bot.body)
		if err != nil {
			return fmt.Errorf("迁移 Bot %s 工具组失败: %w", bot.id, err)
		}
		if !changed {
			continue
		}
		if _, err := tx.Exec(`UPDATE bots SET body=? WHERE id=?`, updated, bot.id); err != nil {
			return err
		}
	}
	return nil
}

// migrateLegacyToolGroupsBody 替换并保序去重 disabledToolGroups 中的旧工具组名，其余字段原样保留。
func migrateLegacyToolGroupsBody(body string) (string, bool, error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(body), &fields); err != nil {
		return body, false, err
	}
	raw, ok := fields["disabledToolGroups"]
	if !ok || len(raw) == 0 || string(raw) == "null" {
		return body, false, nil
	}
	var groups []string
	if err := json.Unmarshal(raw, &groups); err != nil {
		return body, false, err
	}
	migrated := make([]string, 0, len(groups))
	seen := make(map[string]struct{}, len(groups))
	changed := false
	for _, group := range groups {
		next := group
		if renamed, ok := legacyToolGroupRenames[group]; ok {
			next = renamed
			changed = true
		}
		if _, dup := seen[next]; dup {
			changed = true
			continue
		}
		seen[next] = struct{}{}
		migrated = append(migrated, next)
	}
	if !changed {
		return body, false, nil
	}
	encoded, err := json.Marshal(migrated)
	if err != nil {
		return body, false, err
	}
	fields["disabledToolGroups"] = encoded
	out, err := json.Marshal(fields)
	if err != nil {
		return body, false, err
	}
	return string(out), true, nil
}

// migrateSQLiteV3 创建发件箱 deliveries 与看板消费台账 board_deliveries 表及索引。
func migrateSQLiteV3(tx *sql.Tx) error {
	stmts := []string{
		`CREATE TABLE deliveries (
			seq INTEGER PRIMARY KEY AUTOINCREMENT,
			id TEXT NOT NULL UNIQUE,
			thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
			kind TEXT NOT NULL CHECK (kind IN ('deliver','followup','reminder','schedule','interrupt','stop','keys')),
			priority INTEGER NOT NULL DEFAULT 0,
			task_id TEXT,
			ref_id TEXT,
			dedup_key TEXT NOT NULL,
			generation INTEGER NOT NULL DEFAULT 0,
			state TEXT NOT NULL CHECK (state IN ('pending','sending','done','failed','indeterminate','superseded')),
			attempt INTEGER NOT NULL DEFAULT 0,
			turn_before INTEGER,
			send_token TEXT,
			payload TEXT NOT NULL,
			result TEXT,
			created_ms INTEGER NOT NULL,
			updated_ms INTEGER NOT NULL
		)`,
		`CREATE UNIQUE INDEX deliveries_open_dedup ON deliveries(dedup_key) WHERE state IN ('pending','sending')`,
		`CREATE INDEX deliveries_open_thread ON deliveries(thread_id, priority DESC, seq) WHERE state IN ('pending','sending')`,
		`CREATE INDEX deliveries_task ON deliveries(task_id) WHERE task_id IS NOT NULL`,
		`CREATE INDEX deliveries_gc ON deliveries(updated_ms) WHERE state NOT IN ('pending','sending')`,
		`CREATE TABLE board_deliveries (
			board_key TEXT NOT NULL,
			event_seq INTEGER NOT NULL,
			target_thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
			wake_task_id TEXT,
			state TEXT NOT NULL CHECK (state IN ('pending','enqueued','delivered','dropped')),
			created_ms INTEGER NOT NULL,
			updated_ms INTEGER NOT NULL,
			PRIMARY KEY (board_key, event_seq, target_thread_id)
		) WITHOUT ROWID`,
		`CREATE INDEX board_deliveries_pending ON board_deliveries(target_thread_id, board_key, event_seq) WHERE state IN ('pending','enqueued')`,
		`ALTER TABLE tasks ADD COLUMN retry_epoch INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE tasks ADD COLUMN attempt_generation INTEGER NOT NULL DEFAULT 0`,
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt); err != nil {
			return err
		}
	}
	return nil
}

// migrateSQLiteV4 将已合并进 artifacts 的图片 / 视频制品工具组名从 Bot disabledToolGroups 中剥离，防止新协议解码 fail-closed 失败。
func migrateSQLiteV4(tx *sql.Tx) error {
	return migrateBotBodies(tx, migrateArtifactMediaToolGroupsBody)
}

// migrateArtifactMediaToolGroupsBody 剥离已废弃的图片 / 视频制品工具组名，其余禁用项保序去重，其他字段原样保留。
func migrateArtifactMediaToolGroupsBody(body string) (string, bool, error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(body), &fields); err != nil {
		return body, false, err
	}
	raw, ok := fields["disabledToolGroups"]
	if !ok || len(raw) == 0 || string(raw) == "null" {
		return body, false, nil
	}
	var groups []string
	if err := json.Unmarshal(raw, &groups); err != nil {
		return body, false, err
	}
	migrated := make([]string, 0, len(groups))
	seen := make(map[string]struct{}, len(groups))
	changed := false
	for _, group := range groups {
		if _, removed := removedArtifactMediaToolGroups[group]; removed {
			changed = true
			continue
		}
		if _, dup := seen[group]; dup {
			changed = true
			continue
		}
		seen[group] = struct{}{}
		migrated = append(migrated, group)
	}
	if !changed {
		return body, false, nil
	}
	encoded, err := json.Marshal(migrated)
	if err != nil {
		return body, false, err
	}
	fields["disabledToolGroups"] = encoded
	out, err := json.Marshal(fields)
	if err != nil {
		return body, false, err
	}
	return string(out), true, nil
}

func (s *SQLStore) RootDir() string     { return s.rootDir }
func (s *SQLStore) RunDir() string      { return s.runDir }
func (s *SQLStore) LogsDir() string     { return s.logsDir }
func (s *SQLStore) UploadsDir() string  { return s.uploadsDir }
func (s *SQLStore) AvatarsDir() string  { return s.avatarsDir }
func (s *SQLStore) ThreadsDir() string  { return s.threadsDir }
func (s *SQLStore) ProjectsDir() string { return s.projectsDir }
func (s *SQLStore) ArtifactStore() *ArtifactStore {
	return NewArtifactStore(s.rootDir)
}
func (s *SQLStore) Bootstrap() error {
	for _, dir := range []string{
		s.rootDir, s.configDir, s.stateDir, s.runDir, s.logsDir, s.sharedDir, s.sharedSkillsDir,
		s.botsDir, s.botsSharedDir, s.threadsDir, s.projectsDir, s.avatarsDir,
	} {
		if err := os.MkdirAll(dir, storeDirPerm); err != nil {
			return err
		}
	}
	_ = os.RemoveAll(filepath.Join(s.sharedSkillsDir, RetiredInboxSkillName))
	return nil
}
func (s *SQLStore) ResetUploads() error { return os.RemoveAll(s.uploadsDir) }

type WALCheckpointResult struct {
	Busy         int
	Log          int
	Checkpointed int
}

func (s *SQLStore) WALCheckpointTruncate() (WALCheckpointResult, error) {
	var res WALCheckpointResult
	if s.writeDB == nil {
		return res, errors.New("写连接未打开")
	}
	if err := s.writeDB.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&res.Busy, &res.Log, &res.Checkpointed); err != nil {
		return res, err
	}
	if res.Busy != 0 {
		log.Printf("[store] WAL 截断未完成：仍有连接阻塞（busy=%d log=%d checkpointed=%d）", res.Busy, res.Log, res.Checkpointed)
	}
	return res, nil
}
func (s *SQLStore) EnableShutdownCheckpoint() { s.checkpointOnClose = true }
func (s *SQLStore) Close() error {
	s.txMu.Lock()
	defer s.txMu.Unlock()
	s.closeMu.Lock()
	defer s.closeMu.Unlock()
	if s.closed {
		return nil
	}
	s.closed = true
	var firstErr error
	takeErr := func(err error) {
		if err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if s.readDB != nil {
		takeErr(s.readDB.Close())
	}
	if s.writeDB != nil {
		if s.checkpointOnClose {
			_, err := s.WALCheckpointTruncate()
			takeErr(err)
		}
		takeErr(s.writeDB.Close())
	}
	return firstErr
}
func (s *SQLStore) nowTimestamp() protocol.Timestamp {
	if s.now != nil {
		return s.now()
	}
	return protocol.NowTimestamp()
}

// checkReadGuard 严格读守卫：持有写事务的同协程访问只读连接池直接 panic。
func (s *SQLStore) checkReadGuard() {
	if owner := s.txOwner.Load(); owner != 0 && owner == goroutineID() {
		panic("strict read guard: 写事务内禁止经只读池读取 SQLStore")
	}
}
func goroutineID() int64 {
	var buf [64]byte
	n := runtime.Stack(buf[:], false)
	fields := strings.Fields(string(buf[:n]))
	if len(fields) >= 2 {
		if id, err := strconv.ParseInt(fields[1], 10, 64); err == nil {
			return id
		}
	}
	return 0
}
func (s *SQLStore) withWriteTx(fn func(tx *sql.Tx) error) error {
	if owner := s.txOwner.Load(); owner != 0 && owner == goroutineID() {
		return ErrTxReentrant
	}
	s.txMu.Lock()
	defer s.txMu.Unlock()
	s.txOwner.Store(goroutineID())
	defer s.txOwner.Store(0)
	if s.writeDB == nil {
		return errors.New("写连接未打开")
	}
	tx, err := s.writeDB.BeginTx(context.Background(), nil)
	if err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()
	if err := fn(tx); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	committed = true
	return nil
}
