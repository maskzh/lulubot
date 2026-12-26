package engine

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 话题 ID 生成与默认标题常量。
const (
	// defaultUserThreadTitle 用户新建话题未传标题时的默认标题。
	defaultUserThreadTitle = "新话题"
	// scheduleThreadIDPrefix 调度任务话题的稳定 ID 前缀。
	scheduleThreadIDPrefix = "thread-"
)

// findThreadLocked 按 ID 查找话题，返回话题副本与切片下标。
func (e *Engine) findThreadLocked(threadID string) (protocol.Thread, int, bool) {
	for i := range e.threads {
		if e.threads[i].ID == threadID {
			return e.threads[i], i, true
		}
	}
	return protocol.Thread{}, -1, false
}

// defaultThreadForBotLocked 返回指定 Bot 的默认话题（ID 等于 botId）。
func (e *Engine) defaultThreadForBotLocked(botID string) (protocol.Thread, bool) {
	for _, th := range e.threads {
		if th.BotID == botID && (th.Kind == protocol.ThreadKindDefault || th.ID == botID) {
			return th, true
		}
	}
	if th, _, ok := e.findThreadLocked(botID); ok {
		return th, true
	}
	return protocol.Thread{}, false
}

// openThreadsSnapshotLocked 返回当前开放话题的快照副本（默认话题按 Bot 顺序稳定输出）。
func (e *Engine) openThreadsSnapshotLocked() []protocol.Thread {
	out := make([]protocol.Thread, 0, len(e.threads))
	for _, th := range e.threads {
		if th.IsOpen() {
			out = append(out, th)
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].BotID != out[j].BotID {
			return out[i].BotID < out[j].BotID
		}
		if out[i].Kind != out[j].Kind {
			return out[i].Kind == protocol.ThreadKindDefault
		}
		if !out[i].LastActiveAt.Equal(out[j].LastActiveAt) {
			return out[i].LastActiveAt.After(out[j].LastActiveAt.Time)
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// threadAgentLocked 返回话题固化的外部 Agent 配置（缺失时回退 Bot 当前 Agent）。
func (e *Engine) threadAgentLocked(thread protocol.Thread, bot protocol.Bot) (protocol.ExternalAgent, bool) {
	if thread.AgentID != "" {
		if ag, ok := e.findAgentLocked(thread.AgentID); ok {
			return ag, true
		}
	}
	return e.findAgentLocked(bot.AgentID)
}

// saveThreadLocked 持久化并更新内存中的话题，按开放状态广播 threads 增量事件。
func (e *Engine) saveThreadLocked(thread protocol.Thread) {
	thread.UpdatedAt = protocol.NowTimestamp()
	if thread.Status == "" {
		thread.Status = protocol.ThreadStatusOpen
	}
	if thread.LaunchMode == "" {
		thread.LaunchMode = protocol.ThreadLaunchModeHosted
	}
	if _, idx, ok := e.findThreadLocked(thread.ID); ok {
		e.threads[idx] = thread
	} else {
		e.threads = append(e.threads, thread)
	}
	_ = e.store.UpsertThread(thread)
	if thread.IsOpen() {
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{thread}, RemovedIDs: []string{}})
	} else {
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{}, RemovedIDs: []string{thread.ID}})
	}
}

// preallocatedSession 为新话题生成初始会话绑定：Claude Code / Pi 预分配 UUID（bound），其余等 Hook 回写。
func preallocatedSession(integration protocol.AgentIntegration) protocol.ThreadSession {
	if integration == protocol.IntegrationClaudeCode || integration == protocol.IntegrationPi {
		return protocol.ThreadSession{
			Integration: string(integration),
			ExternalID:  util.NewUUID(),
			State:       protocol.ThreadSessionBound,
		}
	}
	return protocol.ThreadSession{
		Integration: string(integration),
		State:       protocol.ThreadSessionNone,
	}
}

