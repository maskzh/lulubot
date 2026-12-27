package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	_ "modernc.org/sqlite"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// SQLite 存储层路径、连接池与 PRAGMA 固定约束常量。
const (
	// stateDirName 业务状态子目录名。
	stateDirName = "state"
	// SQLiteDBFileName 单库 SQLite 文件名（位于 <LULUBOT_HOME>/state/）。
	SQLiteDBFileName = "lulubot.db"
	// importingDBSuffix 迁移导入期临时库文件后缀。
	importingDBSuffix = ".importing"
	// schemaFileName 旧 JSON 数据布局的 schema 版本标记文件名。
	schemaFileName = "schema.json"
	// sqliteFilePerm SQLite 数据库文件权限（仅属主可读写）。
	sqliteFilePerm os.FileMode = 0o600
	// sqliteWritePoolMaxConns 写连接池最大连接数（单连接串行写，BEGIN IMMEDIATE）。
	sqliteWritePoolMaxConns = 1
	// sqliteReadPoolMaxConns 读连接池最大连接数（长读、分页、导出使用）。
	sqliteReadPoolMaxConns = 4
	// sqliteBusyTimeoutMs SQLite 锁等待超时（毫秒）。
	sqliteBusyTimeoutMs = 5000
	// sqliteJournalSizeLimitBytes WAL 日志大小软上限（64 MB）。
	sqliteJournalSizeLimitBytes = 67108864
	// sqliteMmapSizeBytes 只读连接内存映射上限（256 MB），减少大字段整表读取的逐页 pread 开销。
	sqliteMmapSizeBytes = 268435456
	// sqliteTaskLoadDecodeWorkers 启动加载任务时并发 JSON 解码的 worker 数。
	sqliteTaskLoadDecodeWorkers = 4
	// currentSQLiteSchemaVersion 当前数据库 schema 版本（阶段 A 为 1，阶段 B 升为 2）。
	currentSQLiteSchemaVersion = 1
	// sqliteSchemaV3Version schema.json 标记 SQLite 布局的版本号。
	sqliteSchemaV3Version = 3
	// sqliteDriverName modernc.org/sqlite 注册的 database/sql 驱动名。
	sqliteDriverName = "sqlite"
	// storeDirPerm 创建数据目录使用的默认权限。
	storeDirPerm os.FileMode = 0o755
	// storeFilePerm 创建普通文件使用的默认权限。
	storeFilePerm os.FileMode = 0o644
)

// meta 表键名常量。
const (
	// metaKeyNextTaskSeq 任务单调插入序号分配器（删除最大 seq 后不复用）。
	metaKeyNextTaskSeq = "next_task_seq"
	// metaKeyCommitSeq 任务提交严格递增序号（内存镜像按序应用）。
	metaKeyCommitSeq = "commit_seq"
	// metaKeyReadCursorsInitialized 已读游标是否曾初始化（对应旧 read-cursors.json 是否存在）。
	metaKeyReadCursorsInitialized = "read_cursors_initialized"
	// metaKeyManifestID 导入备份清单唯一标识。
	metaKeyManifestID = "manifest_id"
	// metaKeyCleanupStage 旧文件清理阶段（pending / done）。
	metaKeyCleanupStage = "cleanup_stage"
	// metaKeyDeletedScheduleIDs 已删除定时任务 ID 墓碑集合（JSON 数组，阻止迟到回写复活幽灵行）。
	metaKeyDeletedScheduleIDs = "deleted_schedule_ids"
	// metaKeyCleanupDeletedFiles 旧文件清理进度集合（JSON 数组，记录已删除路径以识别旧文件重现）。
	metaKeyCleanupDeletedFiles = "cleanup_deleted_files"
	// backupsDirName 备份根目录名。
	backupsDirName = "backups"
	// importBackupPrefix 一次性 SQLite 导入备份目录名前缀。
	importBackupPrefix = "sqlite-import-"
	// manifestFileName 备份清单文件名。
	manifestFileName = "manifest.json"
	// importReportFileName 导入异常与裁决报告文件名。
	importReportFileName = "import-report.json"
	// cleanupStageColumn? no
	// cleanupStagePending 待清理旧文件阶段标记。
	cleanupStagePending = "pending"
	// cleanupStageDone 旧文件清理完成阶段标记。
	cleanupStageDone = "done"
)

