package engine

import (
	"context"
	"fmt"
	"log"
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

// defaultUserThreadTitle 用户新建话题未传标题时的默认标题。
const defaultUserThreadTitle = "新话题"

// 已关闭话题分页常量。
const (
	// defaultListClosedThreadsLimit listClosedThreads 缺省每页条数。
	defaultListClosedThreadsLimit = 30
	// maxListClosedThreadsLimit listClosedThreads 每页条数上限。
	maxListClosedThreadsLimit = 100
)

// cloneThread 复制话题值并深拷贝可变指针字段，确保主循环外快照不共享 Run。
func cloneThread(th protocol.Thread) protocol.Thread {
	if th.Run != nil {
		run := *th.Run
		th.Run = &run
	}
	if th.TargetDir != nil {
		target := *th.TargetDir
		th.TargetDir = &target
	}
	if th.DispatchedByBotID != nil {
		dispatched := *th.DispatchedByBotID
		th.DispatchedByBotID = &dispatched
	}
	return th
}

// findThreadLocked 按 ID 查找话题，返回话题副本与切片下标。
func (e *Engine) findThreadLocked(threadID string) (protocol.Thread, int, bool) {
	for i := range e.threads {
		if e.threads[i].ID == threadID {
			return cloneThread(e.threads[i]), i, true
		}
	}
	return protocol.Thread{}, -1, false
}

// defaultThreadForBotLocked 返回指定 Bot 的默认话题（ID 等于 botId）。
func (e *Engine) defaultThreadForBotLocked(botID string) (protocol.Thread, bool) {
	for _, th := range e.threads {
		if th.BotID == botID && (th.Kind == protocol.ThreadKindDefault || th.ID == botID) {
			return cloneThread(th), true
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
			out = append(out, cloneThread(th))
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

// broadcastThreadLocked 按开放状态广播话题新增/更新或移除事件。
func (e *Engine) broadcastThreadLocked(thread protocol.Thread) {
	if thread.IsOpen() {
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{cloneThread(thread)}, RemovedIDs: []string{}})
		return
	}
	e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: []protocol.Thread{}, RemovedIDs: []string{thread.ID}})
}

// insertThreadLocked 持久化新话题，写入成功后再加入内存并广播。
func (e *Engine) insertThreadLocked(thread protocol.Thread) error {
	if s := e.activeTxOnLoop(); s != nil {
		return s.PutThread(thread)
	}
	return e.commitOnLoop(func(s *txSession) error { return s.PutThread(thread) })
}

// mutateThreadLocked 统一话题写入口：先构造新值并原子写盘，成功后才替换内存并广播；写盘失败不改内存不广播。
func (e *Engine) mutateThreadLocked(threadID string, mutate func(*protocol.Thread) bool) (protocol.Thread, bool, error) {
	if s := e.activeTxOnLoop(); s != nil {
		return e.mutateThreadTxLocked(s, threadID, mutate)
	}
	var (
		updated protocol.Thread
		changed bool
		err     error
	)
	if runErr := e.commitOnLoop(func(s *txSession) error {
		var txErr error
		updated, changed, txErr = e.mutateThreadTxLocked(s, threadID, mutate)
		return txErr
	}); runErr != nil {
		return protocol.Thread{}, false, runErr
	}
	return updated, changed, err
}