// createThreadRecordLocked 构造并持久化一条新话题（不启动终端）。
func (e *Engine) createThreadRecordLocked(bot protocol.Bot, title, kind string, targetDir *string, scheduleID *string) (protocol.Thread, error) {
	now := protocol.NowTimestamp()
	agent, _ := e.findAgentLocked(bot.AgentID)
	integration := agent.Integration
	if integration == "" {
		integration = protocol.IntegrationCodex
	}
	id := util.NewUUID()
	runDir := filepath.Join(e.store.ThreadsDir(), id)
	if kind == protocol.ThreadKindDefault {
		id = bot.ID
		runDir = bot.WorkspacePath
	}
	if strings.TrimSpace(title) == "" {
		switch kind {
		case protocol.ThreadKindDefault:
			title = bot.Name
		case protocol.ThreadKindSchedule:
			title = "定时任务"
		default:
			title = defaultUserThreadTitle
		}
	}
	thread := protocol.Thread{
		ID:           id,
		BotID:        bot.ID,
		Title:        title,
		Kind:         kind,
		Status:       protocol.ThreadStatusOpen,
		RunDir:       runDir,
		TargetDir:    targetDir,
		LaunchMode:   adapter.ResolveLaunchMode(integration, targetDir),
		AgentID:      bot.AgentID,
		Session:      preallocatedSession(integration),
		Generation:   0,
		ScheduleID:   scheduleID,
		CreatedAt:    now,
		UpdatedAt:    now,
		LastActiveAt: now,
	}
	if err := e.persistNewThread(thread); err != nil {
		return protocol.Thread{}, err
	}
	e.threads = append(e.threads, thread)
	e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{thread}, RemovedIDs: []string{}})
	return thread, nil
}

// newDefaultThreadRecord 构造 Bot 的默认话题记录（ID 沿用 botId，运行目录为 Bot 工作区）。
func newDefaultThreadRecord(bot protocol.Bot, agent protocol.ExternalAgent, now protocol.Timestamp) protocol.Thread {
	integration := agent.Integration
	if integration == "" {
		integration = protocol.IntegrationCodex
	}
	return protocol.Thread{
		ID:           bot.ID,
		BotID:        bot.ID,
		Title:        bot.Name,
		Kind:         protocol.ThreadKindDefault,
		Status:       protocol.ThreadStatusOpen,
		RunDir:       bot.WorkspacePath,
		LaunchMode:   protocol.ThreadLaunchModeHosted,
		AgentID:      bot.AgentID,
		Session:      preallocatedSession(integration),
		CreatedAt:    now,
		UpdatedAt:    now,
		LastActiveAt: now,
	}
}

// terminalOpMutex 返回指定键对应的串行互斥锁（话题用 "thread:"+id，子代理用终端名）。
func (e *Engine) terminalOpMutex(name string) *sync.Mutex {
	e.terminalOpMu.Lock()
	defer e.terminalOpMu.Unlock()
	if e.terminalOpLocks == nil {
		e.terminalOpLocks = make(map[string]*sync.Mutex)
	}
	mu, ok := e.terminalOpLocks[name]
	if !ok {
		mu = &sync.Mutex{}
		e.terminalOpLocks[name] = mu
	}
	return mu
}

// persistNewThread 持久化新话题（用于 runLoop 外部或首次建档）。
func (e *Engine) persistNewThread(thread protocol.Thread) error {
	return e.store.UpsertThread(thread)
}

