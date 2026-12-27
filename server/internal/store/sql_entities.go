package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/gofrs/flock"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// ===== Bot =====

// LoadBots 按 ord 顺序读取全部 Bot。
func (s *SQLStore) LoadBots() []protocol.Bot {
	bots, err := loadBotsFromQuery(s.readDB)
	if err != nil {
		return []protocol.Bot{}
	}
	return bots
}

// SaveBots 差集替换 Bot 列表：仅删除已移除 ID 并 UPSERT 保留/新增行，避免整表删除触发话题级联误删。
func (s *SQLStore) SaveBots(bots []protocol.Bot) error {
	if bots == nil {
		bots = []protocol.Bot{}
	}
	return s.withWriteTx(func(tx *sql.Tx) error {
		keep := make(map[string]struct{}, len(bots))
		for _, bot := range bots {
			keep[bot.ID] = struct{}{}
		}
		rows, err := tx.Query(`SELECT id FROM bots`)
		if err != nil {
			return err
		}
		var toDelete []string
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			if _, ok := keep[id]; !ok {
				toDelete = append(toDelete, id)
			}
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		for _, id := range toDelete {
			if _, err := tx.Exec(`DELETE FROM bots WHERE id=?`, id); err != nil {
				return err
			}
		}
		for i, bot := range bots {
			row, err := botRowOf(bot, i)
			if err != nil {
				return err
			}
			if _, err := tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES(?,?,?,?,?)
				ON CONFLICT(id) DO UPDATE SET is_lead=excluded.is_lead, created_ms=excluded.created_ms, ord=excluded.ord, body=excluded.body`,
				row.id, row.isLead, row.createdMS, row.ord, row.body); err != nil {
				return err
			}
		}
		return nil
	})
}

// UpsertBot 新增或更新单个 Bot；更换头像时在提交成功后尽力删除旧头像文件。
func (s *SQLStore) UpsertBot(bot protocol.Bot) error {
	var oldAvatar *string
	var removeOld bool
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var existingOrd int
		var existingBody string
		err := tx.QueryRow(`SELECT ord, body FROM bots WHERE id=?`, bot.ID).Scan(&existingOrd, &existingBody)
		exists := true
		if errors.Is(err, sql.ErrNoRows) {
			exists = false
		} else if err != nil {
			return err
		}
		if exists {
			var oldBot protocol.Bot
			if decodeJSONBody(existingBody, &oldBot) == nil && !equalStrPtr(oldBot.Avatar, bot.Avatar) {
				oldAvatar = oldBot.Avatar
				removeOld = true
			}
		}
		ord := existingOrd
		if !exists {
			var maxOrd sql.NullInt64
			if err := tx.QueryRow(`SELECT MAX(ord) FROM bots`).Scan(&maxOrd); err != nil {
				return err
			}
			ord = 0
			if maxOrd.Valid {
				ord = int(maxOrd.Int64) + 1
			}
		}
		row, err := botRowOf(bot, ord)
		if err != nil {
			return err
		}
		if exists {
			_, err = tx.Exec(`UPDATE bots SET is_lead=?, created_ms=?, ord=?, body=? WHERE id=?`,
				row.isLead, row.createdMS, row.ord, row.body, row.id)
		} else {
			_, err = tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body) VALUES(?,?,?,?,?)`,
				row.id, row.isLead, row.createdMS, row.ord, row.body)
		}
		return err
	})
	if err != nil {
		return err
	}
	if removeOld && oldAvatar != nil {
		s.removeAvatarFile(oldAvatar)
	}
	return nil
}

// DeleteBot 旧接口薄封装（满足 Store 接口签名；详细结果请使用 DeleteBotWithResult）。
func (s *SQLStore) DeleteBot(id string) error {
	_, err := s.DeleteBotWithResult(id)
	return err
}