func (e *Engine) mutateThreadTxLocked(s *txSession, threadID string, mutate func(*protocol.Thread) bool) (protocol.Thread, bool, error) {
	th, idx, ok := e.findThreadLocked(threadID)
	if !ok {
		return protocol.Thread{}, false, nil
	}
	next := cloneThread(th)
	if !mutate(&next) {
		return th, false, nil
	}
	next.ID = threadID
	next.UpdatedAt = protocol.NowTimestamp()
	if err := s.PutThread(next); err != nil {
		return protocol.Thread{}, false, err
	}
	_ = idx
	return cloneThread(next), true, nil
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

// createThreadRecordLocked 构造并持久化一条新话题（不启动终端）；dispatchedByBotID 仅派单话题传入发起 Bot ID。
func (e *Engine) createThreadRecordLocked(bot protocol.Bot, title, kind string, targetDir *string, scheduleID *string, projectID *string, dispatchedByBotID *string) (protocol.Thread, error) {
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
	// autoTitle 未传自定义标题的新非默认话题标记为自动标题，允许后续升级。
	autoTitle := false
	if strings.TrimSpace(title) == "" {
		switch kind {
		case protocol.ThreadKindDefault:
			title = bot.Name
		case protocol.ThreadKindSchedule:
			title = "定时任务"
		default:
			title = defaultUserThreadTitle
			autoTitle = true
		}
	}
	if projectID == nil && bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) != "" {
		pid := strings.TrimSpace(*bot.ProjectID)
		projectID = &pid
	}
	thread := protocol.Thread{
		ID:                id,
		BotID:             bot.ID,
		ProjectID:         projectID,
		Title:             title,
		TitleAuto:         autoTitle,
		Kind:              kind,
		Status:            protocol.ThreadStatusOpen,
		RunDir:            runDir,
		TargetDir:         targetDir,
		LaunchMode:        adapter.ResolveLaunchMode(integration, targetDir),
		AgentID:           bot.AgentID,
		Session:           preallocatedSession(integration),
		Generation:        0,
		ScheduleID:        scheduleID,
		DispatchedByBotID: dispatchedByBotID,
		CreatedAt:         now,
		UpdatedAt:         now,
		LastActiveAt:      now,
	}
	if err := e.insertThreadLocked(thread); err != nil {
		return protocol.Thread{}, err
	}
	return cloneThread(thread), nil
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

// threadOpMutex 返回指定话题的进程内串行互斥锁。
func (e *Engine) threadOpMutex(threadID string) *sync.Mutex {
	return e.terminalOpMutex("thread:" + threadID)
}

// removeThreadOpMutex 删除指定话题的互斥锁；仅在线程已关闭或已删除后调用。
func (e *Engine) removeThreadOpMutex(threadID string) {
	e.terminalOpMu.Lock()
	defer e.terminalOpMu.Unlock()
	delete(e.terminalOpLocks, "thread:"+threadID)
}

// cleanupClosedThreadMutex 话题已关闭或删除时清理其锁表项，避免锁表无限增长。
func (e *Engine) cleanupClosedThreadMutex(threadID string) {
	closed := true
	e.doSync(func() {
		if th, _, ok := e.findThreadLocked(threadID); ok {
			closed = !th.IsOpen()
		}
	})
	if closed {
		e.removeThreadOpMutex(threadID)
	}
}

// resolveThreadBindingLocked 按 BotID 与终端名精确匹配当前开放话题的 Run，拒绝跨 Bot、旧代次与关闭话题。
func (e *Engine) resolveThreadBindingLocked(botID, terminalName string) (protocol.Thread, int, bool) {
	name := strings.TrimSpace(terminalName)
	if name == "" {
		return protocol.Thread{}, 0, false
	}
	for _, th := range e.threads {
		if th.BotID != botID || th.Run == nil || th.Run.TerminalName != name {
			continue
		}
		if !e.isCurrentThreadRun(th, th.Run.Generation) {
			return cloneThread(th), th.Run.Generation, false
		}
		return cloneThread(th), th.Run.Generation, true
	}
	return protocol.Thread{}, 0, false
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

// resolveCallerThreadLocked 解析 Hook/MCP 的调用话题：空 sessionKey 及非当前 Run 精确绑定一律判无效。
func (e *Engine) resolveCallerThreadLocked(botID, sessionKey string) (protocol.Thread, int, bool) {
	bot, ok := e.findBotLocked(botID)
	if !ok {
		return protocol.Thread{}, 0, false
	}
	key := strings.TrimSpace(sessionKey)
	if key == "" {
		return protocol.Thread{}, 0, false
	}
	return e.resolveThreadBindingLocked(bot.ID, key)
}

// prepareThreadWorkspace 幂等准备指定话题的托管运行目录（Agent 由调用方传入快照，不读引擎状态）。
func (e *Engine) prepareThreadWorkspace(thread protocol.Thread, bot protocol.Bot, agent protocol.ExternalAgent) error {
	var memLoc *memory.Location
	if e.memoryClient != nil {
		loc := e.memoryClient.Location()
		if loc.Database == "" {
			loc = memory.DefaultLocation(e.store.RootDir())
		}
		memLoc = &loc
	}
	sharedDir := filepath.Join(e.store.RootDir(), "shared")
	projectCtx, memoryNamespaces := e.projectContextForThread(thread, bot)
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
		Project:              projectCtx,
		MemoryNamespaces:     memoryNamespaces,
	})
}

