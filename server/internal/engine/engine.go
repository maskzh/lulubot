package engine

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// 引擎运行与环境探测常量。
const (
	// commandQueueCapacity 单写者主状态循环的命令通道缓冲大小。
	commandQueueCapacity = 256
	// deepseekAPIKeyEnvName DeepSeek 语音识别密钥的环境变量名。
	deepseekAPIKeyEnvName = "DEEPSEEK_API_KEY"
	// rexAppBundleName Rex 应用包目录名。
	rexAppBundleName = "Rex.app"
	// rexCLIRelativePath Rex CLI 在应用包内的相对路径。
	rexCLIRelativePath = "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
	// uploadFilePerm 上传文件创建的默认权限。
	uploadFilePerm os.FileMode = 0o644
	// uploadDirPerm 上传目录创建的默认权限。
	uploadDirPerm os.FileMode = 0o755
	// darwinOSName macOS 平台 GOOS 名称。
	darwinOSName = "darwin"
)

// Options 创建 Engine 时的可选配置与测试注入项。
type Options struct {
	Build                string
	EventByteBudget      int
	HomeDirectory        string
	RexInstalledDetector func() bool
	AgentInstalledLookup func(executable string) bool
}

// Engine 单 goroutine 主状态循环（单写者）实现的 M1 业务引擎。
type Engine struct {
	store                store.Store
	build                string
	homeDirectory        string
	rexInstalledDetector func() bool
	agentInstalledLookup func(executable string) bool

	// 以下所有状态均仅由 runLoop 单一 goroutine 读写，无需额外互斥锁
	bots                       []protocol.Bot
	agents                     []protocol.ExternalAgent
	installedAgentIDs          []string
	groups                     []protocol.BotGroup
	railOrder                  []string
	tasks                      []protocol.DispatchTask
	surfaces                   []protocol.BotSurface
	schedules                  []protocol.BotSchedule
	botStatuses                map[string]protocol.BotRuntimeStatus
	sessionTitles              map[string]string
	botActivities              map[string]protocol.BotActivity
	subagentsByBot             map[string][]protocol.SubagentTerminalInfo
	scheduleSessionStatuses    map[string]protocol.BotRuntimeStatus
	imStatuses                 []protocol.IMChannelStatusEntry
	featureSettings            protocol.FeatureSettings
	sharedSkills               []string
	readCursors                map[string]time.Time
	isRexInstalled             bool
	botModels                  map[string]string
	botUsages                  map[string]protocol.BotUsage
	speechRecognitionAvailable bool

	eventLog    *transport.EventLog
	subscribers map[uint64]*transport.Conn

	cmdCh    chan func()
	stopOnce sync.Once
	stopCh   chan struct{}
	doneCh   chan struct{}
}

// New 创建业务引擎实例（需调用 Start 后处理请求）。
func New(st store.Store, opts Options) *Engine {
	home := opts.HomeDirectory
	if home == "" {
		if h, err := os.UserHomeDir(); err == nil && h != "" {
			home = h
		} else {
			home = os.Getenv("HOME")
		}
	}
	rexDetector := opts.RexInstalledDetector
	if rexDetector == nil {
		rexDetector = defaultRexInstalledDetector
	}
	agentLookup := opts.AgentInstalledLookup
	if agentLookup == nil {
		agentLookup = defaultAgentInstalledLookup
	}
	build := opts.Build
	if build == "" {
		build = "dev"
	}
	return &Engine{
		store:                      st,
		build:                      build,
		homeDirectory:              home,
		rexInstalledDetector:       rexDetector,
		agentInstalledLookup:       agentLookup,
		bots:                       []protocol.Bot{},
		agents:                     []protocol.ExternalAgent{},
		installedAgentIDs:          []string{},
		groups:                     []protocol.BotGroup{},
		railOrder:                  []string{},
		tasks:                      []protocol.DispatchTask{},
		surfaces:                   []protocol.BotSurface{},
		schedules:                  []protocol.BotSchedule{},
		botStatuses:                map[string]protocol.BotRuntimeStatus{},
		sessionTitles:              map[string]string{},
		botActivities:              map[string]protocol.BotActivity{},
		subagentsByBot:             map[string][]protocol.SubagentTerminalInfo{},
		scheduleSessionStatuses:    map[string]protocol.BotRuntimeStatus{},
		imStatuses:                 []protocol.IMChannelStatusEntry{},
		featureSettings:            protocol.DefaultFeatureSettings(),
		sharedSkills:               []string{},
		readCursors:                map[string]time.Time{},
		botModels:                  map[string]string{},
		botUsages:                  map[string]protocol.BotUsage{},
		speechRecognitionAvailable: strings.TrimSpace(os.Getenv(deepseekAPIKeyEnvName)) != "",
		eventLog:                   transport.NewEventLog(opts.EventByteBudget),
		subscribers:                make(map[uint64]*transport.Conn),
		cmdCh:                      make(chan func(), commandQueueCapacity),
		stopCh:                     make(chan struct{}),
		doneCh:                     make(chan struct{}),
	}
}

