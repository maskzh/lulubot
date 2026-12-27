package store

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store/legacyjson"
	"github.com/maskzh/lulubot/server/internal/util"
)

// importAnomaly 导入期异常或显式裁决明细（写入 import-report.json 供审计）。
type importAnomaly struct {
	Category string `json:"category"`
	Entity   string `json:"entity,omitempty"`
	ID       string `json:"id,omitempty"`
	Detail   string `json:"detail"`
}

// importReport 一次性导入报告。
type importReport struct {
	ManifestID  string          `json:"manifest_id"`
	GeneratedAt string          `json:"generated_at"`
	Anomalies   []importAnomaly `json:"anomalies"`
}

func (r *importReport) add(category, entity, id, detail string) {
	r.Anomalies = append(r.Anomalies, importAnomaly{Category: category, Entity: entity, ID: id, Detail: detail})
}

// importTaskEntry 带内部 seq 的导入任务记录。
type importTaskEntry struct {
	task protocol.DispatchTask
	seq  int64
}

// importArchivedSurface 随归档任务打包的卡片及关联归档任务 ID。
type importArchivedSurface struct {
	surface        protocol.BotSurface
	archivedTaskID string
	ord            int
}

// importBoardEntry 看板单条原始事件行。
type importBoardEntry struct {
	entry BoardEntry
	line  string
	seq   int
}

// importBoard 导入期单个看板的状态与原始日志行。
type importBoard struct {
	key     string
	state   BoardState
	tailSeq int
	entries []importBoardEntry
	lines   []string
}

// importDataset 从旧 JSON/JSONL 解析出的完整导入数据集。
type importDataset struct {
	bots               []protocol.Bot
	threads            []protocol.Thread
	projects           []protocol.Project
	activeTasks        []importTaskEntry
	archivedTasks      []importTaskEntry
	activeSurfaces     []protocol.BotSurface
	archivedSurfaces   []importArchivedSurface
	schedules          []protocol.BotSchedule
	readCursors        map[string]time.Time
	cursorsInitialized bool
	boards             []importBoard
	nextTaskSeq        int64
	report             *importReport
}

func (ds *importDataset) counts() backupCounts {
	return backupCounts{
		Bots:             len(ds.bots),
		Threads:          len(ds.threads),
		Projects:         len(ds.projects),
		ActiveTasks:      len(ds.activeTasks),
		ArchivedTasks:    len(ds.archivedTasks),
		ActiveSurfaces:   len(ds.activeSurfaces),
		ArchivedSurfaces: len(ds.archivedSurfaces),
		Schedules:        len(ds.schedules),
		ReadCursors:      len(ds.readCursors),
		Boards:           len(ds.boards),
		BoardEvents:      ds.boardEventCount(),
	}
}

func (ds *importDataset) boardEventCount() int {
	total := 0
	for _, b := range ds.boards {
		total += len(b.entries)
	}
	return total
}

// importLegacyIntoSQLite 执行一次性导入：staging（v1→v2）→ 备份与清单 → 单事务导入 → 自检 → 原子切换。
func importLegacyIntoSQLite(paths sqlStorePaths, schemaBefore int, nowFn func() protocol.Timestamp) error {
	_ = nowFn
	sourceStateDir, stagingRoot, cleanupStage, err := prepareImportSource(paths, schemaBefore)
	if err != nil {
		return err
	}
	defer cleanupStage()

	ds, err := parseImportDataset(paths, sourceStateDir, stagingRoot)
	if err != nil {
		return err
	}
	ds.report.ManifestID = "" // 由 manifest 创建后回填
	manifest, backupDir, err := createImportBackup(paths, schemaBefore, ds.counts())
	if err != nil {
		return err
	}
	ds.report.ManifestID = manifest.ManifestID

	if err := importDatasetToFile(paths, ds, manifest.ManifestID); err != nil {
		return err
	}
	reportData, err := json.MarshalIndent(ds.report, "", "  ")
	if err != nil {
		return err
	}
	reportData = append(reportData, '\n')
	if err := util.WriteFileAtomic(filepath.Join(backupDir, importReportFileName), reportData, storeFilePerm); err != nil {
		return fmt.Errorf("写入导入报告失败: %w", err)
	}
	return nil
}

// prepareImportSource schema<2 时在临时 staging 副本上执行 legacy v1→v2 升级，绝不改写原始旧文件。
func prepareImportSource(paths sqlStorePaths, schemaBefore int) (string, string, func(), error) {
	noop := func() {}
	if schemaBefore >= SchemaVersionCurrent {
		return paths.stateDir, "", noop, nil
	}
	stageRoot, err := os.MkdirTemp("", "lulubot-import-stage-*")
	if err != nil {
		return "", "", noop, err
	}
	cleanup := func() { _ = os.RemoveAll(stageRoot) }
	// 复制 state 文件与 config/agents.json 到 staging
	entries, err := os.ReadDir(paths.stateDir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		cleanup()
		return "", "", noop, err
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name == SQLiteDBFileName || strings.HasPrefix(name, SQLiteDBFileName+"-") || strings.HasPrefix(name, SQLiteDBFileName+importingDBSuffix) {
			continue
		}
		src := filepath.Join(paths.stateDir, name)
		dst := filepath.Join(stageRoot, "state", name)
		if err := os.MkdirAll(filepath.Dir(dst), storeDirPerm); err != nil {
			cleanup()
			return "", "", noop, err
		}
		if err := copyPath(src, dst); err != nil {
			cleanup()
			return "", "", noop, err
		}
	}
	agentsSrc := filepath.Join(paths.configDir, "agents.json")
	if fileExistsSQL(agentsSrc) {
		dst := filepath.Join(stageRoot, ConfigDirName, "agents.json")
		if err := os.MkdirAll(filepath.Dir(dst), storeDirPerm); err != nil {
			cleanup()
			return "", "", noop, err
		}
		if err := copyPath(agentsSrc, dst); err != nil {
			cleanup()
			return "", "", noop, err
		}
	}
	stageStore := legacyjson.NewFileStore(stageRoot)
	if err := stageStore.Migrate(); err != nil {
		cleanup()
		return "", "", noop, fmt.Errorf("staging 副本 v1→v2 升级失败: %w", err)
	}
	return filepath.Join(stageRoot, "state"), stageRoot, cleanup, nil
}