// normalizeThreadsStateLocked 启动后补齐缺失的默认话题、定时任务话题与定时任务 threadId 引用。
func (e *Engine) normalizeThreadsStateLocked() {
	now := protocol.NowTimestamp()
	for _, bot := range e.bots {
		if _, ok := e.defaultThreadForBotLocked(bot.ID); ok {
			continue
		}
		thread, err := e.createThreadRecordLocked(bot, bot.Name, protocol.ThreadKindDefault, nil, nil)
		if err != nil {
			continue
		}
		_ = thread
	}
	for i := range e.schedules {
		sc := &e.schedules[i]
		bot, ok := e.findBotLocked(sc.BotID)
		if !ok {
			continue
		}
		changed := false
		if sc.ThreadID == "" {
			if sc.SessionMode == protocol.ScheduleSessionIsolated {
				sc.ThreadID = scheduleThreadIDPrefix + sc.ID
			} else {
				sc.ThreadID = bot.ID
			}
			changed = true
		}
		if sc.SessionMode == protocol.ScheduleSessionIsolated {
			if _, _, exists := e.findThreadLocked(sc.ThreadID); !exists {
				agentID := bot.AgentID
				if bot.ScheduleAgentID != nil && *bot.ScheduleAgentID != "" {
					agentID = *bot.ScheduleAgentID
				}
				agent, _ := e.findAgentLocked(agentID)
				integration := agent.Integration
				if integration == "" {
					integration = protocol.IntegrationCodex
				}
				schedID := sc.ID
				thread := protocol.Thread{
					ID:           sc.ThreadID,
					BotID:        sc.BotID,
					Title:        sc.Name,
					Kind:         protocol.ThreadKindSchedule,
					Status:       protocol.ThreadStatusOpen,
					RunDir:       filepath.Join(e.store.ThreadsDir(), sc.ThreadID),
					LaunchMode:   protocol.ThreadLaunchModeHosted,
					AgentID:      agentID,
					Session:      preallocatedSession(integration),
					ScheduleID:   &schedID,
					CreatedAt:    sc.CreatedAt,
					UpdatedAt:    now,
					LastActiveAt: now,
				}
				e.threads = append(e.threads, thread)
				_ = e.store.UpsertThread(thread)
				e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{thread}, RemovedIDs: []string{}})
			}
		}
		if changed {
			_ = e.store.UpsertSchedule(*sc)
		}
	}
}

// resolveThreadBindingLocked 按终端名解析当前有效的话题绑定（旧代次、已关闭、非当前执行一律判无效）。
func (e *Engine) resolveThreadBindingLocked(terminalName string) (protocol.Thread, int, bool) {
	name := strings.TrimSpace(terminalName)
	if name == "" {
		return protocol.Thread{}, 0, false
	}
	th, gen, ok := protocol.FindThreadByTerminalName(e.threads, name)
	if !ok {
		return protocol.Thread{}, gen, false
	}
	if !e.isCurrentThreadRun(th, gen) {
		return th, gen, false
	}
	return th, gen, true
}

func (e *Engine) isCurrentThreadRun(thread protocol.Thread, generation int) bool {
	if !thread.IsOpen() || thread.Run == nil {
		return false
	}
	if thread.Generation != generation || thread.Run.Generation != generation {
		return false
	}
	return thread.Run.State == protocol.ThreadRunStarting || thread.Run.State == protocol.ThreadRunRunning
}

// resolveCallerThreadLocked 解析 Hook/MCP 的调用话题：空 sessionKey 回退默认话题，非当前终端绑定直接判无效。
func (e *Engine) resolveCallerThreadLocked(botID, sessionKey string) (protocol.Thread, int, bool) {
	bot, ok := e.findBotLocked(botID)
	if !ok {
		return protocol.Thread{}, 0, false
	}
	key := strings.TrimSpace(sessionKey)
	if key == "" {
		th, ok := e.defaultThreadForBotLocked(bot.ID)
		if !ok {
			return protocol.Thread{}, 0, false
		}
		return th, th.Generation, true
	}
	return e.resolveThreadBindingLocked(key)
}

