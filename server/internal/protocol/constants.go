package protocol

// 线协议核心参数常量。
const (
	// Version 当前线协议版本号（Protocol v9）。
	Version = 9
	// DefaultPort 远程 WebSocket 与同端口 HTTP 服务的默认监听端口。
	DefaultPort = 7788
	// HistoryLimitPerConversation 单会话推给客户端的最近任务窗口条数上限。
	HistoryLimitPerConversation = 50
	// HistoryPageSize 每次加载更早历史任务的默认分页条数。
	HistoryPageSize = 50
	// MaxHistoryPageMultiplier 单次 taskHistory 请求允许的最大页数倍数。
	MaxHistoryPageMultiplier = 4
	// MaxFrameSize 单帧最大字节数（64 MiB）。
	MaxFrameSize = 64 << 20
	// FileChunkSize 远程分块读写文件的单块字节上限（4 MiB）。
	FileChunkSize = 4 << 20
	// WebSocketPath 远程 WebSocket 握手路径。
	WebSocketPath = "/v1"
	// ArtifactHTTPPrefix 同端口静态网页作品的 HTTP 挂载路径前缀。
	ArtifactHTTPPrefix = "/a/"
)

// 标准 RPC 错误码常量。
const (
	// ErrCodeProtocolMismatch 协议版本不一致错误码。
	ErrCodeProtocolMismatch = "protocol_mismatch"
	// ErrCodeUnauthenticated 未完成握手错误码。
	ErrCodeUnauthenticated = "unauthenticated"
	// ErrCodeUnauthorized 令牌鉴权失败错误码。
	ErrCodeUnauthorized = "unauthorized"
	// ErrCodeCursorExpired 事件游标已过期错误码。
	ErrCodeCursorExpired = "cursor_expired"
	// ErrCodeInvalidParams 请求参数不合法错误码。
	ErrCodeInvalidParams = "invalid_params"
	// ErrCodeNotFound 目标资源不存在错误码。
	ErrCodeNotFound = "not_found"
	// ErrCodeNotImplemented 当前里程碑尚未实现的方法错误码。
	ErrCodeNotImplemented = "not_implemented"
	// ErrCodeUnknownMethod 未知请求方法错误码。
	ErrCodeUnknownMethod = "unknown_method"
	// ErrCodeFailed 通用执行失败错误码。
	ErrCodeFailed = "failed"
)

// ClientKind 客户端类型。
type ClientKind string

// 客户端类型枚举值常量。
const (
	// ClientKindApp macOS 主应用客户端（拉快照、收事件并提供 Mac 系统能力）。
	ClientKindApp ClientKind = "app"
	// ClientKindMobile 移动端客户端（拉快照、收事件）。
	ClientKindMobile ClientKind = "mobile"
	// ClientKindTool 命令行与 MCP/Hook 工具客户端（仅发请求）。
	ClientKindTool ClientKind = "tool"
)

// IsValid 判断客户端类型是否为合法枚举值。
func (k ClientKind) IsValid() bool {
	switch k {
	case ClientKindApp, ClientKindMobile, ClientKindTool:
		return true
	default:
		return false
	}
}

// M1 阶段已实现的请求方法名常量。
const (
	// MethodHello 建连握手请求方法。
	MethodHello = "hello"
	// MethodSnapshot 拉取全量状态快照并订阅事件方法。
	MethodSnapshot = "snapshot"
	// MethodResume 按游标补发缺失事件并订阅方法。
	MethodResume = "resume"
	// MethodTaskHistory 分页读取会话更早历史任务方法。
	MethodTaskHistory = "taskHistory"
	// MethodReadFile 分块读取服务端文件方法。
	MethodReadFile = "readFile"
	// MethodUploadFile 分块上传文件到服务端方法。
	MethodUploadFile = "uploadFile"
	// MethodReload 从磁盘重读状态方法。
	MethodReload = "reload"
	// MethodMarkRead 推进会话已读游标方法。
	MethodMarkRead = "markRead"
	// MethodMarkUnread 将会话手动标为未读方法。
	MethodMarkUnread = "markUnread"
	// MethodArrangeRail 重排侧栏会话顺序方法。
	MethodArrangeRail = "arrangeRail"
	// MethodStopServer 仅退出当前服务端进程方法。
	MethodStopServer = "stopServer"
	// MethodShutdown 彻底关闭服务端及托管运行时方法。
	MethodShutdown = "shutdown"
)