func copyPath(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, in)
	if closeErr := out.Close(); copyErr == nil {
		copyErr = closeErr
	}
	return copyErr
}

// readFileLossyArray 解析旧 JSON 数组文件，单条损坏时回退逐条解析并记录报告；顶层错误直接返回。
func readFileLossyArray[T any](path string, report *importReport, entity string) ([]T, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []T{}, nil
		}
		return nil, err
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return []T{}, nil
	}
	var fast []T
	if err := json.Unmarshal(data, &fast); err == nil {
		if fast == nil {
			return []T{}, nil
		}
		return fast, nil
	}
	var rawItems []json.RawMessage
	if err := json.Unmarshal(data, &rawItems); err != nil {
		return nil, fmt.Errorf("解析 %s 失败: %w", path, err)
	}
	out := make([]T, 0, len(rawItems))
	for i, item := range rawItems {
		var v T
		if err := json.Unmarshal(item, &v); err != nil {
			report.add("malformed_record", entity, fmt.Sprintf("#%d", i+1), err.Error())
			continue
		}
		out = append(out, v)
	}
	return out, nil
}

// parseImportDataset 解析旧 state、history 与看板数据（只读，不改写任何旧文件）。
func parseImportDataset(paths sqlStorePaths, sourceStateDir, stagingRoot string) (*importDataset, error) {
	report := &importReport{Anomalies: make([]importAnomaly, 0)}
	ds := &importDataset{
		report: report,
		bots:   make([]protocol.Bot, 0), threads: make([]protocol.Thread, 0),
		projects:    make([]protocol.Project, 0),
		activeTasks: make([]importTaskEntry, 0), archivedTasks: make([]importTaskEntry, 0),
		activeSurfaces: make([]protocol.BotSurface, 0), archivedSurfaces: make([]importArchivedSurface, 0),
		schedules: make([]protocol.BotSchedule, 0), boards: make([]importBoard, 0),
	}

	// 1. Bots / Projects / Threads
	if data, err := os.ReadFile(filepath.Join(sourceStateDir, "bots.json")); err == nil {
		var bots []protocol.Bot
		if err := json.Unmarshal(data, &bots); err != nil {
			return nil, fmt.Errorf("解析 bots.json 失败: %w", err)
		}
		if bots != nil {
			ds.bots = bots
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	projectsPath := filepath.Join(sourceStateDir, "projects.json")
	if data, err := os.ReadFile(projectsPath); err == nil {
		if len(bytes.TrimSpace(data)) == 0 {
			return nil, fmt.Errorf("项目索引损坏：%s 为空文件", projectsPath)
		}
		var projects []protocol.Project
		if err := json.Unmarshal(data, &projects); err != nil {
			return nil, fmt.Errorf("项目索引损坏：%w", err)
		}
		if projects == nil {
			return nil, fmt.Errorf("项目索引损坏：%s 不是项目数组", projectsPath)
		}
		for i := range projects {
			projects[i].Normalize()
		}
		ds.projects = projects
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	threadsPath := filepath.Join(sourceStateDir, "threads.json")
	if data, err := os.ReadFile(threadsPath); err == nil {
		if strings.TrimSpace(string(data)) == "null" {
			return nil, fmt.Errorf("读取 %s 失败：内容为空", threadsPath)
		}
		var threads []protocol.Thread
		if err := json.Unmarshal(data, &threads); err != nil {
			return nil, fmt.Errorf("解析 %s 失败: %w", threadsPath, err)
		}
		for i := range threads {
			threads[i].Normalize()
			if stagingRoot != "" && threads[i].RunDir != "" {
				if rel, err := filepath.Rel(stagingRoot, threads[i].RunDir); err == nil && rel != "." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel) {
					threads[i].RunDir = filepath.Join(paths.rootDir, rel)
				}
			}
		}
		ds.threads = threads
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	} else if stagingRoot != "" {
		return nil, fmt.Errorf("staging 副本缺少 threads.json")
	}
	if err := validateThreadRunDirs(paths, ds.threads); err != nil {
		return nil, err
	}

	botByID := make(map[string]protocol.Bot, len(ds.bots))
	for _, bot := range ds.bots {
		botByID[bot.ID] = bot
	}

	// 2. 历史归档（按 threads 顺序扫描各自 history.jsonl，行序递增分配 seq）
	seqCounter := int64(0)
	historyTaskIndex := make(map[string]int)
	surfaceIndex := make(map[string]int)
	processedHistoryPaths := make(map[string]struct{})
	for _, thread := range ds.threads {
		historyPath := resolveLegacyHistoryPath(paths, thread, botByID)
		if historyPath == "" {
			continue
		}
		if _, seen := processedHistoryPaths[historyPath]; seen {
			continue
		}
		processedHistoryPaths[historyPath] = struct{}{}
		if err := validateLegacyFilePath(paths.rootDir, historyPath); err != nil {
			return nil, err
		}
		data, err := os.ReadFile(historyPath)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return nil, err
		}
		lines := bytes.Split(data, []byte{'\n'})
		unterminated := len(data) > 0 && data[len(data)-1] != '\n'
		for idx, raw := range lines {
			trimmed := bytes.TrimSpace(raw)
			if len(trimmed) == 0 {
				continue
			}
			isTail := unterminated && idx == len(lines)-1
			var rec protocol.TaskHistoryRecord
			parsed := false
			if err := json.Unmarshal(trimmed, &rec); err == nil && rec.Task.ID != "" {
				parsed = true
			} else {
				var bare protocol.DispatchTask
				if err := json.Unmarshal(trimmed, &bare); err == nil && bare.ID != "" {
					rec = protocol.TaskHistoryRecord{Task: bare}
					parsed = true
				}
			}
			if !parsed {
				if isTail {
					report.add("history_tail_dropped", "history", historyPath, fmt.Sprintf("第 %d 行未换行残缺尾行已丢弃", idx+1))
				} else {
					report.add("malformed_history_line", "history", historyPath, fmt.Sprintf("第 %d 行无法解析已跳过", idx+1))
				}
				continue
			}
			seqCounter++
			task := rec.Task
			if task.ThreadID == "" {
				task.ThreadID = thread.ID
				report.add("history_thread_id_filled", "task", task.ID, "按来源话题补齐 threadId="+thread.ID)
			}
			collectTaskAnomalies(task, "history", report)
			if existingIdx, dup := historyTaskIndex[task.ID]; dup {
				report.add("duplicate_history_task", "task", task.ID, "同 history.jsonl 重复任务 ID，以最后出现为准")
				ds.archivedTasks[existingIdx].task = task
				ds.archivedTasks[existingIdx].seq = seqCounter
			} else {
				historyTaskIndex[task.ID] = len(ds.archivedTasks)
				ds.archivedTasks = append(ds.archivedTasks, importTaskEntry{task: task, seq: seqCounter})
			}
			for _, sf := range rec.Surfaces {
				if existingIdx, dup := surfaceIndex[sf.ID]; dup {
					report.add("duplicate_archived_surface", "surface", sf.ID, "历史卡片 ID 重复，以最后出现为准")
					ds.archivedSurfaces[existingIdx].surface = sf
					ds.archivedSurfaces[existingIdx].archivedTaskID = task.ID
				} else {
					surfaceIndex[sf.ID] = len(ds.archivedSurfaces)
					ds.archivedSurfaces = append(ds.archivedSurfaces, importArchivedSurface{
						surface: sf, archivedTaskID: task.ID, ord: len(ds.archivedSurfaces),
					})
				}
			}
		}
	}

	// 3. 活跃任务：倒序遍历 tasks.json 继续递增分配 seq（保证 ORDER BY created_ms DESC, seq DESC 与旧 LoadTasks 一致）
	rawTasks, err := readFileLossyArray[protocol.DispatchTask](filepath.Join(sourceStateDir, "tasks.json"), report, "task")
	if err != nil {
		return nil, err
	}
	seenActive := make(map[string]struct{})
	activeSeqById := make(map[string]int64)
	winningIndex := make(map[string]int)
	for i := len(rawTasks) - 1; i >= 0; i-- {
		task := rawTasks[i]
		if task.ID == "" {
			report.add("task_missing_id", "task", fmt.Sprintf("#%d", i+1), "任务缺少 ID，已跳过")
			continue
		}
		if _, dup := seenActive[task.ID]; dup {
			report.add("duplicate_active_task", "task", task.ID, "tasks.json 重复任务 ID，以最后出现为准")
			continue
		}
		seenActive[task.ID] = struct{}{}
		winningIndex[task.ID] = i
		seqCounter++
		activeSeqById[task.ID] = seqCounter
	}
	seenActiveOut := make(map[string]struct{})
	for i := 0; i < len(rawTasks); i++ {
		task := rawTasks[i]
		if task.ID == "" {
			continue
		}
		seq, ok := activeSeqById[task.ID]
		if !ok || winningIndex[task.ID] != i {
			continue
		}
		for _, existing := range ds.activeTasks {
			if existing.task.ID == task.ID {
				report.add("duplicate_active_task", "task", task.ID, "tasks.json 重复任务 ID，以最后出现为准")
				break
			}
		}
		seenActiveOut[task.ID] = struct{}{}
		if _, inHistory := historyTaskIndex[task.ID]; inHistory {
			report.add("active_history_task_conflict", "task", task.ID, "同一任务 ID 同时在 tasks.json 与 history.jsonl，以 tasks.json(archived=0) 为准")
		}
		collectTaskAnomalies(task, "tasks.json", report)
		ds.activeTasks = append(ds.activeTasks, importTaskEntry{task: task, seq: seq})
	}
	ds.nextTaskSeq = seqCounter

	// 移除被活跃任务覆盖的归档任务记录，但保留其历史卡片关联（与旧 LoadTaskHistory 行为一致）
	if len(historyTaskIndex) > 0 && len(seenActiveOut) > 0 {
		kept := make([]importTaskEntry, 0, len(ds.archivedTasks))
		for _, entry := range ds.archivedTasks {
			if _, active := seenActiveOut[entry.task.ID]; active {
				continue
			}
			kept = append(kept, entry)
		}
		ds.archivedTasks = kept
	}

	// 4. 活跃卡片（冲突时活跃卡片优先）
	rawSurfaces, err := readFileLossyArray[protocol.BotSurface](filepath.Join(sourceStateDir, "surfaces.json"), report, "surface")
	if err != nil {
		return nil, err
	}
	activeSurfaceIndex := make(map[string]int)
	for _, sf := range rawSurfaces {
		if sf.ID == "" {
			report.add("surface_missing_id", "surface", "", "卡片缺少 ID，已跳过")
			continue
		}
		if idx, dup := activeSurfaceIndex[sf.ID]; dup {
			report.add("duplicate_active_surface", "surface", sf.ID, "surfaces.json 重复卡片 ID，以最后出现为准")
			ds.activeSurfaces[idx] = sf
			continue
		}
		activeSurfaceIndex[sf.ID] = len(ds.activeSurfaces)
		ds.activeSurfaces = append(ds.activeSurfaces, sf)
	}
	if len(surfaceIndex) > 0 && len(activeSurfaceIndex) > 0 {
		keptSurfaces := make([]importArchivedSurface, 0, len(ds.archivedSurfaces))
		for _, entry := range ds.archivedSurfaces {
			if _, active := activeSurfaceIndex[entry.surface.ID]; active {
				report.add("surface_active_wins", "surface", entry.surface.ID, "活跃卡片与归档卡片 ID 冲突，以活跃卡片为准")
				continue
			}
			keptSurfaces = append(keptSurfaces, entry)
		}
		ds.archivedSurfaces = keptSurfaces
		for i := range ds.archivedSurfaces {
			ds.archivedSurfaces[i].ord = i
		}
	}

	// 5. 定时任务
	schedules, err := readFileLossyArray[protocol.BotSchedule](filepath.Join(sourceStateDir, "schedules.json"), report, "schedule")
	if err != nil {
		return nil, err
	}
	ds.schedules = schedules

	// 6. 已读游标
	ds.readCursors = map[string]time.Time{}
	cursorsPath := filepath.Join(sourceStateDir, "read-cursors.json")
	if data, err := os.ReadFile(cursorsPath); err == nil {
		var raw map[string]float64
		if err := json.Unmarshal(data, &raw); err != nil {
			report.add("read_cursors_corrupt", "read_cursors", cursorsPath, err.Error())
		} else {
			ds.cursorsInitialized = true
			for threadID, secs := range raw {
				ds.readCursors[threadID] = protocol.UnixSecondsToTime(secs)
			}
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	// 7. 看板
	boards, err := parseLegacyBoards(paths, report)
	if err != nil {
		return nil, err
	}
	ds.boards = boards
	return ds, nil
}

func validateThreadRunDirs(paths sqlStorePaths, threads []protocol.Thread) error {
	rootResolved, _ := filepath.EvalSymlinks(paths.rootDir)
	if rootResolved == "" {
		rootResolved = paths.rootDir
	}
	for _, th := range threads {
		if strings.TrimSpace(th.RunDir) == "" {
			continue
		}
		clean := th.RunDir
		if !filepath.IsAbs(clean) {
			clean = filepath.Join(paths.rootDir, clean)
		}
		clean = filepath.Clean(clean)
		if !pathWithinRoot(paths.rootDir, clean) {
			return fmt.Errorf("话题 %s 的 RunDir 越界: %s", th.ID, th.RunDir)
		}
		info, err := os.Lstat(clean)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("话题 %s 的 RunDir 为软链，拒绝导入: %s", th.ID, th.RunDir)
		}
		resolved, err := filepath.EvalSymlinks(clean)
		if err != nil {
			return err
		}
		if !pathWithinRoot(rootResolved, resolved) {
			return fmt.Errorf("话题 %s 的 RunDir 软链越界: %s", th.ID, th.RunDir)
		}
	}
	return nil
}

func validateLegacyFilePath(rootDir, path string) error {
	clean := filepath.Clean(path)
	if !pathWithinRoot(rootDir, clean) {
		return fmt.Errorf("旧历史文件路径越界: %s", path)
	}
	info, err := os.Lstat(clean)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("旧历史文件为软链，拒绝导入: %s", path)
	}
	rootResolved, _ := filepath.EvalSymlinks(rootDir)
	if rootResolved == "" {
		rootResolved = rootDir
	}
	resolved, err := filepath.EvalSymlinks(clean)
	if err != nil {
		return err
	}
	if !pathWithinRoot(rootResolved, resolved) {
		return fmt.Errorf("旧历史文件软链越界: %s", path)
	}
	return nil
}

func resolveLegacyHistoryPath(paths sqlStorePaths, thread protocol.Thread, bots map[string]protocol.Bot) string {
	if strings.TrimSpace(thread.RunDir) != "" {
		runDir := thread.RunDir
		if !filepath.IsAbs(runDir) {
			runDir = filepath.Join(paths.rootDir, runDir)
		}
		return filepath.Join(filepath.Clean(runDir), HistoryFileName)
	}
	if bot, ok := bots[thread.ID]; ok && strings.TrimSpace(bot.WorkspacePath) != "" {
		return filepath.Join(bot.WorkspacePath, HistoryFileName)
	}
	return ""
}

func collectTaskAnomalies(task protocol.DispatchTask, source string, report *importReport) {
	if !isKnownTaskStatus(task.Status) {
		report.add("unknown_task_status", "task", task.ID, fmt.Sprintf("来源 %s 未知状态 %q（原样保留）", source, task.Status))
	}
	if task.Reply != nil && task.Status != protocol.TaskStatusCompleted && task.Status != protocol.TaskStatusRunning {
		report.add("reply_in_non_completed_status", "task", task.ID, fmt.Sprintf("来源 %s 状态 %q 仍携带 Reply（原样保留）", source, task.Status))
	}
	if (isTerminalTaskStatus(task.Status) && task.Status != protocol.TaskStatusContextReset) && task.CompletedAt == nil {
		report.add("missing_completed_at", "task", task.ID, fmt.Sprintf("来源 %s 终态 %q 缺少 CompletedAt（原样保留）", source, task.Status))
	}
	if protocol.IsPendingTaskStatus(task.Status) && task.CompletedAt != nil {
		report.add("pending_with_completed_at", "task", task.ID, fmt.Sprintf("来源 %s 进行中状态 %q 含 CompletedAt（原样保留）", source, task.Status))
	}
	if task.CreatedAt.IsZero() {
		report.add("missing_created_at", "task", task.ID, fmt.Sprintf("来源 %s 缺少 CreatedAt（原样保留）", source))
	}
}

// ===== 看板解析 =====

type rawBoardStateImport struct {
	RootTaskID                   string                   `json:"rootTaskId"`
	CoordinatorBotID             string                   `json:"coordinatorBotId"`
	LastSeq                      int                      `json:"lastSeq"`
	WakeCount                    int                      `json:"wakeCount"`
	CircuitBroken                bool                     `json:"circuitBroken"`
	WakeCountByTurn              map[string]int           `json:"wakeCountByTurn"`
	CircuitBrokenByTurn          map[string]bool          `json:"circuitBrokenByTurn"`
	ReadSeqByThread              map[string]int           `json:"readSeqByThread"`
	ReadSeqByBot                 map[string]int           `json:"readSeqByBot"`
	PendingWakeByThread          map[string]bool          `json:"pendingWakeByThread"`
	PendingWakeByBot             map[string]bool          `json:"pendingWakeByBot"`
	PendingWakeRequesterByThread map[string]string        `json:"pendingWakeRequesterByThread"`
	PendingWakeRequesterByBot    map[string]string        `json:"pendingWakeRequesterByBot"`
	PendingWakeTaskIDByThread    map[string]string        `json:"pendingWakeTaskIdByThread"`
	Subagents                    map[string]SubagentWatch `json:"subagents"`
}

func mergeIntMaps(newMap, oldMap map[string]int, field string, boardKey string, report *importReport) map[string]int {
	out := make(map[string]int, len(newMap)+len(oldMap))
	for k, v := range oldMap {
		out[k] = v
	}
	for k, v := range newMap {
		if oldV, existed := out[k]; existed && oldV != v {
			report.add("board_pending_wake_conflict", "board_state", boardKey, fmt.Sprintf("%s[%s] 旧值=%d 新值=%d（新键优先）", field, k, oldV, v))
		}
		out[k] = v
	}
	return out
}

func mergeBoolMaps(newMap, oldMap map[string]bool, field string, boardKey string, report *importReport) map[string]bool {
	out := make(map[string]bool, len(newMap)+len(oldMap))
	for k, v := range oldMap {
		out[k] = v
	}
	for k, v := range newMap {
		if oldV, existed := out[k]; existed && oldV != v {
			report.add("board_pending_wake_conflict", "board_state", boardKey, fmt.Sprintf("%s[%s] 旧值=%v 新值=%v（新键优先）", field, k, oldV, v))
		}
		out[k] = v
	}
	return out
}

func mergeStringMaps(newMap, oldMap map[string]string, field string, boardKey string, report *importReport) map[string]string {
	out := make(map[string]string, len(newMap)+len(oldMap))
	for k, v := range oldMap {
		out[k] = v
	}
	for k, v := range newMap {
		if oldV, existed := out[k]; existed && oldV != v {
			report.add("board_pending_wake_conflict", "board_state", boardKey, fmt.Sprintf("%s[%s] 旧值=%q 新值=%q（新键优先）", field, k, oldV, v))
		}
		out[k] = v
	}
	return out
}

func parseLegacyBoards(paths sqlStorePaths, report *importReport) ([]importBoard, error) {
	keys := make(map[string]string) // boardKey -> boardDir
	for _, root := range []string{paths.botsSharedDir, paths.projectsDir} {
		entries, err := os.ReadDir(root)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return nil, err
		}
		for _, entry := range entries {
			if !entry.IsDir() {
				continue
			}
			key := entry.Name()
			if ValidateBoardRootTaskID(key) != nil {
				continue
			}
			dir := filepath.Join(root, key)
			if _, dup := keys[key]; dup {
				continue
			}
			boardPath := filepath.Join(dir, BoardEntriesFileName)
			statePath := filepath.Join(dir, BoardStateFileName)
			if !fileExistsSQL(boardPath) && !fileExistsSQL(statePath) {
				continue
			}
			keys[key] = dir
		}
	}
	orderedKeys := make([]string, 0, len(keys))
	for key := range keys {
		orderedKeys = append(orderedKeys, key)
	}
	sort.Strings(orderedKeys)

	boards := make([]importBoard, 0, len(orderedKeys))
	for _, key := range orderedKeys {
		dir := keys[key]
		board := importBoard{key: key, entries: make([]importBoardEntry, 0)}

		// 解析 board-state.json（含旧新 PendingWake 字段按 key 无损合并）
		statePath := filepath.Join(dir, BoardStateFileName)
		rawState := rawBoardStateImport{}
		hasRawState := false
		if data, err := os.ReadFile(statePath); err == nil {
			if err := json.Unmarshal(data, &rawState); err != nil {
				report.add("board_state_corrupt", "board_state", key, err.Error())
			} else {
				hasRawState = true
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		state := emptyBoardStateSQL(key)
		state.CoordinatorBotID = rawState.CoordinatorBotID
		state.WakeCount = rawState.WakeCount
		state.CircuitBroken = rawState.CircuitBroken
		state.PendingWakeByThread = mergeBoolMaps(rawState.PendingWakeByThread, rawState.PendingWakeByBot, "pendingWakeByThread", key, report)
		state.PendingWakeRequesterByThread = mergeStringMaps(rawState.PendingWakeRequesterByThread, rawState.PendingWakeRequesterByBot, "pendingWakeRequesterByThread", key, report)
		if rawState.PendingWakeTaskIDByThread != nil {
			state.PendingWakeTaskIDByThread = cloneMapSQL(rawState.PendingWakeTaskIDByThread)
		}
		if len(rawState.Subagents) > 0 {
			state.Subagents = cloneMapSQL(rawState.Subagents)
		}
		if !isProjectBoardKeySQL(key) {
			state.ReadSeqByThread = mergeIntMaps(rawState.ReadSeqByThread, rawState.ReadSeqByBot, "readSeqByThread", key, report)
		}
		if hasRawState {
			state.LastSeq = rawState.LastSeq
		}

		// 解析 board.jsonl：保留原始行字节、去重保留首次出现并校验 JSON
		boardPath := filepath.Join(dir, BoardEntriesFileName)
		var keptLines []string
		if data, err := os.ReadFile(boardPath); err == nil {
			seenSeq := make(map[int]struct{})
			seenDedup := make(map[string]struct{})
			lines := bytes.Split(data, []byte{'\n'})
			unterminated := len(data) > 0 && data[len(data)-1] != '\n'
			for idx, raw := range lines {
				if idx == len(lines)-1 && len(raw) == 0 {
					continue
				}
				trimmed := bytes.TrimSpace(raw)
				if len(trimmed) == 0 {
					continue
				}
				isTail := unterminated && idx == len(lines)-1
				var entry BoardEntry
				parseErr := json.Unmarshal(trimmed, &entry)
				if parseErr != nil || entry.Seq <= 0 {
					if isTail {
						report.add("board_tail_dropped", "board", key, fmt.Sprintf("第 %d 行未换行残缺尾行已丢弃", idx+1))
						continue
					}
					if parseErr != nil {
						return nil, fmt.Errorf("看板日志损坏：%s 第 %d 行无法解析: %w", boardPath, idx+1, parseErr)
					}
					return nil, fmt.Errorf("看板日志损坏：%s 第 %d 行 seq 非法", boardPath, idx+1)
				}
				if _, dupSeq := seenSeq[entry.Seq]; dupSeq {
					report.add("board_duplicate_seq", "board", key, fmt.Sprintf("第 %d 行 seq=%d 重复，保留首次出现", idx+1, entry.Seq))
					continue
				}
				if entry.DedupKey != "" {
					if _, dupDedup := seenDedup[entry.DedupKey]; dupDedup {
						report.add("board_duplicate_dedup_key", "board", key, fmt.Sprintf("第 %d 行 dedupKey=%s 重复，保留首次出现", idx+1, entry.DedupKey))
						continue
					}
					seenDedup[entry.DedupKey] = struct{}{}
				}
				seenSeq[entry.Seq] = struct{}{}
				lineStr := string(raw)
				keptLines = append(keptLines, lineStr)
				board.entries = append(board.entries, importBoardEntry{entry: entry, line: lineStr, seq: entry.Seq})
				if entry.Seq > board.tailSeq {
					board.tailSeq = entry.Seq
				}
				foldBoardEntrySQL(&state, entry, key)
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		if state.CoordinatorBotID == "" {
			for _, e := range board.entries {
				if (e.entry.Kind == BoardEntryKindDispatch || e.entry.Kind == BoardEntryKindRoot) && e.entry.FromBotID != "" {
					state.CoordinatorBotID = e.entry.FromBotID
					break
				}
			}
		}
		ensureBoardStateSQL(&state, key)
		board.state = state
		board.lines = keptLines
		boards = append(boards, board)
	}
	return boards, nil
}

// ===== 导入单事务与内存校验 =====

func importDatasetToFile(paths sqlStorePaths, ds *importDataset, manifestID string) error {
	importingPath := paths.dbPath + importingDBSuffix
	for _, suffix := range []string{"", "-wal", "-shm"} {
		if err := os.Remove(importingPath + suffix); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("清理残留导入文件失败: %w", err)
		}
	}
	db, err := sql.Open(sqliteDriverName, sqliteWriteDSN(importingPath))
	if err != nil {
		return err
	}
	db.SetMaxOpenConns(sqliteWritePoolMaxConns)
	if err := db.Ping(); err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return err
	}
	// 先建表（不写 user_version，按契约在数据提交后再设）
	initTx, err := db.Begin()
	if err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return err
	}
	if err := migrateSQLiteV1(initTx); err != nil {
		_ = initTx.Rollback()
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return err
	}
	if err := initTx.Commit(); err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return err
	}

	// 单事务导入全部数据、meta 与内存自检
	dataTx, err := db.Begin()
	if err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return err
	}
	if err := insertImportedDatasetTx(dataTx, ds, manifestID); err != nil {
		_ = dataTx.Rollback()
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return fmt.Errorf("导入数据失败: %w", err)
	}
	if err := validateImportedDatasetTx(dataTx, ds); err != nil {
		_ = dataTx.Rollback()
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return fmt.Errorf("导入内存自检失败: %w", err)
	}
	if err := dataTx.Commit(); err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return fmt.Errorf("导入事务提交失败: %w", err)
	}

	// 提交后设 user_version=1
	if _, err := db.Exec(fmt.Sprintf("PRAGMA user_version = %d", currentSQLiteSchemaVersion)); err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return err
	}
	// WAL 截断并验证三列均为 0
	var busy, logFrames, checkpointed int
	if err := db.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &logFrames, &checkpointed); err != nil {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return fmt.Errorf("导入库 WAL 截断失败: %w", err)
	}
	if busy != 0 || logFrames != 0 || checkpointed != 0 {
		_ = db.Close()
		cleanupImportingFiles(importingPath)
		return fmt.Errorf("导入库 WAL 未完全截断: busy=%d log=%d checkpointed=%d", busy, logFrames, checkpointed)
	}
	if err := db.Close(); err != nil {
		cleanupImportingFiles(importingPath)
		return err
	}
	// 清理 .importing-wal/-shm 后 fsync、rename、fsync 父目录
	removeImportingSidecars(importingPath)
	if err := syncFile(importingPath); err != nil {
		return err
	}
	fireOpenFault("before_rename", importingPath)
	if err := os.Rename(importingPath, paths.dbPath); err != nil {
		return fmt.Errorf("原子切换数据库失败: %w", err)
	}
	if err := syncDir(paths.stateDir); err != nil {
		return err
	}
	fireOpenFault("after_rename", paths.dbPath)
	return nil
}