// DeleteBotWithResult 单事务删除 Bot 及其话题、任务（活跃+归档）、卡片、定时任务与已读游标；
// 提交成功后才删除头像文件（失败只记日志）。
func (s *SQLStore) DeleteBotWithResult(id string) (DeletedBot, error) {
	var result DeletedBot
	var avatarToRemove *string
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var body string
		err := tx.QueryRow(`SELECT body FROM bots WHERE id=?`, id).Scan(&body)
		if err == nil {
			var bot protocol.Bot
			if decodeJSONBody(body, &bot) == nil {
				avatarToRemove = bot.Avatar
			}
		} else if !errors.Is(err, sql.ErrNoRows) {
			return err
		}

		threadIDs, err := queryIDsTx(tx, `SELECT id FROM threads WHERE bot_id=? ORDER BY ord ASC`, id)
		if err != nil {
			return err
		}
		threadSet := make(map[string]struct{}, len(threadIDs))
		for _, tid := range threadIDs {
			threadSet[tid] = struct{}{}
		}

		taskIDs, err := queryTaskIDsForDeleteBot(tx, id, threadIDs)
		if err != nil {
			return err
		}

		surfaceIDs, err := querySurfaceIDsForDeleteBot(tx, id, taskIDs)
		if err != nil {
			return err
		}
		scheduleIDs, err := queryIDsTx(tx, `SELECT id FROM schedules WHERE bot_id=? ORDER BY ord ASC`, id)
		if err != nil {
			return err
		}

		// 先删除弱外键依赖行，再删话题与 Bot
		if _, err := tx.Exec(`DELETE FROM surfaces WHERE bot_id=?`, id); err != nil {
			return err
		}
		if err := deleteByIDSet(tx, "surfaces", "archived_task_id", taskIDs); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM tasks WHERE bot_id=?`, id); err != nil {
			return err
		}
		if len(threadIDs) > 0 {
			placeholders, args := inClauseArgs(threadIDs)
			if _, err := tx.Exec(`DELETE FROM tasks WHERE thread_id IN (`+placeholders+`)`, args...); err != nil {
				return err
			}
			if _, err := tx.Exec(`DELETE FROM read_cursors WHERE thread_id IN (`+placeholders+`)`, args...); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(`DELETE FROM schedules WHERE bot_id=?`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM threads WHERE bot_id=?`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM bots WHERE id=?`, id); err != nil {
			return err
		}

		commitSeq, err := nextCommitSeqTx(tx)
		if err != nil {
			return err
		}
		result = DeletedBot{
			CommitSeq:   commitSeq,
			ThreadIDs:   threadIDs,
			TaskIDs:     taskIDs,
			SurfaceIDs:  surfaceIDs,
			ScheduleIDs: scheduleIDs,
		}
		return nil
	})
	if err != nil {
		return DeletedBot{}, err
	}
	if avatarToRemove != nil && *avatarToRemove != "" {
		s.removeAvatarFile(avatarToRemove)
	}
	return result, nil
}

func queryIDsTx(tx *sql.Tx, query string, args ...any) ([]string, error) {
	rows, err := tx.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	ids := make([]string, 0)
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return ids, nil
}

func queryTaskIDsForDeleteBot(tx *sql.Tx, botID string, threadIDs []string) ([]string, error) {
	if len(threadIDs) == 0 {
		return queryIDsTx(tx, `SELECT id FROM tasks WHERE bot_id=? ORDER BY seq ASC`, botID)
	}
	placeholders, args := inClauseArgs(threadIDs)
	args = append([]any{botID}, args...)
	return queryIDsTx(tx, `SELECT id FROM tasks WHERE bot_id=? OR thread_id IN (`+placeholders+`) ORDER BY seq ASC`, args...)
}

func querySurfaceIDsForDeleteBot(tx *sql.Tx, botID string, taskIDs []string) ([]string, error) {
	seen := make(map[string]struct{})
	ids := make([]string, 0)
	rows, err := tx.Query(`SELECT id FROM surfaces WHERE bot_id=? ORDER BY ord ASC`, botID)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return nil, err
		}
		if _, ok := seen[id]; !ok {
			seen[id] = struct{}{}
			ids = append(ids, id)
		}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, err
	}
	rows.Close()
	if len(taskIDs) > 0 {
		placeholders, args := inClauseArgs(taskIDs)
		srows, err := tx.Query(`SELECT id FROM surfaces WHERE archived_task_id IN (`+placeholders+`) ORDER BY ord ASC`, args...)
		if err != nil {
			return nil, err
		}
		for srows.Next() {
			var id string
			if err := srows.Scan(&id); err != nil {
				srows.Close()
				return nil, err
			}
			if _, ok := seen[id]; !ok {
				seen[id] = struct{}{}
				ids = append(ids, id)
			}
		}
		if err := srows.Err(); err != nil {
			srows.Close()
			return nil, err
		}
		srows.Close()
	}
	return ids, nil
}

func deleteByIDSet(tx *sql.Tx, table, column string, ids []string) error {
	if len(ids) == 0 {
		return nil
	}
	placeholders, args := inClauseArgs(ids)
	_, err := tx.Exec(`DELETE FROM `+table+` WHERE `+column+` IN (`+placeholders+`)`, args...)
	return err
}

func inClauseArgs(ids []string) (string, []any) {
	placeholders := make([]string, len(ids))
	args := make([]any, len(ids))
	for i, id := range ids {
		placeholders[i] = "?"
		args[i] = id
	}
	return strings.Join(placeholders, ","), args
}

func (s *SQLStore) removeAvatarFile(avatar *string) {
	if avatar == nil || *avatar == "" {
		return
	}
	cleanAvatar := filepath.Clean(*avatar)
	cleanDir := filepath.Clean(s.avatarsDir)
	if filepath.Dir(cleanAvatar) != cleanDir {
		return
	}
	if err := os.Remove(cleanAvatar); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Printf("[store] 删除旧头像文件失败: %v", err)
	}
}

func equalStrPtr(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

// EnsureLead 当存在 Bot 但缺少 Lead 时，将最早创建的 Bot 设为 Lead。
func (s *SQLStore) EnsureLead() (bool, error) {
	changed := false
	err := s.withWriteTx(func(tx *sql.Tx) error {
		rows, err := tx.Query(`SELECT id, body FROM bots ORDER BY ord ASC`)
		if err != nil {
			return err
		}
		type botItem struct {
			bot protocol.Bot
		}
		var bots []botItem
		for rows.Next() {
			var id, body string
			if err := rows.Scan(&id, &body); err != nil {
				rows.Close()
				return err
			}
			var bot protocol.Bot
			if err := decodeJSONBody(body, &bot); err != nil {
				rows.Close()
				return err
			}
			bots = append(bots, botItem{bot: bot})
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		if len(bots) == 0 {
			return nil
		}
		oldestIdx := 0
		for i := range bots {
			if bots[i].bot.IsLead {
				return nil
			}
			if bots[i].bot.CreatedAt.Before(bots[oldestIdx].bot.CreatedAt.Time) {
				oldestIdx = i
			}
		}
		chosen := bots[oldestIdx].bot
		chosen.IsLead = true
		row, err := botRowOf(chosen, oldestIdx)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE bots SET is_lead=1, body=? WHERE id=?`, row.body, chosen.ID); err != nil {
			return err
		}
		changed = true
		return nil
	})
	return changed, err
}

