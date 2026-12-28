package engine

import (
	"context"
	"io"
	"log"
	"os/exec"
	"reflect"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/notify"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// 外部 Agent 模型列表探测重试常量。
const (
	// agentModelProbeMaxRetries 单个可探测 Agent 首次失败后的最大重试次数（缓解启动并发或网络抖动导致的空列表）。
	agentModelProbeMaxRetries = 2
	// agentModelProbeRetryBaseDelay 首次重试退避基准时长（第 n 次重试等待 n 倍）。
	agentModelProbeRetryBaseDelay = 15 * time.Second
)

func (e *Engine) buildSnapshotLocked() protocol.EngineSnapshot {
	wireCursors := make(map[string]protocol.Timestamp, len(e.readCursors))
	for k, t := range e.readCursors {
		wireCursors[k] = protocol.NewTimestamp(t)
	}
	return protocol.EngineSnapshot{
		Bots:                       append([]protocol.Bot{}, e.bots...),
		Agents:                     append([]protocol.ExternalAgent{}, e.agents...),
		Threads:                    e.openThreadsSnapshotLocked(),
		Projects:                   e.projectSnapshotLocked(),
		Tasks:                      protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation),
		Surfaces:                   append([]protocol.BotSurface{}, e.surfaces...),
		Schedules:                  append([]protocol.BotSchedule{}, e.schedules...),
		ThreadStatuses:             copyMap(e.threadStatuses),
		SessionTitles:              copyMap(e.sessionTitles),
		ThreadActivities:           copyMap(e.threadActivities),
		SubagentsByThread:          copySubagentsMap(e.subagentsByThread),
		IMStatuses:                 append([]protocol.IMChannelStatusEntry{}, e.imStatuses...),
		ServerSettings:             e.serverSettings,
		SharedSkills:               append([]string{}, e.sharedSkills...),
		InstalledAgentIDs:          append([]string{}, e.installedAgentIDs...),
		ReadCursors:                wireCursors,
		IsRexInstalled:             e.isRexInstalled,
		BotModels:                  copyMap(e.botModels),
		AgentModels:                copyAgentModelsMap(e.agentModels),
		BotUsages:                  copyMap(e.botUsages),
		HomeDirectory:              e.homeDirectory,
		SpeechRecognitionAvailable: e.speechRecognitionAvailable,
		Artifacts:                  e.listArtifactsSnapshot(),
	}
}

// listArtifactsSnapshot 读取磁盘上全部制品元数据列表（永不返回 nil）。
func (e *Engine) listArtifactsSnapshot() []protocol.ArtifactMeta {
	if e.store == nil || e.store.ArtifactStore() == nil {
		return []protocol.ArtifactMeta{}
	}
	list := e.store.ArtifactStore().List("")
	if list == nil {
		return []protocol.ArtifactMeta{}
	}
	return list
}

// broadcastArtifacts 异步向全部订阅端广播最新的全量制品列表。
func (e *Engine) broadcastArtifacts() {
	e.doSync(func() {
		e.broadcastLocked(protocol.EventArtifacts, protocol.ArtifactsEventData{
			Artifacts: e.listArtifactsSnapshot(),
		})
	})
}

func (e *Engine) broadcastLocked(eventName string, data any) {
	ev, err := protocol.NewEngineEvent(eventName, data)
	if err != nil {
		return
	}
	raw, _, err := e.eventLog.Append(ev)
	if err != nil {
		return
	}
	for _, conn := range e.subscribers {
		conn.SendRaw(raw)
	}
}

func (e *Engine) notifyLocked(bot protocol.Bot, kind protocol.BotNotificationKind, conversationID *string) {
	e.broadcastLocked(protocol.EventNotify, protocol.NotifyEventData{
		BotID:          bot.ID,
		ConversationID: conversationID,
		Notification:   kind,
	})
	e.dispatchBarkNotificationLocked(bot, kind, conversationID)
}

// shouldSuppressBarkLocked 统一前台活跃抑制规则：任一在线客户端处于前台活跃态即抑制 Bark 推送。
// FocusedConversationID 仍随存在感上报用于记录与后续扩展。
func (e *Engine) shouldSuppressBarkLocked() bool {
	for _, p := range e.clientPresences {
		if p.IsActive {
			return true
		}
	}
	return false
}

