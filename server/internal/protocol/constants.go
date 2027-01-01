package protocol

// 线协议核心参数常量。
const (
	// Version 当前线协议版本号（Protocol v16）。
	Version = 16
	// DefaultPort 远程 WebSocket 与同端口 HTTP 服务的默认监听端口。
	DefaultPort = 7788
	// HistoryLimitPerConversation 单会话推给客户端的最近任务窗口条数上限。
	HistoryLimitPerConversation = 50
	// HistoryPageSize 每次加载更早历史任务的默认分页条数。
	HistoryPageSize = 50
	// MaxHistoryPageMultiplier 单次 taskHistory 请求允许的最大页数倍数。
	MaxHistoryPageMultiplier = 4
	// SearchMessagesDefaultLimit 会话消息搜索默认返回的命中条数上限。
	SearchMessagesDefaultLimit = 50
	// SearchMessagesMaxLimit 会话消息搜索单次返回的命中条数上限。
	SearchMessagesMaxLimit = 200
	// MaxFrameSize 单帧最大字节数（64 MiB）。
	MaxFrameSize = 64 << 20
	// FileChunkSize 远程分块读写文件的单块字节上限（4 MiB）。
	FileChunkSize = 4 << 20
	// WebSocketPath 远程 WebSocket 握手路径。
	WebSocketPath = "/v1"
	// ArtifactHTTPPrefix 同端口制品的统一 HTTP 挂载路径前缀。
	ArtifactHTTPPrefix = "/artifacts/"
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

// 会话消息搜索命中的消息角色与类型常量。
const (
	// MessageRoleUser 用户发送的消息。
	MessageRoleUser = "user"
	// MessageRoleBot Bot 回复的消息。
	MessageRoleBot = "bot"
	// MessageKindPrompt 用户发起任务的原始消息。
	MessageKindPrompt = "prompt"
	// MessageKindFollowUp 任务进行中用户的追发消息。
	MessageKindFollowUp = "followup"
	// MessageKindPost Bot 带 task_id 的过程说明消息。
	MessageKindPost = "post"
	// MessageKindReply Bot 的正式回复。
	MessageKindReply = "reply"
)

// 语音转文字提供商常量（ServerSettings.SpeechToTextProvider）。
const (
	// SpeechProviderDeepSeek DeepSeek 语音识别（默认提供商）。
	SpeechProviderDeepSeek = "deepseek"
	// SpeechProviderMagpie Magpie 网关语音转文字接口。
	SpeechProviderMagpie = "magpie"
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
	// MethodSearchMessages 按关键词搜索会话消息（含历史会话归档）方法。
	MethodSearchMessages = "searchMessages"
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
	// MethodSetConversationPinned 设置会话置顶状态方法。
	MethodSetConversationPinned = "setConversationPinned"
	// MethodStopServer 仅退出当前服务端进程方法。
	MethodStopServer = "stopServer"
	// MethodShutdown 彻底关闭服务端及托管运行时方法。
	MethodShutdown = "shutdown"
)

// M2 与 M3 阶段规划的请求方法名常量（M1 统一返回 not_implemented）。
const (
	// MethodRefreshBotStates 刷新所有 Bot 运行态方法。
	MethodRefreshBotStates = "refreshBotStates"
	// MethodUpdateServerSettings 更新服务端设置方法。
	MethodUpdateServerSettings = "updateServerSettings"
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
	// MethodStopSubagent 停止子代理终端方法。
	MethodStopSubagent = "stopSubagent"
	// MethodTailnetStatus 查询内置 Tailscale 节点状态方法。
	MethodTailnetStatus = "tailnetStatus"
	// MethodTailnetLogout 退出内置 Tailscale 节点登录方法。
	MethodTailnetLogout = "tailnetLogout"
	// MethodTailnetPeers 查询 tailnet 其他设备列表方法。
	MethodTailnetPeers = "tailnetPeers"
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
	// MethodCreateThread 在指定 Bot 下新建会话方法。
	MethodCreateThread = "createThread"
	// MethodCloseThread 关闭指定会话方法。
	MethodCloseThread = "closeThread"
	// MethodRenameThread 重命名指定会话方法。
	MethodRenameThread = "renameThread"
	// MethodReopenThread 重新打开已关闭会话方法。
	MethodReopenThread = "reopenThread"
	// MethodListClosedThreads 分页列出项目已关闭会话方法。
	MethodListClosedThreads = "listClosedThreads"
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
	// MethodUpdateClientPresence 上报客户端前后台活跃与聚焦会话状态方法。
	MethodUpdateClientPresence = "updateClientPresence"
	// MethodTestBarkPush 发送 Bark 测试推送方法。
	MethodTestBarkPush = "testBarkPush"
	// MethodDeleteArtifact 删除指定制品方法。
	MethodDeleteArtifact = "deleteArtifact"
	// MethodSaveArtifactCover 保存网页制品封面快照方法。
	MethodSaveArtifactCover = "saveArtifactCover"
	// MethodCreateProject 新建项目方法。
	MethodCreateProject = "createProject"
	// MethodUpdateProject 更新项目属性方法。
	MethodUpdateProject = "updateProject"
	// MethodInviteProjectMember 邀请长期角色加入项目方法。
	MethodInviteProjectMember = "inviteProjectMember"
	// MethodRemoveProjectMember 移除项目受邀成员方法。
	MethodRemoveProjectMember = "removeProjectMember"
	// MethodArchiveProject 预检并确认归档项目方法。
	MethodArchiveProject = "archiveProject"
	// MethodDeleteProject 完整删除项目方法（未归档的先归档再删除）。
	MethodDeleteProject = "deleteProject"
)

// 客户端平台标识常量（用于 updateClientPresence 上报与 Bark 智能抑制）。
const (
	// ClientPlatformMacOS macOS 桌面端平台标识。
	ClientPlatformMacOS = "macos"
	// ClientPlatformIOS iOS 移动端平台标识。
	ClientPlatformIOS = "ios"
)

// 服务端推送事件名常量。
const (
	// EventBots 全量 Bot 列表替换事件。
	EventBots = "bots"
	// EventAgents 全量外部 Agent 列表替换事件。
	EventAgents = "agents"
	// EventInstalledAgents 已安装 Agent ID 列表替换事件。
	EventInstalledAgents = "installedAgents"
	// EventThreads 会话列表增量变更事件（upserted / removedIds）。
	EventThreads = "threads"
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
	// EventThreadStatuses 各会话运行态字典替换事件。
	EventThreadStatuses = "threadStatuses"
	// EventSessionTitles 各会话标题字典替换事件。
	EventSessionTitles = "sessionTitles"
	// EventThreadActivities 各会话实时过程活动字典替换事件。
	EventThreadActivities = "threadActivities"
	// EventSubagents 各会话子代理列表替换事件。
	EventSubagents = "subagents"
	// EventIMStatuses 各 Bot IM 渠道连接状态列表替换事件。
	EventIMStatuses = "imStatuses"
	// EventServerSettings 服务端设置替换事件。
	EventServerSettings = "serverSettings"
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
	// EventAgentModels 各外部 Agent 可选模型目录替换事件。
	EventAgentModels = "agentModels"
	// EventBotUsages 各 Bot 配额用量替换事件。
	EventBotUsages = "botUsages"
	// EventNotify 客户端通知提醒事件。
	EventNotify = "notify"
	// EventClearNotifications 清除指定会话通知事件。
	EventClearNotifications = "clearNotifications"
	// EventToast 轻量提示事件。
	EventToast = "toast"
	// EventArtifacts 全量制品列表替换事件。
	EventArtifacts = "artifacts"
	// EventProjects 显式项目列表与看板摘要替换事件。
	EventProjects = "projects"
)
