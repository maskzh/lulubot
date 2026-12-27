package store

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/gofrs/flock"
	"github.com/google/uuid"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// OpenMode 存储打开模式：server 模式负责看板派生副本对账，CLI 模式绝不重建 board.jsonl。
type OpenMode int

const (
	// OpenModeServer 常驻 server 模式：允许迁移、清理并按需对账/重建 board.jsonl。
	OpenModeServer OpenMode = iota
	// OpenModeCLI 本地 CLI 模式：只读/导出或离线操作，绝不重建 board.jsonl。
	OpenModeCLI
)

// OpenOptions store.Open 启动选项。
type OpenOptions struct {
	// Mode 打开模式（默认 OpenModeServer）。
	Mode OpenMode
	// Now 可注入时钟（测试使用固定时钟；nil 使用 protocol.NowTimestamp）。
	Now func() protocol.Timestamp
	// ReadOnly 预留：CLI 只读场景可由调用方控制是否使用写能力。
	ReadOnly bool
}

// openFaultHook 测试用故障注入钩子：在关键落盘点触发（生产为 nil）。
var openFaultHook func(stage, detail string)

func fireOpenFault(stage, detail string) {
	if openFaultHook != nil {
		openFaultHook(stage, detail)
	}
}

// sqliteSchemaMarker state/schema.json 的 SQLite 布局标记。
type sqliteSchemaMarker struct {
	Version int    `json:"version"`
	Storage string `json:"storage"`
}

const (
	// sqliteStorageMarker schema.json 标记 SQLite 存储的 storage 字段值。
	sqliteStorageMarker = "sqlite"
)

// legacySchemaFile state/schema.json 旧 JSON 布局读取结构（兼容 version 与可选 storage）。
type legacySchemaFile struct {
	Version int    `json:"version"`
	Storage string `json:"storage"`
}