// dispatchBarkNotificationLocked 在开启 Bark 且未被在线客户端抑制时，异步发送 Bark 推送（不阻塞主循环）。
// 密钥读取（macOS 钥匙串会执行外部命令）放到后台协程，避免在引擎锁内阻塞。
func (e *Engine) dispatchBarkNotificationLocked(bot protocol.Bot, kind protocol.BotNotificationKind, conversationID *string) {
	if e.barkSender == nil || !e.serverSettings.BarkPushEnabled {
		return
	}
	targetKey := bot.ID
	groupName := ""
	var projectCtx *notify.BarkProjectContext
	if conversationID != nil && strings.TrimSpace(*conversationID) != "" {
		targetKey = strings.TrimSpace(*conversationID)
		if targetKey != bot.ID {
			if th, _, ok := e.findThreadLocked(targetKey); ok {
				groupName = th.Title
				if th.ProjectID != nil && strings.TrimSpace(*th.ProjectID) != "" {
					projectID := strings.TrimSpace(*th.ProjectID)
					projectCtx = &notify.BarkProjectContext{
						ProjectID:         projectID,
						ConversationTitle: th.Title,
					}
					if project, found := e.findProjectLocked(projectID); found {
						projectCtx.ProjectID = project.ID
						projectCtx.ProjectName = project.Name
					}
				}
			}
		}
	}
	if e.shouldSuppressBarkLocked() {
		return
	}
	payload := notify.BuildBarkPayload(bot.Name, groupName, targetKey, kind, projectCtx)
	sender := e.barkSender
	sec := e.secrets
	e.spawn(func(ctx context.Context) {
		rawURL, ok := sec.Value(secrets.BarkPushURL)
		if !ok {
			return
		}
		encryptionKey := ""
		if key, ok := sec.Value(secrets.BarkEncryptionKey); ok {
			encryptionKey = key
		}
		sendCtx, cancel := context.WithTimeout(ctx, notify.DefaultBarkTimeout)
		defer cancel()
		if err := sender.SendWithKey(sendCtx, rawURL, payload, encryptionKey); err != nil {
			log.Printf("[bark] 推送失败（target=%s url=%s）：%v", targetKey, notify.MaskBarkURL(rawURL), err)
		}
	})
}

// testBarkPush 同步发送一条 Bark 测试推送；未传入参数时分别回退密钥存储中已保存的 BARK_PUSH_URL 与 BARK_ENCRYPTION_KEY。
func (e *Engine) testBarkPush(ctx context.Context, overrideURL string, overrideKey *string) error {
	targetURL := strings.TrimSpace(overrideURL)
	if targetURL == "" {
		targetURL, _ = e.secrets.Value(secrets.BarkPushURL)
	}
	targetKey := ""
	if overrideKey != nil {
		targetKey = strings.TrimSpace(*overrideKey)
	} else if savedKey, ok := e.secrets.Value(secrets.BarkEncryptionKey); ok {
		targetKey = savedKey
	}
	if e.barkSender == nil {
		return notify.NewBarkSender(nil).SendTestWithKey(ctx, targetURL, targetKey)
	}
	sendCtx, cancel := context.WithTimeout(ctx, notify.DefaultBarkTimeout)
	defer cancel()
	return e.barkSender.SendTestWithKey(sendCtx, targetURL, targetKey)
}

func (e *Engine) toastLocked(message string, conversationID string) {
	var cid *string
	if conversationID != "" {
		c := conversationID
		cid = &c
	}
	e.broadcastLocked(protocol.EventToast, protocol.ToastEventData{
		Message:        message,
		ConversationID: cid,
	})
}

func (e *Engine) broadcastReadCursorsLocked() {
	wireCursors := make(map[string]protocol.Timestamp, len(e.readCursors))
	for k, t := range e.readCursors {
		wireCursors[k] = protocol.NewTimestamp(t)
	}
	e.broadcastLocked(protocol.EventReadCursors, protocol.ReadCursorsEventData{ReadCursors: wireCursors})
}

func (e *Engine) reloadLocked(broadcast bool) {
	e.reloadStateLocked(broadcast, true)
}

