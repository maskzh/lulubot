package store

import (
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store/legacyjson"
)

// 兼容旧 JSON 文件实现的导出别名（A0–A2 期间供 engine / archive / cmd 持续编译使用）。
const (
	// HomeEnvName 自定义数据根目录的环境变量名。
	HomeEnvName = legacyjson.HomeEnvName
	// DefaultRootFolderName 默认数据目录名（位于用户主目录下）。
	DefaultRootFolderName = legacyjson.DefaultRootFolderName
	// RetiredInboxSkillName 已停用的旧内置收件箱技能目录名。
	RetiredInboxSkillName = legacyjson.RetiredInboxSkillName
	// BotsSharedDirName Bot 间共享协作子目录名。
	BotsSharedDirName = legacyjson.BotsSharedDirName
	// ConfigDirName 低频配置子目录名。
	ConfigDirName = legacyjson.ConfigDirName
	// MaxPersistedTasksPerConversation 每个会话活跃任务保留上限。
	MaxPersistedTasksPerConversation = legacyjson.MaxPersistedTasksPerConversation
	// MaxPersistedSurfaces 卡片保留上限。
	MaxPersistedSurfaces = legacyjson.MaxPersistedSurfaces
	// HistoryFileName 被淘汰任务归档文件名。
	HistoryFileName = legacyjson.HistoryFileName
	// ThreadsDirName 非默认话题托管运行目录在数据根目录下的子目录名。
	ThreadsDirName = legacyjson.ThreadsDirName
	// SchemaVersionCurrent 旧 JSON 数据 schema 当前版本。
	SchemaVersionCurrent = legacyjson.SchemaVersionCurrent
	// ProjectsDirName 项目数据子目录名。
	ProjectsDirName = legacyjson.ProjectsDirName
	// ProjectDocsDirName 无外部目录时存放项目文档的子目录名。
	ProjectDocsDirName = legacyjson.ProjectDocsDirName
	// ProjectFilesDirName 项目共享产物目录名。
	ProjectFilesDirName = legacyjson.ProjectFilesDirName
	// BoardEntriesFileName 看板 append-only 消息日志文件名。
	BoardEntriesFileName = legacyjson.BoardEntriesFileName
	// BoardStateFileName 看板状态缓存/元数据文件名。
	BoardStateFileName = legacyjson.BoardStateFileName
	// BoardEntryKindRoot 根任务原始请求条目类型。
	BoardEntryKindRoot = legacyjson.BoardEntryKindRoot
	// BoardEntryKindDispatch Bot 间派单消息条目类型。
	BoardEntryKindDispatch = legacyjson.BoardEntryKindDispatch
	// BoardEntryKindReply Bot 任务回复或补充回复条目类型。
	BoardEntryKindReply = legacyjson.BoardEntryKindReply
	// BoardEntryKindNote 普通说明或拒绝记录条目类型。
	BoardEntryKindNote = legacyjson.BoardEntryKindNote
	// BoardEntryKindCard 历史卡片条目类型。
	BoardEntryKindCard = legacyjson.BoardEntryKindCard
	// BoardEntryKindFeedback 用户反馈条目类型。
	BoardEntryKindFeedback = legacyjson.BoardEntryKindFeedback
	// BoardEntryKindSubagent 异步编码子代理汇报条目类型。
	BoardEntryKindSubagent = legacyjson.BoardEntryKindSubagent
	// BoardEntryKindRead 话题已读水位推进条目类型。
	BoardEntryKindRead = legacyjson.BoardEntryKindRead
	// BoardEntryKindWake 自动唤醒扣次条目类型。
	BoardEntryKindWake = legacyjson.BoardEntryKindWake
	// BoardEntryKindSystem 引擎写入的系统状态/熔断条目类型。
	BoardEntryKindSystem = legacyjson.BoardEntryKindSystem
	// GeneratedContentEntryFileName 生成内容入口文件名。
	GeneratedContentEntryFileName = legacyjson.GeneratedContentEntryFileName
	// GeneratedContentMetaFileName 生成内容元数据文件名。
	GeneratedContentMetaFileName = legacyjson.GeneratedContentMetaFileName
	// GeneratedContentMaxIDLength 生成内容 ID 最大长度。
	GeneratedContentMaxIDLength = legacyjson.GeneratedContentMaxIDLength
	// GeneratedContentMaxPublishBytes 生成内容单次发布字节上限。
	GeneratedContentMaxPublishBytes = legacyjson.GeneratedContentMaxPublishBytes
	// GeneratedContentMaxMediaBytes 生成内容媒体字节上限。
	GeneratedContentMaxMediaBytes = legacyjson.GeneratedContentMaxMediaBytes
	// GeneratedContentMaxFileCount 生成内容文件数上限。
	GeneratedContentMaxFileCount = legacyjson.GeneratedContentMaxFileCount
	// GeneratedContentMaxReadTextBytes 读取文本文件字节上限。
	GeneratedContentMaxReadTextBytes = legacyjson.GeneratedContentMaxReadTextBytes
	// GeneratedContentDirName 生成内容目录名。
	GeneratedContentDirName = legacyjson.GeneratedContentDirName
)

