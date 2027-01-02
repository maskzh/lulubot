package engine

import (
	"context"
	"log"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/asr"
	"github.com/maskzh/lulubot/server/internal/im"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/notify"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/schedule"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/tailnet"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// 引擎运行与环境探测常量。
const (
	// commandQueueCapacity 单写者主状态循环的命令通道缓冲大小。
	commandQueueCapacity = 256
	// uploadFilePerm 上传文件创建的默认权限。
	uploadFilePerm os.FileMode = 0o644
	// uploadDirPerm 上传目录创建的默认权限。
	uploadDirPerm os.FileMode = 0o755
	// defaultTurnSettleDuration 回到空闲后确认本轮真正结束的默认等待时长。
	defaultTurnSettleDuration = 2 * time.Second
	// defaultPostReplyGraceDuration 收到 reply 结单后暂时隐藏 loading 的默认静默窗口时长。
	defaultPostReplyGraceDuration = 10 * time.Second
	// defaultRenderCardTimeout blocking 交互卡片等待用户作答的默认超时（30 分钟）。
	defaultRenderCardTimeout = 30 * time.Minute
	// defaultIdleReclaimDuration 主会话与独立定时任务会话的默认空闲回收时限（1 小时）。
	defaultIdleReclaimDuration = time.Hour
	// defaultIdleReclaimCheckInterval 检查空闲会话回收的默认间隔（60 秒）。
	defaultIdleReclaimCheckInterval = 60 * time.Second
	// mcpHTTPShutdownTimeout 引擎托管的本机 MCP HTTP 服务停机超时上限。
	mcpHTTPShutdownTimeout = 2 * time.Second
)

// MacInvoker 反向调用在线 Mac App 执行系统能力的函数签名。
type MacInvoker func(ctx context.Context, req protocol.SystemActionRequest) (protocol.SystemActionResponse, error)

// Options 创建 Engine 时的可选配置与测试注入项。
type Options struct {
	Build                string
	EventByteBudget      int
	HomeDirectory        string
	LulubotPath          string
	Runtime              *rt.HerdrRuntime
	DisableEventFollower bool
	DisableScheduleLoop  bool
	Memory               *memory.Client
	MacInvoker           MacInvoker
	ArtifactBaseURL      string
	MCPPort              *int
	MCPHandlerOptions    []mcp.HTTPHandlerOption
	RenderCardTimeout    time.Duration
	TurnSettleDuration   time.Duration
	// PostReplyGraceDuration 收到 reply 后隐藏 loading 的静默窗口时长（<=0 时默认 10s）。
	PostReplyGraceDuration time.Duration
	ScheduleCheckInterval  time.Duration
	IdleReclaimDuration    time.Duration
	IdleReclaimCheckEvery  time.Duration
	Clock                  func() time.Time
	RexInstalledDetector   func() bool
	AgentInstalledLookup   func(executable string) bool
	LoginShell             *adapter.LoginShell
	IMManager              *im.Manager
	Secrets                *secrets.Secrets
	Transcriber            *asr.Transcriber
	Tailnet                tailnet.Controller
	ForceEnableTailnet     bool
	TailnetHostname        string
	BarkSender             *notify.BarkSender
	// MaxBoardRelayDepth 协作板单树允许的最大接力深度（<=0 时采用默认值）。
	MaxBoardRelayDepth int
	// MaxBoardWakes 协作板单树允许的最大自动唤醒总次数（<=0 时采用默认值）。
	MaxBoardWakes int
	// SubagentAutoWakeLimit 子代理同一 launch_id 连续自动唤醒独立上限（<=0 时采用默认值）。
	SubagentAutoWakeLimit int
	// MaxActiveThreadsPerBot 每 Bot 允许同时活跃的会话数上限（<=0 表示不限制）。
	MaxActiveThreadsPerBot int
	// MaxActiveThreadsPerServer 每服务器允许同时活跃的会话终端数上限（<=0 表示不限制）。
	MaxActiveThreadsPerServer int
}

// clientPresence 单个在线客户端上报的前后台活跃状态与当前聚焦会话（由 runLoop 单协程独占访问）。
type clientPresence struct {
	Platform              string
	IsActive              bool
	FocusedConversationID string
}

// Engine 单 goroutine 主状态循环（单写者）实现的业务引擎。
type Engine struct {
	store                  store.Store
	build                  string
	homeDirectory          string
	runtime                *rt.HerdrRuntime
	disableEventFollower   bool
	disableScheduleLoop    bool
	memoryClient           *memory.Client
	scheduler              *schedule.Scheduler
	renderCardTimeout      time.Duration
	turnSettleDuration     time.Duration
	postReplyGraceDuration time.Duration
	scheduleCheckInterval  time.Duration
	idleReclaimDuration    time.Duration
	idleReclaimCheckEvery  time.Duration
	clock                  func() time.Time
	rexInstalledDetector   func() bool
	agentInstalledLookup   func(executable string) bool
	hasCustomAgentLookup   bool
	loginShell             *adapter.LoginShell
	modelCommandRunner     adapter.ModelCommandRunner
	modelStdioRunner       adapter.ModelStdioRunner
	modelRetryDelay        time.Duration
	mcpPortOpt             *int
	mcpHandlerOpts         []mcp.HTTPHandlerOption
	imManager              *im.Manager
	imSyncMu               sync.Mutex
	secrets                *secrets.Secrets
	transcriber            *asr.Transcriber
	secretMu               sync.Mutex
	secretStatuses         map[string]protocol.SecretStatus
	refreshSecretsOnStart  bool
	tailnetMu              sync.Mutex
	tailnetCtrl            tailnet.Controller
	forceEnableTailnet     bool
	tailnetHostname        string
	barkSender             *notify.BarkSender
	maxBoardRelayDepth     int
	maxBoardWakes          int
	// subagentMaxAutoWakes 子代理同一 launch_id 连续自动唤醒独立上限（测试可调小）。
	subagentMaxAutoWakes      int
	maxActiveThreadsPerBot    int
	maxActiveThreadsPerServer int

	// 跨协程读写元信息锁（保护运行期注入的 MacInvoker / MCPHTTPAccess / ArtifactBaseURL / Helpers）
	metaMu          sync.RWMutex
	macInvoker      MacInvoker
	artifactBaseURL string
	helpers         adapter.Helpers
	mcpHTTPServer   *mcp.HTTPServer

	// 任务提交序镜像（按下发 CommitSeq 连续应用）
	lastCommitSeq uint64
	taskSeqs      map[string]int64
	loopGID       atomic.Int64

	// 进行中的事务会话（仅 runLoop 单协程读写）
	activeTx *txSession

	// 每会话串行 Worker 与当前 attempt 状态（仅 runLoop 单协程读写）
	workers        map[string]*threadWorkerState
	activeAttempts map[string]*deliveryAttemptState
	workerSeq      int64
	stopWaiters    map[string][]*threadStopWaiter
	// lastDeliveryCleanupMs 最近一次终态发件箱清理时间（毫秒，仅 runLoop/启动期读写）。
	lastDeliveryCleanupMs int64
	// confirmRetryDelay 确认查询失败后的独立重查间隔（测试可调小）
	confirmRetryDelay time.Duration
	// stopRetryBaseDelay stop 投递失败退避基准（测试可调小）
	stopRetryBaseDelay time.Duration
	// preemptTimeout 控制抢占取消 attempt 后的退让上限（测试可调小，默认 controlPreemptTimeout）
	preemptTimeout time.Duration
	// 启动对账收集的后台确认、中断复验与待 kick 会话
	startupConfirms    []startupConfirm
	startupInterrupts  []startupInterrupt
	startupKickThreads map[string]bool
	// txApplyFailureHook 测试注入：模拟提交成功后本地恢复失败。
	txApplyFailureHook func() error
	// fatalErr 记录 fail-closed 停机原因。
	fatalErr error

	// herdr 终端状态刷新的按终端去重与合并调度器（不同终端并发刷新，同终端突发事件合并）
	refreshMu       sync.Mutex
	refreshInFlight map[string]bool
	refreshPending  map[string]bool

	// 会话状态与标题回写的单调序号（仅由 runLoop 单协程读写，按已发起序号拦截乱序旧响应）
	threadRefreshSeq         uint64
	threadLatestRequestedSeq map[string]uint64
	threadTitleSeq           map[string]uint64

	// blocking 交互卡片的即时唤醒协调器（跨协程并发安全）
	surfaceWaiters *blockingSurfaceWaiter

	// 以下所有状态均仅由 runLoop 单一 goroutine 读写，无需额外互斥锁
	bots                       []protocol.Bot
	agents                     []protocol.ExternalAgent
	installedAgentIDs          []string
	threads                    []protocol.Thread
	projects                   []protocol.Project
	tasks                      []protocol.DispatchTask
	surfaces                   []protocol.BotSurface
	schedules                  []protocol.BotSchedule
	threadStatuses             map[string]protocol.BotRuntimeStatus
	sessionTitles              map[string]string
	threadActivities           map[string]protocol.BotActivity
	threadProgress             map[string]*threadProgressState
	subagentsByThread          map[string][]protocol.SubagentTerminalInfo
	imStatuses                 []protocol.IMChannelStatusEntry
	serverSettings             protocol.ServerSettings
	sharedSkills               []string
	readCursors                map[string]time.Time
	isRexInstalled             bool
	botModels                  map[string]string
	agentModels                map[string][]protocol.AgentModelOption
	botUsages                  map[string]protocol.BotUsage
	speechRecognitionAvailable bool

	surfaceSync                   *surfaceSyncState
	turnState                     *turnLifecycleState
	hasLoadedInitialRuntimeStates bool
	hasLoadedInitialSubagents     bool
	activeMainScheduleIDs         map[string]string
	terminalOpMu                  sync.Mutex
	terminalOpLocks               map[string]*sync.Mutex
	lastIdleReclaimCheckAt        time.Time
	blockedAlerts                 *blockedAlertTracker
	topicArchives                 map[string]*topicArchiveWriter
	refreshingSubagents           bool
	needsSubagentRefresh          bool
	// subagentStartPending 记录 subagent_start 成功但尚未被后续 refreshSubagents 观测覆盖的子代理（终端名 → 所属会话与待覆盖刷新序号）。
	subagentStartPending map[string]pendingSubagentStart
	// subagentRefreshSeq 子代理刷新起始序号，用于判断某次刷新是否已覆盖同步登记的启动。
	subagentRefreshSeq int

	eventLog        *transport.EventLog
	subscribers     map[uint64]*transport.Conn
	clientPresences map[uint64]clientPresence

	ctx             context.Context
	cancel          context.CancelFunc
	cmdCh           chan func()
	stopOnce        sync.Once
	stopPersistOnce sync.Once
	shutdownOnce    sync.Once
	stopChOnce      sync.Once
	stopCh          chan struct{}
	doneCh          chan struct{}
	bgWG            sync.WaitGroup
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
		rexDetector = rt.IsRexInstalledOnHost
	}
	loginShell := opts.LoginShell
	hasCustomLookup := opts.AgentInstalledLookup != nil
	agentLookup := opts.AgentInstalledLookup
	if agentLookup == nil {
		if loginShell == nil {
			loginShell = adapter.NewLoginShell("", nil)
		}
		ls := loginShell
		agentLookup = func(executable string) bool {
			if defaultAgentInstalledLookup(executable) {
				return true
			}
			avail, ok := ls.IsCachedAvailable(executable)
			return ok && avail
		}
	}
	build := opts.Build
	if build == "" {
		build = "dev"
	}
	lulubotBin := strings.TrimSpace(opts.LulubotPath)
	if lulubotBin == "" {
		if exe, err := os.Executable(); err == nil {
			lulubotBin = exe
		}
	}
	memClient := opts.Memory
	memPath := ""
	if memClient != nil {
		memPath = memClient.BinaryPath()
	} else {
		if bin := memory.LocateBinary(lulubotBin); bin != "" {
			memClient = memory.NewClient(bin, memory.DefaultLocation(st.RootDir()))
			memPath = bin
		}
	}
	herdr := opts.Runtime
	if herdr == nil {
		// 默认数据目录 ~/.lulubot 且未设置 LULUBOT_HOME 时必须沿用 "lulubot"，与 Mac App 端 HerdrCoreRuntime 一致；
		// 仅在显式设置 LULUBOT_HOME 或使用非默认数据目录（如隔离测试目录）时派生 lulubot-<hash>。
		sessionEnv := strings.TrimSpace(os.Getenv(store.HomeEnvName))
		if sessionEnv == "" && st.RootDir() != "" {
			defaultRoot := filepath.Clean(filepath.Join(home, store.DefaultRootFolderName))
			if filepath.Clean(st.RootDir()) != defaultRoot {
				sessionEnv = st.RootDir()
			}
		}
		herdr = rt.NewHerdrRuntime(rt.HerdrOptions{
			SessionName: rt.CoreSessionName(map[string]string{store.HomeEnvName: sessionEnv}),
			LoginShell:  loginShell,
		})
	}
	renderTimeout := opts.RenderCardTimeout
	if renderTimeout <= 0 {
		renderTimeout = defaultRenderCardTimeout
	}
	settleDur := opts.TurnSettleDuration
	if settleDur <= 0 {
		settleDur = defaultTurnSettleDuration
	}
	postReplyGraceDur := opts.PostReplyGraceDuration
	if postReplyGraceDur <= 0 {
		postReplyGraceDur = defaultPostReplyGraceDuration
	}
	schedInterval := opts.ScheduleCheckInterval
	if schedInterval <= 0 {
		schedInterval = schedule.DefaultCheckInterval
	}
	idleDur := opts.IdleReclaimDuration
	if idleDur <= 0 {
		idleDur = defaultIdleReclaimDuration
	}
	idleCheckEvery := opts.IdleReclaimCheckEvery
	if idleCheckEvery <= 0 {
		idleCheckEvery = defaultIdleReclaimCheckInterval
	}
	clockFn := opts.Clock
	if clockFn == nil {
		clockFn = time.Now
	}
	imMgr := opts.IMManager
	if imMgr == nil {
		imMgr = im.NewManager(nil)
	}
	sec := opts.Secrets
	secretStatuses := make(map[string]protocol.SecretStatus)
	refreshSecretsOnStart := false
	speechAvailable := false
	if sec == nil {
		sec = secrets.NewLive(secrets.DefaultStore(st.RootDir()))
		speechAvailable = strings.TrimSpace(os.Getenv(secrets.DeepSeekAPIKey)) != ""
		refreshSecretsOnStart = true
	} else {
		st0 := sec.Status(secrets.DeepSeekAPIKey)
		secretStatuses[secrets.DeepSeekAPIKey] = st0
		secretStatuses[secrets.MagpieAPIKey] = sec.Status(secrets.MagpieAPIKey)
		speechAvailable = st0.IsConfigured
	}
	transcriber := opts.Transcriber
	if transcriber == nil {
		transcriber = asr.NewTranscriber(sec)
	}
	barkSender := opts.BarkSender
	if barkSender == nil {
		barkSender = notify.NewBarkSender(nil)
	}
	maxBoardRelayDepth := opts.MaxBoardRelayDepth
	if maxBoardRelayDepth <= 0 {
		maxBoardRelayDepth = defaultMaxBoardRelayDepth
	}
	maxBoardWakes := opts.MaxBoardWakes
	if maxBoardWakes <= 0 {
		maxBoardWakes = defaultMaxBoardWakes
	}
	subagentMaxAutoWakes := opts.SubagentAutoWakeLimit
	if subagentMaxAutoWakes <= 0 {
		subagentMaxAutoWakes = subagentAutoWakeLimit
	}

	ctx, cancel := context.WithCancel(context.Background())
	e := &Engine{
		store:                      st,
		build:                      build,
		homeDirectory:              home,
		runtime:                    herdr,
		disableEventFollower:       opts.DisableEventFollower,
		disableScheduleLoop:        opts.DisableScheduleLoop,
		memoryClient:               memClient,
		renderCardTimeout:          renderTimeout,
		turnSettleDuration:         settleDur,
		postReplyGraceDuration:     postReplyGraceDur,
		scheduleCheckInterval:      schedInterval,
		idleReclaimDuration:        idleDur,
		idleReclaimCheckEvery:      idleCheckEvery,
		clock:                      clockFn,
		rexInstalledDetector:       rexDetector,
		agentInstalledLookup:       agentLookup,
		hasCustomAgentLookup:       hasCustomLookup,
		loginShell:                 loginShell,
		mcpPortOpt:                 opts.MCPPort,
		mcpHandlerOpts:             opts.MCPHandlerOptions,
		imManager:                  imMgr,
		secrets:                    sec,
		transcriber:                transcriber,
		secretStatuses:             secretStatuses,
		refreshSecretsOnStart:      refreshSecretsOnStart,
		tailnetCtrl:                opts.Tailnet,
		forceEnableTailnet:         opts.ForceEnableTailnet,
		tailnetHostname:            strings.TrimSpace(opts.TailnetHostname),
		barkSender:                 barkSender,
		maxBoardRelayDepth:         maxBoardRelayDepth,
		maxBoardWakes:              maxBoardWakes,
		subagentMaxAutoWakes:       subagentMaxAutoWakes,
		macInvoker:                 opts.MacInvoker,
		artifactBaseURL:            opts.ArtifactBaseURL,
		helpers:                    adapter.Helpers{LulubotPath: lulubotBin, MemoryPath: memPath},
		surfaceWaiters:             newBlockingSurfaceWaiter(),
		refreshInFlight:            make(map[string]bool),
		refreshPending:             make(map[string]bool),
		threadLatestRequestedSeq:   make(map[string]uint64),
		threadTitleSeq:             make(map[string]uint64),
		bots:                       []protocol.Bot{},
		agents:                     []protocol.ExternalAgent{},
		installedAgentIDs:          []string{},
		threads:                    []protocol.Thread{},
		projects:                   []protocol.Project{},
		tasks:                      []protocol.DispatchTask{},
		taskSeqs:                   map[string]int64{},
		surfaces:                   []protocol.BotSurface{},
		schedules:                  []protocol.BotSchedule{},
		threadStatuses:             map[string]protocol.BotRuntimeStatus{},
		sessionTitles:              map[string]string{},
		threadActivities:           map[string]protocol.BotActivity{},
		threadProgress:             map[string]*threadProgressState{},
		subagentsByThread:          map[string][]protocol.SubagentTerminalInfo{},
		subagentStartPending:       map[string]pendingSubagentStart{},
		imStatuses:                 []protocol.IMChannelStatusEntry{},
		serverSettings:             protocol.DefaultServerSettings(),
		sharedSkills:               []string{},
		readCursors:                map[string]time.Time{},
		botModels:                  map[string]string{},
		agentModels:                map[string][]protocol.AgentModelOption{},
		botUsages:                  map[string]protocol.BotUsage{},
		speechRecognitionAvailable: speechAvailable,
		surfaceSync:                newSurfaceSyncState(),
		turnState:                  newTurnLifecycleState(),
		maxActiveThreadsPerBot:     opts.MaxActiveThreadsPerBot,
		maxActiveThreadsPerServer:  opts.MaxActiveThreadsPerServer,
		activeMainScheduleIDs:      make(map[string]string),
		terminalOpLocks:            make(map[string]*sync.Mutex),
		blockedAlerts:              newBlockedAlertTracker(),
		topicArchives:              make(map[string]*topicArchiveWriter),
		workers:                    make(map[string]*threadWorkerState),
		activeAttempts:             make(map[string]*deliveryAttemptState),
		stopWaiters:                make(map[string][]*threadStopWaiter),
		confirmRetryDelay:          defaultConfirmRetryDelay,
		stopRetryBaseDelay:         defaultStopRetryBaseDelay,
		preemptTimeout:             controlPreemptTimeout,
		startupKickThreads:         make(map[string]bool),
		eventLog:                   transport.NewEventLog(opts.EventByteBudget),
		subscribers:                make(map[uint64]*transport.Conn),
		clientPresences:            make(map[uint64]clientPresence),
		ctx:                        ctx,
		cancel:                     cancel,
		cmdCh:                      make(chan func(), commandQueueCapacity),
		stopCh:                     make(chan struct{}),
		doneCh:                     make(chan struct{}),
	}
	e.scheduler = e.newScheduler()
	if e.memoryClient != nil {
		e.memoryClient.SetProjectAccess(e.projectMemoryAccess)
	}
	if e.runtime != nil {
		e.runtime.SetOnAutoConfirmEnded(func(terminalName string) {
			e.spawn(func(ctx context.Context) {
				e.refreshBotStates(ctx, terminalName)
			})
		})
	}
	return e
}