// reloadStateLocked 从磁盘重载引擎状态；reloadThreads=false 用于 MCP 任务/卡片/配置变更，避免整表重载会话覆盖引擎内已写状态。
func (e *Engine) reloadStateLocked(broadcast bool, reloadThreads bool) {
	nextBots := e.store.LoadBots()
	if !reflect.DeepEqual(e.bots, nextBots) {
		e.bots = nextBots
		active := make(map[string]struct{}, len(nextBots))
		for _, b := range nextBots {
			active[b.ID] = struct{}{}
		}
		modelsChanged := false
		for k := range e.botModels {
			if _, ok := active[k]; !ok {
				delete(e.botModels, k)
				modelsChanged = true
			}
		}
		usagesChanged := false
		for k := range e.botUsages {
			if _, ok := active[k]; !ok {
				delete(e.botUsages, k)
				usagesChanged = true
			}
		}
		if broadcast {
			e.broadcastLocked(protocol.EventBots, protocol.BotsEventData{Bots: e.bots})
			if modelsChanged {
				e.broadcastLocked(protocol.EventBotModels, protocol.BotModelsEventData{BotModels: copyMap(e.botModels)})
			}
			if usagesChanged {
				e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
			}
		}
	}

	nextAgents := e.store.LoadAgents()
	agentsChanged := !reflect.DeepEqual(e.agents, nextAgents)
	if agentsChanged {
		prevAgents := make(map[string]protocol.ExternalAgent, len(e.agents))
		for _, ag := range e.agents {
			prevAgents[ag.ID] = ag
		}
		e.agents = nextAgents
		activeAgents := make(map[string]struct{}, len(nextAgents))
		modelsPruned := false
		for _, ag := range nextAgents {
			activeAgents[ag.ID] = struct{}{}
			if prev, ok := prevAgents[ag.ID]; ok {
				if prev.Integration != ag.Integration || strings.TrimSpace(prev.ExecutableName()) != strings.TrimSpace(ag.ExecutableName()) {
					if _, exists := e.agentModels[ag.ID]; exists {
						delete(e.agentModels, ag.ID)
						modelsPruned = true
					}
				}
			}
		}
		for id := range e.agentModels {
			if _, ok := activeAgents[id]; !ok {
				delete(e.agentModels, id)
				modelsPruned = true
			}
		}
		if broadcast {
			e.broadcastLocked(protocol.EventAgents, protocol.AgentsEventData{Agents: e.agents})
			if modelsPruned {
				e.broadcastLocked(protocol.EventAgentModels, protocol.AgentModelsEventData{
					AgentModels: copyAgentModelsMap(e.agentModels),
				})
			}
		}
	}

	e.recomputeInstalledAgentsLocked(broadcast)
	if agentsChanged && !e.hasCustomAgentLookup && e.loginShell != nil {
		missing := make([]string, 0, len(e.agents))
		for _, agent := range e.agents {
			exe := agent.ExecutableName()
			if exe != "" && !defaultAgentInstalledLookup(exe) {
				missing = append(missing, exe)
			}
		}
		if len(missing) > 0 {
			e.refreshShellAgentsAsync(missing)
		}
		if broadcast {
			e.refreshAgentModelsForSnapshotAsync(append([]protocol.ExternalAgent(nil), e.agents...), copyAgentModelsMap(e.agentModels), false)
		}
	}

	e.reloadTasksLocked(broadcast)
	if reloadThreads {
		e.reloadThreadsLocked(broadcast)
	}
	e.reloadProjectsLocked(broadcast)
	e.reloadSurfacesLocked(broadcast)
	e.reloadSchedulesLocked(broadcast, true)

	nextSkills := e.store.ListSharedSkills()
	if !reflect.DeepEqual(e.sharedSkills, nextSkills) {
		e.sharedSkills = nextSkills
		if broadcast {
			e.broadcastLocked(protocol.EventSharedSkills, protocol.SharedSkillsEventData{SharedSkills: e.sharedSkills})
		}
	}

	nextSettings := e.store.LoadServerSettings()
	if !reflect.DeepEqual(e.serverSettings, nextSettings) {
		e.serverSettings = nextSettings
		if broadcast {
			e.broadcastLocked(protocol.EventServerSettings, protocol.ServerSettingsEventData{ServerSettings: e.serverSettings})
		}
	}
	e.applySpeechSettingsLocked(broadcast)

	e.refreshRexInstalledLocked(broadcast)
}