// SetLead 将指定 Bot 设为唯一 Lead。
func (s *SQLStore) SetLead(botID string) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		rows, err := tx.Query(`SELECT id, ord, body FROM bots ORDER BY ord ASC`)
		if err != nil {
			return err
		}
		type botRowItem struct {
			ord  int
			body string
		}
		var items []botRowItem
		for rows.Next() {
			var id, body string
			var ord int
			if err := rows.Scan(&id, &ord, &body); err != nil {
				rows.Close()
				return err
			}
			var bot protocol.Bot
			if err := decodeJSONBody(body, &bot); err != nil {
				rows.Close()
				return err
			}
			want := bot.ID == botID
			if bot.IsLead != want || bot.IsLead {
				bot.IsLead = want
				row, err := botRowOf(bot, ord)
				if err != nil {
					rows.Close()
					return err
				}
				if _, err := tx.Exec(`UPDATE bots SET is_lead=?, body=? WHERE id=?`, row.isLead, row.body, row.id); err != nil {
					rows.Close()
					return err
				}
			}
			items = append(items, botRowItem{ord: ord, body: body})
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		return nil
	})
}

// ===== 话题（threads） =====

// LoadThreads 读取并规范化全部话题（错误时返回空列表）。
func (s *SQLStore) LoadThreads() []protocol.Thread {
	threads, err := loadThreadsFromQuery(s.readDB)
	if err != nil {
		return []protocol.Thread{}
	}
	return threads
}

// LoadThreadsChecked 严格读取并规范化全部话题。
func (s *SQLStore) LoadThreadsChecked() ([]protocol.Thread, error) {
	if err := s.checkTxReentry(); err != nil {
		return nil, err
	}
	return loadThreadsFromQuery(s.readDB)
}