// Start 启动单写者主循环并同步完成磁盘初始化、孤儿清理与初始状态加载。
func (e *Engine) Start() error {
	go e.runLoop()
	var initErr error
	e.doSync(func() {
		initErr = e.bootstrapLocked()
	})
	return initErr
}

// Stop 优雅停止单写者主循环。
func (e *Engine) Stop() {
	e.stopOnce.Do(func() {
		close(e.stopCh)
	})
	<-e.doneCh
}

func (e *Engine) runLoop() {
	defer close(e.doneCh)
	for {
		select {
		case <-e.stopCh:
			return
		case fn := <-e.cmdCh:
			fn()
		}
	}
}

func (e *Engine) doSync(fn func()) bool {
	done := make(chan struct{})
	wrapped := func() {
		defer close(done)
		fn()
	}
	select {
	case <-e.stopCh:
		return false
	case e.cmdCh <- wrapped:
	}
	select {
	case <-done:
		return true
	case <-e.stopCh:
		return false
	}
}

func (e *Engine) bootstrapLocked() error {
	if err := e.store.Bootstrap(); err != nil {
		return err
	}
	_ = e.store.ResetUploads()
	_, _ = e.store.EnsureLead()
	_ = e.store.PruneOrphanedState()

	e.reloadLocked(false)
	e.normalizeStaleBlockingSurfacesLocked()
	e.botActivities = e.store.LoadActivities()
	e.initializeReadCursorsIfNeededLocked(time.Now().UTC())
	return nil
}

// HandleHello 处理握手成功后的应答生成。
func (e *Engine) HandleHello(_ *transport.Conn, _ int, _ protocol.HelloParams) protocol.EngineReply {
	return protocol.HelloReply(protocol.Version, e.build)
}

// HandleDisconnect 连接断开时将其从订阅者集合移除。
func (e *Engine) HandleDisconnect(connID uint64) {
	e.doSync(func() {
		delete(e.subscribers, connID)
	})
}

