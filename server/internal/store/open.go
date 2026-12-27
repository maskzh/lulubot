package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/maskzh/lulubot/server/internal/util"
	"os"
	"path/filepath"
	"strings"
)

var legacyStateFiles = []string{"bots.json", "threads.json", "tasks.json", "projects.json", "surfaces.json", "schedules.json", "read-cursors.json"} // legacyStateFiles 旧版 JSON 状态文件名清单。

// legacyArtifactDirName 旧版制品库目录名，仅用于启动时一次性目录迁移。
const legacyArtifactDirName = "generated-content"

// checkArtifactDirEntry 用 Lstat 校验目录项：不存在返回 false；符号链接（含悬空链接）或非目录一律拒绝。
func checkArtifactDirEntry(path, label string) (bool, error) {
	info, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return false, nil
		}
		return false, err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return false, fmt.Errorf("%s 不能是符号链接，拒绝启动（%s）", label, path)
	}
	if !info.IsDir() {
		return false, fmt.Errorf("%s 不是目录，拒绝启动（%s）", label, path)
	}
	return true, nil
}

// migrateArtifactDir 在打开数据库前把旧版 generated-content/ 原子改名为 artifacts/；两目录并存时拒绝启动。
func migrateArtifactDir(rootDir string) error {
	legacyDir := filepath.Join(rootDir, legacyArtifactDirName)
	targetDir := filepath.Join(rootDir, ArtifactsDirName)
	legacyExists, err := checkArtifactDirEntry(legacyDir, legacyArtifactDirName+"/")
	if err != nil {
		return err
	}
	targetExists, err := checkArtifactDirEntry(targetDir, ArtifactsDirName+"/")
	if err != nil {
		return err
	}
	if legacyExists && targetExists {
		return fmt.Errorf("旧版 %s/ 与 %s/ 目录同时存在，拒绝启动（数据目录：%s）", legacyArtifactDirName, ArtifactsDirName, rootDir)
	}
	if legacyExists {
		if err := os.Rename(legacyDir, targetDir); err != nil {
			return fmt.Errorf("迁移 %s/ 到 %s/ 失败: %w", legacyArtifactDirName, ArtifactsDirName, err)
		}
	}
	return nil
}

func Open(home string) (*SQLStore, error) {
	paths := deriveSQLStorePaths(home)
	if err := migrateArtifactDir(paths.rootDir); err != nil {
		return nil, err
	}
	if fileExists(paths.dbPath) {
		empty, err := validateExistingSQLite(paths.dbPath)
		if err != nil {
			return nil, fmt.Errorf("数据库校验失败，拒绝启动: %w", err)
		}
		if empty && legacyStatePresent(paths) {
			return nil, fmt.Errorf("%w（空数据库与旧状态文件共存，数据目录：%s）", ErrLegacyDataNeedsMigration, paths.rootDir)
		}
		return openSQLiteStore(paths)
	}
	if legacyStatePresent(paths) {
		return nil, fmt.Errorf("%w（数据目录：%s）", ErrLegacyDataNeedsMigration, paths.rootDir)
	}
	for _, dir := range []string{paths.rootDir, paths.runDir} {
		if err := os.MkdirAll(dir, storeDirPerm); err != nil {
			return nil, err
		}
	}
	if err := ensureSQLiteFile(paths.dbPath); err != nil {
		return nil, fmt.Errorf("准备数据库文件失败: %w", err)
	}
	st, err := openSQLiteStore(paths)
	if err != nil {
		return nil, err
	}
	if err := writeSchemaMarker(filepath.Join(paths.stateDir, schemaFileName)); err != nil {
		_ = st.Close()
		return nil, err
	}
	return st, nil
}
func fileExists(path string) bool { _, err := os.Stat(path); return !os.IsNotExist(err) }
func legacyStatePresent(paths sqlStorePaths) bool {
	for _, name := range legacyStateFiles {
		if fileExists(filepath.Join(paths.stateDir, name)) {
			return true
		}
	}
	var marker struct {
		Version int `json:"version"`
	}
	data, err := os.ReadFile(filepath.Join(paths.stateDir, schemaFileName))
	return err == nil && json.Unmarshal(data, &marker) == nil && marker.Version == 2
}
func validateExistingSQLite(dbPath string) (bool, error) {
	db, err := sql.Open(sqliteDriverName, "file:"+dbPath+"?mode=rw&_txlock=deferred&_pragma=busy_timeout(5000)")
	if err != nil {
		return false, fmt.Errorf("打开数据库失败: %w", err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	results, err := queryStrings(db, "PRAGMA quick_check")
	if err != nil {
		return false, fmt.Errorf("数据库 quick_check 失败: %w", err)
	}
	if len(results) != 1 || !strings.EqualFold(strings.TrimSpace(results[0]), "ok") {
		return false, fmt.Errorf("数据库 quick_check 异常: %v", results)
	}
	tx, err := db.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return false, fmt.Errorf("开启只读事务失败: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	var version int
	if err := tx.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		return false, fmt.Errorf("读取 user_version 失败: %w", err)
	}
	if version < 0 {
		return false, fmt.Errorf("数据库 user_version=%d 为负数，拒绝启动", version)
	}
	if version > currentSQLiteSchemaVersion {
		return false, fmt.Errorf("数据库 user_version=%d 高于当前支持版本 %d", version, currentSQLiteSchemaVersion)
	}
	if version != 0 {
		return false, nil
	}
	var tables int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'`).Scan(&tables); err != nil {
		return false, fmt.Errorf("检查数据库表失败: %w", err)
	}
	if tables > 0 {
		return false, errors.New("数据库 user_version=0 且已存在表，拒绝启动")
	}
	return true, nil
}
func openSQLiteStore(paths sqlStorePaths) (*SQLStore, error) {
	writeDB, err := openSQLiteWriteDB(paths.dbPath)
	if err != nil {
		return nil, err
	}
	readDB, err := openSQLiteReadDB(paths.dbPath)
	if err != nil {
		_ = writeDB.Close()
		return nil, err
	}
	st := newSQLStoreFromPaths(paths, nil)
	st.writeDB, st.readDB = writeDB, readDB
	return st, nil
}
func writeSchemaMarker(path string) error {
	return util.WriteFileAtomic(path, []byte(`{"version":3,"storage":"sqlite"}`), storeFilePerm)
}