// 兼容旧 JSON 文件实现的错误变量别名。
var (
	// ErrInvalidBoardRootTaskID 非法协作板根任务 ID。
	ErrInvalidBoardRootTaskID = legacyjson.ErrInvalidBoardRootTaskID
	// ErrInvalidGeneratedContentID 生成内容 ID 不合法。
	ErrInvalidGeneratedContentID = legacyjson.ErrInvalidGeneratedContentID
	// ErrInvalidGeneratedContentPath 生成内容资源路径不合法。
	ErrInvalidGeneratedContentPath = legacyjson.ErrInvalidGeneratedContentPath
	// ErrInvalidGeneratedContentKind 生成内容类型不合法。
	ErrInvalidGeneratedContentKind = legacyjson.ErrInvalidGeneratedContentKind
	// ErrMissingGeneratedContentEntryFile 发布网页缺少入口页面。
	ErrMissingGeneratedContentEntryFile = legacyjson.ErrMissingGeneratedContentEntryFile
	// ErrMissingGeneratedContentFile 生成内容缺少文件。
	ErrMissingGeneratedContentFile = legacyjson.ErrMissingGeneratedContentFile
	// ErrGeneratedContentNotFound 找不到生成内容。
	ErrGeneratedContentNotFound = legacyjson.ErrGeneratedContentNotFound
	// ErrGeneratedContentVersionNotFound 生成内容版本不存在。
	ErrGeneratedContentVersionNotFound = legacyjson.ErrGeneratedContentVersionNotFound
	// ErrGeneratedContentLimitExceeded 生成内容超过大小或文件数上限。
	ErrGeneratedContentLimitExceeded = legacyjson.ErrGeneratedContentLimitExceeded
	// ErrGeneratedContentExists 生成内容已存在。
	ErrGeneratedContentExists = legacyjson.ErrGeneratedContentExists
)

// 兼容旧 JSON 文件实现的类型别名。
type (
	// FileStore 旧 JSON 文件存储实现。
	FileStore = legacyjson.FileStore
	// BoardEntry 共享协作板单条消息记录。
	BoardEntry = legacyjson.BoardEntry
	// BoardState 共享协作板持久化元数据。
	BoardState = legacyjson.BoardState
	// SubagentWatch 异步编码子代理追踪记录。
	SubagentWatch = legacyjson.SubagentWatch
	// WatchedSubagentRef 活跃异步子代理及其所属协作板 ID。
	WatchedSubagentRef = legacyjson.WatchedSubagentRef
	// SearchableMessage 可被会话消息搜索命中的单条消息。
	SearchableMessage = legacyjson.SearchableMessage
	// GeneratedContentStore 统一生成内容文件存储。
	GeneratedContentStore = legacyjson.GeneratedContentStore
	// GeneratedContentPublishParams 发布网页生成内容参数。
	GeneratedContentPublishParams = legacyjson.GeneratedContentPublishParams
	// GeneratedContentCreateParams 创建通用生成内容参数。
	GeneratedContentCreateParams = legacyjson.GeneratedContentCreateParams
	// GeneratedContentMediaParams 创建媒体生成内容参数。
	GeneratedContentMediaParams = legacyjson.GeneratedContentMediaParams
)

// ResolveHomeDir 解析数据目录：优先取 LULUBOT_HOME，否则回退为 ~/.lulubot。
func ResolveHomeDir() string { return legacyjson.ResolveHomeDir() }

// NewFileStore 创建指向指定根目录的旧 JSON 文件存储。
func NewFileStore(rootDir string) *legacyjson.FileStore { return legacyjson.NewFileStore(rootDir) }

// ValidateBoardRootTaskID 校验共享板根任务 ID。
func ValidateBoardRootTaskID(rootTaskID string) error {
	return legacyjson.ValidateBoardRootTaskID(rootTaskID)
}

// ValidateProjectID 校验项目 ID。
func ValidateProjectID(projectID string) error { return legacyjson.ValidateProjectID(projectID) }

// NewGeneratedContentStore 创建指定数据根目录下的生成内容存储。
func NewGeneratedContentStore(rootDir string) *legacyjson.GeneratedContentStore {
	return legacyjson.NewGeneratedContentStore(rootDir)
}