// Start 启动单写者主循环，先完成磁盘初始化再开放主循环处理请求，随后启动本机 MCP、工作区补齐、herdr 事件跟随与定时任务循环。
func (e *Engine) Start() error {
	if initErr := e.bootstrapLocked(); initErr != nil {
		e.stopOnce.Do(func() {
			e.cancel()
			e.stopChOnce.Do(func() { close(e.stopCh) })
			close(e.doneCh)
		})
		return initErr
	}
	go func() {
		e.loopGID.Store(currentGoroutineID())
		defer e.loopGID.Store(0)
		e.runLoop()
	}()
	e.launchStartupReconcile()
	if e.mcpPortOpt != nil && *e.mcpPortOpt >= 0 {
		if err := e.startManagedMCPHTTP(*e.mcpPortOpt); err != nil {
			// MCP HTTP 启动失败时允许回退为 stdio 进程模式，不阻断引擎启动
			_ = err
		}
	}
	// 幂等补齐所有已有 Bot 的工作区配置
	var botsSnapshot []protocol.Bot
	e.doSync(func() {
		botsSnapshot = append([]protocol.Bot(nil), e.bots...)
	})
	for _, b := range botsSnapshot {
		_ = e.prepareWorkspace(b)
	}
	if e.runtime != nil && e.runtime.IsAvailable() {
		if err := e.reconcileThreadRuns(e.ctx); err != nil {
			log.Printf("[engine] 启动对账失败：%v", err)
		}
		e.refreshBotStates(e.ctx, "")
	}
	e.resumeArchivingProjects()
	if !e.disableEventFollower && e.runtime != nil && e.runtime.IsAvailable() {
		e.startFollowingEvents()
	}
	if !e.disableScheduleLoop {
		e.startScheduleLoop()
	}
	e.startIMChannels(botsSnapshot)
	e.applyTailnetSetting()
	if e.refreshSecretsOnStart {
		e.refreshInitialSecretStatus()
	}
	if !e.hasCustomAgentLookup {
		e.refreshAgentModelsAsync()
	}
	return nil
}