// HandleRequest 分发所有 M1 方法、M2/M3 未实现方法与未知方法。
func (e *Engine) HandleRequest(conn *transport.Conn, frame protocol.ClientFrame) (*protocol.EngineReply, transport.StopReason) {
	switch frame.Method {
	case protocol.MethodSnapshot:
		e.doSync(func() {
			e.refreshRexInstalledLocked(true)
			snap := e.buildSnapshotLocked()
			cursor := e.eventLog.Cursor()
			// 先同步入队 snapshot 应答，再加入订阅者，保证不错过也不倒序
			conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.SnapshotReply(snap, cursor)))
			e.subscribers[conn.ID()] = conn
		})
		return nil, transport.StopReasonNone

	case protocol.MethodResume:
		var params protocol.ResumeParams
		if err := frame.DecodeParams(&params); err != nil {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, fmt.Sprintf("resume 参数不合法：%v", err))
			return &r, transport.StopReasonNone
		}
		e.doSync(func() {
			e.refreshRexInstalledLocked(true)
			missed, ok := e.eventLog.EventsAfter(protocol.EventCursor{Epoch: params.Epoch, Seq: params.Seq})
			if !ok {
				conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.ErrorReply(protocol.ErrCodeCursorExpired, "事件位置已过期")))
				return
			}
			for _, raw := range missed {
				conn.SendRaw(raw)
			}
			// 无论游标后是否有新事件，均按当前游标位补发宿主机 Rex 状态
			seq := e.eventLog.Cursor().Seq
			if ev, err := protocol.NewEngineEvent(protocol.EventRexInstalled, protocol.RexInstalledEventData{IsRexInstalled: e.isRexInstalled}); err == nil {
				conn.SendFrame(protocol.NewEventFrame(ev, &seq))
			}
			conn.SendFrame(protocol.NewReplyFrame(frame.ID, protocol.OKReply()))
			e.subscribers[conn.ID()] = conn
		})
		return nil, transport.StopReasonNone

	case protocol.MethodTaskHistory:
		var params protocol.TaskHistoryParams
		if err := frame.DecodeParams(&params); err != nil || params.ConversationID == "" {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, "taskHistory 缺少有效 conversationId")
			return &r, transport.StopReasonNone
		}
		limit := params.Limit
		if limit < 1 {
			limit = 1
		}
		maxLimit := protocol.HistoryPageSize * protocol.MaxHistoryPageMultiplier
		if limit > maxLimit {
			limit = maxLimit
		}
		page := e.store.LoadTaskHistory(params.ConversationID, params.BeforeTaskID, limit)
		r := protocol.TaskHistoryReply(page)
		return &r, transport.StopReasonNone

	case protocol.MethodReadFile:
		var params protocol.ReadFileParams
		if err := frame.DecodeParams(&params); err != nil || params.Path == "" {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, "readFile 缺少有效 path")
			return &r, transport.StopReasonNone
		}
		r := e.handleReadFile(params)
		return &r, transport.StopReasonNone

	case protocol.MethodUploadFile:
		var params protocol.UploadFileParams
		if err := frame.DecodeParams(&params); err != nil {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, fmt.Sprintf("uploadFile 参数不合法：%v", err))
			return &r, transport.StopReasonNone
		}
		r := e.handleUploadFile(params)
		return &r, transport.StopReasonNone

	case protocol.MethodReload:
		e.doSync(func() {
			e.reloadLocked(true)
			nextActivities := e.store.LoadActivities()
			if !reflect.DeepEqual(e.botActivities, nextActivities) {
				e.botActivities = nextActivities
				e.broadcastLocked(protocol.EventBotActivities, protocol.BotActivitiesEventData{BotActivities: e.botActivities})
			}
			if storedCursors, exists := e.store.LoadReadCursors(); exists && !equalTimeMaps(e.readCursors, storedCursors) {
				e.readCursors = storedCursors
				e.broadcastReadCursorsLocked()
			}
		})
		r := protocol.OKReply()
		return &r, transport.StopReasonNone

	case protocol.MethodMarkRead:
		var params protocol.MarkReadParams
		if err := frame.DecodeParams(&params); err != nil || params.ConversationID == "" || params.At.IsZero() {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, "markRead 缺少 conversationId 或有效 at 时间")
			return &r, transport.StopReasonNone
		}
		e.doSync(func() {
			e.markReadLocked(params.ConversationID, params.At.Time.UTC())
		})
		r := protocol.OKReply()
		return &r, transport.StopReasonNone

	case protocol.MethodMarkUnread:
		var params protocol.MarkUnreadParams
		if err := frame.DecodeParams(&params); err != nil || params.ConversationID == "" {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, "markUnread 缺少有效 conversationId")
			return &r, transport.StopReasonNone
		}
		e.doSync(func() {
			e.markUnreadLocked(params.ConversationID)
		})
		r := protocol.OKReply()
		return &r, transport.StopReasonNone

	case protocol.MethodArrangeRail:
		var params protocol.ArrangeRailParams
		if err := frame.DecodeParams(&params); err != nil {
			r := protocol.ErrorReply(protocol.ErrCodeInvalidParams, fmt.Sprintf("arrangeRail 参数不合法：%v", err))
			return &r, transport.StopReasonNone
		}
		e.doSync(func() {
			e.arrangeRailLocked(params.Order)
		})
		r := protocol.OKReply()
		return &r, transport.StopReasonNone

	case protocol.MethodStopServer:
		r := protocol.OKReply()
		return &r, transport.StopReasonStopServer

	case protocol.MethodShutdown:
		r := protocol.OKReply()
		return &r, transport.StopReasonShutdown
	}

	if protocol.IsPlannedUnimplementedMethod(frame.Method) {
		r := protocol.ErrorReply(protocol.ErrCodeNotImplemented, fmt.Sprintf("method %s is not implemented in M1", frame.Method))
		return &r, transport.StopReasonNone
	}

	r := protocol.ErrorReply(protocol.ErrCodeUnknownMethod, fmt.Sprintf("unknown method: %s", frame.Method))
	return &r, transport.StopReasonNone
}