// M2 与 M3 阶段规划的请求方法名常量（M1 统一返回 not_implemented）。
const (
	// MethodRefreshBotStates 刷新所有 Bot 运行态方法。
	MethodRefreshBotStates = "refreshBotStates"
	// MethodUpdateFeatureSettings 更新功能开关设置方法。
	MethodUpdateFeatureSettings = "updateFeatureSettings"
	// MethodUpdateBot 更新 Bot 配置方法。
	MethodUpdateBot = "updateBot"
	// MethodDeleteBot 删除 Bot 方法。
	MethodDeleteBot = "deleteBot"
	// MethodResetBotContext 重置 Bot 会话上下文方法。
	MethodResetBotContext = "resetBotContext"
	// MethodSwitchBotAgent 切换 Bot 绑定的外部 Agent 方法。
	MethodSwitchBotAgent = "switchBotAgent"
	// MethodCreateLead 创建主助手 Lead Bot 方法。
	MethodCreateLead = "createLead"
	// MethodMakeLead 将指定 Bot 设为主助手方法。
	MethodMakeLead = "makeLead"
	// MethodCreateBot 创建新 Bot 方法。
	MethodCreateBot = "createBot"
	// MethodUpdateAgent 新增或更新外部 Agent 配置方法。
	MethodUpdateAgent = "updateAgent"
	// MethodRemoveAgent 移除自定义外部 Agent 方法。
	MethodRemoveAgent = "removeAgent"
	// MethodStopSubagent 停止编码子代理终端方法。
	MethodStopSubagent = "stopSubagent"
	// MethodTailnetStatus 查询内置 Tailscale 节点状态方法。
	MethodTailnetStatus = "tailnetStatus"
	// MethodTailnetLogout 退出内置 Tailscale 节点登录方法。
	MethodTailnetLogout = "tailnetLogout"
	// MethodOpenInRex 在 Mac Rex 中打开会话终端方法。
	MethodOpenInRex = "openInRex"
	// MethodAnswerBlocked 回复阻塞提问方法。
	MethodAnswerBlocked = "answerBlocked"
	// MethodRespondToPermission 响应权限确认请求方法。
	MethodRespondToPermission = "respondToPermission"
	// MethodSubmitSurfaceAction 提交 A2UI 交互卡片动作方法。
	MethodSubmitSurfaceAction = "submitSurfaceAction"
	// MethodDismissSurface 关闭取消 A2UI 交互卡片方法。
	MethodDismissSurface = "dismissSurface"
	// MethodDispatchUserMessage 发送用户消息或追发补充方法。
	MethodDispatchUserMessage = "dispatchUserMessage"
	// MethodRetryTask 重试失败任务方法。
	MethodRetryTask = "retryTask"
	// MethodCancelTask 取消进行中任务方法。
	MethodCancelTask = "cancelTask"
	// MethodStopConversation 停止会话当前运行方法。
	MethodStopConversation = "stopConversation"
	// MethodCreateGroup 创建群聊方法。
	MethodCreateGroup = "createGroup"
	// MethodDeleteGroup 删除群聊方法。
	MethodDeleteGroup = "deleteGroup"
	// MethodRenameGroup 重命名群聊方法。
	MethodRenameGroup = "renameGroup"
	// MethodRemoveMember 移出群聊成员方法。
	MethodRemoveMember = "removeMember"
	// MethodPostGroupMessage 发送群聊消息方法。
	MethodPostGroupMessage = "postGroupMessage"
	// MethodRunScheduleNow 立即触发一次定时任务方法。
	MethodRunScheduleNow = "runScheduleNow"
	// MethodToggleScheduleEnabled 切换定时任务启用状态方法。
	MethodToggleScheduleEnabled = "toggleScheduleEnabled"
	// MethodDeleteSchedule 删除定时任务方法。
	MethodDeleteSchedule = "deleteSchedule"
	// MethodUpdateIMChannel 更新 Bot IM 渠道配置方法。
	MethodUpdateIMChannel = "updateIMChannel"
	// MethodRemoveIMChannel 移除 Bot IM 渠道配置方法。
	MethodRemoveIMChannel = "removeIMChannel"
	// MethodTestIMConnection 测试 IM 渠道凭据连通性方法。
	MethodTestIMConnection = "testIMConnection"
	// MethodMCPSession 识别 MCP 调用方会话方法。
	MethodMCPSession = "mcpSession"
	// MethodMCPCall 执行内置 MCP 工具调用方法。
	MethodMCPCall = "mcpCall"
	// MethodHook 上报 Agent 生命周期钩子载荷方法。
	MethodHook = "hook"
	// MethodStatusLine 上报 Claude Code 状态栏用量载荷方法。
	MethodStatusLine = "statusLine"
	// MethodRefreshBotUsage 主动刷新 Bot 配额用量方法。
	MethodRefreshBotUsage = "refreshBotUsage"
	// MethodMacResult 回传 Mac 系统能力执行结果方法。
	MethodMacResult = "macResult"
	// MethodTranscribeAudio 语音转文字方法。
	MethodTranscribeAudio = "transcribeAudio"
	// MethodSecretStatus 查询密钥配置状态方法。
	MethodSecretStatus = "secretStatus"
	// MethodSetSecret 写入或清除密钥方法。
	MethodSetSecret = "setSecret"
)