// Stop 优雅停止后台循环、IM 渠道、内嵌 Tailscale 节点、引擎托管的 MCP HTTP 服务与单写者主循环（不停止外部 herdr-core 进程）。
func (e *Engine) Stop() {
	e.stopOnce.Do(func() {
		e.cancel()
		e.stopTailnet()
		e.stopIMChannels()
		e.stopManagedMCPHTTP()
		e.wakeAllBlockingSurfaceWaiters()
		e.doSync(func() {
			e.turnState.stopAllTimers()
		})
		e.stopChOnce.Do(func() { close(e.stopCh) })
	})
	<-e.doneCh
	e.bgWG.Wait()
	// 主循环与后台协程均已退出后再一次性落盘未结单步骤，确保不漏队列尾部 Hook 且并发 Stop 均等落盘完成。
	e.stopPersistOnce.Do(e.persistPendingTaskStepsOnStop)
	if e.scheduler != nil {
		e.scheduler.Wait()
	}
}

// persistPendingTaskStepsOnStop 主循环退出后直接串行提交未结单任务的内存步骤，不依赖 runOnLoop。
func (e *Engine) persistPendingTaskStepsOnStop() {
	for _, tk := range e.tasks {
		if !protocol.IsPendingTaskStatus(tk.Status) || len(tk.Steps) == 0 {
			continue
		}
		steps := append([]protocol.TaskStep(nil), tk.Steps...)
		err := e.commitOffLoop(func(s *txSession) error {
			rec, ok, err := s.GetTask(tk.ID)
			if err != nil || !ok {
				return err
			}
			if !protocol.IsPendingTaskStatus(rec.Task.Status) {
				return nil
			}
			cand := rec.Task
			cand.Steps = steps
			_, err = s.PutTask(cand)
			return err
		})
		if err != nil {
			log.Printf("[engine] 停机保存进行中任务 %s 步骤失败：%v", tk.ID, err)
		}
	}
}