func (e *Engine) buildSnapshotLocked() protocol.EngineSnapshot {
	wireCursors := make(map[string]protocol.Timestamp, len(e.readCursors))
	for k, t := range e.readCursors {
		wireCursors[k] = protocol.NewTimestamp(t)
	}
	return protocol.EngineSnapshot{
		Bots:                       append([]protocol.Bot{}, e.bots...),
		Agents:                     append([]protocol.ExternalAgent{}, e.agents...),
		Groups:                     append([]protocol.BotGroup{}, e.groups...),
		RailOrder:                  append([]string{}, e.railOrder...),
		Tasks:                      protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation),
		Surfaces:                   append([]protocol.BotSurface{}, e.surfaces...),
		Schedules:                  append([]protocol.BotSchedule{}, e.schedules...),
		BotStatuses:                copyMap(e.botStatuses),
		SessionTitles:              copyMap(e.sessionTitles),
		BotActivities:              copyMap(e.botActivities),
		SubagentsByBot:             copySubagentsMap(e.subagentsByBot),
		ScheduleSessionStatuses:    copyMap(e.scheduleSessionStatuses),
		IMStatuses:                 append([]protocol.IMChannelStatusEntry{}, e.imStatuses...),
		FeatureSettings:            e.featureSettings,
		SharedSkills:               append([]string{}, e.sharedSkills...),
		InstalledAgentIDs:          append([]string{}, e.installedAgentIDs...),
		ReadCursors:                wireCursors,
		IsRexInstalled:             e.isRexInstalled,
		BotModels:                  copyMap(e.botModels),
		BotUsages:                  copyMap(e.botUsages),
		HomeDirectory:              e.homeDirectory,
		SpeechRecognitionAvailable: e.speechRecognitionAvailable,
	}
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

func (e *Engine) broadcastReadCursorsLocked() {
	wireCursors := make(map[string]protocol.Timestamp, len(e.readCursors))
	for k, t := range e.readCursors {
		wireCursors[k] = protocol.NewTimestamp(t)
	}
	e.broadcastLocked(protocol.EventReadCursors, protocol.ReadCursorsEventData{ReadCursors: wireCursors})
}