// SaveThreads 差集替换话题列表（仅删除已移除 ID 并 UPSERT，不触发其他表级联）。
func (s *SQLStore) SaveThreads(threads []protocol.Thread) error {
	if threads == nil {
		threads = []protocol.Thread{}
	}
	return s.withWriteTx(func(tx *sql.Tx) error {
		keep := make(map[string]struct{}, len(threads))
		for _, th := range threads {
			keep[th.ID] = struct{}{}
		}
		rows, err := tx.Query(`SELECT id FROM threads`)
		if err != nil {
			return err
		}
		var toDelete []string
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			if _, ok := keep[id]; !ok {
				toDelete = append(toDelete, id)
			}
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		for _, id := range toDelete {
			if _, err := tx.Exec(`DELETE FROM threads WHERE id=?`, id); err != nil {
				return err
			}
		}
		for i, th := range threads {
			row, err := threadRowOf(th, i)
			if err != nil {
				return err
			}
			if _, err := tx.Exec(`INSERT INTO threads(id, bot_id, project_id, kind, status, ord, body) VALUES(?,?,?,?,?,?,?)
				ON CONFLICT(id) DO UPDATE SET bot_id=excluded.bot_id, project_id=excluded.project_id, kind=excluded.kind,
					status=excluded.status, ord=excluded.ord, body=excluded.body`,
				row.id, row.botID, row.projectID, row.kind, row.status, row.ord, row.body); err != nil {
				return err
			}
		}
		return nil
	})
}

// UpsertThread 新增或更新单个话题（Bot 必须存在，否则返回 ErrNotFound）。
func (s *SQLStore) UpsertThread(thread protocol.Thread) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		var one int
		if err := tx.QueryRow(`SELECT 1 FROM bots WHERE id=?`, thread.BotID).Scan(&one); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return fmt.Errorf("%w: Bot %s 不存在", ErrNotFound, thread.BotID)
			}
			return err
		}
		var existingOrd int
		err := tx.QueryRow(`SELECT ord FROM threads WHERE id=?`, thread.ID).Scan(&existingOrd)
		exists := true
		if errors.Is(err, sql.ErrNoRows) {
			exists = false
		} else if err != nil {
			return err
		}
		ord := existingOrd
		if !exists {
			var maxOrd sql.NullInt64
			if err := tx.QueryRow(`SELECT MAX(ord) FROM threads`).Scan(&maxOrd); err != nil {
				return err
			}
			ord = 0
			if maxOrd.Valid {
				ord = int(maxOrd.Int64) + 1
			}
		}
		row, err := threadRowOf(thread, ord)
		if err != nil {
			return err
		}
		if exists {
			_, err = tx.Exec(`UPDATE threads SET bot_id=?, project_id=?, kind=?, status=?, ord=?, body=? WHERE id=?`,
				row.botID, row.projectID, row.kind, row.status, row.ord, row.body, row.id)
		} else {
			_, err = tx.Exec(`INSERT INTO threads(id, bot_id, project_id, kind, status, ord, body) VALUES(?,?,?,?,?,?,?)`,
				row.id, row.botID, row.projectID, row.kind, row.status, row.ord, row.body)
		}
		return err
	})
}

// ===== 项目（projects） =====