// Shutdown 彻底停止引擎并关闭托管的 herdr-core 守护进程（幂等）。
func (e *Engine) Shutdown() {
	e.Stop()
	e.shutdownOnce.Do(func() {
		if e.runtime != nil && e.runtime.IsAvailable() {
			stopCtx, cancel := context.WithTimeout(context.Background(), rt.ControlCommandTimeout)
			defer cancel()
			e.runtime.StopServer(stopCtx)
		}
	})
}

// SetMacInvoker 注入反向 Mac 系统能力调用器（通常由 transport.Server.InvokeMac 提供）。
func (e *Engine) SetMacInvoker(fn MacInvoker) {
	e.metaMu.Lock()
	e.macInvoker = fn
	e.metaMu.Unlock()
}

// SetArtifactBaseURL 更新本机制品 HTTP 基址（用于发布链接）。
func (e *Engine) SetArtifactBaseURL(baseURL string) {
	e.metaMu.Lock()
	e.artifactBaseURL = strings.TrimRight(strings.TrimSpace(baseURL), "/")
	e.metaMu.Unlock()
}

// SetMCPHTTPAccess 注入外部托管（如 transport.Server）的本机 HTTP MCP 接入信息。
func (e *Engine) SetMCPHTTPAccess(access *mcp.MCPHTTPAccess) {
	e.metaMu.Lock()
	if access != nil {
		cp := *access
		e.helpers.MCPHTTP = &cp
	} else {
		e.helpers.MCPHTTP = nil
	}
	e.metaMu.Unlock()
}