func (e *Engine) reloadLocked(broadcast bool) {
	nextBots := e.store.LoadBots()
	if !reflect.DeepEqual(e.bots, nextBots) {
		e.bots = nextBots
		if broadcast {
			e.broadcastLocked(protocol.EventBots, protocol.BotsEventData{Bots: e.bots})
		}
	}

	nextAgents := e.store.LoadAgents()
	if !reflect.DeepEqual(e.agents, nextAgents) {
		e.agents = nextAgents
		if broadcast {
			e.broadcastLocked(protocol.EventAgents, protocol.AgentsEventData{Agents: e.agents})
		}
	}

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

	nextTasks := e.store.LoadTasks()
	if !reflect.DeepEqual(e.tasks, nextTasks) {
		e.tasks = nextTasks
		if broadcast {
			window := protocol.RecentTasksPerConversation(e.tasks, protocol.HistoryLimitPerConversation)
			e.broadcastLocked(protocol.EventTasks, protocol.TasksEventData{Tasks: window})
		}
	}

	nextOrder := e.store.LoadRailOrder()
	if !reflect.DeepEqual(e.railOrder, nextOrder) {
		e.railOrder = nextOrder
		if broadcast {
			e.broadcastLocked(protocol.EventRailOrder, protocol.RailOrderEventData{RailOrder: e.railOrder})
		}
	}

	nextGroups := e.store.LoadGroups()
	if !reflect.DeepEqual(e.groups, nextGroups) {
		e.groups = nextGroups
		if broadcast {
			e.broadcastLocked(protocol.EventGroups, protocol.GroupsEventData{Groups: e.groups})
		}
	}

	nextSurfaces := e.store.LoadSurfaces()
	if !reflect.DeepEqual(e.surfaces, nextSurfaces) {
		e.surfaces = nextSurfaces
		if broadcast {
			e.broadcastLocked(protocol.EventSurfaces, protocol.SurfacesEventData{Surfaces: e.surfaces})
		}
	}

	nextSchedules := e.store.LoadSchedules()
	if !reflect.DeepEqual(e.schedules, nextSchedules) {
		e.schedules = nextSchedules
		if broadcast {
			e.broadcastLocked(protocol.EventSchedules, protocol.SchedulesEventData{Schedules: e.schedules})
		}
	}

	nextSkills := e.store.ListSharedSkills()
	if !reflect.DeepEqual(e.sharedSkills, nextSkills) {
		e.sharedSkills = nextSkills
		if broadcast {
			e.broadcastLocked(protocol.EventSharedSkills, protocol.SharedSkillsEventData{SharedSkills: e.sharedSkills})
		}
	}

	nextSettings := e.store.LoadFeatureSettings()
	if !reflect.DeepEqual(e.featureSettings, nextSettings) {
		e.featureSettings = nextSettings
		if broadcast {
			e.broadcastLocked(protocol.EventFeatureSettings, protocol.FeatureSettingsEventData{FeatureSettings: e.featureSettings})
		}
	}

	e.refreshRexInstalledLocked(broadcast)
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

func (e *Engine) normalizeStaleBlockingSurfacesLocked() {
	pendingTaskIDs := make(map[string]struct{})
	pendingBotIDs := make(map[string]struct{})
	knownTaskIDs := make(map[string]struct{}, len(e.tasks))
	for _, tk := range e.tasks {
		knownTaskIDs[tk.ID] = struct{}{}
		if protocol.IsPendingTaskStatus(tk.Status) {
			pendingTaskIDs[tk.ID] = struct{}{}
			pendingBotIDs[tk.BotID] = struct{}{}
		}
	}
	changed, _ := e.store.DismissActiveBlockingSurfaces(func(sf protocol.BotSurface) bool {
		if sf.TaskID != nil {
			if _, known := knownTaskIDs[*sf.TaskID]; known {
				_, pending := pendingTaskIDs[*sf.TaskID]
				return !pending
			}
			_, botPending := pendingBotIDs[sf.BotID]
			return !botPending
		}
		_, botPending := pendingBotIDs[sf.BotID]
		return !botPending
	})
	if changed {
		e.surfaces = e.store.LoadSurfaces()
	}
}

func (e *Engine) initializeReadCursorsIfNeededLocked(now time.Time) {
	allIDs := make([]string, 0, len(e.bots)+len(e.groups))
	for _, b := range e.bots {
		allIDs = append(allIDs, b.ID)
	}
	for _, g := range e.groups {
		allIDs = append(allIDs, g.ID)
	}
	initialFor := func(cid string) time.Time {
		if latest, ok := LatestUnreadEventDate(cid, e.tasks, e.surfaces); ok {
			return latest
		}
		return EmptyConversationInitialCursor(now)
	}

	if stored, exists := e.store.LoadReadCursors(); exists {
		changed := false
		for _, id := range allIDs {
			if _, ok := stored[id]; !ok {
				stored[id] = initialFor(id)
				changed = true
			}
		}
		e.readCursors = stored
		if changed {
			_ = e.store.SaveReadCursors(stored)
		}
		return
	}

	initial := make(map[string]time.Time, len(allIDs))
	for _, id := range allIDs {
		initial[id] = initialFor(id)
	}
	e.readCursors = initial
	_ = e.store.SaveReadCursors(initial)
}

func (e *Engine) markReadLocked(conversationID string, at time.Time) {
	if current, ok := e.readCursors[conversationID]; ok && !at.After(current) {
		return
	}
	e.readCursors[conversationID] = at
	_ = e.store.SaveReadCursors(e.readCursors)
	e.broadcastReadCursorsLocked()
	e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: conversationID})
}

func (e *Engine) markUnreadLocked(conversationID string) {
	rollback, ok := UnreadRollbackCursor(conversationID, e.tasks, e.surfaces)
	if !ok {
		return
	}
	e.readCursors[conversationID] = rollback
	_ = e.store.SaveReadCursors(e.readCursors)
	e.broadcastReadCursorsLocked()
}