// SQLStore 基于单库 SQLite WAL 的持久化实现（实现 Store 接口并额外提供事务 API）。
type SQLStore struct {
	rootDir         string
	configDir       string
	stateDir        string
	dbPath          string
	runDir          string
	logsDir         string
	uploadsDir      string
	sharedDir       string
	sharedSkillsDir string
	botsDir         string
	botsSharedDir   string
	threadsDir      string
	projectsDir     string
	avatarsDir      string

	agentsFile         string
	serverSettingsFile string
	sharedMCPsFile     string

	writeDB *sql.DB
	readDB  *sql.DB

	// now 可注入时钟（差分测试使用固定时钟；默认为 protocol.NowTimestamp）。
	now func() protocol.Timestamp

	// txMu 串行化写事务入口；txOwner 记录当前写事务回调所属协程号用于重入检测。
	txMu    sync.Mutex
	txOwner atomic.Int64

	// configMu 保护非数据库配置文件读写；closeMu 保护优雅停机幂等。
	configMu sync.Mutex
	closeMu  sync.Mutex
	closed   bool

	// publisherOnce/publisher 保证同一 Store 仅持有一个 board.jsonl 派生副本发布器（per-board 串行锁）。
	publisherOnce sync.Once
	publisher     *BoardPublisher
}

// sqlStorePaths 纯路径推导结果（不创建目录、不打开任何文件）。
type sqlStorePaths struct {
	rootDir         string
	configDir       string
	stateDir        string
	dbPath          string
	runDir          string
	logsDir         string
	uploadsDir      string
	sharedDir       string
	sharedSkillsDir string
	botsDir         string
	botsSharedDir   string
	threadsDir      string
	projectsDir     string
	avatarsDir      string
	agentsFile      string
	serverSettings  string
	sharedMCPsFile  string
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
		rootDir:         rootDir,
		configDir:       configDir,
		stateDir:        stateDir,
		dbPath:          filepath.Join(stateDir, SQLiteDBFileName),
		runDir:          filepath.Join(rootDir, "run"),
		logsDir:         filepath.Join(rootDir, "logs"),
		uploadsDir:      filepath.Join(rootDir, "uploads"),
		sharedDir:       sharedDir,
		sharedSkillsDir: filepath.Join(sharedDir, "skills"),
		botsDir:         botsDir,
		botsSharedDir:   filepath.Join(botsDir, BotsSharedDirName),
		threadsDir:      filepath.Join(rootDir, ThreadsDirName),
		projectsDir:     filepath.Join(rootDir, ProjectsDirName),
		avatarsDir:      filepath.Join(rootDir, "avatars"),
		agentsFile:      filepath.Join(configDir, "agents.json"),
		serverSettings:  filepath.Join(configDir, "server.json"),
		sharedMCPsFile:  filepath.Join(configDir, "mcps.json"),
	}
}

func newSQLStoreFromPaths(p sqlStorePaths, now func() protocol.Timestamp) *SQLStore {
	if now == nil {
		now = protocol.NowTimestamp
	}
	return &SQLStore{
		rootDir:            p.rootDir,
		configDir:          p.configDir,
		stateDir:           p.stateDir,
		dbPath:             p.dbPath,
		runDir:             p.runDir,
		logsDir:            p.logsDir,
		uploadsDir:         p.uploadsDir,
		sharedDir:          p.sharedDir,
		sharedSkillsDir:    p.sharedSkillsDir,
		botsDir:            p.botsDir,
		botsSharedDir:      p.botsSharedDir,
		threadsDir:         p.threadsDir,
		projectsDir:        p.projectsDir,
		avatarsDir:         p.avatarsDir,
		agentsFile:         p.agentsFile,
		serverSettingsFile: p.serverSettings,
		sharedMCPsFile:     p.sharedMCPsFile,
		now:                now,
	}
}