// MCPHTTPAccess 返回当前生效的本机 HTTP MCP 接入信息（未启用时为 nil）。
func (e *Engine) MCPHTTPAccess() *mcp.MCPHTTPAccess {
	e.metaMu.RLock()
	defer e.metaMu.RUnlock()
	if e.helpers.MCPHTTP == nil {
		return nil
	}
	cp := *e.helpers.MCPHTTP
	return &cp
}

// MCPAddr 返回当前生效的本机 HTTP MCP 监听地址（127.0.0.1:<port>），未启用时为空。
func (e *Engine) MCPAddr() string {
	acc := e.MCPHTTPAccess()
	if acc == nil || acc.Port <= 0 {
		return ""
	}
	return net.JoinHostPort(mcp.HTTPLoopbackHost, strconv.Itoa(acc.Port))
}

func (e *Engine) startManagedMCPHTTP(port int) error {
	token, err := mcp.LoadOrCreateToken(e.store.RunDir())
	if err != nil {
		return err
	}
	hs, err := mcp.StartHTTPServer(port, token, e.ResolveMCPSession, e.mcpHandlerOpts...)
	if err != nil {
		return err
	}
	e.metaMu.Lock()
	e.mcpHTTPServer = hs
	e.helpers.MCPHTTP = &mcp.MCPHTTPAccess{Port: hs.Port(), Token: hs.Token()}
	e.metaMu.Unlock()
	return nil
}