func cleanupImportingFiles(importingPath string) {
	for _, suffix := range []string{"", "-wal", "-shm"} {
		_ = os.Remove(importingPath + suffix)
	}
}

func removeImportingSidecars(importingPath string) {
	for _, suffix := range []string{"-wal", "-shm"} {
		_ = os.Remove(importingPath + suffix)
	}
}

func syncFile(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}

func syncDir(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}

func insertImportedDatasetTx(tx *sql.Tx, ds *importDataset, manifestID string) error {
	for i, bot := range ds.bots {
		row, err := botRowOf(bot, i)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES(?,?,?,?,?)`,
			row.id, row.isLead, row.createdMS, row.ord, row.body); err != nil {
			return err
		}
	}
	for i, project := range ds.projects {
		row, err := projectRowOf(project, i)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO projects(id, ord, body) VALUES(?,?,?)`, row.id, row.ord, row.body); err != nil {
			return err
		}
	}
	for i, thread := range ds.threads {
		row, err := threadRowOf(thread, i)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO threads(id, bot_id, project_id, kind, status, ord, body) VALUES(?,?,?,?,?,?,?)`,
			row.id, row.botID, row.projectID, row.kind, row.status, row.ord, row.body); err != nil {
			return err
		}
	}
	for _, entry := range ds.activeTasks {
		row, err := taskRowOf(entry.task, entry.seq, false)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO tasks(id, seq, thread_id, bot_id, status, parent_task_id, root_task_id, created_ms, archived, body) VALUES(?,?,?,?,?,?,?,?,?,?)`,
			row.id, row.seq, row.threadID, row.botID, row.status, row.parentTaskID, row.rootTaskID, row.createdMS, row.archived, row.body); err != nil {
			return err
		}
	}
	for _, entry := range ds.archivedTasks {
		row, err := taskRowOf(entry.task, entry.seq, true)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO tasks(id, seq, thread_id, bot_id, status, parent_task_id, root_task_id, created_ms, archived, body) VALUES(?,?,?,?,?,?,?,?,?,?)`,
			row.id, row.seq, row.threadID, row.botID, row.status, row.parentTaskID, row.rootTaskID, row.createdMS, row.archived, row.body); err != nil {
			return err
		}
	}
	for i, sf := range ds.activeSurfaces {
		row, err := surfaceRowOf(sf, i, false, "")
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO surfaces(id, bot_id, thread_id, task_id, archived_task_id, status, mode, updated_ms, archived, ord, body) VALUES(?,?,?,?,?,?,?,?,?,?,?)`,
			row.id, row.botID, row.threadID, row.taskID, row.archivedTaskID, row.status, row.mode, row.updatedMS, row.archived, row.ord, row.body); err != nil {
			return err
		}
	}
	for _, entry := range ds.archivedSurfaces {
		row, err := surfaceRowOf(entry.surface, entry.ord, true, entry.archivedTaskID)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO surfaces(id, bot_id, thread_id, task_id, archived_task_id, status, mode, updated_ms, archived, ord, body) VALUES(?,?,?,?,?,?,?,?,?,?,?)`,
			row.id, row.botID, row.threadID, row.taskID, row.archivedTaskID, row.status, row.mode, row.updatedMS, row.archived, row.ord, row.body); err != nil {
			return err
		}
	}
	for i, sc := range ds.schedules {
		row, err := scheduleRowOf(sc, i)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`INSERT INTO schedules(id, bot_id, thread_id, created_ms, ord, body) VALUES(?,?,?,?,?,?)`,
			row.id, row.botID, row.threadID, row.createdMS, row.ord, row.body); err != nil {
			return err
		}
	}
	for threadID, t := range ds.readCursors {
		normalized := protocol.UnixSecondsToTime(protocol.TimeToUnixSeconds(t))
		if _, err := tx.Exec(`INSERT INTO read_cursors(thread_id, read_at_us) VALUES(?,?)`, threadID, normalized.UnixMicro()); err != nil {
			return err
		}
	}
	flag := "0"
	if ds.cursorsInitialized {
		flag = "1"
	}
	for _, kv := range [][2]string{
		{metaKeyManifestID, manifestID},
		{metaKeyCleanupStage, cleanupStagePending},
		{metaKeyNextTaskSeq, fmt.Sprintf("%d", ds.nextTaskSeq)},
		{metaKeyCommitSeq, "0"},
		{metaKeyReadCursorsInitialized, flag},
	} {
		if err := metaSetTx(tx, kv[0], kv[1]); err != nil {
			return err
		}
	}
	for _, board := range ds.boards {
		if err := saveBoardStateTx(tx, board.key, board.state, board.tailSeq); err != nil {
			return err
		}
		for _, event := range board.entries {
			if err := insertBoardEventTx(tx, board.key, event.entry, []byte(event.line)); err != nil {
				return err
			}
		}
	}
	return nil
}

// validateImportedDatasetTx 在提交前做内存自检：实体计数、语义导出比对、board 原始行逐字节比对。
func validateImportedDatasetTx(tx *sql.Tx, ds *importDataset) error {
	count := func(table string) (int, error) {
		var n int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM ` + table).Scan(&n); err != nil {
			return 0, err
		}
		return n, nil
	}
	checks := []struct {
		table string
		want  int
	}{
		{"bots", len(ds.bots)},
		{"threads", len(ds.threads)},
		{"projects", len(ds.projects)},
		{"schedules", len(ds.schedules)},
		{"read_cursors", len(ds.readCursors)},
		{"board_state", len(ds.boards)},
		{"board_events", ds.boardEventCount()},
	}
	for _, c := range checks {
		n, err := count(c.table)
		if err != nil {
			return err
		}
		if n != c.want {
			return fmt.Errorf("表 %s 计数不符: got=%d want=%d", c.table, n, c.want)
		}
	}
	activeCount, err := countTasksTx(tx, 0)
	if err != nil {
		return err
	}
	if activeCount != len(ds.activeTasks) {
		return fmt.Errorf("活跃任务计数不符: got=%d want=%d", activeCount, len(ds.activeTasks))
	}
	archivedCount, err := countTasksTx(tx, 1)
	if err != nil {
		return err
	}
	if archivedCount != len(ds.archivedTasks) {
		return fmt.Errorf("归档任务计数不符: got=%d want=%d", archivedCount, len(ds.archivedTasks))
	}
	activeSurfaces, err := countSurfacesTx(tx, 0)
	if err != nil {
		return err
	}
	if activeSurfaces != len(ds.activeSurfaces) {
		return fmt.Errorf("活跃卡片计数不符: got=%d want=%d", activeSurfaces, len(ds.activeSurfaces))
	}
	archivedSurfaces, err := countSurfacesTx(tx, 1)
	if err != nil {
		return err
	}
	if archivedSurfaces != len(ds.archivedSurfaces) {
		return fmt.Errorf("归档卡片计数不符: got=%d want=%d", archivedSurfaces, len(ds.archivedSurfaces))
	}

	// 语义比对：核心实体按 body 解码后的线协议 JSON 比较
	compareJSON := func(label string, got, want any) error {
		gotJSON, err := json.Marshal(got)
		if err != nil {
			return err
		}
		wantJSON, err := json.Marshal(want)
		if err != nil {
			return err
		}
		if string(gotJSON) != string(wantJSON) {
			return fmt.Errorf("语义导出校验失败 %s:\n got=%s\nwant=%s", label, gotJSON, wantJSON)
		}
		return nil
	}
	bots, err := loadBotsFromQuery(tx)
	if err != nil {
		return err
	}
	if err := compareJSON("bots", bots, ds.bots); err != nil {
		return err
	}
	threads, err := loadThreadsFromQuery(tx)
	if err != nil {
		return err
	}
	if err := compareJSON("threads", threads, ds.threads); err != nil {
		return err
	}
	projects := make([]protocol.Project, 0, len(ds.projects))
	prows, err := tx.Query(`SELECT body FROM projects ORDER BY ord ASC`)
	if err != nil {
		return err
	}
	for prows.Next() {
		var body string
		if err := prows.Scan(&body); err != nil {
			prows.Close()
			return err
		}
		var p protocol.Project
		if err := decodeJSONBody(body, &p); err != nil {
			prows.Close()
			return err
		}
		p.Normalize()
		projects = append(projects, p)
	}
	prows.Close()
	if err := compareJSON("projects", projects, ds.projects); err != nil {
		return err
	}
	schedules := make([]protocol.BotSchedule, 0, len(ds.schedules))
	srows, err := tx.Query(`SELECT body FROM schedules ORDER BY created_ms ASC, ord ASC`)
	if err != nil {
		return err
	}
	for srows.Next() {
		var body string
		if err := srows.Scan(&body); err != nil {
			srows.Close()
			return err
		}
		var sc protocol.BotSchedule
		if err := decodeJSONBody(body, &sc); err != nil {
			srows.Close()
			return err
		}
		schedules = append(schedules, sc)
	}
	srows.Close()
	wantSchedules := make([]protocol.BotSchedule, len(ds.schedules))
	copy(wantSchedules, ds.schedules)
	sort.SliceStable(wantSchedules, func(i, j int) bool {
		return timestampMillis(wantSchedules[i].CreatedAt) < timestampMillis(wantSchedules[j].CreatedAt)
	})
	if err := compareJSON("schedules", schedules, wantSchedules); err != nil {
		return err
	}
	// active tasks 顺序与语义
	wantActive := make([]importTaskEntry, len(ds.activeTasks))
	copy(wantActive, ds.activeTasks)
	sort.SliceStable(wantActive, func(i, j int) bool {
		mi := timestampMillis(wantActive[i].task.CreatedAt)
		mj := timestampMillis(wantActive[j].task.CreatedAt)
		if mi != mj {
			return mi > mj
		}
		return wantActive[i].seq > wantActive[j].seq
	})
	trows, err := tx.Query(`SELECT seq, body FROM tasks WHERE archived=0 ORDER BY created_ms DESC, seq DESC`)
	if err != nil {
		return err
	}
	gotActive := make([]protocol.DispatchTask, 0, len(wantActive))
	var gotMaxSeq int64
	for trows.Next() {
		var seq int64
		var body string
		if err := trows.Scan(&seq, &body); err != nil {
			trows.Close()
			return err
		}
		var task protocol.DispatchTask
		if err := decodeJSONBody(body, &task); err != nil {
			trows.Close()
			return err
		}
		if seq > gotMaxSeq {
			gotMaxSeq = seq
		}
		gotActive = append(gotActive, task)
	}
	trows.Close()
	wantActiveTasks := make([]protocol.DispatchTask, 0, len(wantActive))
	for _, entry := range wantActive {
		wantActiveTasks = append(wantActiveTasks, entry.task)
	}
	if err := compareJSON("active_tasks", gotActive, wantActiveTasks); err != nil {
		return err
	}
	nextSeq, err := metaGetInt64Tx(tx, metaKeyNextTaskSeq)
	if err != nil {
		return err
	}
	if nextSeq != ds.nextTaskSeq {
		return fmt.Errorf("meta.next_task_seq 不符: got=%d want=%d", nextSeq, ds.nextTaskSeq)
	}
	// active surfaces 语义
	gotSurfaces := make([]protocol.BotSurface, 0, len(ds.activeSurfaces))
	sfrows, err := tx.Query(`SELECT body FROM surfaces WHERE archived=0 ORDER BY ord ASC`)
	if err != nil {
		return err
	}
	for sfrows.Next() {
		var body string
		if err := sfrows.Scan(&body); err != nil {
			sfrows.Close()
			return err
		}
		var sf protocol.BotSurface
		if err := decodeJSONBody(body, &sf); err != nil {
			sfrows.Close()
			return err
		}
		gotSurfaces = append(gotSurfaces, sf)
	}
	sfrows.Close()
	if err := compareJSON("active_surfaces", gotSurfaces, ds.activeSurfaces); err != nil {
		return err
	}
	// read_cursors 语义
	gotCursors := make(map[string]time.Time)
	crows, err := tx.Query(`SELECT thread_id, read_at_us FROM read_cursors`)
	if err != nil {
		return err
	}
	for crows.Next() {
		var threadID string
		var us int64
		if err := crows.Scan(&threadID, &us); err != nil {
			crows.Close()
			return err
		}
		gotCursors[threadID] = time.UnixMicro(us).UTC()
	}
	crows.Close()
	if err := compareJSON("read_cursors", gotCursors, ds.readCursors); err != nil {
		return err
	}
	cursorFlag, ok, err := metaGetTx(tx, metaKeyReadCursorsInitialized)
	if err != nil {
		return err
	}
	wantFlag := "0"
	if ds.cursorsInitialized {
		wantFlag = "1"
	}
	if !ok || cursorFlag != wantFlag {
		return fmt.Errorf("read_cursors_initialized 不符: got=%q want=%q", cursorFlag, wantFlag)
	}

	// 看板：状态、event_tail_seq 与原始行逐字节比对
	for _, board := range ds.boards {
		var lastSeq, tailSeq int
		var body string
		if err := tx.QueryRow(`SELECT last_seq, event_tail_seq, body FROM board_state WHERE board_key=?`, board.key).Scan(&lastSeq, &tailSeq, &body); err != nil {
			return err
		}
		var gotState BoardState
		if err := decodeJSONBody(body, &gotState); err != nil {
			return err
		}
		ensureBoardStateSQL(&gotState, board.key)
		if err := compareJSON("board_state/"+board.key, cloneBoardStateSQL(gotState, board.key), cloneBoardStateSQL(board.state, board.key)); err != nil {
			return err
		}
		if tailSeq != board.tailSeq || lastSeq != board.state.LastSeq {
			return fmt.Errorf("看板 %s 状态列不符: last=(%d,%d) tail=(%d,%d)", board.key, lastSeq, board.state.LastSeq, tailSeq, board.tailSeq)
		}
		erows, err := tx.Query(`SELECT seq, line FROM board_events WHERE board_key=? ORDER BY seq ASC`, board.key)
		if err != nil {
			return err
		}
		idx := 0
		for erows.Next() {
			var seq int
			var line string
			if err := erows.Scan(&seq, &line); err != nil {
				erows.Close()
				return err
			}
			if idx >= len(board.entries) {
				erows.Close()
				return fmt.Errorf("看板 %s 事件数超出预期", board.key)
			}
			if seq != board.entries[idx].seq || !bytes.Equal([]byte(line), []byte(board.lines[idx])) {
				erows.Close()
				return fmt.Errorf("看板 %s 第 %d 条原始行逐字节比对失败", board.key, idx+1)
			}
			idx++
		}
		erows.Close()
		if idx != len(board.entries) {
			return fmt.Errorf("看板 %s 事件数不符: got=%d want=%d", board.key, idx, len(board.entries))
		}
	}
	return nil
}

func countTasksTx(tx *sql.Tx, archived int) (int, error) {
	var n int
	err := tx.QueryRow(`SELECT COUNT(*) FROM tasks WHERE archived=?`, archived).Scan(&n)
	return n, err
}

func countSurfacesTx(tx *sql.Tx, archived int) (int, error) {
	var n int
	err := tx.QueryRow(`SELECT COUNT(*) FROM surfaces WHERE archived=?`, archived).Scan(&n)
	return n, err
}