// checkThreadTerminalNameLocked 生成新终端名前核对所有历史短键，避免 16 位短键冲突。
func (e *Engine) checkThreadTerminalNameLocked(threadID string) error {
	key := protocol.ThreadTerminalKey(threadID)
	for _, other := range e.threads {
		if other.ID == threadID {
			continue
		}
		if protocol.ThreadTerminalKey(other.ID) == key {
			return fmt.Errorf("话题 %s 的终端名短键与其他话题冲突", threadID)
		}
	}
	return nil
}

// beginThreadRunStartingLocked 先持久化启动意图：仅开放且 Run 为空的话题允许递增代次并写入 Run(starting)。
func (e *Engine) beginThreadRunStartingLocked(threadID string) (protocol.Thread, error) {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return protocol.Thread{}, fmt.Errorf("话题不存在：%s", threadID)
	}
	if !th.IsOpen() {
		return protocol.Thread{}, fmt.Errorf("话题已关闭：%s", threadID)
	}
	if th.Run != nil {
		if th.Run.State == protocol.ThreadRunStopping {
			return protocol.Thread{}, fmt.Errorf("话题正在停止或重置，请稍后重试")
		}
		return protocol.Thread{}, fmt.Errorf("话题 %s 已有运行中的终端", threadID)
	}
	if err := e.checkThreadTerminalNameLocked(threadID); err != nil {
		return protocol.Thread{}, err
	}
	gen := th.Generation + 1
	now := protocol.NowTimestamp()
	updated, changed, err := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		if !cur.IsOpen() || cur.Run != nil {
			return false
		}
		cur.Generation = gen
		cur.Run = &protocol.ThreadRun{
			Generation:   gen,
			TerminalName: protocol.ThreadTerminalName(cur.ID, gen),
			State:        protocol.ThreadRunStarting,
			StartedAt:    now,
		}
		cur.LastActiveAt = now
		return true
	})
	if err != nil {
		return protocol.Thread{}, err
	}
	if !changed {
		return protocol.Thread{}, fmt.Errorf("话题 %s 状态已变化，无法启动", threadID)
	}
	return updated, nil
}

// markThreadRunRunningLocked 按代次与 starting 状态 CAS 推进为 running，返回确认后的快照。
func (e *Engine) markThreadRunRunningLocked(threadID string, generation int) (protocol.Thread, bool, error) {
	return e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		if !cur.IsOpen() || cur.Generation != generation || cur.Run == nil {
			return false
		}
		if cur.Run.Generation != generation || cur.Run.State != protocol.ThreadRunStarting {
			return false
		}
		run := *cur.Run
		run.State = protocol.ThreadRunRunning
		cur.Run = &run
		return true
	})
}

// clearThreadRunLocked 按代次 CAS 清空执行意图并保留单调代次。
func (e *Engine) clearThreadRunLocked(threadID string, generation int) (bool, error) {
	_, changed, err := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		if cur.Run == nil || cur.Run.Generation != generation {
			return false
		}
		cur.Run = nil
		return true
	})
	return changed, err
}