func (e *Engine) arrangeRailLocked(order []string) {
	if order == nil {
		order = []string{}
	}
	rank := make(map[string]int, len(order))
	for i, id := range order {
		if _, ok := rank[id]; !ok {
			rank[id] = i
		}
	}
	e.railOrder = append([]string{}, order...)
	e.broadcastLocked(protocol.EventRailOrder, protocol.RailOrderEventData{RailOrder: e.railOrder})

	reordered := append([]protocol.Bot{}, e.bots...)
	sort.SliceStable(reordered, func(i, j int) bool {
		ri, okI := rank[reordered[i].ID]
		if !okI {
			ri = len(order) + i
		}
		rj, okJ := rank[reordered[j].ID]
		if !okJ {
			rj = len(order) + j
		}
		return ri < rj
	})
	if !reflect.DeepEqual(e.bots, reordered) {
		e.bots = reordered
		e.broadcastLocked(protocol.EventBots, protocol.BotsEventData{Bots: e.bots})
	}
	_ = e.store.ArrangeConversations(order)
}

func (e *Engine) handleReadFile(params protocol.ReadFileParams) protocol.EngineReply {
	f, err := os.Open(params.Path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return protocol.ErrorReply(protocol.ErrCodeNotFound, fmt.Sprintf("文件不存在：%s", params.Path))
		}
		return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil {
		return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
	}
	if info.IsDir() {
		return protocol.ErrorReply(protocol.ErrCodeInvalidParams, "不支持读取目录")
	}
	totalSize := int(info.Size())
	offset := params.Offset
	if offset < 0 {
		offset = 0
	}
	if offset > totalSize {
		offset = totalSize
	}
	length := params.Length
	if length < 0 {
		length = 0
	}
	if length > protocol.FileChunkSize {
		length = protocol.FileChunkSize
	}
	if length == 0 || offset == totalSize {
		return protocol.FileChunkReply([]byte{}, totalSize)
	}
	buf := make([]byte, min(length, totalSize-offset))
	n, err := f.ReadAt(buf, int64(offset))
	if err != nil && !errors.Is(err, io.EOF) {
		return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
	}
	return protocol.FileChunkReply(buf[:n], totalSize)
}

func (e *Engine) handleUploadFile(params protocol.UploadFileParams) protocol.EngineReply {
	safeID := sanitizeUploadID(params.UploadID)
	normalizedName := strings.ReplaceAll(params.Name, "\\", "/")
	safeName := filepath.Base(normalizedName)
	if safeID == "" || safeName == "" || safeName == "." || safeName == ".." || params.Offset < 0 {
		return protocol.ErrorReply(protocol.ErrCodeInvalidParams, "上传文件名不合法")
	}

	dir := filepath.Join(e.store.UploadsDir(), safeID)
	filePath := filepath.Join(dir, safeName)
	if params.Offset == 0 {
		if err := os.MkdirAll(dir, uploadDirPerm); err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
		f, err := os.OpenFile(filePath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, uploadFilePerm)
		if err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
		if len(params.Data) > 0 {
			if _, err := f.WriteAt(params.Data, 0); err != nil {
				_ = f.Close()
				return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
			}
		}
		if err := f.Close(); err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
	} else {
		f, err := os.OpenFile(filePath, os.O_WRONLY, uploadFilePerm)
		if err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
		if len(params.Data) > 0 {
			if _, err := f.WriteAt(params.Data, int64(params.Offset)); err != nil {
				_ = f.Close()
				return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
			}
		}
		if err := f.Close(); err != nil {
			return protocol.ErrorReply(protocol.ErrCodeFailed, err.Error())
		}
	}

	if params.IsLast {
		return protocol.TextReply(filePath)
	}
	return protocol.OKReply()
}

func sanitizeUploadID(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		if unicode.IsLetter(r) || unicode.IsNumber(r) || r == '-' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func defaultRexInstalledDetector() bool {
	if runtime.GOOS != darwinOSName {
		return false
	}
	dirs := []string{"/Applications"}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		dirs = append(dirs, filepath.Join(home, "Applications"))
	}
	for _, dir := range dirs {
		cli := filepath.Join(dir, rexAppBundleName, rexCLIRelativePath)
		info, err := os.Stat(cli)
		if err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return true
		}
	}
	return false
}

func defaultAgentInstalledLookup(executable string) bool {
	if executable == "" {
		return false
	}
	_, err := exec.LookPath(executable)
	return err == nil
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

// EncodeEventForTest 供测试将单个引擎事件编码为 JSON。
func EncodeEventForTest(ev protocol.EngineEvent) ([]byte, error) {
	return json.Marshal(protocol.NewEventFrame(ev, nil))
}
