package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/gofrs/flock"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"log"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
)

func (s *SQLStore) LoadBots() []protocol.Bot {
	s.checkReadGuard()
	return orEmpty(loadBotsFromQuery(s.readDB))
}
func loadBotsFromQuery(q queryer) ([]protocol.Bot, error) {
	return queryBodies[protocol.Bot](q, `SELECT body FROM bots ORDER BY ord ASC`)
}
func upsertBotRowTx(tx *sql.Tx, bot protocol.Bot) (*string, error) {
	var oldAvatar *string
	var existingBody string
	err := tx.QueryRow(`SELECT body FROM bots WHERE id=?`, bot.ID).Scan(&existingBody)
	if err == nil {
		var oldBot protocol.Bot
		if decodeJSONBody(existingBody, &oldBot) == nil && !equalStrPtr(oldBot.Avatar, bot.Avatar) {
			oldAvatar = oldBot.Avatar
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	body, err := encodeBody(bot)
	if err != nil {
		return nil, err
	}
	isLead := 0
	if bot.IsLead {
		isLead = 1
	}
	_, err = tx.Exec(`INSERT INTO bots(id, is_lead, created_ms, ord, body)
		VALUES(?,?,?, COALESCE((SELECT ord FROM bots WHERE id=?), (SELECT IFNULL(MAX(ord)+1, 0) FROM bots)), ?)
		ON CONFLICT(id) DO UPDATE SET is_lead=excluded.is_lead, created_ms=excluded.created_ms, body=excluded.body`,
		bot.ID, isLead, TimestampMillis(bot.CreatedAt), bot.ID, body)
	return oldAvatar, err
}
func (s *SQLStore) UpsertBot(bot protocol.Bot) error {
	var oldAvatar *string
	if err := s.withWriteTx(func(tx *sql.Tx) error {
		var err error
		oldAvatar, err = upsertBotRowTx(tx, bot)
		return err
	}); err != nil {
		return err
	}
	if oldAvatar != nil && *oldAvatar != "" {
		s.removeAvatarFile(oldAvatar)
	}
	return nil
}
func deleteBotRowsTx(tx *sql.Tx, id string) (DeletedBot, *string, error) {
	var avatarToRemove *string
	var body string
	err := tx.QueryRow(`SELECT body FROM bots WHERE id=?`, id).Scan(&body)
	if err == nil {
		var bot protocol.Bot
		if decodeJSONBody(body, &bot) == nil {
			avatarToRemove = bot.Avatar
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return DeletedBot{}, nil, err
	}
	threadIDs, err := queryStrings(tx, `SELECT id FROM threads WHERE bot_id=? ORDER BY ord ASC`, id)
	if err != nil {
		return DeletedBot{}, nil, err
	}
	taskIDs, err := queryStrings(tx, `SELECT id FROM tasks WHERE bot_id=? OR thread_id IN (SELECT id FROM threads WHERE bot_id=?) ORDER BY seq ASC`, id, id)
	if err != nil {
		return DeletedBot{}, nil, err
	}
	surfaceIDs, err := queryStrings(tx, `SELECT id FROM surfaces WHERE bot_id=? OR archived_task_id IN (SELECT id FROM tasks WHERE bot_id=? OR thread_id IN (SELECT id FROM threads WHERE bot_id=?)) ORDER BY ord ASC`, id, id, id)
	if err != nil {
		return DeletedBot{}, nil, err
	}
	scheduleIDs, err := queryStrings(tx, `SELECT id FROM schedules WHERE bot_id=? ORDER BY ord ASC`, id)
	if err != nil {
		return DeletedBot{}, nil, err
	}
	result := DeletedBot{ThreadIDs: threadIDs, TaskIDs: taskIDs, SurfaceIDs: surfaceIDs, ScheduleIDs: scheduleIDs}
	// 主会话 ID 等于 Bot ID，已读游标按 Bot ID 一并清理
	if err := deleteCollectedRowsTx(tx, result, id); err != nil {
		return DeletedBot{}, nil, err
	}
	if _, err := tx.Exec(`DELETE FROM bots WHERE id=?`, id); err != nil {
		return DeletedBot{}, nil, err
	}
	return result, avatarToRemove, nil
}

// deleteCollectedRowsTx 按收集到的 ID 删除卡片、任务、已读游标、定时任务与会话行（顺序满足外键约束）。
func deleteCollectedRowsTx(tx *sql.Tx, r DeletedBot, extraCursorIDs ...string) error {
	if err := deleteByIDSet(tx, "surfaces", "id", r.SurfaceIDs); err != nil {
		return err
	}
	if err := deleteByIDSet(tx, "tasks", "id", r.TaskIDs); err != nil {
		return err
	}
	if err := deleteByIDSet(tx, "read_cursors", "thread_id", append(append([]string(nil), r.ThreadIDs...), extraCursorIDs...)); err != nil {
		return err
	}
	if err := deleteByIDSet(tx, "schedules", "id", r.ScheduleIDs); err != nil {
		return err
	}
	return deleteByIDSet(tx, "threads", "id", r.ThreadIDs)
}

// deleteProjectRowsTx 删除项目行及其会话、任务、卡片、定时任务与看板数据（投递台账随会话与看板外键级联）。
func deleteProjectRowsTx(tx *sql.Tx, projectID string) (DeletedBot, error) {
	threadIDs, err := queryStrings(tx, `SELECT id FROM threads WHERE project_id=? ORDER BY ord ASC`, projectID)
	if err != nil {
		return DeletedBot{}, err
	}
	taskIDs, err := queryStrings(tx, `SELECT id FROM tasks WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?) ORDER BY seq ASC`, projectID)
	if err != nil {
		return DeletedBot{}, err
	}
	surfaceIDs, err := queryStrings(tx, `SELECT id FROM surfaces WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?) OR archived_task_id IN (SELECT id FROM tasks WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?)) ORDER BY ord ASC`, projectID, projectID)
	if err != nil {
		return DeletedBot{}, err
	}
	scheduleIDs, err := queryStrings(tx, `SELECT id FROM schedules WHERE thread_id IN (SELECT id FROM threads WHERE project_id=?) ORDER BY ord ASC`, projectID)
	if err != nil {
		return DeletedBot{}, err
	}
	result := DeletedBot{ThreadIDs: threadIDs, TaskIDs: taskIDs, SurfaceIDs: surfaceIDs, ScheduleIDs: scheduleIDs}
	if err := deleteCollectedRowsTx(tx, result); err != nil {
		return DeletedBot{}, err
	}
	for _, stmt := range []string{
		`DELETE FROM board_deliveries WHERE board_key=?`,
		`DELETE FROM board_state WHERE board_key=?`,
		`DELETE FROM projects WHERE id=?`,
	} {
		if _, err := tx.Exec(stmt, projectID); err != nil {
			return DeletedBot{}, err
		}
	}
	return result, nil
}
func (s *SQLStore) DeleteBotWithResult(id string) (DeletedBot, error) {
	var result DeletedBot
	var avatarToRemove *string
	err := s.withWriteTx(func(tx *sql.Tx) error {
		var rowErr error
		result, avatarToRemove, rowErr = deleteBotRowsTx(tx, id)
		if rowErr != nil {
			return rowErr
		}
		commitSeq, err := nextCommitSeqTx(tx)
		if err != nil {
			return err
		}
		result.CommitSeq = commitSeq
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
func (t *taskTxImpl) DeleteBotWithResult(id string) (r1 DeletedBot, retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("delete_bot"); err != nil {
		return DeletedBot{}, err
	}
	deleted, _, err := deleteBotRowsTx(t.tx, id)
	if err != nil {
		return DeletedBot{}, err
	}
	t.result.DeletedBot = &deleted
	for _, tid := range deleted.TaskIDs {
		t.recordDelete(tid)
	}
	for _, thID := range deleted.ThreadIDs {
		delete(t.touchedThread, thID)
	}
	t.changed = true
	return deleted, nil
}
func (t *taskTxImpl) DeleteProjectWithResult(projectID string) (r1 DeletedBot, retErr error) {
	defer func() { t.latch(retErr) }()
	if err := t.s.runTxOpHook("delete_project"); err != nil {
		return DeletedBot{}, err
	}
	deleted, err := deleteProjectRowsTx(t.tx, projectID)
	if err != nil {
		return DeletedBot{}, err
	}
	t.result.DeletedBot = &deleted
	for _, tid := range deleted.TaskIDs {
		t.recordDelete(tid)
	}
	for _, thID := range deleted.ThreadIDs {
		delete(t.touchedThread, thID)
	}
	t.changed = true
	return deleted, nil
}
func deleteByIDSet(tx *sql.Tx, table, column string, ids []string) error {
	if len(ids) == 0 {
		return nil
	}
	ph, args := inClauseArgs(ids)
	_, err := tx.Exec(`DELETE FROM `+table+` WHERE `+column+` IN (`+ph+`)`, args...)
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
	if avatar == nil || *avatar == "" || filepath.Dir(filepath.Clean(*avatar)) != filepath.Clean(s.avatarsDir) {
		return
	}
	if err := os.Remove(filepath.Clean(*avatar)); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Printf("[store] 删除旧头像文件失败: %v", err)
	}
}
func equalStrPtr(a, b *string) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return *a == *b
}
func (s *SQLStore) EnsureLead() (bool, error) {
	changed := false
	err := s.withWriteTx(func(tx *sql.Tx) error {
		bots, err := loadBotsFromQuery(tx)
		if err != nil || len(bots) == 0 {
			return err
		}
		oldest := 0
		for i := range bots {
			if bots[i].IsLead {
				return nil
			}
			if bots[i].CreatedAt.Before(bots[oldest].CreatedAt.Time) {
				oldest = i
			}
		}
		chosen := bots[oldest]
		chosen.IsLead = true
		body, err := encodeBody(chosen)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(`UPDATE bots SET is_lead=1, body=? WHERE id=?`, body, chosen.ID); err != nil {
			return err
		}
		changed = true
		return nil
	})
	return changed, err
}
func (s *SQLStore) SetLead(botID string) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		bots, err := loadBotsFromQuery(tx)
		if err != nil {
			return err
		}
		for _, bot := range bots {
			want := bot.ID == botID
			if bot.IsLead == want {
				continue
			}
			bot.IsLead = want
			body, err := encodeBody(bot)
			if err != nil {
				return err
			}
			isLead := 0
			if want {
				isLead = 1
			}
			if _, err := tx.Exec(`UPDATE bots SET is_lead=?, body=? WHERE id=?`, isLead, body, bot.ID); err != nil {
				return err
			}
		}
		return nil
	})
}
func (s *SQLStore) LoadThreads() []protocol.Thread {
	s.checkReadGuard()
	return orEmpty(loadThreadsFromQuery(s.readDB))
}
func (s *SQLStore) LoadThreadsChecked() ([]protocol.Thread, error) {
	s.checkReadGuard()
	return loadThreadsFromQuery(s.readDB)
}
func loadThreadsFromQuery(q queryer) ([]protocol.Thread, error) {
	threads, err := queryBodies[protocol.Thread](q, `SELECT body FROM threads ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	for i := range threads {
		threads[i].Normalize()
	}
	return threads, nil
}
func upsertThreadRowTx(tx *sql.Tx, thread protocol.Thread) error {
	if err := validateBotThreadRefs(tx, thread.BotID, ""); err != nil {
		return err
	}
	if err := ensureRowOwnerTx(tx, "threads", thread.ID, thread.BotID); err != nil {
		return err
	}
	body, err := encodeBody(thread)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO threads(id, bot_id, project_id, kind, status, ord, body)
		VALUES(?,?,?,?,?, COALESCE((SELECT ord FROM threads WHERE id=?), (SELECT IFNULL(MAX(ord)+1, 0) FROM threads)), ?)
		ON CONFLICT(id) DO UPDATE SET bot_id=excluded.bot_id, project_id=excluded.project_id, kind=excluded.kind,
			status=excluded.status, body=excluded.body`,
		thread.ID, thread.BotID, nullableTextPtr(thread.ProjectID), thread.Kind, thread.Status, thread.ID, body)
	return err
}
func (s *SQLStore) UpsertThread(thread protocol.Thread) error {
	return s.withWriteTx(func(tx *sql.Tx) error { return upsertThreadRowTx(tx, thread) })
}
func (s *SQLStore) LoadProjects() ([]protocol.Project, error) {
	s.checkReadGuard()
	s.checkReadGuard()
	projects, err := queryBodies[protocol.Project](s.readDB, `SELECT body FROM projects ORDER BY ord ASC`)
	if err != nil {
		return nil, err
	}
	for i := range projects {
		projects[i].Normalize()
	}
	return projects, nil
}
func upsertProjectTx(tx *sql.Tx, project protocol.Project) error {
	if err := ValidateProjectID(project.ID); err != nil {
		return err
	}
	project.Normalize()
	body, err := encodeBody(project)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO projects(id, ord, body)
			VALUES(?, COALESCE((SELECT ord FROM projects WHERE id=?), (SELECT IFNULL(MAX(ord)+1, 0) FROM projects)), ?)
			ON CONFLICT(id) DO UPDATE SET body=excluded.body`,
		project.ID, project.ID, body)
	return err
}
func (s *SQLStore) UpsertProject(project protocol.Project) error {
	return s.withWriteTx(func(tx *sql.Tx) error {
		return upsertProjectTx(tx, project)
	})
}
func (s *SQLStore) ProjectDir(projectID string) string {
	if ValidateProjectID(projectID) != nil {
		return ""
	}
	return filepath.Join(s.projectsDir, projectID)
}
func (s *SQLStore) projectSubDir(projectID, name string) string {
	if dir := s.ProjectDir(projectID); dir != "" {
		return filepath.Join(dir, name)
	}
	return ""
}
func (s *SQLStore) ProjectDocsDir(projectID string) string {
	return s.projectSubDir(projectID, ProjectDocsDirName)
}
func (s *SQLStore) ProjectFilesDir(projectID string) string {
	return s.projectSubDir(projectID, ProjectFilesDirName)
}
func (s *SQLStore) ProjectBoardPath(projectID string) string { return s.BoardFilePath(projectID) }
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
func (s *SQLStore) withConfigLock(fn func() error) error {
	s.configMu.Lock()
	defer s.configMu.Unlock()
	if err := os.MkdirAll(s.runDir, storeDirPerm); err != nil {
		return err
	}
	fl := flock.New(filepath.Join(s.runDir, "config.lock"))
	if err := fl.Lock(); err != nil {
		return fmt.Errorf("获取文件锁失败: %w", err)
	}
	defer func() { _ = fl.Unlock() }()
	return fn()
}
func readConfigJSON[T any](path string, fallback T) T {
	data, err := os.ReadFile(path)
	if err != nil {
		return fallback
	}
	var out T
	if json.Unmarshal(data, &out) != nil {
		return fallback
	}
	return out
}
func (s *SQLStore) LoadAgents() []protocol.ExternalAgent {
	s.checkReadGuard()
	s.checkReadGuard()
	custom := readConfigJSON[[]protocol.ExternalAgent](s.agentsFile, []protocol.ExternalAgent{})
	builtins := protocol.BuiltinAgents()
	customByID := make(map[string]protocol.ExternalAgent, len(custom))
	extra := make([]protocol.ExternalAgent, 0)
	for _, a := range custom {
		if _, ok := customByID[a.ID]; !ok {
			customByID[a.ID] = a
		}
		if !slices.ContainsFunc(builtins, func(b protocol.ExternalAgent) bool { return b.ID == a.ID }) {
			extra = append(extra, a)
		}
	}
	sort.Slice(extra, func(i, j int) bool { return extra[i].Name < extra[j].Name })
	result := make([]protocol.ExternalAgent, 0, len(builtins)+len(extra))
	for _, b := range builtins {
		if override, ok := customByID[b.ID]; ok {
			result = append(result, override)
		} else {
			result = append(result, b)
		}
	}
	return append(result, extra...)
}
func (s *SQLStore) SaveAgents(agents []protocol.ExternalAgent) error {
	builtins := protocol.BuiltinAgents()
	changed := make([]protocol.ExternalAgent, 0)
	for _, a := range agents {
		if !slices.ContainsFunc(builtins, a.Equal) {
			changed = append(changed, a)
		}
	}
	return s.withConfigLock(func() error { return writeJSONAtomic(s.agentsFile, changed, true) })
}
func (s *SQLStore) LoadServerSettings() protocol.ServerSettings {
	settings := readConfigJSON[protocol.ServerSettings](s.serverSettings, protocol.DefaultServerSettings())
	data, err := os.ReadFile(s.serverSettings)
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
func (s *SQLStore) SaveServerSettings(settings protocol.ServerSettings) error {
	return s.withConfigLock(func() error { return writeJSONAtomic(s.serverSettings, settings, true) })
}
func (s *SQLStore) LoadSharedMCPs() []protocol.SharedMCPServer {
	servers := readConfigJSON[[]protocol.SharedMCPServer](s.sharedMCPsFile, []protocol.SharedMCPServer{})
	if servers == nil {
		return []protocol.SharedMCPServer{}
	}
	return servers
}
func (s *SQLStore) SaveSharedMCPs(servers []protocol.SharedMCPServer) error {
	if servers == nil {
		servers = []protocol.SharedMCPServer{}
	}
	return s.withConfigLock(func() error { return writeJSONAtomic(s.sharedMCPsFile, servers, true) })
}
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
		if info, err := os.Stat(filepath.Join(resolved, name)); err == nil && info.IsDir() {
			skills = append(skills, name)
		}
	}
	sort.Strings(skills)
	return skills
}