// updateThreadSessionLocked 更新话题外部会话绑定并广播（经统一写入口）。
func (e *Engine) updateThreadSessionLocked(threadID string, session protocol.ThreadSession) (bool, error) {
	_, changed, err := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		if cur.Session == session {
			return false
		}
		cur.Session = session
		return true
	})
	return changed, err
}

// stopThreadRun 幂等停止指定话题代次：主循环 CAS 写 stopping → 停终端 → 主循环 CAS 清空 Run；失败保留 stopping 供回收重试。
func (e *Engine) stopThreadRun(ctx context.Context, threadID string, generation int) error {
	lock := e.threadOpMutex(threadID)
	lock.Lock()
	err := e.stopThreadRunLocked(ctx, threadID, generation)
	lock.Unlock()
	if err == nil {
		e.cleanupClosedThreadMutex(threadID)
	}
	return err
}

// stopThreadRunLocked 调用方必须持有该话题互斥锁。
func (e *Engine) stopThreadRunLocked(ctx context.Context, threadID string, generation int) error {
	var (
		termName string
		needStop bool
		writeErr error
	)
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || th.Run == nil || th.Run.Generation != generation {
			return
		}
		needStop = true
		termName = th.Run.TerminalName
		if th.Run.State == protocol.ThreadRunStopping {
			return
		}
		_, _, writeErr = e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			if cur.Run == nil || cur.Run.Generation != generation {
				return false
			}
			run := *cur.Run
			run.State = protocol.ThreadRunStopping
			cur.Run = &run
			return true
		})
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if writeErr != nil {
		return writeErr
	}
	if !needStop {
		return nil
	}
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return fmt.Errorf("herdr 运行时不可用，无法确认终端 %s 已停止", termName)
	}
	if err := e.runtime.StopTerminal(ctx, termName); err != nil {
		log.Printf("[thread] 停止终端 %s 失败，保留 stopping 等待重试：%v", termName, err)
		return err
	}
	var clearErr error
	if !e.doSync(func() {
		_, clearErr = e.clearThreadRunLocked(threadID, generation)
	}) {
		return fmt.Errorf("引擎正在停止")
	}
	if clearErr != nil {
		log.Printf("[thread] 清空话题 %s 执行意图失败，保留 stopping 等待重试：%v", threadID, clearErr)
		return clearErr
	}
	return nil
}

// spawnStopThreadRun 异步执行 stopThreadRun，失败时保留 stopping 等待定时回收重试。
func (e *Engine) spawnStopThreadRun(threadID string, generation int) {
	e.spawn(func(ctx context.Context) {
		if err := e.stopThreadRun(ctx, threadID, generation); err != nil {
			log.Printf("[thread] 停止话题 %s 第 %d 代失败：%v", threadID, generation, err)
		}
	})
}

// createThread 创建用户话题：校验目标目录真实路径并按引擎能力固化启动模式。
func (e *Engine) createThread(botID, title string, targetDir *string, projectID *string) (protocol.Thread, error) {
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
	var resolvedProject *string
	if projectID != nil && strings.TrimSpace(*projectID) != "" {
		pid := strings.TrimSpace(*projectID)
		resolvedProject = &pid
	}
	var (
		thread protocol.Thread
		err    error
	)
	if !e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			err = fmt.Errorf("Bot 不存在：%s", botID)
			return
		}
		effectiveProject := resolvedProject
		if effectiveProject == nil && bot.ProjectID != nil && strings.TrimSpace(*bot.ProjectID) != "" {
			pid := strings.TrimSpace(*bot.ProjectID)
			effectiveProject = &pid
		}
		if effectiveProject != nil {
			project, ok := e.findProjectLocked(*effectiveProject)
			if !ok {
				err = fmt.Errorf("项目不存在：%s", *effectiveProject)
				return
			}
			if project.Status != protocol.ProjectStatusActive {
				err = fmt.Errorf("项目已归档或正在归档：%s", project.Name)
				return
			}
			if !isBotProjectMember(project, bot) {
				err = fmt.Errorf("Bot「%s」不是项目成员", bot.Name)
				return
			}
		}
		thread, err = e.createThreadRecordLocked(bot, title, protocol.ThreadKindUser, resolvedTarget, nil, effectiveProject, nil)
		if err != nil {
			return
		}
		e.initializeReadCursorLocked(thread.ID, e.clock().UTC())
	}) {
		return protocol.Thread{}, fmt.Errorf("引擎正在停止")
	}
	return thread, err
}