// backupFileEntry 清单中单个备份文件的相对路径、字节数与校验和。
type backupFileEntry struct {
	Path   string `json:"path"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// backupCounts 清单记录的各实体计数。
type backupCounts struct {
	Bots             int `json:"bots"`
	Threads          int `json:"threads"`
	Projects         int `json:"projects"`
	ActiveTasks      int `json:"activeTasks"`
	ArchivedTasks    int `json:"archivedTasks"`
	ActiveSurfaces   int `json:"activeSurfaces"`
	ArchivedSurfaces int `json:"archivedSurfaces"`
	Schedules        int `json:"schedules"`
	ReadCursors      int `json:"readCursors"`
	Boards           int `json:"boards"`
	BoardEvents      int `json:"boardEvents"`
}

// backupManifest 一次性导入备份清单（manifest.json）。
type backupManifest struct {
	ManifestID   string            `json:"manifest_id"`
	CreatedAt    string            `json:"created_at"`
	SourceHome   string            `json:"source_home"`
	SchemaBefore int               `json:"schema_before"`
	Files        []backupFileEntry `json:"files"`
	CleanupFiles []string          `json:"cleanup_files"`
	Counts       backupCounts      `json:"counts"`
}

// cleanupStateJSONSchema 待清理旧文件清单集合（原 state/*.json 中已入库的 7 个文件）。
var legacyStateCleanupFiles = map[string]struct{}{
	"bots.json":         {},
	"threads.json":      {},
	"projects.json":     {},
	"tasks.json":        {},
	"surfaces.json":     {},
	"schedules.json":    {},
	"read-cursors.json": {},
}

// Open 打开或初始化指定数据根目录的 SQLStore（须在持有 server 单实例锁后调用）。
func Open(home string, opts OpenOptions) (*SQLStore, error) {
	paths := deriveSQLStorePaths(home)
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = protocol.NowTimestamp
	}
	if err := os.MkdirAll(paths.rootDir, storeDirPerm); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(paths.stateDir, storeDirPerm); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(paths.runDir, storeDirPerm); err != nil {
		return nil, err
	}
	// 迁移期互斥文件锁（run/store.lock）
	lock := flock.New(filepath.Join(paths.runDir, "store.lock"))
	if err := lock.Lock(); err != nil {
		return nil, fmt.Errorf("获取迁移文件锁失败: %w", err)
	}
	defer func() { _ = lock.Unlock() }()

	if fileExistsSQL(paths.dbPath) {
		if opts.ReadOnly {
			return openReadOnlyExistingSQLStore(paths, nowFn)
		}
		return openExistingSQLStore(paths, opts, nowFn)
	}
	if opts.ReadOnly {
		return nil, fmt.Errorf("数据库不存在，无法只读打开: %s", paths.dbPath)
	}

	schemaPath := filepath.Join(paths.stateDir, schemaFileName)
	schema, schemaExists, err := readLegacySchemaFile(schemaPath)
	if err != nil {
		return nil, err
	}
	if schemaExists && schema.Version >= sqliteSchemaV3Version {
		return nil, fmt.Errorf("schema.json 已标记为 SQLite v%d 但 %s 缺失，拒绝降级重导", schema.Version, paths.dbPath)
	}

	legacyExists, err := detectLegacyData(paths)
	if err != nil {
		return nil, err
	}
	if !legacyExists {
		return createFreshSQLStore(paths, opts, nowFn)
	}

	// schema.json >= 2 时必须存在且可解析的 threads.json（同 loadThreadsStrict）
	if schema.Version >= SchemaVersionCurrent {
		threadsPath := filepath.Join(paths.stateDir, "threads.json")
		if err := validateLegacyThreadsFile(threadsPath); err != nil {
			return nil, fmt.Errorf("旧数据校验失败，拒绝启动: %w", err)
		}
	}

	if err := importLegacyIntoSQLite(paths, schema.Version, nowFn); err != nil {
		return nil, err
	}
	return openExistingSQLStore(paths, opts, nowFn)
}

func fileExistsSQL(path string) bool {
	_, err := os.Stat(path)
	return err == nil || !errors.Is(err, os.ErrNotExist)
}

func readLegacySchemaFile(path string) (legacySchemaFile, bool, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return legacySchemaFile{}, false, nil
		}
		return legacySchemaFile{}, false, err
	}
	var schema legacySchemaFile
	if err := json.Unmarshal(data, &schema); err != nil {
		return legacySchemaFile{}, false, fmt.Errorf("state/schema.json 损坏: %w", err)
	}
	return schema, true, nil
}

// validateLegacyThreadsFile 与 legacy loadThreadsStrict 等价校验：非空、合法 JSON 数组且不为 null。
func validateLegacyThreadsFile(path string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("读取 %s 失败: %w", path, err)
	}
	if strings.TrimSpace(string(data)) == "null" {
		return fmt.Errorf("读取 %s 失败：内容为空", path)
	}
	var threads []protocol.Thread
	if err := json.Unmarshal(data, &threads); err != nil {
		return fmt.Errorf("解析 %s 失败: %w", path, err)
	}
	return nil
}

// detectLegacyData 判断是否存在需要迁移的旧 JSON/JSONL 数据。
func detectLegacyData(paths sqlStorePaths) (bool, error) {
	entries, err := os.ReadDir(paths.stateDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			entries = nil
		} else {
			return false, err
		}
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name == SQLiteDBFileName || strings.HasPrefix(name, SQLiteDBFileName+"-") ||
			strings.HasPrefix(name, SQLiteDBFileName+importingDBSuffix) {
			continue
		}
		return true, nil
	}
	// 即使 state 为空，只要存在旧 history/board 文件也算旧数据
	found := false
	err = filepath.WalkDir(paths.rootDir, func(p string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			if p != paths.rootDir && (d.Name() == backupsDirName || d.Name() == "logs" || d.Name() == "generated-content") {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		base := d.Name()
		if base == HistoryFileName || base == BoardEntriesFileName || base == BoardStateFileName {
			found = true
			return filepath.SkipAll
		}
		return nil
	})
	if err != nil && !errors.Is(err, filepath.SkipAll) {
		return false, err
	}
	return found, nil
}

// createFreshSQLStore 无旧数据时创建全新 SQLite 库并写入 schema.json v3。
func createFreshSQLStore(paths sqlStorePaths, opts OpenOptions, nowFn func() protocol.Timestamp) (*SQLStore, error) {
	st, err := openSQLStoreForRoot(paths.rootDir, nowFn)
	if err != nil {
		return nil, err
	}
	if err := st.withWriteTx(func(tx *sql.Tx) error {
		return metaSetTx(tx, metaKeyCleanupStage, cleanupStageDone)
	}); err != nil {
		_ = st.Close()
		return nil, err
	}
	if err := writeSchemaMarker(filepath.Join(paths.stateDir, schemaFileName)); err != nil {
		_ = st.Close()
		return nil, err
	}
	if opts.Mode == OpenModeServer {
		if err := st.ensureBoardPublisher().ReconcileAll(); err != nil {
			_ = st.Close()
			return nil, err
		}
	}
	return st, nil
}

// validateSQLiteDatabaseFile 在打开写连接前只读校验已有库：可打开、quick_check 正常、user_version 合法。
func validateSQLiteDatabaseFile(dbPath string, readOnly bool) (int, error) {
	mode := "rw"
	if readOnly {
		mode = "ro"
	}
	dsn := "file:" + dbPath + "?mode=" + mode + "&_pragma=busy_timeout(5000)"
	if readOnly && !sqliteHasPendingWAL(dbPath) {
		dsn = sqliteImmutableReadDSN(dbPath)
	}
	db, err := sql.Open(sqliteDriverName, dsn)
	if err != nil {
		return 0, fmt.Errorf("打开数据库失败: %w", err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	if err := db.Ping(); err != nil {
		return 0, fmt.Errorf("数据库无法打开: %w", err)
	}
	rows, err := db.Query("PRAGMA quick_check")
	if err != nil {
		return 0, fmt.Errorf("数据库 quick_check 失败: %w", err)
	}
	checked := false
	for rows.Next() {
		var result string
		if err := rows.Scan(&result); err != nil {
			rows.Close()
			return 0, fmt.Errorf("数据库 quick_check 读取失败: %w", err)
		}
		if !strings.EqualFold(strings.TrimSpace(result), "ok") {
			rows.Close()
			return 0, fmt.Errorf("数据库 quick_check 异常: %s", result)
		}
		checked = true
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return 0, fmt.Errorf("数据库 quick_check 失败: %w", err)
	}
	rows.Close()
	if !checked {
		return 0, errors.New("数据库 quick_check 未返回结果")
	}
	var version int
	if err := db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		return 0, fmt.Errorf("读取 user_version 失败: %w", err)
	}
	if version == 0 {
		return 0, errors.New("数据库 user_version=0（未初始化或损坏），拒绝启动")
	}
	if version > currentSQLiteSchemaVersion {
		return 0, fmt.Errorf("数据库 user_version=%d 高于当前支持版本 %d，拒绝启动", version, currentSQLiteSchemaVersion)
	}
	return version, nil
}

// openExistingSQLStore 打开已存在的库：校验 → 升级 → 幂等清理 → 读池校验 → server 模式对账看板。
func openExistingSQLStore(paths sqlStorePaths, opts OpenOptions, nowFn func() protocol.Timestamp) (*SQLStore, error) {
	if _, err := validateSQLiteDatabaseFile(paths.dbPath, false); err != nil {
		return nil, fmt.Errorf("数据库校验失败，拒绝启动: %w", err)
	}
	writeDB, err := openSQLiteWriteDB(paths.dbPath)
	if err != nil {
		return nil, err
	}
	stage, ok, err := stringMetaDB(writeDB, metaKeyCleanupStage)
	if err != nil {
		_ = writeDB.Close()
		return nil, err
	}
	if !ok || stage == "" {
		// 兼容无清理阶段的已初始化库：补齐标记
		if err := setMetaDB(writeDB, metaKeyCleanupStage, cleanupStageDone); err != nil {
			_ = writeDB.Close()
			return nil, err
		}
		if err := writeSchemaMarker(filepath.Join(paths.stateDir, schemaFileName)); err != nil {
			_ = writeDB.Close()
			return nil, err
		}
	} else if stage == cleanupStagePending {
		manifestID, _, err := stringMetaDB(writeDB, metaKeyManifestID)
		if err != nil {
			_ = writeDB.Close()
			return nil, err
		}
		if err := runPendingCleanup(writeDB, paths, manifestID); err != nil {
			_ = writeDB.Close()
			return nil, fmt.Errorf("旧文件清理未完成，拒绝启动: %w", err)
		}
	} else if stage != cleanupStageDone {
		_ = writeDB.Close()
		return nil, fmt.Errorf("未知的 cleanup_stage=%q", stage)
	}
	readDB, err := openSQLiteReadDB(paths.dbPath)
	if err != nil {
		_ = writeDB.Close()
		return nil, err
	}
	st := newSQLStoreFromPaths(paths, nowFn)
	st.writeDB = writeDB
	st.readDB = readDB
	if opts.Mode == OpenModeServer {
		if err := st.ensureBoardPublisher().ReconcileAll(); err != nil {
			_ = st.Close()
			return nil, fmt.Errorf("看板派生副本对账失败: %w", err)
		}
	}
	return st, nil
}

// openReadOnlyExistingSQLStore 只读打开已有库（单只读连接池，不写库、不清理、不重建 board.jsonl）。
func openReadOnlyExistingSQLStore(paths sqlStorePaths, nowFn func() protocol.Timestamp) (*SQLStore, error) {
	if _, err := validateSQLiteDatabaseFile(paths.dbPath, true); err != nil {
		return nil, fmt.Errorf("数据库校验失败，拒绝打开: %w", err)
	}
	readDB, err := openSQLiteReadOnlyDB(paths.dbPath)
	if err != nil {
		return nil, err
	}
	stage, ok, err := stringMetaDB(readDB, metaKeyCleanupStage)
	if err != nil {
		_ = readDB.Close()
		return nil, err
	}
	if ok && stage == cleanupStagePending {
		_ = readDB.Close()
		return nil, errors.New("旧文件清理未完成，只读模式不能继续清理，拒绝打开")
	}
	if ok && stage != cleanupStageDone && stage != "" {
		_ = readDB.Close()
		return nil, fmt.Errorf("未知的 cleanup_stage=%q", stage)
	}
	st := newSQLStoreFromPaths(paths, nowFn)
	st.readDB = readDB
	return st, nil
}

func stringMetaDB(db *sql.DB, key string) (string, bool, error) {
	var value string
	err := db.QueryRow(`SELECT value FROM meta WHERE key=?`, key).Scan(&value)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", false, nil
		}
		return "", false, err
	}
	return value, true, nil
}

func setMetaDB(db *sql.DB, key, value string) error {
	_, err := db.Exec(`INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`, key, value)
	return err
}

func isSQLiteSchemaMarker(data []byte) bool {
	var marker sqliteSchemaMarker
	if json.Unmarshal(data, &marker) != nil {
		return false
	}
	return marker.Version == sqliteSchemaV3Version && marker.Storage == sqliteStorageMarker
}

func writeSchemaMarker(path string) error {
	data, err := json.Marshal(sqliteSchemaMarker{Version: sqliteSchemaV3Version, Storage: sqliteStorageMarker})
	if err != nil {
		return err
	}
	return util.WriteFileAtomic(path, data, storeFilePerm)
}

// ===== 备份、清单与清理 =====

func sha256File(path string) (int64, string, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, "", err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return 0, "", err
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

// collectBackupFiles 收集需要备份的旧文件相对路径（state/ 全量、全部 history/board 文件）。
func collectBackupFiles(paths sqlStorePaths) ([]string, error) {
	seen := make(map[string]struct{})
	add := func(abs string) {
		rel, err := filepath.Rel(paths.rootDir, abs)
		if err != nil {
			return
		}
		rel = filepath.ToSlash(rel)
		if strings.HasPrefix(rel, "backups/") {
			return
		}
		seen[rel] = struct{}{}
	}
	entries, err := os.ReadDir(paths.stateDir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name == SQLiteDBFileName || strings.HasPrefix(name, SQLiteDBFileName+"-") || strings.HasPrefix(name, SQLiteDBFileName+importingDBSuffix) {
			continue
		}
		add(filepath.Join(paths.stateDir, name))
	}
	err = filepath.WalkDir(paths.rootDir, func(p string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			if p != paths.rootDir && (d.Name() == backupsDirName || d.Name() == "logs" || d.Name() == "generated-content") {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		base := d.Name()
		if base == HistoryFileName || base == BoardEntriesFileName || base == BoardStateFileName {
			add(p)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	files := make([]string, 0, len(seen))
	for rel := range seen {
		files = append(files, rel)
	}
	sort.Strings(files)
	return files, nil
}

// createImportBackup 将旧文件原样复制到 <HOME>/backups/sqlite-import-<UTC时间戳>/ 并生成清单数据。
func createImportBackup(paths sqlStorePaths, schemaBefore int, counts backupCounts) (backupManifest, string, error) {
	files, err := collectBackupFiles(paths)
	if err != nil {
		return backupManifest{}, "", err
	}
	now := time.Now().UTC()
	stamp := now.Format("20060102-150405")
	backupsRoot := filepath.Join(paths.rootDir, backupsDirName)
	if err := os.MkdirAll(backupsRoot, storeDirPerm); err != nil {
		return backupManifest{}, "", err
	}
	backupDir := filepath.Join(backupsRoot, importBackupPrefix+stamp)
	for i := 1; ; i++ {
		if _, err := os.Stat(backupDir); errors.Is(err, os.ErrNotExist) {
			break
		}
		backupDir = filepath.Join(backupsRoot, fmt.Sprintf("%s%s-%d", importBackupPrefix, stamp, i))
	}
	if err := os.MkdirAll(backupDir, storeDirPerm); err != nil {
		return backupManifest{}, "", err
	}

	manifest := backupManifest{
		ManifestID:   uuid.NewString(),
		CreatedAt:    now.Format(time.RFC3339Nano),
		SourceHome:   paths.rootDir,
		SchemaBefore: schemaBefore,
		Files:        make([]backupFileEntry, 0, len(files)),
		Counts:       counts,
	}
	for _, rel := range files {
		src := filepath.Join(paths.rootDir, filepath.FromSlash(rel))
		dst := filepath.Join(backupDir, filepath.FromSlash(rel))
		size, sum, err := copyFileToBackup(src, dst)
		if err != nil {
			return backupManifest{}, "", fmt.Errorf("备份 %s 失败: %w", rel, err)
		}
		manifest.Files = append(manifest.Files, backupFileEntry{Path: rel, Size: size, SHA256: sum})
		base := filepath.Base(rel)
		dir := filepath.Dir(rel)
		if dir == "state" {
			if _, ok := legacyStateCleanupFiles[base]; ok {
				manifest.CleanupFiles = append(manifest.CleanupFiles, rel)
				continue
			}
		}
		if base == HistoryFileName || base == BoardStateFileName {
			manifest.CleanupFiles = append(manifest.CleanupFiles, rel)
		}
	}
	sort.Strings(manifest.CleanupFiles)
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return backupManifest{}, "", err
	}
	data = append(data, '\n')
	if err := util.WriteFileAtomic(filepath.Join(backupDir, manifestFileName), data, storeFilePerm); err != nil {
		return backupManifest{}, "", err
	}
	return manifest, backupDir, nil
}

func copyFileToBackup(src, dst string) (int64, string, error) {
	info, err := os.Lstat(src)
	if err != nil {
		return 0, "", err
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return 0, "", fmt.Errorf("非常规文件")
	}
	if err := os.MkdirAll(filepath.Dir(dst), storeDirPerm); err != nil {
		return 0, "", err
	}
	in, err := os.Open(src)
	if err != nil {
		return 0, "", err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, info.Mode().Perm())
	if err != nil {
		return 0, "", err
	}
	h := sha256.New()
	n, copyErr := io.Copy(io.MultiWriter(out, h), in)
	if syncErr := out.Sync(); copyErr == nil {
		copyErr = syncErr
	}
	if closeErr := out.Close(); copyErr == nil {
		copyErr = closeErr
	}
	if copyErr != nil {
		return 0, "", copyErr
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

// findManifestByID 在 <HOME>/backups 下按 manifest_id 查找清单。
func findManifestByID(paths sqlStorePaths, manifestID string) (backupManifest, string, error) {
	if strings.TrimSpace(manifestID) == "" {
		return backupManifest{}, "", errors.New("meta.manifest_id 为空")
	}
	backupsRoot := filepath.Join(paths.rootDir, backupsDirName)
	entries, err := os.ReadDir(backupsRoot)
	if err != nil {
		return backupManifest{}, "", err
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		dir := filepath.Join(backupsRoot, entry.Name())
		data, err := os.ReadFile(filepath.Join(dir, manifestFileName))
		if err != nil {
			continue
		}
		var manifest backupManifest
		if json.Unmarshal(data, &manifest) != nil {
			continue
		}
		if manifest.ManifestID == manifestID {
			return manifest, dir, nil
		}
	}
	return backupManifest{}, "", fmt.Errorf("找不到 manifest_id=%s 对应的备份清单", manifestID)
}

func loadCleanupDeletedSet(db *sql.DB) (map[string]struct{}, error) {
	raw, ok, err := stringMetaDB(db, metaKeyCleanupDeletedFiles)
	if err != nil {
		return nil, err
	}
	set := make(map[string]struct{})
	if !ok || strings.TrimSpace(raw) == "" {
		return set, nil
	}
	var paths []string
	if err := json.Unmarshal([]byte(raw), &paths); err != nil {
		return nil, fmt.Errorf("解析清理进度失败: %w", err)
	}
	for _, p := range paths {
		set[p] = struct{}{}
	}
	return set, nil
}

func saveCleanupDeletedSet(db *sql.DB, set map[string]struct{}) error {
	paths := make([]string, 0, len(set))
	for p := range set {
		paths = append(paths, p)
	}
	sort.Strings(paths)
	data, err := json.Marshal(paths)
	if err != nil {
		return err
	}
	return setMetaDB(db, metaKeyCleanupDeletedFiles, string(data))
}

// runPendingCleanup 清单驱动逐文件 sha256 校验清理（严禁通删 state/*.json），冲突时保留文件并拒绝启动。
func runPendingCleanup(db *sql.DB, paths sqlStorePaths, manifestID string) error {
	manifest, _, err := findManifestByID(paths, manifestID)
	if err != nil {
		return err
	}
	deletedSet, err := loadCleanupDeletedSet(db)
	if err != nil {
		return err
	}
	manifestByPath := make(map[string]backupFileEntry, len(manifest.Files))
	for _, f := range manifest.Files {
		manifestByPath[f.Path] = f
	}
	cleanupSet := make(map[string]struct{}, len(manifest.CleanupFiles))
	for _, rel := range manifest.CleanupFiles {
		cleanupSet[rel] = struct{}{}
	}

	var conflicts []string
	type cleanupTarget struct {
		rel string
		abs string
	}
	var toDelete []cleanupTarget
	var absentCleanup []string

	// 1. 校验待清理文件哈希 / 重现
	for _, rel := range manifest.CleanupFiles {
		entry, ok := manifestByPath[rel]
		if !ok {
			conflicts = append(conflicts, fmt.Sprintf("%s 未在 manifest.files 中记录", rel))
			continue
		}
		abs := filepath.Join(paths.rootDir, filepath.FromSlash(rel))
		if !pathWithinRoot(paths.rootDir, abs) {
			conflicts = append(conflicts, fmt.Sprintf("%s 越界", rel))
			continue
		}
		info, statErr := os.Lstat(abs)
		if errors.Is(statErr, os.ErrNotExist) {
			absentCleanup = append(absentCleanup, rel)
			continue
		}
		if statErr != nil {
			return statErr
		}
		if info.IsDir() {
			conflicts = append(conflicts, fmt.Sprintf("%s 不是普通文件", rel))
			continue
		}
		if _, reappeared := deletedSet[rel]; reappeared {
			conflicts = append(conflicts, fmt.Sprintf("%s 被外部重现", rel))
			continue
		}
		_, sum, hashErr := sha256File(abs)
		if hashErr != nil {
			return hashErr
		}
		if sum != entry.SHA256 {
			conflicts = append(conflicts, fmt.Sprintf("%s 内容已变更", rel))
			continue
		}
		toDelete = append(toDelete, cleanupTarget{rel: rel, abs: abs})
	}

	// 2. 校验保留的清单文件未被篡改（schema.json 由清理阶段重写，跳过校验）
	for _, f := range manifest.Files {
		if _, isCleanup := cleanupSet[f.Path]; isCleanup {
			continue
		}
		abs := filepath.Join(paths.rootDir, filepath.FromSlash(f.Path))
		info, statErr := os.Lstat(abs)
		if statErr != nil {
			if errors.Is(statErr, os.ErrNotExist) {
				continue
			}
			return statErr
		}
		if info.IsDir() {
			conflicts = append(conflicts, fmt.Sprintf("%s 不是普通文件", f.Path))
			continue
		}
		_, sum, hashErr := sha256File(abs)
		if hashErr != nil {
			return hashErr
		}
		if f.Path == "state/"+schemaFileName && sum != f.SHA256 {
			// schema.json 可能已被清理阶段自身原子改写为 v3 标记（改写后崩溃恢复），仅此情况豁免
			data, readErr := os.ReadFile(abs)
			if readErr != nil {
				return readErr
			}
			if isSQLiteSchemaMarker(data) {
				continue
			}
		}
		if sum != f.SHA256 {
			conflicts = append(conflicts, fmt.Sprintf("%s 内容已变更", f.Path))
		}
	}

	// 3. 检测新增文件：state 目录内非运行时文件 + 全目录新增 history/board 文件
	if entries, readErr := os.ReadDir(paths.stateDir); readErr == nil {
		for _, entry := range entries {
			if entry.IsDir() {
				continue
			}
			name := entry.Name()
			if name == SQLiteDBFileName || name == SQLiteDBFileName+"-wal" || name == SQLiteDBFileName+"-shm" {
				continue
			}
			rel := "state/" + name
			if _, ok := manifestByPath[rel]; ok {
				continue
			}
			if name == schemaFileName {
				// 原始无 schema.json 时，清理阶段改写出的 v3 标记（崩溃恢复）允许存在
				if data, err := os.ReadFile(filepath.Join(paths.stateDir, name)); err == nil && isSQLiteSchemaMarker(data) {
					continue
				}
			}
			conflicts = append(conflicts, fmt.Sprintf("发现新增文件 %s", rel))
		}
	} else if !errors.Is(readErr, os.ErrNotExist) {
		return readErr
	}
	_ = filepath.WalkDir(paths.rootDir, func(p string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if d.IsDir() {
			if p != paths.rootDir && (d.Name() == backupsDirName || d.Name() == "logs" || d.Name() == "generated-content") {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		base := d.Name()
		if base != HistoryFileName && base != BoardStateFileName && base != BoardEntriesFileName {
			return nil
		}
		rel, err := filepath.Rel(paths.rootDir, p)
		if err != nil {
			return nil
		}
		rel = filepath.ToSlash(rel)
		if _, ok := manifestByPath[rel]; !ok {
			conflicts = append(conflicts, fmt.Sprintf("发现新增文件 %s", rel))
		}
		return nil
	})

	if len(conflicts) > 0 {
		return fmt.Errorf("清理冲突（保留全部文件并拒绝启动）: %s", strings.Join(conflicts, "; "))
	}

	// 4. 记录缺席的清理文件为已删除，再逐文件删除并持久化进度（支持逐文件崩溃恢复）
	changedProgress := false
	for _, rel := range absentCleanup {
		if _, ok := deletedSet[rel]; !ok {
			deletedSet[rel] = struct{}{}
			changedProgress = true
		}
	}
	if changedProgress {
		if err := saveCleanupDeletedSet(db, deletedSet); err != nil {
			return err
		}
	}
	for _, target := range toDelete {
		if err := os.Remove(target.abs); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("删除旧文件 %s 失败: %w", target.rel, err)
		}
		_ = syncDir(filepath.Dir(target.abs))
		deletedSet[target.rel] = struct{}{}
		if err := saveCleanupDeletedSet(db, deletedSet); err != nil {
			return err
		}
		fireOpenFault("cleanup_file_deleted", target.rel)
	}

	// 5. 全部清理完后原子改写 schema.json v3，再更新 cleanup_stage=done
	schemaPath := filepath.Join(paths.stateDir, schemaFileName)
	fireOpenFault("before_schema_write", schemaPath)
	if err := writeSchemaMarker(schemaPath); err != nil {
		return err
	}
	fireOpenFault("after_schema_write", schemaPath)
	if err := setMetaDB(db, metaKeyCleanupStage, cleanupStageDone); err != nil {
		return err
	}
	return nil
}

func pathWithinRoot(root, target string) bool {
	rel, err := filepath.Rel(root, target)
	if err != nil {
		return false
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return false
	}
	return true
}