// IsPlannedUnimplementedMethod 判断方法名是否属于 M2/M3 已规划但 M1 未实现的方法。
func IsPlannedUnimplementedMethod(method string) bool {
	switch method {
	case MethodRefreshBotStates,
		MethodUpdateFeatureSettings,
		MethodUpdateBot,
		MethodDeleteBot,
		MethodResetBotContext,
		MethodSwitchBotAgent,
		MethodCreateLead,
		MethodMakeLead,
		MethodCreateBot,
		MethodUpdateAgent,
		MethodRemoveAgent,
		MethodStopSubagent,
		MethodTailnetStatus,
		MethodTailnetLogout,
		MethodOpenInRex,
		MethodAnswerBlocked,
		MethodRespondToPermission,
		MethodSubmitSurfaceAction,
		MethodDismissSurface,
		MethodDispatchUserMessage,
		MethodRetryTask,
		MethodCancelTask,
		MethodStopConversation,
		MethodCreateGroup,
		MethodDeleteGroup,
		MethodRenameGroup,
		MethodRemoveMember,
		MethodPostGroupMessage,
		MethodRunScheduleNow,
		MethodToggleScheduleEnabled,
		MethodDeleteSchedule,
		MethodUpdateIMChannel,
		MethodRemoveIMChannel,
		MethodTestIMConnection,
		MethodMCPSession,
		MethodMCPCall,
		MethodHook,
		MethodStatusLine,
		MethodRefreshBotUsage,
		MethodMacResult,
		MethodTranscribeAudio,
		MethodSecretStatus,
		MethodSetSecret:
		return true
	default:
		return false
	}
}

// 服务端推送事件名常量。
const (
	// EventBots 全量 Bot 列表替换事件。
	EventBots = "bots"
	// EventAgents 全量外部 Agent 列表替换事件。
	EventAgents = "agents"
	// EventInstalledAgents 已安装 Agent ID 列表替换事件。
	EventInstalledAgents = "installedAgents"
	// EventGroups 全量群聊列表替换事件。
	EventGroups = "groups"
	// EventRailOrder 侧栏排序替换事件。
	EventRailOrder = "railOrder"
	// EventTasks 最近任务窗口整份替换事件。
	EventTasks = "tasks"
	// EventTasksChanged 任务窗口增量变更事件。
	EventTasksChanged = "tasksChanged"
	// EventTaskSteps 单条任务过程步骤追加事件。
	EventTaskSteps = "taskSteps"
	// EventSurfaces 交互卡片列表替换事件。
	EventSurfaces = "surfaces"
	// EventSchedules 定时任务列表替换事件。
	EventSchedules = "schedules"
	// EventBotStatuses 各 Bot 运行态字典替换事件。
	EventBotStatuses = "botStatuses"
	// EventSessionTitles 各 Bot 会话标题字典替换事件。
	EventSessionTitles = "sessionTitles"
	// EventBotActivities 各 Bot 实时过程活动字典替换事件。
	EventBotActivities = "botActivities"
	// EventSubagents 各 Bot 子代理列表替换事件。
	EventSubagents = "subagents"
	// EventScheduleSessionStatuses 各独立定时会话运行态替换事件。
	EventScheduleSessionStatuses = "scheduleSessionStatuses"
	// EventIMStatuses 各 Bot IM 渠道连接状态列表替换事件。
	EventIMStatuses = "imStatuses"
	// EventFeatureSettings 功能开关设置替换事件。
	EventFeatureSettings = "featureSettings"
	// EventSharedSkills 共享技能名称列表替换事件。
	EventSharedSkills = "sharedSkills"
	// EventReadCursors 各会话已读游标替换事件。
	EventReadCursors = "readCursors"
	// EventRexInstalled 宿主机 Rex 可用性变化事件。
	EventRexInstalled = "rexInstalled"
	// EventSpeechRecognitionAvailable 语音识别可用性变化事件。
	EventSpeechRecognitionAvailable = "speechRecognitionAvailable"
	// EventBotModels 各 Bot 当前模型名替换事件。
	EventBotModels = "botModels"
	// EventBotUsages 各 Bot 配额用量替换事件。
	EventBotUsages = "botUsages"
	// EventNotify 客户端通知提醒事件。
	EventNotify = "notify"
	// EventClearNotifications 清除指定会话通知事件。
	EventClearNotifications = "clearNotifications"
	// EventToast 轻量提示事件。
	EventToast = "toast"
)