// cancelThreadTasksLocked 取消话题上所有排队/运行中的未完成任务并回流发起方。
func (e *Engine) cancelThreadTasksLocked(threadID string) {
	var pending []protocol.DispatchTask
	for _, tk := range e.tasks {
		if tk.ThreadID == threadID && protocol.IsPendingTaskStatus(tk.Status) {
			pending = append(pending, tk)
		}
	}
	for i, tk := range pending {
		_ = e.cancelTaskInternalLocked(tk, i == len(pending)-1, "")
	}
}

// closeThreadLocked 在已持有主循环上下文的条件下关闭话题，返回关闭后的话题与需要回收终端的运行代次。
func (e *Engine) closeThreadLocked(threadID string) (protocol.Thread, int, error) {
	th, _, ok := e.findThreadLocked(threadID)
	if !ok {
		return protocol.Thread{}, 0, fmt.Errorf("话题不存在：%s", threadID)
	}
	if th.Kind == protocol.ThreadKindDefault {
		return protocol.Thread{}, 0, fmt.Errorf("默认话题不可关闭")
	}
	if !th.IsOpen() {
		return th, 0, nil
	}
	updated, changed, writeErr := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
		cur.Status = protocol.ThreadStatusClosed
		return true
	})
	if writeErr != nil {
		return protocol.Thread{}, 0, writeErr
	}
	if !changed {
		current, _, _ := e.findThreadLocked(threadID)
		return current, 0, nil
	}
	e.cancelThreadTasksLocked(threadID)
	stopGen := 0
	if updated.Run != nil && updated.Run.TerminalName != "" {
		stopGen = updated.Run.Generation
	}
	return updated, stopGen, nil
}

// closeThread 关闭话题：默认话题不可关闭；先写盘成功再取消未完成任务并回收终端。
func (e *Engine) closeThread(threadID string) (protocol.Thread, error) {
	var (
		thread  protocol.Thread
		err     error
		stopGen int
	)
	if !e.doSync(func() {
		if cur, _, ok := e.findThreadLocked(threadID); ok && !e.projectThreadActiveLocked(cur) {
			err = fmt.Errorf("话题所属项目已归档或正在归档，只读不可关闭")
			return
		}
		thread, stopGen, err = e.closeThreadLocked(threadID)
	}) {
		return protocol.Thread{}, fmt.Errorf("引擎正在停止")
	}
	if err != nil {
		return protocol.Thread{}, err
	}
	if stopGen > 0 {
		e.spawnStopThreadRun(threadID, stopGen)
	} else {
		e.removeThreadOpMutex(threadID)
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

// reopenThread 重新打开活跃项目中非默认的已关闭话题；对已开放话题幂等。
func (e *Engine) reopenThread(threadID string) (protocol.Thread, error) {
	var (
		thread protocol.Thread
		err    error
	)
	if !e.doSync(func() {
		th, _, ok := e.findThreadLocked(threadID)
		if !ok {
			err = fmt.Errorf("话题不存在：%s", threadID)
			return
		}
		if th.IsDefault() {
			err = fmt.Errorf("默认话题不可重新打开")
			return
		}
		projectID := ptrValue(th.ProjectID)
		if projectID == "" {
			err = fmt.Errorf("话题不属于任何项目，不能重新打开")
			return
		}
		project, ok := e.findProjectLocked(projectID)
		if !ok || project.Status != protocol.ProjectStatusActive {
			err = fmt.Errorf("话题所属项目已归档或正在归档，只读不可重新打开")
			return
		}
		if th.IsOpen() {
			thread = th
			return
		}
		updated, changed, mutateErr := e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			if cur.IsOpen() {
				return false
			}
			cur.Status = protocol.ThreadStatusOpen
			return true
		})
		if mutateErr != nil {
			err = mutateErr
			return
		}
		if changed {
			thread = updated
			return
		}
		current, _, _ := e.findThreadLocked(threadID)
		thread = current
	}) {
		return protocol.Thread{}, fmt.Errorf("引擎正在停止")
	}
	return thread, err
}

