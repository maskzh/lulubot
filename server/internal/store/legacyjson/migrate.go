package legacyjson

import (
	"crypto/md5"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// legacyScheduleHashBytes 旧版独立定时会话终端名中任务 ID 哈希截取字节数。
const legacyScheduleHashBytes = 4

// legacyBot 兼容读取迁移前 bots.json 中已移除的会话字段。
type legacyBot struct {
	protocol.Bot
	LegacyHerdrSessionName string  `json:"herdrSessionName"`
	LegacySessionID        *string `json:"sessionId"`
	LegacyHasConversation  bool    `json:"hasConversation"`
}

// UnmarshalJSON 分别解析旧会话字段与 Bot 本体，避免嵌入类型的自定义解码屏蔽旧字段。
func (lb *legacyBot) UnmarshalJSON(data []byte) error {
	var legacy struct {
		HerdrSessionName string  `json:"herdrSessionName"`
		SessionID        *string `json:"sessionId"`
		HasConversation  bool    `json:"hasConversation"`
	}
	if err := json.Unmarshal(data, &legacy); err != nil {
		return err
	}
	lb.LegacyHerdrSessionName = legacy.HerdrSessionName
	lb.LegacySessionID = legacy.SessionID
	lb.LegacyHasConversation = legacy.HasConversation
	return json.Unmarshal(data, &lb.Bot)
}

// legacyTaskThread 只解析旧任务用于判断是否属于已废弃群聊。
type legacyTaskGroup struct {
	GroupID *string `json:"groupId"`
}

// legacyScheduleSessionName 还原旧版独立定时会话终端名：<Bot 终端名>-sched-<任务 ID 的 4 字节 MD5 十六进制>。
func legacyScheduleSessionName(baseSessionName, scheduleID string) string {
	if baseSessionName == "" {
		return ""
	}
	sum := md5.Sum([]byte(scheduleID))
	return fmt.Sprintf("%s%s%x", baseSessionName, scheduleSessionMarker, sum[:legacyScheduleHashBytes])
}

// Migrate 启动时一次性数据迁移（schema.json 驱动）：备份 state/，为存量 Bot 生成默认话题，
// 把单聊任务补 threadId、独立定时任务迁为 schedule 话题，并写回新的 schema.json；重复执行幂等。
func (s *FileStore) Migrate() error {
	if s.schemaVersion() >= SchemaVersionCurrent {
		return nil
	}

	botsRaw, err := readJSONStrict[[]json.RawMessage](s.botsFile, []json.RawMessage{})
	if err != nil {
		return err
	}
	bots := make([]legacyBot, 0, len(botsRaw))
	for _, raw := range botsRaw {
		var lb legacyBot
		if err := json.Unmarshal(raw, &lb); err != nil {
			return fmt.Errorf("解析 bots.json 失败: %w", err)
		}
		bots = append(bots, lb)
	}

	tasksRaw, err := readJSONStrict[[]json.RawMessage](s.tasksFile, []json.RawMessage{})
	if err != nil {
		return err
	}
	schedules, err := readJSONStrict[[]protocol.BotSchedule](s.schedulesFile, []protocol.BotSchedule{})
	if err != nil {
		return err
	}
	surfaces, err := readJSONStrict[[]protocol.BotSurface](s.surfacesFile, []protocol.BotSurface{})
	if err != nil {
		return err
	}
	existingThreads, err := s.loadThreadsStrict()
	if err != nil {
		return err
	}
	agentSessions := s.loadAgentSessionsUnlocked()
	agents := s.LoadAgents()
	agentIntegrations := make(map[string]string, len(agents))
	for _, ag := range agents {
		agentIntegrations[ag.ID] = string(ag.Integration)
	}

	if err := s.backupStateDir(); err != nil {
		return err
	}

	threadByID := make(map[string]protocol.Thread, len(existingThreads)+len(bots))
	for _, th := range existingThreads {
		threadByID[th.ID] = th
	}
	now := protocol.NowTimestamp()

	botByID := make(map[string]legacyBot, len(bots))
	for _, lb := range bots {
		botByID[lb.ID] = lb
		if _, exists := threadByID[lb.ID]; exists {
			continue
		}
		session, generation, run := legacyDefaultThreadState(lb, agentSessions, agentIntegrations[lb.AgentID])
		threadByID[lb.ID] = protocol.Thread{
			ID:           lb.ID,
			BotID:        lb.ID,
			Title:        lb.Name,
			Kind:         protocol.ThreadKindDefault,
			Status:       protocol.ThreadStatusOpen,
			RunDir:       lb.WorkspacePath,
			LaunchMode:   protocol.ThreadLaunchModeHosted,
			AgentID:      lb.AgentID,
			Session:      session,
			Generation:   generation,
			Run:          run,
			CreatedAt:    lb.CreatedAt,
			UpdatedAt:    now,
			LastActiveAt: now,
		}
	}

	schedulesChanged := false
	for i := range schedules {
		sc := &schedules[i]
		lb, ok := botByID[sc.BotID]
		if !ok {
			continue
		}
		if sc.ThreadID == "" {
			schedulesChanged = true
			if sc.SessionMode == protocol.ScheduleSessionIsolated {
				sc.ThreadID = protocol.ScheduleThreadIDPrefix + sc.ID
			} else {
				sc.ThreadID = sc.BotID
			}
		}
		if sc.SessionMode != protocol.ScheduleSessionIsolated {
			continue
		}
		if _, exists := threadByID[sc.ThreadID]; exists {
			continue
		}
		agentID := lb.AgentID
		if lb.ScheduleAgentID != nil && *lb.ScheduleAgentID != "" {
			agentID = *lb.ScheduleAgentID
		}
		threadByID[sc.ThreadID] = s.buildLegacyScheduleThread(*sc, lb, agentSessions, agentIntegrations[agentID], now)
	}

	// 旧群聊任务已随群聊功能下线，不再进入单聊默认话题
	tasks := make([]protocol.DispatchTask, 0, len(tasksRaw))
	tasksChanged := false
	for i, raw := range tasksRaw {
		var lg legacyTaskGroup
		if err := json.Unmarshal(raw, &lg); err != nil {
			return fmt.Errorf("解析 tasks.json 第 %d 条失败: %w", i+1, err)
		}
		if lg.GroupID != nil && *lg.GroupID != "" {
			tasksChanged = true
			continue
		}
		var task protocol.DispatchTask
		if err := json.Unmarshal(raw, &task); err != nil {
			return fmt.Errorf("解析 tasks.json 第 %d 条失败: %w", i+1, err)
		}
		if task.ThreadID == "" {
			task.ThreadID = task.BotID
			tasksChanged = true
		}
		tasks = append(tasks, task)
	}

	surfacesChanged := false
	for i := range surfaces {
		if surfaces[i].ThreadID == "" {
			surfaces[i].ThreadID = surfaces[i].BotID
			surfacesChanged = true
		}
	}

	threads := make([]protocol.Thread, 0, len(threadByID))
	seen := make(map[string]struct{}, len(threadByID))
	for _, th := range existingThreads {
		if cur, ok := threadByID[th.ID]; ok {
			threads = append(threads, cur)
			seen[th.ID] = struct{}{}
		}
	}
	for _, th := range threadByID {
		if _, ok := seen[th.ID]; ok {
			continue
		}
		threads = append(threads, th)
	}

	if err := writeJSONAtomic(s.threadsFile, threads, false); err != nil {
		return err
	}
	if tasksChanged {
		if err := writeJSONAtomic(s.tasksFile, tasks, true); err != nil {
			return err
		}
	}
	if schedulesChanged {
		if err := writeJSONAtomic(s.schedulesFile, schedules, false); err != nil {
			return err
		}
	}
	if surfacesChanged {
		if err := writeJSONAtomic(s.surfacesFile, surfaces, true); err != nil {
			return err
		}
	}
	return writeJSONAtomic(s.schemaFile, dataSchema{Version: SchemaVersionCurrent}, false)
}

// legacyDefaultThreadState 根据迁移前 Bot 会话历史推导默认话题的会话绑定与代次。
func legacyDefaultThreadState(lb legacyBot, agentSessions map[string]string, integration string) (protocol.ThreadSession, int, *protocol.ThreadRun) {
	session := protocol.ThreadSession{Integration: integration, State: protocol.ThreadSessionNone}
	recorded := ""
	if lb.LegacyHerdrSessionName != "" {
		recorded = agentSessions[lb.LegacyHerdrSessionName]
	}
	switch {
	case recorded != "":
		session.ExternalID = recorded
		session.State = protocol.ThreadSessionBound
	case (integration == string(protocol.IntegrationClaudeCode) || integration == string(protocol.IntegrationPi)) &&
		lb.LegacySessionID != nil && *lb.LegacySessionID != "":
		session.ExternalID = *lb.LegacySessionID
		session.State = protocol.ThreadSessionBound
	}
	addopt := lb.LegacyHerdrSessionName != "" && (lb.LegacyHasConversation || recorded != "")
	generation := 0
	var run *protocol.ThreadRun
	if addopt || lb.LegacyHasConversation {
		generation = 1
	}
	if addopt {
		run = &protocol.ThreadRun{
			Generation:   generation,
			TerminalName: lb.LegacyHerdrSessionName,
			State:        protocol.ThreadRunRunning,
			StartedAt:    protocol.NowTimestamp(),
		}
	}
	return session, generation, run
}

// buildLegacyScheduleThread 为存量独立定时任务构造 Kind=schedule 话题，旧终端名存活状态与会话绑定分开记录。
func (s *FileStore) buildLegacyScheduleThread(sc protocol.BotSchedule, lb legacyBot, agentSessions map[string]string, integration string, now protocol.Timestamp) protocol.Thread {
	agentID := lb.AgentID
	if lb.ScheduleAgentID != nil && *lb.ScheduleAgentID != "" {
		agentID = *lb.ScheduleAgentID
	}
	session := protocol.ThreadSession{Integration: integration, State: protocol.ThreadSessionNone}
	generation := 0
	var run *protocol.ThreadRun
	oldTerm := legacyScheduleSessionName(lb.LegacyHerdrSessionName, sc.ID)
	if oldTerm != "" {
		generation = 1
		run = &protocol.ThreadRun{
			Generation:   generation,
			TerminalName: oldTerm,
			State:        protocol.ThreadRunRunning,
			StartedAt:    protocol.NowTimestamp(),
		}
		if recorded := agentSessions[oldTerm]; recorded != "" {
			session.ExternalID = recorded
			session.State = protocol.ThreadSessionBound
		}
	}
	scheduleID := sc.ID
	return protocol.Thread{
		ID:           sc.ThreadID,
		BotID:        sc.BotID,
		Title:        sc.Name,
		Kind:         protocol.ThreadKindSchedule,
		Status:       protocol.ThreadStatusOpen,
		RunDir:       filepath.Join(s.threadsDir, sc.ThreadID),
		LaunchMode:   protocol.ThreadLaunchModeHosted,
		AgentID:      agentID,
		Session:      session,
		Generation:   generation,
		Run:          run,
		ScheduleID:   &scheduleID,
		CreatedAt:    sc.CreatedAt,
		UpdatedAt:    now,
		LastActiveAt: now,
	}
}

// schemaVersion 读取 state/schema.json 的当前 schema 版本，缺失或损坏时视为 0。
func (s *FileStore) schemaVersion() int {
	schema := readJSON[dataSchema](s.schemaFile, dataSchema{})
	return schema.Version
}

// backupStateDir 将 state/ 整体复制到 state.bak-<时间戳>/；state 目录为空时跳过。
func (s *FileStore) backupStateDir() error {
	entries, err := os.ReadDir(s.stateDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if len(entries) == 0 {
		return nil
	}
	stamp := time.Now().UTC().Format("20060102-150405")
	backupDir := filepath.Join(s.rootDir, schemaBackupPrefix+stamp)
	for i := 1; ; i++ {
		if _, err := os.Stat(backupDir); errors.Is(err, os.ErrNotExist) {
			break
		}
		backupDir = filepath.Join(s.rootDir, fmt.Sprintf("%s%s-%d", schemaBackupPrefix, stamp, i))
	}
	if err := os.MkdirAll(backupDir, dirPerm); err != nil {
		return err
	}
	for _, entry := range entries {
		src := filepath.Join(s.stateDir, entry.Name())
		dst := filepath.Join(backupDir, entry.Name())
		if err := copyEntry(src, dst); err != nil {
			return err
		}
	}
	return nil
}

func copyEntry(src, dst string) error {
	info, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if info.IsDir() {
		if err := os.MkdirAll(dst, dirPerm); err != nil {
			return err
		}
		entries, err := os.ReadDir(src)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if err := copyEntry(filepath.Join(src, entry.Name()), filepath.Join(dst, entry.Name())); err != nil {
				return err
			}
		}
		return nil
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, info.Mode().Perm())
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		return err
	}
	return out.Close()
}
