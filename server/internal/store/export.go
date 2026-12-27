package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// exportDataSchema 导出旧布局 schema.json v2 结构。
type exportDataSchema struct {
	Version int `json:"version"`
}

type exportBoard struct {
	key   string
	state BoardState
	lines []string
}

type exportData struct {
	bots             []protocol.Bot
	threads          []protocol.Thread
	projects         []protocol.Project
	activeTasks      []protocol.DispatchTask
	activeSurfaces   []protocol.BotSurface
	schedules        []protocol.BotSchedule
	readCursors      map[string]time.Time
	cursorsInit      bool
	archivedByThread map[string][]protocol.TaskHistoryRecord
	boards           []exportBoard
}

// ExportLegacyJSON 在单一只读事务快照内导出旧 JSON 布局到 toDir（state/*.json、history.jsonl、board*.jsonl、schema.json v2）。
func (s *SQLStore) ExportLegacyJSON(toDir string) error {
	if err := s.checkTxReentry(); err != nil {
		return err
	}
	if strings.TrimSpace(toDir) == "" {
		return errors.New("导出目录不能为空")
	}
	ctx := context.Background()
	tx, err := s.readDB.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return err
	}
	data, err := readExportSnapshot(tx)
	if err != nil {
		_ = tx.Rollback()
		return err
	}
	if err := tx.Rollback(); err != nil && !errors.Is(err, sql.ErrTxDone) {
		return err
	}
	return writeExportSnapshot(s, toDir, data)
}