func (e *Engine) reloadTasksLocked(broadcast bool) {
	records, commitSeq, err := e.store.LoadTasksWithSeq()
	if err != nil {
		log.Printf("[engine] 读取任务列表失败，保留内存现状：%v", err)
		return
	}
	nextTasks := make([]protocol.DispatchTask, len(records))
	e.taskSeqs = make(map[string]int64, len(records))
	for i, rec := range records {
		nextTasks[i] = rec.Task
		e.taskSeqs[rec.Task.ID] = rec.Seq
	}
	e.lastCommitSeq = commitSeq
	// 保留进行中任务仅存于内存的实时过程步骤，防止磁盘重载覆盖未结单步骤。
	if len(e.tasks) > 0 {
		memSteps := make(map[string][]protocol.TaskStep)
		for _, cur := range e.tasks {
			if protocol.IsPendingTaskStatus(cur.Status) && len(cur.Steps) > 0 {
				memSteps[cur.ID] = cur.Steps
			}
		}
		if len(memSteps) > 0 {
			for i := range nextTasks {
				if steps, ok := memSteps[nextTasks[i].ID]; ok && protocol.IsPendingTaskStatus(nextTasks[i].Status) {
					nextTasks[i].Steps = steps
				}
			}
		}
	}
	if reflect.DeepEqual(e.tasks, nextTasks) {
		return
	}
	oldWindow := protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation)
	newWindow := protocol.RecentTasksPerConversation(nextTasks, protocol.HistoryLimitPerConversation)
	e.tasks = nextTasks
	if !broadcast {
		return
	}
	e.broadcastTaskWindowLocked(oldWindow, newWindow)
}

// reloadThreadsLocked 从磁盘重读会话元数据，并以 threads 增量事件广播新增、变更或关闭移除的会话。
func (e *Engine) reloadThreadsLocked(broadcast bool) {
	nextThreads, err := e.store.LoadThreadsChecked()
	if err != nil {
		log.Printf("[engine] 读取会话索引失败，保留内存现状：%v", err)
		return
	}
	if reflect.DeepEqual(e.threads, nextThreads) {
		return
	}
	prevByID := make(map[string]protocol.Thread, len(e.threads))
	for _, th := range e.threads {
		prevByID[th.ID] = th
	}
	e.threads = nextThreads
	if !broadcast {
		return
	}
	var upserted []protocol.Thread
	var removedIDs []string
	nextByID := make(map[string]protocol.Thread, len(nextThreads))
	for _, th := range nextThreads {
		nextByID[th.ID] = th
		if !th.IsOpen() {
			continue
		}
		if prev, ok := prevByID[th.ID]; !ok || !reflect.DeepEqual(prev, th) {
			upserted = append(upserted, th)
		}
	}
	for id, prev := range prevByID {
		if _, ok := nextByID[id]; !ok || !prev.IsOpen() {
			continue
		}
		if cur, ok := nextByID[id]; ok && cur.IsOpen() {
			continue
		}
		removedIDs = append(removedIDs, id)
	}
	if len(upserted) > 0 || len(removedIDs) > 0 {
		e.broadcastLocked(protocol.EventThreads, protocol.ThreadsEventData{Upserted: upserted, RemovedIDs: removedIDs})
	}
}

func (e *Engine) reloadSurfacesLocked(broadcast bool) {
	nextSurfaces := e.store.LoadSurfaces()
	if reflect.DeepEqual(e.surfaces, nextSurfaces) {
		return
	}
	e.surfaces = nextSurfaces
	if broadcast {
		e.broadcastLocked(protocol.EventSurfaces, protocol.SurfacesEventData{Surfaces: e.surfaces})
	}
	nextKnown := make(map[string]struct{})
	for _, sf := range nextSurfaces {
		if sf.Mode == protocol.SurfaceModeBlocking && sf.Status == protocol.SurfaceStatusActive {
			nextKnown[sf.ID] = struct{}{}
			if e.surfaceSync.initialized {
				if _, seen := e.surfaceSync.knownBlockingIDs[sf.ID]; !seen {
					if bot, ok := e.findBotLocked(sf.BotID); ok {
						title := "交互卡片"
						if sf.Title != nil && strings.TrimSpace(*sf.Title) != "" {
							title = *sf.Title
						}
						var convID *string
						if sf.ThreadID != "" && sf.ThreadID != bot.ID {
							threadID := sf.ThreadID
							convID = &threadID
						}
						e.notifyLocked(bot, protocol.BotNotificationKind{
							Kind:  protocol.NotifyKindQuestion,
							Title: &title,
						}, convID)
					}
				}
			}
		}
	}
	e.surfaceSync.knownBlockingIDs = nextKnown
	e.syncSurfacesToIMLocked(nextSurfaces, !e.surfaceSync.initialized)
}

