package main

import (
	"database/sql"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// storeCheckSchemaMarker store-check 临时目录使用的 SQLite 存储标记。
const storeCheckSchemaMarker = `{"version":3,"storage":"sqlite"}`

func runStoreCheck(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("store-check", flag.ContinueOnError)
	fs.SetOutput(stderr)
	dbPath := fs.String("db", "", "待校验的 SQLite 数据库文件路径（只读，复制到临时目录校验）")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 || strings.TrimSpace(*dbPath) == "" {
		_, _ = fmt.Fprintln(stderr, "用法：lulubot store-check --db <sqlite路径>")
		return exitCodeErr
	}
	if err := verifyStoreDatabase(*dbPath, stdout); err != nil {
		_, _ = fmt.Fprintf(stderr, "store-check 失败：%v\n", err)
		return exitCodeErr
	}
	return exitCodeOK
}

func verifyStoreDatabase(sourceDBPath string, stdout io.Writer) error {
	info, err := os.Lstat(sourceDBPath)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("不是普通文件：%s", sourceDBPath)
	}
	tmpHome, err := os.MkdirTemp("", "lulubot-store-check-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmpHome)
	stateDir := filepath.Join(tmpHome, "state")
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		return err
	}
	tmpDB := filepath.Join(stateDir, store.SQLiteDBFileName)
	if err := copyFileBytes(sourceDBPath, tmpDB); err != nil {
		return err
	}
	for _, suffix := range []string{"-wal", "-shm"} {
		if _, statErr := os.Stat(sourceDBPath + suffix); statErr == nil {
			if err := copyFileBytes(sourceDBPath+suffix, tmpDB+suffix); err != nil {
				return err
			}
		}
	}
	if err := verifyInitializedDatabase(tmpDB); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(stateDir, "schema.json"), []byte(storeCheckSchemaMarker), 0o644); err != nil {
		return err
	}

	st, err := store.Open(tmpHome)
	if err != nil {
		return fmt.Errorf("store.Open 失败：%w", err)
	}
	defer st.Close()

	raw, err := sql.Open("sqlite", "file:"+tmpDB+"?mode=ro&_pragma=busy_timeout(5000)")
	if err != nil {
		return err
	}
	defer raw.Close()

	botCount, err := decodeEvery[protocol.Bot](raw, `SELECT body FROM bots`, "bots")
	if err != nil {
		return err
	}
	projectCount, err := decodeEvery[protocol.Project](raw, `SELECT body FROM projects`, "projects")
	if err != nil {
		return err
	}
	threadCount, err := decodeEvery[protocol.Thread](raw, `SELECT body FROM threads`, "threads")
	if err != nil {
		return err
	}
	taskCount, err := decodeEvery[protocol.DispatchTask](raw, `SELECT body FROM tasks`, "tasks")
	if err != nil {
		return err
	}
	surfaceCount, err := decodeEvery[protocol.BotSurface](raw, `SELECT body FROM surfaces`, "surfaces")
	if err != nil {
		return err
	}
	scheduleCount, err := decodeEvery[protocol.BotSchedule](raw, `SELECT body FROM schedules`, "schedules")
	if err != nil {
		return err
	}
	boardCount, err := decodeEvery[store.BoardState](raw, `SELECT body FROM board_state`, "board_state")
	if err != nil {
		return err
	}
	boardEventCount, err := decodeEvery[store.BoardEntry](raw, `SELECT line FROM board_events`, "board_events")
	if err != nil {
		return err
	}
	if err := verifyAuxTables(raw); err != nil {
		return err
	}

	if got := len(st.LoadBots()); got != botCount {
		return fmt.Errorf("SQLStore.LoadBots 计数不符：%d != %d", got, botCount)
	}
	projects, err := st.LoadProjects()
	if err != nil || len(projects) != projectCount {
		return fmt.Errorf("SQLStore.LoadProjects 失败或计数不符：len=%d err=%v", len(projects), err)
	}
	threads, err := st.LoadThreadsChecked()
	if err != nil || len(threads) != threadCount {
		return fmt.Errorf("SQLStore.LoadThreadsChecked 失败或计数不符：len=%d err=%v", len(threads), err)
	}
	activeRecords, _, err := st.LoadTasksWithSeq()
	if err != nil {
		return fmt.Errorf("SQLStore.LoadTasksWithSeq 失败：%w", err)
	}
	activeTaskCount, err := rawCount(raw, `SELECT COUNT(*) FROM tasks WHERE archived=0`)
	if err != nil || len(activeRecords) != activeTaskCount {
		return fmt.Errorf("SQLStore.LoadTasksWithSeq 活跃计数不符：len=%d raw=%d err=%v", len(activeRecords), activeTaskCount, err)
	}
	activeSurfaceCount, err := rawCount(raw, `SELECT COUNT(*) FROM surfaces WHERE archived=0`)
	if err != nil || len(st.LoadSurfaces()) != activeSurfaceCount {
		return fmt.Errorf("SQLStore.LoadSurfaces 活跃计数不符：len=%d raw=%d err=%v", len(st.LoadSurfaces()), activeSurfaceCount, err)
	}
	if len(st.LoadSchedules()) != scheduleCount {
		return fmt.Errorf("SQLStore.LoadSchedules 计数不符：%d != %d", len(st.LoadSchedules()), scheduleCount)
	}
	keys, err := st.ListBoardKeys()
	if err != nil || len(keys) != boardCount {
		return fmt.Errorf("SQLStore.ListBoardKeys 失败或计数不符：len=%d err=%v", len(keys), err)
	}
	loadedEvents := 0
	for _, key := range keys {
		if _, err := st.LoadBoardState(key); err != nil {
			return fmt.Errorf("SQLStore.LoadBoardState(%s) 失败：%w", key, err)
		}
		entries, err := st.LoadBoardEntries(key)
		if err != nil {
			return fmt.Errorf("SQLStore.LoadBoardEntries(%s) 失败：%w", key, err)
		}
		loadedEvents += len(entries)
	}
	if loadedEvents != boardEventCount {
		return fmt.Errorf("SQLStore.LoadBoardEntries 计数不符：%d != %d", loadedEvents, boardEventCount)
	}
	taskThreadIDs, err := rawStrings(raw, `SELECT DISTINCT thread_id FROM tasks WHERE thread_id <> ''`)
	if err != nil {
		return err
	}
	for _, threadID := range taskThreadIDs {
		if _, _, err := st.LoadArchivedTaskRecordsForThread(threadID); err != nil {
			return fmt.Errorf("SQLStore.LoadArchivedTaskRecordsForThread(%s) 失败：%w", threadID, err)
		}
	}
	_, _ = fmt.Fprintf(stdout, "store-check ok: bots=%d projects=%d threads=%d tasks=%d active=%d surfaces=%d schedules=%d boards=%d board_events=%d\n",
		botCount, projectCount, threadCount, taskCount, len(activeRecords), surfaceCount, scheduleCount, boardCount, boardEventCount)
	return nil
}