// sqliteWriteDSN 构造写连接 DSN：BEGIN IMMEDIATE、WAL、synchronous=FULL 等固定 PRAGMA。
func sqliteWriteDSN(dbPath string) string {
	q := url.Values{}
	q.Set("_txlock", "immediate")
	q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", sqliteBusyTimeoutMs))
	q.Add("_pragma", "journal_mode(WAL)")
	q.Add("_pragma", "synchronous(FULL)")
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "temp_store(MEMORY)")
	q.Add("_pragma", fmt.Sprintf("journal_size_limit(%d)", sqliteJournalSizeLimitBytes))
	return "file:" + dbPath + "?" + q.Encode()
}

// sqliteReadDSN 构造只读连接 DSN：mode=ro，且不尝试写切 journal_mode。
func sqliteReadDSN(dbPath string) string {
	q := url.Values{}
	q.Set("mode", "ro")
	q.Add("_pragma", fmt.Sprintf("mmap_size(%d)", sqliteMmapSizeBytes))
	q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", sqliteBusyTimeoutMs))
	q.Add("_pragma", "synchronous(FULL)")
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "temp_store(MEMORY)")
	q.Add("_pragma", fmt.Sprintf("journal_size_limit(%d)", sqliteJournalSizeLimitBytes))
	return "file:" + dbPath + "?" + q.Encode()
}

// openSQLiteWriteDB 打开写连接池并执行 schema 迁移；要求写端先打开并启用 WAL。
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
	if err := migrateSQLiteSchema(db); err != nil {
		_ = db.Close()
		return nil, err
	}
	return db, nil
}

// sqliteHasPendingWAL 判断数据库旁是否存在非空 -wal 文件（存在时只读打开需走 WAL 快照）。
func sqliteHasPendingWAL(dbPath string) bool {
	info, err := os.Stat(dbPath + "-wal")
	return err == nil && info.Size() > 0
}

// sqliteImmutableReadDSN 构造无 WAL 时的只读 DSN：immutable=1 避免 SQLite 创建 -wal/-shm 副文件。
func sqliteImmutableReadDSN(dbPath string) string {
	q := url.Values{}
	q.Set("mode", "ro")
	q.Set("immutable", "1")
	q.Add("_pragma", fmt.Sprintf("busy_timeout(%d)", sqliteBusyTimeoutMs))
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "temp_store(MEMORY)")
	return "file:" + dbPath + "?" + q.Encode()
}

// openSQLiteReadDBWithDSN 按给定 DSN 打开只读连接池；requireWAL 为真时校验 journal_mode 确为 wal。
func openSQLiteReadDBWithDSN(dbPath, dsn string, requireWAL bool) (*sql.DB, error) {
	db, err := sql.Open(sqliteDriverName, dsn)
	if err != nil {
		return nil, fmt.Errorf("打开读连接失败: %w", err)
	}
	db.SetMaxOpenConns(sqliteReadPoolMaxConns)
	if requireWAL {
		var mode string
		if err := db.QueryRow("PRAGMA journal_mode").Scan(&mode); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("校验读连接 journal_mode 失败: %w", err)
		}
		if !strings.EqualFold(strings.TrimSpace(mode), "wal") {
			_ = db.Close()
			return nil, fmt.Errorf("读连接 journal_mode 必须为 wal，实际为 %q", mode)
		}
	}
	return db, nil
}

// openSQLiteReadDB 在写端启用 WAL 后打开只读连接池，并校验 journal_mode 确为 wal。
func openSQLiteReadDB(dbPath string) (*sql.DB, error) {
	return openSQLiteReadDBWithDSN(dbPath, sqliteReadDSN(dbPath), true)
}

// openSQLiteReadOnlyDB 打开离线只读连接池：无 WAL 时走 immutable 避免写侧文件；有 WAL 时只读快照读取。
func openSQLiteReadOnlyDB(dbPath string) (*sql.DB, error) {
	if !sqliteHasPendingWAL(dbPath) {
		return openSQLiteReadDBWithDSN(dbPath, sqliteImmutableReadDSN(dbPath), false)
	}
	return openSQLiteReadDBWithDSN(dbPath, sqliteReadDSN(dbPath), true)
}