// listClosedThreads 按 (updatedAt desc, id asc) 分页列出项目已关闭话题，排除系统后台话题。
func (e *Engine) listClosedThreads(projectID, cursor string, limit int) (protocol.ClosedThreadsResult, error) {
	projectID = strings.TrimSpace(projectID)
	if projectID == "" {
		return protocol.ClosedThreadsResult{}, fmt.Errorf("缺少 projectId")
	}
	if limit <= 0 {
		limit = defaultListClosedThreadsLimit
	}
	if limit > maxListClosedThreadsLimit {
		limit = maxListClosedThreadsLimit
	}
	cursor = strings.TrimSpace(cursor)
	var result protocol.ClosedThreadsResult
	if !e.doSync(func() {
		if _, ok := e.findProjectLocked(projectID); !ok {
			// 已归档 / 归档中项目仍可查，但项目记录必须存在
			result = protocol.ClosedThreadsResult{ClosedThreads: []protocol.Thread{}}
			return
		}
		items := make([]protocol.Thread, 0)
		for _, th := range e.threads {
			if ptrValue(th.ProjectID) != projectID || th.IsOpen() || th.IsSystemBackground() {
				continue
			}
			items = append(items, cloneThread(th))
		}
		sort.SliceStable(items, func(i, j int) bool {
			if !items[i].UpdatedAt.Equal(items[j].UpdatedAt) {
				return items[i].UpdatedAt.After(items[j].UpdatedAt.Time)
			}
			return items[i].ID < items[j].ID
		})
		if cursor != "" {
			idx := -1
			for i, th := range items {
				if th.ID == cursor {
					idx = i
					break
				}
			}
			if idx < 0 {
				result = protocol.ClosedThreadsResult{ClosedThreads: []protocol.Thread{}}
				return
			}
			items = items[idx+1:]
		}
		page := items
		var nextCursor *string
		if len(page) > limit {
			page = page[:limit]
			last := page[len(page)-1].ID
			nextCursor = &last
		}
		result = protocol.ClosedThreadsResult{ClosedThreads: page, NextCursor: nextCursor}
	}) {
		return protocol.ClosedThreadsResult{}, fmt.Errorf("引擎正在停止")
	}
	return result, nil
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
	if !e.doSync(func() {
		if cur, _, ok := e.findThreadLocked(threadID); ok && !e.projectThreadActiveLocked(cur) {
			err = fmt.Errorf("话题所属项目已归档或正在归档，只读不可重命名")
			return
		}
		_, _, err = e.mutateThreadLocked(threadID, func(cur *protocol.Thread) bool {
			if cur.Title == trimmed && !cur.TitleAuto {
				return false
			}
			cur.Title = trimmed
			// 用户手工重命名后锁定标题，不再被自动标题覆盖。
			cur.TitleAuto = false
			return true
		})
		if err != nil {
			return
		}
		th, _, ok := e.findThreadLocked(threadID)
		if !ok {
			err = fmt.Errorf("话题不存在：%s", threadID)
			return
		}
		thread = th
	}) {
		return protocol.Thread{}, fmt.Errorf("引擎正在停止")
	}
	return thread, err
}
