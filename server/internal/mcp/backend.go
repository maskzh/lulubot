package mcp

import (
	"context"
	"slices"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 会话键、定时任务与记忆默认配置常量。
const (
	// BotIDEnvName 标识当前调用方 Bot ID 的环境变量名。
	BotIDEnvName = "LULUBOT_BOT_ID"
	// SessionKeyEnvName 标识当前话题终端名的环境变量名。
	SessionKeyEnvName = "LULUBOT_SESSION_KEY"
	// SharedMemoryNamespace 所有 Bot 共享的记忆命名空间名。
	SharedMemoryNamespace = "shared"
	// AllMemoryNamespaces 表示全部命名空间的参数值（仅 Lead 可用）。
	AllMemoryNamespaces = "all"
	// DefaultMemoryLimit 记忆搜索与列表的默认返回条数。
	DefaultMemoryLimit = 20
	// DefaultScheduleRotateRuns 独立定时任务后台会话默认轮换轮数。
	DefaultScheduleRotateRuns = 30
	// DefaultSubagentWaitTimeoutSeconds subagent_wait 默认等待超时秒数。
	DefaultSubagentWaitTimeoutSeconds = 180
	// DefaultSubagentWaitTailLines subagent_wait 默认附带的终端尾部行数。
	DefaultSubagentWaitTailLines = 60
	// DefaultSubagentReadLines subagent_read 默认向上读取的历史行数。
	DefaultSubagentReadLines = 120
)

// ToolError MCP 工具执行失败时返回给 Agent 的可读错误。
type ToolError struct {
	Message string
}

// Error 返回工具执行错误信息。
func (e ToolError) Error() string {
	return e.Message
}

// AgentOption 描述可选的外部 Agent 信息（用于生成工具 schema 的 enum 与说明）。
type AgentOption struct {
	ID          string
	Name        string
	IsInstalled bool
}

// ProfileUpdateParams bot_profile_update 工具参数。
type ProfileUpdateParams struct {
	Name         *string
	Summary      *string
	Avatar       *string
	Instructions *string
}

// RenderCardParams render 工具参数（components 已经过 a2ui 规范化与结构校验）。
type RenderCardParams struct {
	SurfaceID  *string
	TaskID     *string
	Title      *string
	Mode       string
	Components []map[string]protocol.A2UIValue
	Data       map[string]protocol.A2UIValue
}

// CreateBotParams bot_create 工具参数（仅 Lead）。
type CreateBotParams struct {
	Name         string
	Summary      *string
	Persona      *string
	AgentID      string
	Instructions *string
	ProjectID    *string
	TemplateBot  *string
}

// UpdateBotParams bot_update 工具参数（仅 Lead）。
type UpdateBotParams struct {
	BotName      string
	NewName      *string
	Summary      *string
	Instructions *string
}

// ProjectCreateParams project_create 工具参数（仅全局 Lead）。
type ProjectCreateParams struct {
	Name string
	Dir  *string
	Lead *string
}

// ProjectUpdateParams project_update 工具参数。
type ProjectUpdateParams struct {
	Project  string
	Name     *string
	Dir      *string
	ClearDir *bool
	Lead     *string
}

// ProjectMemberParams project_invite_member / project_remove_member 工具参数。
type ProjectMemberParams struct {
	Project string
	Bot     string
}

// ProjectArchiveParams project_archive 工具参数。
type ProjectArchiveParams struct {
	Project string
	Confirm bool
}

// ScheduleCreateParams schedule_create 工具参数。
type ScheduleCreateParams struct {
	Name              string
	Prompt            string
	Cron              *string
	DelaySeconds      *int
	FireAt            *string
	SessionMode       *string
	MaxRuns           *int
	SessionRotateRuns *int
	DeliveryThreadID  string
}

// ScheduleListParams schedule_list 工具参数。
type ScheduleListParams struct {
	ID              *string
	IncludeDisabled bool
	IncludePrompt   bool
}

// ScheduleUpdateParams schedule_update 工具参数。
type ScheduleUpdateParams struct {
	ID                string
	Name              *string
	Prompt            *string
	Cron              *string
	FireAt            *string
	Enabled           *bool
	MaxRuns           *int
	SessionRotateRuns *int
	DeliveryThreadID  *string
}

// SubagentStartParams subagent_start 工具参数（含可选 Model、Effort、TaskID 与 Async 字段）。
type SubagentStartParams struct {
	CWD     string
	Task    string
	AgentID *string
	Name    *string
	Model   *string
	Effort  *string
	TaskID  *string
	Async   bool
}

// SubagentWaitParams subagent_wait 工具参数。
type SubagentWaitParams struct {
	ID             *string
	Mode           string
	TimeoutSeconds int
	TailLines      int
}

// MemoryRecord 单条长期记忆记录（与 Swift BotMemory.MemoryRecord 字段对齐）。
type MemoryRecord struct {
	ID        string   `json:"id"`
	Namespace string   `json:"namespace"`
	Title     string   `json:"title"`
	Content   string   `json:"content"`
	Tags      []string `json:"tags"`
	UpdatedAt string   `json:"updatedAt"`
}

// Caller MCP 调用方完整身份：所属 Bot 与当前终端绑定的 (threadId, generation)。
type Caller struct {
	Bot          protocol.Bot
	ThreadID     string
	TerminalName string
	Generation   int
}

// Backend 由 engine 注入的业务执行后端接口，承接协作、定时任务、子代理、交互卡片与 Mac 系统能力调用。
type Backend interface {
	Reply(ctx context.Context, caller Caller, taskID, text, title string, closeThread bool) (string, error)
	Post(ctx context.Context, caller Caller, taskID, text, label string) (string, error)
	UpdateProfile(ctx context.Context, caller Caller, params ProfileUpdateParams) (string, error)
	RenderCard(ctx context.Context, caller Caller, params RenderCardParams) (string, error)

	ListBots(ctx context.Context, caller Caller) (string, error)
	SendBotMessage(ctx context.Context, caller Caller, targetBot, message, parentTaskID, thread string) (string, error)
	CancelBotMessage(ctx context.Context, caller Caller, taskID, reason string) (string, error)
	BoardPost(ctx context.Context, caller Caller, text string) (string, error)
	BoardSnapshot(ctx context.Context, caller Caller) (string, error)

	CreateBot(ctx context.Context, caller Caller, params CreateBotParams) (string, error)
	UpdateBot(ctx context.Context, caller Caller, params UpdateBotParams) (string, error)
	DeleteBot(ctx context.Context, caller Caller, botName string, purgeData bool) (string, error)

	ListProjects(ctx context.Context, caller Caller) (string, error)
	CreateProject(ctx context.Context, caller Caller, params ProjectCreateParams) (string, error)
	UpdateProject(ctx context.Context, caller Caller, params ProjectUpdateParams) (string, error)
	InviteProjectMember(ctx context.Context, caller Caller, params ProjectMemberParams) (string, error)
	RemoveProjectMember(ctx context.Context, caller Caller, params ProjectMemberParams) (string, error)
	ArchiveProject(ctx context.Context, caller Caller, params ProjectArchiveParams) (string, error)

	ScheduleCreate(ctx context.Context, caller Caller, params ScheduleCreateParams) (string, error)
	ScheduleList(ctx context.Context, caller Caller, params ScheduleListParams) (string, error)
	ScheduleUpdate(ctx context.Context, caller Caller, params ScheduleUpdateParams) (string, error)
	ScheduleDelete(ctx context.Context, caller Caller, id string) (string, error)

	SubagentStart(ctx context.Context, caller Caller, params SubagentStartParams) (string, error)
	SubagentModels(ctx context.Context, caller Caller, agentID string) (string, error)
	SubagentList(ctx context.Context, caller Caller, includeFinished bool) (string, error)
	SubagentWait(ctx context.Context, caller Caller, params SubagentWaitParams) (string, error)
	SubagentRead(ctx context.Context, caller Caller, id string, lines int) (string, error)
	SubagentSend(ctx context.Context, caller Caller, id, message string, force bool) (string, error)
	SubagentInterrupt(ctx context.Context, caller Caller, id string) (string, error)
	SubagentStop(ctx context.Context, caller Caller, id string) (string, error)

	InvokeMac(ctx context.Context, req protocol.SystemActionRequest) (string, error)
}

// MemoryBackend 可选的长期记忆后端接口（未配置时 Toolbox 不暴露 bot_memory_* 工具）。
type MemoryBackend interface {
	Search(ctx context.Context, caller protocol.Bot, query string, namespace *string, limit int) ([]MemoryRecord, error)
	List(ctx context.Context, caller protocol.Bot, namespace *string, limit int) ([]MemoryRecord, error)
	Save(ctx context.Context, caller protocol.Bot, title, content string, tags []string, namespace *string) (MemoryRecord, error)
	Update(ctx context.Context, caller protocol.Bot, id string, title, content *string, tags []string) (MemoryRecord, error)
	Delete(ctx context.Context, caller protocol.Bot, id string) error
}

// ToolboxConfig 构造 MCPToolbox 所需的全部依赖配置。
type ToolboxConfig struct {
	Caller                     protocol.Bot
	ThreadID                   string
	TerminalName               string
	Generation                 int
	ThreadKind                 string
	ProjectID                  string
	IsProjectLead              bool
	ProjectMemoryNamespace     string
	ProjectMemoryWritable      bool // 当前项目记忆是否可写（活跃项目为 true，归档/归档中只读）
	Agents                     []AgentOption
	Backend                    Backend
	GeneratedContents          *store.GeneratedContentStore
	GeneratedContentBaseURL    string
	OnGeneratedContentsChanged func()
	Memory                     MemoryBackend
	Providers                  *ProviderRegistry
}

// AllOptionalToolGroups 返回全部允许在 Bot 级别开关的可选工具组（按展示顺序）。
func AllOptionalToolGroups() []string {
	return protocol.AllOptionalToolGroups()
}

// ScheduleSessionAllowedToolGroups 返回定时任务后台会话允许开放的可选工具组白名单
// （排除 schedules 防自我繁殖、cards 防无人响应阻塞、collaboration 防互相触发、subagents 防归属错位）。
func ScheduleSessionAllowedToolGroups() []string {
	return []string{
		protocol.ToolGroupArtifacts,
		protocol.ToolGroupMemory,
		protocol.ToolGroupAppleServices,
	}
}

// ToolGroupTitle 返回工具组的中文展示名称（用于未开启拦截提示）。
func ToolGroupTitle(group string) string {
	switch group {
	case protocol.ToolGroupCore:
		return "核心通信"
	case protocol.ToolGroupCards:
		return "交互卡片"
	case protocol.ToolGroupArtifacts:
		return "生成网页"
	case protocol.ToolGroupCollaboration:
		return "Bot 协作"
	case protocol.ToolGroupSchedules:
		return "定时任务"
	case protocol.ToolGroupSubagents:
		return "编码子代理"
	case protocol.ToolGroupMemory:
		return "记忆"
	case protocol.ToolGroupAppleServices:
		return "苹果服务"
	case protocol.ToolGroupMagpieImage:
		return "生成图片"
	case protocol.ToolGroupMagpieVideo:
		return "生成视频"
	case protocol.ToolGroupMagpieSearch:
		return "搜索"
	default:
		return group
	}
}

// IsToolGroupEnabled 判断某个工具组是否对给定 Bot 开启（core 始终开启）。
func IsToolGroupEnabled(bot protocol.Bot, group string) bool {
	if group == protocol.ToolGroupCore {
		return true
	}
	return !slices.Contains(bot.DisabledToolGroups, group)
}

// EffectiveCaller 按话题种类计算 MCP 调用方工具权限：
// 定时任务话题按白名单与 Bot 自身开关取交集，其余话题保持 Bot 自身配置。
func EffectiveCaller(bot protocol.Bot, threadKind string) protocol.Bot {
	if threadKind != protocol.ThreadKindSchedule {
		return bot
	}
	allowed := ScheduleSessionAllowedToolGroups()
	disabled := append([]string{}, bot.DisabledToolGroups...)
	for _, group := range AllOptionalToolGroups() {
		if !slices.Contains(allowed, group) && !slices.Contains(disabled, group) {
			disabled = append(disabled, group)
		}
	}
	slices.Sort(disabled)
	bot.DisabledToolGroups = disabled
	return bot
}

// FormatMemoryRecords 将记忆列表格式化为给 Agent 阅读的文本（与 Swift BotMemory.format 一致）。
func FormatMemoryRecords(records []MemoryRecord) string {
	if len(records) == 0 {
		return "没有找到记忆"
	}
	lines := make([]string, 0, len(records))
	for _, rec := range records {
		tagsText := ""
		if len(rec.Tags) > 0 {
			tagsText = "，标签 " + strings.Join(rec.Tags, "、")
		}
		lines = append(lines, "- ["+rec.ID+"] "+rec.Title+"（"+rec.Namespace+tagsText+"）\n  "+rec.Content)
	}
	return strings.Join(lines, "\n")
}