// prepareThreadWorkspace 幂等准备指定话题的托管运行目录。
func (e *Engine) prepareThreadWorkspace(thread protocol.Thread, bot protocol.Bot) error {
	agent, ok := e.threadAgentLocked(thread, bot)
	if !ok {
		return fmt.Errorf("未找到外部 Agent「%s」", thread.AgentID)
	}
	var memLoc *memory.Location
	if e.memoryClient != nil {
		loc := e.memoryClient.Location()
		if loc.Database == "" {
			loc = memory.DefaultLocation(e.store.RootDir())
		}
		memLoc = &loc
	}
	sharedDir := filepath.Join(e.store.RootDir(), "shared")
	return adapter.PrepareThreadWorkspace(adapter.ThreadPrepareOptions{
		Thread:               thread,
		Bot:                  bot,
		Agent:                agent,
		Helpers:              e.currentHelpers(),
		SharedMCPs:           e.store.LoadSharedMCPs(),
		SharedSkillsDir:      filepath.Join(sharedDir, "skills"),
		MemoryLocation:       memLoc,
		SharedWorkspacePath:  filepath.Join(e.store.RootDir(), "bots", store.BotsSharedDirName),
		HomeDir:              e.store.RootDir(),
		InstructionsTemplate: adapter.LoadInstructionsTemplate(sharedDir),
	})
}

// beginThreadRunStartingLocked 先持久化启动意图：递增代次并写入 Run(starting)，返回带新绑定的副本。
func (e *Engine) beginThreadRunStartingLocked(threadID string) (protocol.Thread, error) {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return protocol.Thread{}, fmt.Errorf("话题不存在：%s", threadID)
	}
	gen := th.Generation + 1
	th.Generation = gen
	th.Run = &protocol.ThreadRun{
		Generation:   gen,
		TerminalName: protocol.ThreadTerminalName(th.ID, gen),
		State:        protocol.ThreadRunStarting,
		StartedAt:    protocol.NowTimestamp(),
	}
	th.LastActiveAt = protocol.NowTimestamp()
	if err := e.store.UpsertThread(th); err != nil {
		return protocol.Thread{}, err
	}
	if _, idx, exists := e.findThreadLocked(th.ID); exists {
		e.threads[idx] = th
	}
	e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{th}, RemovedIDs: []string{}})
	return th, nil
}

// markThreadRunStateLocked 推进指定代次执行意图状态（running / stopping），代次不符时忽略。
func (e *Engine) markThreadRunStateLocked(threadID string, generation int, state string) bool {
	th, idx, ok := e.findThreadLocked(threadID)
	if !ok || th.Run == nil || th.Run.Generation != generation || th.Generation != generation {
		return false
	}
	if th.Run.State == state {
		return true
	}
	th.Run.State = state
	th.UpdatedAt = protocol.NowTimestamp()
	_ = e.store.UpsertThread(th)
	e.threads[idx] = th
	if th.IsOpen() {
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{th}, RemovedIDs: []string{}})
	}
	return true
}

// clearThreadRunLocked 仅清空当前执行意图并保留单调代次（停止完成或启动失败时调用）。
func (e *Engine) clearThreadRunLocked(threadID string, generation int) bool {
	th, idx, ok := e.findThreadLocked(threadID)
	if !ok || th.Run == nil || th.Run.Generation != generation {
		return false
	}
	th.Run = nil
	th.UpdatedAt = protocol.NowTimestamp()
	_ = e.store.UpsertThread(th)
	e.threads[idx] = th
	if th.IsOpen() {
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{th}, RemovedIDs: []string{}})
	}
	return true
}

// updateThreadSessionLocked 更新话题外部会话绑定并广播。
func (e *Engine) updateThreadSessionLocked(threadID string, session protocol.ThreadSession) bool {
	th, idx, ok := e.findThreadLocked(threadID)
	if !ok {
		return false
	}
	th.Session = session
	th.UpdatedAt = protocol.NowTimestamp()
	_ = e.store.UpsertThread(th)
	e.threads[idx] = th
	return true
}