func (e *Engine) stopManagedMCPHTTP() {
	e.metaMu.Lock()
	hs := e.mcpHTTPServer
	e.mcpHTTPServer = nil
	e.metaMu.Unlock()
	if hs != nil {
		ctx, cancel := context.WithTimeout(context.Background(), mcpHTTPShutdownTimeout)
		_ = hs.Close(ctx)
		cancel()
	}
}

func (e *Engine) currentHelpers() adapter.Helpers {
	e.metaMu.RLock()
	defer e.metaMu.RUnlock()
	h := e.helpers
	if h.MCPHTTP != nil {
		cp := *h.MCPHTTP
		h.MCPHTTP = &cp
	}
	return h
}

func (e *Engine) currentArtifactBaseURL() string {
	e.metaMu.RLock()
	defer e.metaMu.RUnlock()
	return e.artifactBaseURL
}

func (e *Engine) invokeMac(ctx context.Context, req protocol.SystemActionRequest) (protocol.SystemActionResponse, error) {
	e.metaMu.RLock()
	fn := e.macInvoker
	e.metaMu.RUnlock()
	if fn == nil {
		return protocol.SystemActionResponse{}, transport.ErrNoMacProvider
	}
	return fn(ctx, req)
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
	// 主循环内重入（如 afterCommit 副作用）直接执行，避免自投递死锁
	if gid := e.loopGID.Load(); gid != 0 && gid == currentGoroutineID() {
		if e.activeTxOnLoop() != nil {
			panic("doSync 不允许在事务内调用")
		}
		select {
		case <-e.stopCh:
			return false
		default:
			fn()
			return true
		}
	}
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
	// 命令一旦入队，要么等它在主循环内执行完成返回 true，要么等主循环退出确认它不会再执行后返回 false，避免调用方读取尚未落定的闭包结果
	select {
	case <-done:
		return true
	case <-e.doneCh:
		return false
	}
}