// IsValidGeneratedContentID 判断生成内容 ID 是否合法。
func IsValidGeneratedContentID(id string) bool { return legacyjson.IsValidGeneratedContentID(id) }

// IsSafeRelativePath 判断生成内容资源相对路径是否安全。
func IsSafeRelativePath(rel string) bool { return legacyjson.IsSafeRelativePath(rel) }

// GeneratedContentMIMEType 按扩展名推断生成内容 MIME 类型。
func GeneratedContentMIMEType(path string) string { return legacyjson.GeneratedContentMIMEType(path) }

// Store 服务端状态持久化抽象接口（阶段 A 期间保持旧签名，A3 起由引擎切换到 SQLStore 扩展 API）。
type Store interface {
	RootDir() string
	RunDir() string
	LogsDir() string
	UploadsDir() string
	AvatarsDir() string
	ThreadsDir() string
	ProjectsDir() string
	Bootstrap() error
	ResetUploads() error
	Migrate() error
	PruneOrphanedState() error

	LoadBots() []protocol.Bot
	SaveBots(bots []protocol.Bot) error
	UpsertBot(bot protocol.Bot) error
	DeleteBot(id string) error
	EnsureLead() (bool, error)
	SetLead(botID string) error

	LoadThreads() []protocol.Thread
	LoadThreadsChecked() ([]protocol.Thread, error)
	SaveThreads(threads []protocol.Thread) error
	UpsertThread(thread protocol.Thread) error

	LoadProjects() ([]protocol.Project, error)
	SaveProjects(projects []protocol.Project) error
	UpsertProject(project protocol.Project) error
	ProjectDir(projectID string) string
	ProjectDocsDir(projectID string) string
	ProjectFilesDir(projectID string) string
	ProjectBoardPath(projectID string) string
	EnsureProjectDirs(project protocol.Project) error

	LoadAgents() []protocol.ExternalAgent
	SaveAgents(agents []protocol.ExternalAgent) error

	LoadTasks() []protocol.DispatchTask
	LoadTasksChecked() ([]protocol.DispatchTask, error)
	FindTaskByID(conversationID, taskID string) (protocol.DispatchTask, bool)
	UpsertTask(task protocol.DispatchTask) error
	UpdateTask(id string, mutate func(*protocol.DispatchTask) bool) (protocol.DispatchTask, bool, error)
	DeleteTask(id string) error
	LoadTaskHistory(conversationID string, beforeTaskID *string, limit int) protocol.TaskHistoryPage
	LoadSearchableMessages() []SearchableMessage

	LoadSurfaces() []protocol.BotSurface
	SaveSurfaces(surfaces []protocol.BotSurface) error
	UpsertSurface(surface protocol.BotSurface) error
	DismissActiveBlockingSurfaces(predicate func(protocol.BotSurface) bool) (bool, error)

	LoadSchedules() []protocol.BotSchedule
	UpsertSchedule(schedule protocol.BotSchedule) error
	DeleteSchedule(id string) (bool, error)

	LoadReadCursors() (map[string]time.Time, bool)
	SaveReadCursors(cursors map[string]time.Time) error

	LoadServerSettings() protocol.ServerSettings
	SaveServerSettings(settings protocol.ServerSettings) error
	LoadSharedMCPs() []protocol.SharedMCPServer
	SaveSharedMCPs(servers []protocol.SharedMCPServer) error
	ListSharedSkills() []string

	BoardFilePath(rootTaskID string) string
	BoardExists(rootTaskID string) bool
	EnsureBoardDir(rootTaskID string) error
	SubagentDeliverablePath(rootTaskID, subagentID string) string
	AppendBoardEntry(rootTaskID string, entry BoardEntry) (BoardEntry, bool, error)
	AppendSubagentBoardReport(rootTaskID string, entry BoardEntry, mutate func(*BoardState) bool) (bool, bool, error)
	LoadBoardEntries(rootTaskID string) ([]BoardEntry, error)
	LoadBoardState(rootTaskID string) (BoardState, error)
	FindBoardEntryByDedupKey(rootTaskID, dedupKey string) (BoardEntry, bool, error)
	MarkBoardRead(rootTaskID, threadID string, seq int) error
	UpdateBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error)
	UpsertBoardState(rootTaskID string, mutate func(*BoardState) bool) (BoardState, bool, error)
	ListPendingBoardsForThread(threadID string) ([]string, error)
	ListWatchedSubagents() (map[string]WatchedSubagentRef, error)

	GeneratedContentStore() *GeneratedContentStore
}

// 编译期断言：旧 JSON 文件实现满足 Store 接口。
var _ Store = (*legacyjson.FileStore)(nil)

// 编译期断言：SQLStore 满足 Store 接口（A0–A2 期间旧接口签名保持不变）。
var _ Store = (*SQLStore)(nil)