func readExportSnapshot(tx *sql.Tx) (*exportData, error) {
	data := &exportData{
		bots:             make([]protocol.Bot, 0),
		threads:          make([]protocol.Thread, 0),
		projects:         make([]protocol.Project, 0),
		activeTasks:      make([]protocol.DispatchTask, 0),
		activeSurfaces:   make([]protocol.BotSurface, 0),
		schedules:        make([]protocol.BotSchedule, 0),
		archivedByThread: make(map[string][]protocol.TaskHistoryRecord),
	}

	bots, err := loadBotsFromQuery(tx)
	if err != nil {
		return nil, err
	}
	data.bots = bots
	threads, err := loadThreadsFromQuery(tx)
	if err != nil {
		return nil, err
	}
	data.threads = threads

	rows, err := tx.Query(`SELECT body FROM projects ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			rows.Close()
			return nil, err
		}
		var p protocol.Project
		if err := decodeJSONBody(body, &p); err != nil {
			rows.Close()
			return nil, err
		}
		p.Normalize()
		data.projects = append(data.projects, p)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()

	trows, err := tx.Query(`SELECT body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err != nil {
		return nil, err
	}
	for trows.Next() {
		var body string
		if err := trows.Scan(&body); err != nil {
			trows.Close()
			return nil, err
		}
		var task protocol.DispatchTask
		if err := decodeJSONBody(body, &task); err != nil {
			trows.Close()
			return nil, err
		}
		data.activeTasks = append(data.activeTasks, task)
	}
	if err := trows.Err(); err != nil {
		trows.Close()
		return nil, err
	}
	trows.Close()

	srows, err := tx.Query(`SELECT body FROM surfaces WHERE archived=0 ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	for srows.Next() {
		var body string
		if err := srows.Scan(&body); err != nil {
			srows.Close()
			return nil, err
		}
		var sf protocol.BotSurface
		if err := decodeJSONBody(body, &sf); err != nil {
			srows.Close()
			return nil, err
		}
		data.activeSurfaces = append(data.activeSurfaces, sf)
	}
	if err := srows.Err(); err != nil {
		srows.Close()
		return nil, err
	}
	srows.Close()

	scrows, err := tx.Query(`SELECT body FROM schedules ORDER BY created_ms ASC, ord ASC`)
	if err != nil {
		return nil, err
	}
	for scrows.Next() {
		var body string
		if err := scrows.Scan(&body); err != nil {
			scrows.Close()
			return nil, err
		}
		var sc protocol.BotSchedule
		if err := decodeJSONBody(body, &sc); err != nil {
			scrows.Close()
			return nil, err
		}
		data.schedules = append(data.schedules, sc)
	}
	if err := scrows.Err(); err != nil {
		scrows.Close()
		return nil, err
	}
	scrows.Close()

	// 已读游标
	data.readCursors = make(map[string]time.Time)
	var flag string
	if err := tx.QueryRow(`SELECT value FROM meta WHERE key=?`, metaKeyReadCursorsInitialized).Scan(&flag); err == nil && flag == "1" {
		data.cursorsInit = true
		crows, err := tx.Query(`SELECT thread_id, read_at_us FROM read_cursors`)
		if err != nil {
			return nil, err
		}
		for crows.Next() {
			var threadID string
			var us int64
			if err := crows.Scan(&threadID, &us); err != nil {
				crows.Close()
				return nil, err
			}
			data.readCursors[threadID] = time.UnixMicro(us).UTC()
		}
		if err := crows.Err(); err != nil {
			crows.Close()
			return nil, err
		}
		crows.Close()
	} else if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}

	// 归档任务与随任务归档卡片
	archivedSurfaces := make(map[string][]protocol.BotSurface)
	asrows, err := tx.Query(`SELECT archived_task_id, task_id, body FROM surfaces WHERE archived=1 ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	for asrows.Next() {
		var archivedTaskID, taskID sql.NullString
		var body string
		if err := asrows.Scan(&archivedTaskID, &taskID, &body); err != nil {
			asrows.Close()
			return nil, err
		}
		var sf protocol.BotSurface
		if err := decodeJSONBody(body, &sf); err != nil {
			asrows.Close()
			return nil, err
		}
		link := ""
		if archivedTaskID.Valid && archivedTaskID.String != "" {
			link = archivedTaskID.String
		} else if taskID.Valid {
			link = taskID.String
		}
		if link != "" {
			archivedSurfaces[link] = append(archivedSurfaces[link], sf)
		}
	}
	if err := asrows.Err(); err != nil {
		asrows.Close()
		return nil, err
	}
	asrows.Close()

	arows, err := tx.Query(`SELECT thread_id, body FROM tasks WHERE archived=1 ORDER BY thread_id ASC, seq ASC`)
	if err != nil {
		return nil, err
	}
	for arows.Next() {
		var threadID, body string
		if err := arows.Scan(&threadID, &body); err != nil {
			arows.Close()
			return nil, err
		}
		var task protocol.DispatchTask
		if err := decodeJSONBody(body, &task); err != nil {
			arows.Close()
			return nil, err
		}
		convID := threadID
		if convID == "" {
			convID = task.ConversationID()
		}
		rec := protocol.TaskHistoryRecord{
			Task:           task,
			Surfaces:       archivedSurfaces[task.ID],
			AgentID:        task.AgentID,
			AgentName:      task.AgentName,
			Integration:    task.Integration,
			AgentSessionID: task.AgentSessionID,
			CWD:            task.CWD,
		}
		data.archivedByThread[convID] = append(data.archivedByThread[convID], rec)
	}
	if err := arows.Err(); err != nil {
		arows.Close()
		return nil, err
	}
	arows.Close()

	// 看板
	brows, err := tx.Query(`SELECT board_key, body FROM board_state ORDER BY board_key ASC`)
	if err != nil {
		return nil, err
	}
	for brows.Next() {
		var key, body string
		if err := brows.Scan(&key, &body); err != nil {
			brows.Close()
			return nil, err
		}
		var state BoardState
		if err := decodeJSONBody(body, &state); err != nil {
			brows.Close()
			return nil, err
		}
		ensureBoardStateSQL(&state, key)
		data.boards = append(data.boards, exportBoard{key: key, state: cloneBoardStateSQL(state, key)})
	}
	if err := brows.Err(); err != nil {
		brows.Close()
		return nil, err
	}
	brows.Close()
	for i := range data.boards {
		lines, err := queryBoardLinesTx(tx, data.boards[i].key)
		if err != nil {
			return nil, err
		}
		data.boards[i].lines = lines
	}
	return data, nil
}

func queryBoardLinesTx(tx *sql.Tx, boardKey string) ([]string, error) {
	rows, err := tx.Query(`SELECT line FROM board_events WHERE board_key=? ORDER BY seq ASC`, boardKey)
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

func writeExportFile(toDir, relSlash string, data []byte, perm os.FileMode) error {
	path := filepath.Join(toDir, filepath.FromSlash(relSlash))
	return util.WriteFileAtomic(path, data, perm)
}

func marshalExportJSON(v any, indent bool) ([]byte, error) {
	return protocol.MarshalDisk(v, indent)
}

func writeExportSnapshot(s *SQLStore, toDir string, data *exportData) error {
	// state/*.json
	type stateFile struct {
		name    string
		payload any
		indent  bool
	}
	stateFiles := []stateFile{
		{"bots.json", data.bots, true},
		{"threads.json", data.threads, true},
		{"projects.json", data.projects, true},
		{"tasks.json", data.activeTasks, false},
		{"surfaces.json", data.activeSurfaces, false},
		{"schedules.json", data.schedules, true},
		{"schema.json", exportDataSchema{Version: SchemaVersionCurrent}, true},
	}
	for _, f := range stateFiles {
		raw, err := marshalExportJSON(f.payload, f.indent)
		if err != nil {
			return err
		}
		if err := writeExportFile(toDir, "state/"+f.name, raw, 0o644); err != nil {
			return err
		}
	}
	if data.cursorsInit {
		rawMap := make(map[string]float64, len(data.readCursors))
		for k, t := range data.readCursors {
			rawMap[k] = protocol.TimeToUnixSeconds(t)
		}
		raw, err := json.MarshalIndent(rawMap, "", "  ")
		if err != nil {
			return err
		}
		if err := writeExportFile(toDir, "state/read-cursors.json", raw, 0o644); err != nil {
			return err
		}
	}

	threadByID := make(map[string]protocol.Thread, len(data.threads))
	for _, th := range data.threads {
		threadByID[th.ID] = th
	}
	botByID := make(map[string]protocol.Bot, len(data.bots))
	for _, bot := range data.bots {
		botByID[bot.ID] = bot
	}
	for conversationID, records := range data.archivedByThread {
		rel := exportHistoryRelativePath(s.rootDir, conversationID, threadByID, botByID)
		var buf []byte
		for _, rec := range records {
			line, err := marshalExportJSON(rec, false)
			if err != nil {
				return err
			}
			buf = append(buf, line...)
			buf = append(buf, '\n')
		}
		if err := writeExportFile(toDir, rel, buf, 0o644); err != nil {
			return err
		}
	}

	// 看板
	for _, board := range data.boards {
		var dir string
		if isProjectBoardKeySQL(board.key) {
			dir = filepath.ToSlash(filepath.Join("projects", board.key))
		} else {
			dir = filepath.ToSlash(filepath.Join("bots", BotsSharedDirName, board.key))
		}
		if len(board.lines) > 0 {
			var buf []byte
			for _, line := range board.lines {
				buf = append(buf, line...)
				buf = append(buf, '\n')
			}
			if err := writeExportFile(toDir, dir+"/"+BoardEntriesFileName, buf, 0o644); err != nil {
				return err
			}
		}
		stateRaw, err := marshalExportJSON(board.state, false)
		if err != nil {
			return err
		}
		if err := writeExportFile(toDir, dir+"/"+BoardStateFileName, stateRaw, 0o644); err != nil {
			return err
		}
	}
	return nil
}

func exportHistoryRelativePath(rootDir, conversationID string, threads map[string]protocol.Thread, bots map[string]protocol.Bot) string {
	var runDir string
	if th, ok := threads[conversationID]; ok {
		runDir = th.RunDir
	} else if bot, ok := bots[conversationID]; ok {
		runDir = bot.WorkspacePath
	}
	if strings.TrimSpace(runDir) != "" {
		clean := filepath.Clean(runDir)
		if rel, err := filepath.Rel(rootDir, clean); err == nil && rel != "." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel) {
			return filepath.ToSlash(filepath.Join(rel, HistoryFileName))
		}
	}
	return filepath.ToSlash(filepath.Join("bots", conversationID, HistoryFileName))
}