func (e *Engine) doAsync(fn func()) bool {
	select {
	case <-e.stopCh:
		return false
	case e.cmdCh <- fn:
		return true
	}
}

// spawn 启动受引擎生命周期追踪的后台协程，统一登记 bgWG 并注入引擎根上下文；停机后自动忽略。
func (e *Engine) spawn(fn func(ctx context.Context)) {
	select {
	case <-e.stopCh:
		return
	default:
	}
	e.bgWG.Add(1)
	go func() {
		defer e.bgWG.Done()
		fn(e.ctx)
	}()
}

func (e *Engine) bootstrapLocked() error {
	if err := e.store.Bootstrap(); err != nil {
		return err
	}
	_ = e.store.ResetUploads()
	_, _ = e.store.EnsureLead()

	e.reloadLocked(false)
	e.cleanupLegacyProjectDocs()
	if err := e.commitBootstrap(func(s *txSession) error {
		return e.normalizeStaleBlockingSurfacesTx(s)
	}); err != nil {
		return err
	}
	if err := e.prepareStartupReconcileBootstrap(); err != nil {
		return err
	}
	e.cleanupTerminalDeliveries(e.clock().UTC().UnixMilli())
	e.threadActivities = make(map[string]protocol.BotActivity)
	e.threadProgress = make(map[string]*threadProgressState)
	e.initializeReadCursorsIfNeededLocked(e.clock().UTC())
	for _, sf := range e.surfaces {
		if sf.Mode == protocol.SurfaceModeBlocking && sf.Status == protocol.SurfaceStatusActive {
			e.surfaceSync.knownBlockingIDs[sf.ID] = struct{}{}
		}
	}
	e.surfaceSync.initialized = true
	return nil
}

// HandleHello 处理握手成功后的应答生成。
func (e *Engine) HandleHello(_ *transport.Conn, _ int, _ protocol.HelloParams) protocol.EngineReply {
	return protocol.HelloReply(protocol.Version, e.build)
}

// HandleDisconnect 连接断开时将其从订阅者集合与在线存在感表移除。
func (e *Engine) HandleDisconnect(connID uint64) {
	e.doSync(func() {
		delete(e.subscribers, connID)
		delete(e.clientPresences, connID)
	})
}