// LoadProjects 读取并规范化全部项目。
func (s *SQLStore) LoadProjects() ([]protocol.Project, error) {
	if err := s.checkTxReentry(); err != nil {
		return nil, err
	}
	rows, err := s.readDB.Query(`SELECT body FROM projects ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	projects := make([]protocol.Project, 0)
	for rows.Next() {
		var body string
		if err := rows.Scan(&body); err != nil {
			return nil, err
		}
		var project protocol.Project
		if err := decodeJSONBody(body, &project); err != nil {
			return nil, err
		}
		project.Normalize()
		projects = append(projects, project)
	}
	return projects, rows.Err()
}

// SaveProjects 规范化并差集替换全部项目。
func (s *SQLStore) SaveProjects(projects []protocol.Project) error {
	if projects == nil {
		projects = []protocol.Project{}
	}
	for i := range projects {
		projects[i].Normalize()
	}
	return s.withWriteTx(func(tx *sql.Tx) error {
		keep := make(map[string]struct{}, len(projects))
		for _, p := range projects {
			keep[p.ID] = struct{}{}
		}
		rows, err := tx.Query(`SELECT id FROM projects`)
		if err != nil {
			return err
		}
		var toDelete []string
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			if _, ok := keep[id]; !ok {
				toDelete = append(toDelete, id)
			}
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		for _, id := range toDelete {
			if _, err := tx.Exec(`DELETE FROM projects WHERE id=?`, id); err != nil {
				return err
			}
		}
		for i, project := range projects {
			row, err := projectRowOf(project, i)
			if err != nil {
				return err
			}
			if _, err := tx.Exec(`INSERT INTO projects(id, ord, body) VALUES(?,?,?)
				ON CONFLICT(id) DO UPDATE SET ord=excluded.ord, body=excluded.body`,
				row.id, row.ord, row.body); err != nil {
				return err
			}
		}
		return nil
	})
}

// UpsertProject 新增或更新单个项目。
func (s *SQLStore) UpsertProject(project protocol.Project) error {
	if err := ValidateProjectID(project.ID); err != nil {
		return err
	}
	project.Normalize()
	return s.withWriteTx(func(tx *sql.Tx) error {
		var existingOrd int
		err := tx.QueryRow(`SELECT ord FROM projects WHERE id=?`, project.ID).Scan(&existingOrd)
		exists := true
		if errors.Is(err, sql.ErrNoRows) {
			exists = false
		} else if err != nil {
			return err
		}
		ord := existingOrd
		if !exists {
			var maxOrd sql.NullInt64
			if err := tx.QueryRow(`SELECT MAX(ord) FROM projects`).Scan(&maxOrd); err != nil {
				return err
			}
			ord = 0
			if maxOrd.Valid {
				ord = int(maxOrd.Int64) + 1
			}
		}
		row, err := projectRowOf(project, ord)
		if err != nil {
			return err
		}
		if exists {
			_, err = tx.Exec(`UPDATE projects SET ord=?, body=? WHERE id=?`, row.ord, row.body, row.id)
		} else {
			_, err = tx.Exec(`INSERT INTO projects(id, ord, body) VALUES(?,?,?)`, row.id, row.ord, row.body)
		}
		return err
	})
}

// ProjectDir 返回合法项目目录路径，非法项目 ID 返回空串。
func (s *SQLStore) ProjectDir(projectID string) string {
	if ValidateProjectID(projectID) != nil {
		return ""
	}
	return filepath.Join(s.projectsDir, projectID)
}

// ProjectDocsDir 返回项目文档目录路径。
func (s *SQLStore) ProjectDocsDir(projectID string) string {
	if dir := s.ProjectDir(projectID); dir != "" {
		return filepath.Join(dir, ProjectDocsDirName)
	}
	return ""
}

// ProjectFilesDir 返回项目共享产物目录路径。
func (s *SQLStore) ProjectFilesDir(projectID string) string {
	if dir := s.ProjectDir(projectID); dir != "" {
		return filepath.Join(dir, ProjectFilesDirName)
	}
	return ""
}

// ProjectBoardPath 返回项目看板日志路径。
func (s *SQLStore) ProjectBoardPath(projectID string) string { return s.BoardFilePath(projectID) }

// EnsureProjectDirs 确保项目目录结构存在。
func (s *SQLStore) EnsureProjectDirs(project protocol.Project) error {
	if err := ValidateProjectID(project.ID); err != nil {
		return err
	}
	for _, dir := range []string{s.ProjectDir(project.ID), s.ProjectDocsDir(project.ID), s.ProjectFilesDir(project.ID)} {
		if err := os.MkdirAll(dir, storeDirPerm); err != nil {
			return err
		}
	}
	return nil
}

// ===== 配置与遗留清理 =====

func (s *SQLStore) withConfigLock(fn func() error) error {
	s.configMu.Lock()
	defer s.configMu.Unlock()
	if err := os.MkdirAll(s.runDir, storeDirPerm); err != nil {
		return err
	}
	fl := flock.New(filepath.Join(s.runDir, "store.lock"))
	if err := fl.Lock(); err != nil {
		return fmt.Errorf("获取文件锁失败: %w", err)
	}
	defer func() { _ = fl.Unlock() }()
	return fn()
}

func writeConfigJSONAtomic(path string, v any, compact bool) error {
	data, err := protocol.MarshalDisk(v, !compact)
	if err != nil {
		return err
	}
	return util.WriteFileAtomic(path, data, storeFilePerm)
}

func readConfigJSON[T any](path string, fallback T) T {
	data, err := os.ReadFile(path)
	if err != nil {
		return fallback
	}
	var out T
	if err := json.Unmarshal(data, &out); err != nil {
		return fallback
	}
	return out
}

func readConfigJSONStrict[T any](path string, fallback T) (T, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return fallback, nil
		}
		return fallback, err
	}
	var out T
	if err := json.Unmarshal(data, &out); err != nil {
		return fallback, fmt.Errorf("解析 %s 失败: %w", path, err)
	}
	return out, nil
}

// LoadAgents 读取 config/agents.json 并与内置列表合并。
func (s *SQLStore) LoadAgents() []protocol.ExternalAgent {
	custom := readConfigJSON[[]protocol.ExternalAgent](s.agentsFile, []protocol.ExternalAgent{})
	builtins := protocol.BuiltinAgents()
	builtinIDs := make(map[string]struct{}, len(builtins))
	for _, b := range builtins {
		builtinIDs[b.ID] = struct{}{}
	}
	customByID := make(map[string]protocol.ExternalAgent, len(custom))
	extra := make([]protocol.ExternalAgent, 0)
	for _, a := range custom {
		if _, ok := customByID[a.ID]; !ok {
			customByID[a.ID] = a
		}
		if _, isBuiltin := builtinIDs[a.ID]; !isBuiltin {
			extra = append(extra, a)
		}
	}
	sort.Slice(extra, func(i, j int) bool {
		return extra[i].Name < extra[j].Name
	})
	result := make([]protocol.ExternalAgent, 0, len(builtins)+len(extra))
	for _, b := range builtins {
		if override, ok := customByID[b.ID]; ok {
			result = append(result, override)
		} else {
			result = append(result, b)
		}
	}
	result = append(result, extra...)
	return result
}

// SaveAgents 仅持久化与内置列表不同的 Agent 配置项。
func (s *SQLStore) SaveAgents(agents []protocol.ExternalAgent) error {
	builtins := protocol.BuiltinAgents()
	changed := make([]protocol.ExternalAgent, 0)
	for _, a := range agents {
		matchesBuiltin := false
		for _, b := range builtins {
			if a.Equal(b) {
				matchesBuiltin = true
				break
			}
		}
		if !matchesBuiltin {
			changed = append(changed, a)
		}
	}
	return s.withConfigLock(func() error {
		return writeConfigJSONAtomic(s.agentsFile, changed, false)
	})
}

// LoadServerSettings 读取 config/server.json，缺失文件回退默认值并兼容旧版字段迁移。
func (s *SQLStore) LoadServerSettings() protocol.ServerSettings {
	settings := readConfigJSON[protocol.ServerSettings](s.serverSettingsFile, protocol.DefaultServerSettings())
	data, err := os.ReadFile(s.serverSettingsFile)
	if err != nil {
		return settings
	}
	var raw map[string]json.RawMessage
	if json.Unmarshal(data, &raw) != nil {
		return settings
	}
	if _, ok := raw["deepseekEnabled"]; !ok {
		settings.DeepSeekEnabled = true
	}
	if _, ok := raw["magpieEnabled"]; !ok && settings.SpeechToTextProvider == protocol.SpeechProviderMagpie {
		settings.MagpieEnabled = true
	}
	if _, ok := raw["deepseekBaseURL"]; !ok {
		if legacy, ok := raw["speechToTextDeepSeekBaseURL"]; ok {
			_ = json.Unmarshal(legacy, &settings.DeepSeekBaseURL)
		}
	}
	if _, ok := raw["magpieBaseURL"]; !ok {
		if legacy, ok := raw["speechToTextMagpieBaseURL"]; ok {
			_ = json.Unmarshal(legacy, &settings.MagpieBaseURL)
		}
	}
	return settings
}

// SaveServerSettings 原子保存服务端设置。
func (s *SQLStore) SaveServerSettings(settings protocol.ServerSettings) error {
	return s.withConfigLock(func() error {
		return writeConfigJSONAtomic(s.serverSettingsFile, settings, false)
	})
}

// LoadSharedMCPs 读取 config/mcps.json。
func (s *SQLStore) LoadSharedMCPs() []protocol.SharedMCPServer {
	servers := readConfigJSON[[]protocol.SharedMCPServer](s.sharedMCPsFile, []protocol.SharedMCPServer{})
	if servers == nil {
		return []protocol.SharedMCPServer{}
	}
	return servers
}

// SaveSharedMCPs 原子保存共享 MCP 服务列表。
func (s *SQLStore) SaveSharedMCPs(servers []protocol.SharedMCPServer) error {
	if servers == nil {
		servers = []protocol.SharedMCPServer{}
	}
	return s.withConfigLock(func() error {
		return writeConfigJSONAtomic(s.sharedMCPsFile, servers, false)
	})
}

// ListSharedSkills 列出 shared/skills 下的非隐藏子目录名（解析软链并按字母排序）。
func (s *SQLStore) ListSharedSkills() []string {
	resolved, err := filepath.EvalSymlinks(s.sharedSkillsDir)
	if err != nil {
		resolved = s.sharedSkillsDir
	}
	entries, err := os.ReadDir(resolved)
	if err != nil {
		return []string{}
	}
	skills := make([]string, 0, len(entries))
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		info, err := os.Stat(filepath.Join(resolved, name))
		if err == nil && info.IsDir() {
			skills = append(skills, name)
		}
	}
	sort.Strings(skills)
	return skills
}

// Migrate 对 SQLStore 为空操作：JSON v1→v2 升级在导入 staging 副本阶段完成，SQL schema 由 user_version 驱动。
func (s *SQLStore) Migrate() error { return nil }

// PruneOrphanedState 清理对不上现有 Bot 的活跃孤儿卡片（严格限定 archived=0），并兼容清理遗留 agent-sessions.json。
func (s *SQLStore) PruneOrphanedState() error {
	err := s.withWriteTx(func(tx *sql.Tx) error {
		bots, err := loadBotsFromQuery(tx)
		if err != nil {
			return err
		}
		botIDs := make(map[string]struct{}, len(bots))
		for _, b := range bots {
			botIDs[b.ID] = struct{}{}
		}
		rows, err := tx.Query(`SELECT id, bot_id FROM surfaces WHERE archived=0`)
		if err != nil {
			return err
		}
		var orphanIDs []string
		for rows.Next() {
			var id, botID string
			if err := rows.Scan(&id, &botID); err != nil {
				rows.Close()
				return err
			}
			if _, ok := botIDs[botID]; !ok {
				orphanIDs = append(orphanIDs, id)
			}
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		for _, id := range orphanIDs {
			if _, err := tx.Exec(`DELETE FROM surfaces WHERE id=? AND archived=0`, id); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	// 遗留 agent-sessions.json 仅做兼容清理（不属于新库实体）
	return s.cleanupLegacyAgentSessions()
}

func (s *SQLStore) cleanupLegacyAgentSessions() error {
	path := filepath.Join(s.stateDir, "agent-sessions.json")
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	var sessions map[string]string
	if json.Unmarshal(data, &sessions) != nil {
		return nil
	}
	threads, err := s.LoadThreadsChecked()
	if err != nil {
		return err
	}
	sessionNames := make(map[string]struct{}, len(threads))
	for _, th := range threads {
		if th.Run != nil && th.Run.TerminalName != "" {
			sessionNames[th.Run.TerminalName] = struct{}{}
		}
	}
	kept := make(map[string]string, len(sessions))
	for k, v := range sessions {
		if isLiveAgentSessionSQL(k, sessionNames) {
			kept[k] = v
		}
	}
	if len(kept) == len(sessions) {
		return nil
	}
	return writeConfigJSONAtomic(path, kept, false)
}

func isLiveAgentSessionSQL(key string, sessionNames map[string]struct{}) bool {
	if _, ok := sessionNames[key]; ok {
		return true
	}
	if strings.HasPrefix(key, protocol.ThreadTerminalPrefix()) {
		return true
	}
	if !strings.HasPrefix(key, "bot-") {
		return true
	}
	for base := range sessionNames {
		if strings.HasPrefix(key, base+"-sched-") {
			return true
		}
	}
	return false
}