// activeThreadTerminalNamesLocked 返回当前处于执行意图中的话题终端名列表。
func (e *Engine) activeThreadTerminalNamesLocked(excludeThreadID string) []string {
	names := make([]string, 0, len(e.threads))
	for _, th := range e.threads {
		if th.ID == excludeThreadID || th.Run == nil || th.Run.TerminalName == "" {
			continue
		}
		names = append(names, th.Run.TerminalName)
	}
	return names
}

// createThread 创建用户话题：校验目标目录真实路径并按引擎能力固化启动模式。
func (e *Engine) createThread(botID, title string, targetDir *string) (protocol.Thread, error) {
	var resolvedTarget *string
	if targetDir != nil {
		trimmed := strings.TrimSpace(*targetDir)
		if trimmed != "" {
			abs, err := filepath.Abs(trimmed)
			if err != nil {
				return protocol.Thread{}, fmt.Errorf("目标目录不合法：%w", err)
			}
			real, err := filepath.EvalSymlinks(abs)
			if err != nil {
				return protocol.Thread{}, fmt.Errorf("目标目录不存在：%s", trimmed)
			}
			info, err := os.Stat(real)
			if err != nil || !info.IsDir() {
				return protocol.Thread{}, fmt.Errorf("目标目录不是有效目录：%s", trimmed)
			}
			resolvedTarget = &real
		}
	}
	var (
		thread protocol.Thread
		err    error
	)
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			err = fmt.Errorf("Bot 不存在：%s", botID)
			return
		}
		thread, err = e.createThreadRecordLocked(bot, title, protocol.ThreadKindUser, resolvedTarget, nil)
		if err != nil {
			return
		}
		e.initializeReadCursorLocked(thread.ID, e.clock().UTC())
	})
	return thread, err
}

// closeThread 关闭话题：默认话题不可关闭；关闭后立即回收终端并取消未完成任务。
func (e *Engine) closeThread(threadID string) (protocol.Thread, error) {
	var (
		thread   protocol.Thread
		err      error
		stopNeed bool
	)
	e.doSync(func() {
		th, idx, ok := e.findThreadLocked(threadID)
		if !ok {
			err = fmt.Errorf("话题不存在：%s", threadID)
			return
		}
		if th.Kind == protocol.ThreadKindDefault {
			err = fmt.Errorf("默认话题不可关闭")
			return
		}
		if !th.IsOpen() {
			thread = th
			return
		}
		th.Status = protocol.ThreadStatusClosed
		th.UpdatedAt = protocol.NowTimestamp()
		e.threads[idx] = th
		_ = e.store.UpsertThread(th)
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{}, RemovedIDs: []string{th.ID}})
		var pending []protocol.DispatchTask
		for _, tk := range e.tasks {
			if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
				pending = append(pending, tk)
			}
		}
		for i, tk := range pending {
			e.cancelTaskInternalLocked(tk, i == len(pending)-1)
		}
		if th.Run != nil && th.Run.TerminalName != "" {
			stopNeed = true
		}
		thread = th
	})
	if err != nil {
		return protocol.Thread{}, err
	}
	if stopNeed {
		e.stopThreadTerminalAsync(threadID)
	}
	return thread, nil
}

// hasAnyTaskOnThreadLocked 判断指定话题是否存在任意任务记录（含历史终态）。
func (e *Engine) hasAnyTaskOnThreadLocked(threadID string) bool {
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID {
			return true
		}
	}
	return false
}

// renameThread 重命名话题并广播更新。
func (e *Engine) renameThread(threadID, title string) (protocol.Thread, error) {
	trimmed := strings.TrimSpace(title)
	if trimmed == "" {
		return protocol.Thread{}, fmt.Errorf("话题标题不能为空")
	}
	var (
		thread protocol.Thread
		err    error
	)
	e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok {
			err = fmt.Errorf("话题不存在：%s", threadID)
			return
		}
		th.Title = trimmed
		e.saveThreadLocked(th)
		thread = th
	})
	return thread, err
}