// ensureSQLiteFile 确保数据库文件存在且权限为 0600（仅新建时设置权限）。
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
	if err != nil {
		return err
	}
	return f.Close()
}

// openSQLStoreForRoot 创建/打开指定数据根目录的 SQLStore（A0 内部入口，A2 的 Open 负责完整启动判定）。
func openSQLStoreForRoot(rootDir string, now func() protocol.Timestamp) (*SQLStore, error) {
	paths := deriveSQLStorePaths(rootDir)
	if err := ensureSQLiteFile(paths.dbPath); err != nil {
		return nil, fmt.Errorf("准备数据库文件失败: %w", err)
	}
	writeDB, err := openSQLiteWriteDB(paths.dbPath)
	if err != nil {
		return nil, err
	}
	readDB, err := openSQLiteReadDB(paths.dbPath)
	if err != nil {
		_ = writeDB.Close()
		return nil, err
	}
	st := newSQLStoreFromPaths(paths, now)
	st.writeDB = writeDB
	st.readDB = readDB
	return st, nil
}

// schemaMigration 单个有序 schema 迁移步骤（已发布迁移函数不可修改）。
type schemaMigration func(tx *sql.Tx) error

// sqliteMigrations 按 user_version 升序排列的迁移函数列表：索引 i 将版本 i 升至 i+1。
var sqliteMigrations = []schemaMigration{
	migrateSQLiteV1,
}

// migrateSQLiteSchema 读取 user_version 并顺序执行待应用迁移。
func migrateSQLiteSchema(db *sql.DB) error {
	var version int
	if err := db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		return fmt.Errorf("读取 user_version 失败: %w", err)
	}
	if version > currentSQLiteSchemaVersion {
		return fmt.Errorf("数据库 schema 版本 %d 高于当前支持版本 %d", version, currentSQLiteSchemaVersion)
	}
	for version < currentSQLiteSchemaVersion {
		next := version + 1
		migration := sqliteMigrations[version]
		tx, err := db.BeginTx(context.Background(), nil)
		if err != nil {
			return fmt.Errorf("开启迁移 v%d 事务失败: %w", next, err)
		}
		if err := migration(tx); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("执行迁移 v%d 失败: %w", next, err)
		}
		if err := setUserVersion(tx, next); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("写入 user_version=%d 失败: %w", next, err)
		}
		if err := tx.Commit(); err != nil {
			return fmt.Errorf("提交迁移 v%d 失败: %w", next, err)
		}
		version = next
	}
	return nil
}

func setUserVersion(tx *sql.Tx, version int) error {
	// PRAGMA 不支持参数绑定，版本号来自受控整数常量。
	_, err := tx.Exec("PRAGMA user_version = " + strconv.Itoa(version))
	return err
}