func (e *Engine) refreshRexInstalledLocked(broadcast bool) {
	next := e.rexInstalledDetector()
	if e.isRexInstalled != next {
		e.isRexInstalled = next
		if broadcast {
			e.broadcastLocked(protocol.EventRexInstalled, protocol.RexInstalledEventData{IsRexInstalled: e.isRexInstalled})
		}
	}
}

func (e *Engine) recomputeInstalledAgentsLocked(broadcast bool) {
	nextInstalled := make([]string, 0, len(e.agents))
	for _, agent := range e.agents {
		if exe := agent.ExecutableName(); exe != "" && e.agentInstalledLookup(exe) {
			nextInstalled = append(nextInstalled, agent.ID)
		}
	}
	if !reflect.DeepEqual(e.installedAgentIDs, nextInstalled) {
		e.installedAgentIDs = nextInstalled
		if broadcast {
			e.broadcastLocked(protocol.EventInstalledAgents, protocol.InstalledAgentsEventData{AgentIDs: e.installedAgentIDs})
		}
	}
}

func (e *Engine) refreshShellAgentsAsync(executables []string) {
	if e.loginShell == nil || len(executables) == 0 {
		return
	}
	ls := e.loginShell
	e.spawn(func(ctx context.Context) {
		ls.Refresh(ctx, executables)
		if ctx.Err() != nil {
			return
		}
		e.doAsync(func() {
			e.recomputeInstalledAgentsLocked(true)
		})
	})
}

// isAgentInstalledRechecked 启动前实时复查外部 Agent 是否已安装（先查静态 PATH，再回退 LoginShell.Recheck）。
func (e *Engine) isAgentInstalledRechecked(ctx context.Context, executable string) bool {
	if executable == "" {
		return false
	}
	if e.hasCustomAgentLookup {
		return e.agentInstalledLookup(executable)
	}
	if defaultAgentInstalledLookup(executable) {
		return true
	}
	if e.loginShell == nil {
		return false
	}
	if ctx == nil {
		ctx = e.ctx
	}
	if e.loginShell.Recheck(ctx, executable) {
		e.doAsync(func() {
			e.recomputeInstalledAgentsLocked(true)
		})
		return true
	}
	return false
}

func defaultAgentInstalledLookup(executable string) bool {
	if executable == "" {
		return false
	}
	if _, err := exec.LookPath(executable); err == nil {
		return true
	}
	return adapter.FindExecutable(executable) != ""
}

func (e *Engine) refreshAgentModelsAsync() {
	var agentsSnapshot []protocol.ExternalAgent
	var cachedModels map[string][]protocol.AgentModelOption
	e.doSync(func() {
		agentsSnapshot = append([]protocol.ExternalAgent(nil), e.agents...)
		cachedModels = copyAgentModelsMap(e.agentModels)
	})
	e.refreshAgentModelsForSnapshotAsync(agentsSnapshot, cachedModels, false)
}

// refreshAgentModelsForAgentAsync 在清空上下文时后台刷新指定 Agent（及共享同一 CLI 的 Agent）的模型列表并更新缓存。
func (e *Engine) refreshAgentModelsForAgentAsync(agentID string) {
	if e.hasCustomAgentLookup && e.modelCommandRunner == nil && e.modelStdioRunner == nil {
		return
	}
	var matched []protocol.ExternalAgent
	e.doSync(func() {
		var target *protocol.ExternalAgent
		for i := range e.agents {
			if e.agents[i].ID == agentID {
				ag := e.agents[i]
				target = &ag
				break
			}
		}
		if target == nil || !adapter.SupportsModelProbe(target.Integration) {
			return
		}
		targetExe := strings.TrimSpace(target.ExecutableName())
		for _, ag := range e.agents {
			if ag.Integration == target.Integration && strings.TrimSpace(ag.ExecutableName()) == targetExe {
				matched = append(matched, ag)
			}
		}
	})
	if len(matched) == 0 {
		return
	}
	e.refreshAgentModelsForSnapshotAsync(matched, nil, true)
}