func verifyInitializedDatabase(dbPath string) error {
	db, err := sql.Open("sqlite", "file:"+dbPath+"?mode=ro&_pragma=busy_timeout(5000)")
	if err != nil {
		return fmt.Errorf("只读打开数据库失败：%w", err)
	}
	defer db.Close()
	var version int
	if err := db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		return fmt.Errorf("读取 user_version 失败：%w", err)
	}
	if version <= 0 {
		return fmt.Errorf("数据库未初始化或损坏：user_version=%d", version)
	}
	rows, err := db.Query(`SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'`)
	if err != nil {
		return fmt.Errorf("读取数据库表清单失败：%w", err)
	}
	have := make(map[string]struct{})
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			rows.Close()
			return err
		}
		have[name] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return err
	}
	rows.Close()
	for _, table := range []string{"meta", "bots", "projects", "threads", "tasks", "surfaces", "schedules", "read_cursors", "board_state", "board_events"} {
		if _, ok := have[table]; !ok {
			return fmt.Errorf("数据库缺少必需表：%s", table)
		}
	}
	return nil
}

func copyFileBytes(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, in)
	closeErr := out.Close()
	if copyErr != nil {
		return copyErr
	}
	return closeErr
}

func decodeEvery[T any](db *sql.DB, query, label string) (int, error) {
	rows, err := db.Query(query)
	if err != nil {
		return 0, fmt.Errorf("%s 查询失败：%w", label, err)
	}
	defer rows.Close()
	count := 0
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return 0, fmt.Errorf("%s 读取失败：%w", label, err)
		}
		var value T
		if err := json.Unmarshal([]byte(body), &value); err != nil {
			return 0, fmt.Errorf("%s 第 %d 条 Go 解码失败：%w", label, count+1, err)
		}
		count++
	}
	if err := rows.Err(); err != nil {
		return 0, fmt.Errorf("%s 遍历失败：%w", label, err)
	}
	return count, nil
}

func verifyAuxTables(db *sql.DB) error {
	rows, err := db.Query(`SELECT key, value FROM meta`)
	if err != nil {
		return fmt.Errorf("meta 查询失败：%w", err)
	}
	for rows.Next() {
		var key, value string
		if err := rows.Scan(&key, &value); err != nil {
			rows.Close()
			return err
		}
		switch key {
		case "next_task_seq", "commit_seq":
			if _, err := strconv.ParseInt(value, 10, 64); err != nil {
				rows.Close()
				return fmt.Errorf("meta.%s 非整数：%q", key, value)
			}
		case "read_cursors_initialized":
			if value != "0" && value != "1" {
				rows.Close()
				return fmt.Errorf("meta.read_cursors_initialized 非 0/1：%q", value)
			}
		}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return err
	}
	rows.Close()
	crows, err := db.Query(`SELECT thread_id, read_at_us FROM read_cursors`)
	if err != nil {
		return fmt.Errorf("read_cursors 查询失败：%w", err)
	}
	defer crows.Close()
	for crows.Next() {
		var threadID string
		var readAtUS int64
		if err := crows.Scan(&threadID, &readAtUS); err != nil {
			return fmt.Errorf("read_cursors 读取失败：%w", err)
		}
	}
	return crows.Err()
}

func rawCount(db *sql.DB, query string) (int, error) {
	var count int
	if err := db.QueryRow(query).Scan(&count); err != nil {
		return 0, err
	}
	return count, nil
}

func rawStrings(db *sql.DB, query string) ([]string, error) {
	rows, err := db.Query(query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]string, 0)
	for rows.Next() {
		var value string
		if err := rows.Scan(&value); err != nil {
			return nil, err
		}
		out = append(out, value)
	}
	return out, rows.Err()
}