// migrateSQLiteV1 建表与索引，并初始化 meta 基础键。
func migrateSQLiteV1(tx *sql.Tx) error {
	stmts := []string{
		`CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
		`CREATE TABLE bots (
			id TEXT PRIMARY KEY,
			is_lead INTEGER NOT NULL DEFAULT 0,
			created_ms INTEGER NOT NULL,
			ord INTEGER NOT NULL,
			body TEXT NOT NULL
		)`,
		`CREATE TABLE projects (
			id TEXT PRIMARY KEY, ord INTEGER NOT NULL, body TEXT NOT NULL
		)`,
		`CREATE TABLE threads (
			id TEXT PRIMARY KEY,
			bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE,
			project_id TEXT,
			kind TEXT NOT NULL, status TEXT NOT NULL,
			ord INTEGER NOT NULL,
			body TEXT NOT NULL
		)`,
		`CREATE INDEX threads_bot ON threads(bot_id)`,
		`CREATE INDEX threads_project ON threads(project_id) WHERE project_id IS NOT NULL`,
		`CREATE TABLE tasks (
			id TEXT PRIMARY KEY,
			seq INTEGER NOT NULL UNIQUE,
			thread_id TEXT NOT NULL,
			bot_id TEXT NOT NULL,
			status TEXT NOT NULL,
			parent_task_id TEXT, root_task_id TEXT,
			created_ms INTEGER NOT NULL,
			archived INTEGER NOT NULL DEFAULT 0,
			body TEXT NOT NULL
		)`,
		`CREATE INDEX tasks_active  ON tasks(archived, created_ms DESC, seq DESC)`,
		`CREATE INDEX tasks_thread  ON tasks(thread_id, created_ms, seq)`,
		`CREATE INDEX tasks_bot     ON tasks(bot_id)`,
		`CREATE INDEX tasks_pending ON tasks(status) WHERE status IN ('queued','running')`,
		`CREATE INDEX tasks_parent  ON tasks(parent_task_id) WHERE parent_task_id IS NOT NULL`,
		`CREATE INDEX tasks_root    ON tasks(root_task_id)   WHERE root_task_id   IS NOT NULL`,
		`CREATE TABLE surfaces (
			id TEXT PRIMARY KEY,
			bot_id TEXT NOT NULL, thread_id TEXT,
			task_id TEXT,
			archived_task_id TEXT,
			status TEXT NOT NULL, mode TEXT NOT NULL,
			updated_ms INTEGER NOT NULL,
			archived INTEGER NOT NULL DEFAULT 0,
			ord INTEGER NOT NULL,
			body TEXT NOT NULL
		)`,
		`CREATE INDEX surfaces_live          ON surfaces(archived, status, updated_ms DESC)`,
		`CREATE INDEX surfaces_task          ON surfaces(task_id)`,
		`CREATE INDEX surfaces_archived_task ON surfaces(archived_task_id) WHERE archived_task_id IS NOT NULL`,
		`CREATE INDEX surfaces_bot           ON surfaces(bot_id)`,
		`CREATE TABLE schedules (
			id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT,
			created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL
		)`,
		`CREATE INDEX schedules_bot ON schedules(bot_id)`,
		`CREATE TABLE read_cursors (thread_id TEXT PRIMARY KEY, read_at_us INTEGER NOT NULL)`,
		`CREATE TABLE board_state (
			board_key TEXT PRIMARY KEY,
			last_seq INTEGER NOT NULL DEFAULT 0,
			event_tail_seq INTEGER NOT NULL DEFAULT 0,
			body TEXT NOT NULL
		)`,
		`CREATE TABLE board_events (
			board_key TEXT NOT NULL REFERENCES board_state(board_key) ON DELETE CASCADE,
			seq INTEGER NOT NULL,
			kind TEXT NOT NULL,
			task_id TEXT, parent_task_id TEXT, from_thread_id TEXT, target_thread_id TEXT, turn_id TEXT,
			dedup_key TEXT,
			line TEXT NOT NULL,
			PRIMARY KEY (board_key, seq)
		) WITHOUT ROWID`,
		`CREATE UNIQUE INDEX board_events_dedup ON board_events(board_key, dedup_key) WHERE dedup_key <> ''`,
		`CREATE INDEX board_events_task   ON board_events(task_id)`,
		`CREATE INDEX board_events_parent ON board_events(parent_task_id) WHERE parent_task_id IS NOT NULL`,
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt); err != nil {
			return err
		}
	}
	for _, kv := range [][2]string{
		{metaKeyNextTaskSeq, "0"},
		{metaKeyCommitSeq, "0"},
		{metaKeyReadCursorsInitialized, "0"},
	} {
		if _, err := tx.Exec(`INSERT OR IGNORE INTO meta(key, value) VALUES(?, ?)`, kv[0], kv[1]); err != nil {
			return err
		}
	}
	return nil
}

// 基础路径访问方法（与 FileStore 保持一致的目录推导）。
func (s *SQLStore) RootDir() string     { return s.rootDir }
func (s *SQLStore) RunDir() string      { return s.runDir }
func (s *SQLStore) LogsDir() string     { return s.logsDir }
func (s *SQLStore) UploadsDir() string  { return s.uploadsDir }
func (s *SQLStore) AvatarsDir() string  { return s.avatarsDir }
func (s *SQLStore) ThreadsDir() string  { return s.threadsDir }
func (s *SQLStore) ProjectsDir() string { return s.projectsDir }

// GeneratedContentStore 返回同根目录下的统一生成内容存储。
func (s *SQLStore) GeneratedContentStore() *GeneratedContentStore {
	return NewGeneratedContentStore(s.rootDir)
}

// Bootstrap 初始化基础目录结构并清理已停用的旧内置技能目录。
func (s *SQLStore) Bootstrap() error {
	dirs := []string{
		s.rootDir, s.configDir, s.stateDir, s.runDir, s.logsDir,
		s.sharedDir, s.sharedSkillsDir, s.botsDir, s.botsSharedDir,
		s.threadsDir, s.projectsDir, s.avatarsDir,
	}
	for _, dir := range dirs {
		if err := os.MkdirAll(dir, storeDirPerm); err != nil {
			return err
		}
	}
	_ = os.RemoveAll(filepath.Join(s.sharedSkillsDir, RetiredInboxSkillName))
	return nil
}

// ResetUploads 启动时清空 uploads/ 临时上传目录。
func (s *SQLStore) ResetUploads() error {
	return os.RemoveAll(s.uploadsDir)
}

// WALCheckpointResult PRAGMA wal_checkpoint(TRUNCATE) 返回的三列值。
type WALCheckpointResult struct {
	// Busy 非 0 表示有其他连接阻塞未能完成截断。
	Busy int
	// Log WAL 中剩余帧数。
	Log int
	// Checkpointed 已写回主库的帧数。
	Checkpointed int
}

// WALCheckpointTruncate 在写连接上执行 PRAGMA wal_checkpoint(TRUNCATE) 并返回三列结果。
func (s *SQLStore) WALCheckpointTruncate() (WALCheckpointResult, error) {
	var res WALCheckpointResult
	if s.writeDB == nil {
		return res, errors.New("写连接未打开")
	}
	err := s.writeDB.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&res.Busy, &res.Log, &res.Checkpointed)
	if err != nil {
		return res, err
	}
	if res.Busy != 0 {
		log.Printf("[store] WAL 截断未完成：仍有连接阻塞（busy=%d log=%d checkpointed=%d）", res.Busy, res.Log, res.Checkpointed)
	}
	return res, nil
}

// Close 优雅停机：先排空并关闭读连接池，再执行 WAL TRUNCATE 截断并检查三列返回值，最后关闭写连接。
func (s *SQLStore) Close() error {
	s.closeMu.Lock()
	defer s.closeMu.Unlock()
	if s.closed {
		return nil
	}
	s.closed = true
	var firstErr error
	if s.readDB != nil {
		if err := s.readDB.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
		s.readDB = nil
	}
	if s.writeDB != nil {
		if _, err := s.WALCheckpointTruncate(); err != nil {
			if firstErr == nil {
				firstErr = err
			}
		}
		if err := s.writeDB.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
		s.writeDB = nil
	}
	return firstErr
}

// nowTimestamp 返回当前（或注入的固定）时间戳。
func (s *SQLStore) nowTimestamp() protocol.Timestamp {
	if s.now != nil {
		return s.now()
	}
	return protocol.NowTimestamp()
}

// 事务重入守卫辅助函数。

// goroutineID 解析当前协程号用于检测同协程在回调内重入 Store。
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

// checkTxReentry 若当前协程正处于 Store 事务回调内则返回 ErrTxReentrant。
func (s *SQLStore) checkTxReentry() error {
	owner := s.txOwner.Load()
	if owner == 0 {
		return nil
	}
	if owner == goroutineID() {
		return ErrTxReentrant
	}
	return nil
}

// withWriteTx 串行开启 BEGIN IMMEDIATE 写事务、维护重入守卫并提交/回滚。
func (s *SQLStore) withWriteTx(fn func(tx *sql.Tx) error) error {
	if err := s.checkTxReentry(); err != nil {
		return err
	}
	s.txMu.Lock()
	defer s.txMu.Unlock()
	s.txOwner.Store(goroutineID())
	defer s.txOwner.Store(0)
	if s.writeDB == nil {
		return errors.New("写连接未打开")
	}
	ctx := context.Background()
	tx, err := s.writeDB.BeginTx(ctx, &sql.TxOptions{ReadOnly: false})
	if err != nil {
		return err
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback()
		return err
	}
	return tx.Commit()
}