func (e *Engine) refreshAgentModelsForSnapshotAsync(
	agentsSnapshot []protocol.ExternalAgent,
	cachedModels map[string][]protocol.AgentModelOption,
	forceRefresh bool,
) {
	if len(agentsSnapshot) == 0 {
		return
	}
	runners := adapter.ModelProbeRunners{
		Run:      e.modelCommandRunner,
		RunStdio: e.modelStdioRunner,
	}
	if runners.Run == nil && runners.RunStdio == nil && e.loginShell != nil {
		ls := e.loginShell
		runners.Run = func(ctx context.Context, argv []string, timeout time.Duration) (string, error) {
			return ls.Run(ctx, argv, timeout)
		}
		runners.RunStdio = func(ctx context.Context, argv []string, timeout time.Duration, interact func(stdin io.Writer, stdout io.Reader) error) error {
			return ls.RunStdio(ctx, argv, timeout, interact)
		}
	}
	retryBase := e.modelRetryDelay
	if retryBase <= 0 {
		retryBase = agentModelProbeRetryBaseDelay
	}

	// 按（接入类型、可执行文件名）去重，共享同一 CLI 的多个 Agent（如 pi / pi-lite）只启动一次探测
	type probeKey struct {
		integration protocol.AgentIntegration
		executable  string
	}
	type probeGroup struct {
		sample   protocol.ExternalAgent
		agentIDs []string
	}
	order := make([]probeKey, 0, len(agentsSnapshot))
	groups := make(map[probeKey]*probeGroup, len(agentsSnapshot))
	for _, ag := range agentsSnapshot {
		if !adapter.SupportsModelProbe(ag.Integration) {
			continue
		}
		if !forceRefresh && len(cachedModels[ag.ID]) > 0 {
			continue
		}
		key := probeKey{
			integration: ag.Integration,
			executable:  strings.TrimSpace(ag.ExecutableName()),
		}
		g, ok := groups[key]
		if !ok {
			g = &probeGroup{sample: ag}
			groups[key] = g
			order = append(order, key)
		}
		g.agentIDs = append(g.agentIDs, ag.ID)
	}
	if len(order) == 0 {
		return
	}

	for _, key := range order {
		group := groups[key]
		e.spawn(func(ctx context.Context) {
			for attempt := 0; attempt <= agentModelProbeMaxRetries; attempt++ {
				if attempt > 0 {
					timer := time.NewTimer(retryBase * time.Duration(attempt))
					select {
					case <-ctx.Done():
						timer.Stop()
						return
					case <-timer.C:
					}
				}
				opts := adapter.ProbeAgentModels(ctx, group.sample, runners)
				if ctx.Err() != nil {
					return
				}
				if len(opts) == 0 {
					continue
				}
				e.doAsync(func() {
					active := make(map[string]struct{}, len(e.agents))
					for _, ag := range e.agents {
						active[ag.ID] = struct{}{}
					}
					changed := false
					for _, id := range group.agentIDs {
						if _, ok := active[id]; !ok {
							continue
						}
						if !reflect.DeepEqual(e.agentModels[id], opts) {
							e.agentModels[id] = append([]protocol.AgentModelOption(nil), opts...)
							changed = true
						}
					}
					if changed {
						e.broadcastLocked(protocol.EventAgentModels, protocol.AgentModelsEventData{
							AgentModels: copyAgentModelsMap(e.agentModels),
						})
					}
				})
				return
			}
		})
	}
}

func copyAgentModelsMap(src map[string][]protocol.AgentModelOption) map[string][]protocol.AgentModelOption {
	out := make(map[string][]protocol.AgentModelOption, len(src))
	for k, v := range src {
		out[k] = append([]protocol.AgentModelOption(nil), v...)
	}
	return out
}

func copyMap[K comparable, V any](src map[K]V) map[K]V {
	out := make(map[K]V, len(src))
	for k, v := range src {
		out[k] = v
	}
	return out
}

func copySubagentsMap(src map[string][]protocol.SubagentTerminalInfo) map[string][]protocol.SubagentTerminalInfo {
	out := make(map[string][]protocol.SubagentTerminalInfo, len(src))
	for k, v := range src {
		out[k] = append([]protocol.SubagentTerminalInfo{}, v...)
	}
	return out
}

func equalTimeMaps(a, b map[string]time.Time) bool {
	if len(a) != len(b) {
		return false
	}
	for k, va := range a {
		vb, ok := b[k]
		if !ok || !va.Equal(vb) {
			return false
		}
	}
	return true
}
