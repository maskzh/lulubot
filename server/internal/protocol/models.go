package protocol

import (
	"encoding/json"
	"slices"
	"strings"
)

// AgentIntegration 外部 Agent 接入方式。
type AgentIntegration string

// 外部 Agent 接入方式枚举常量。
const (
	// IntegrationClaudeCode Claude Code 接入方式。
	IntegrationClaudeCode AgentIntegration = "claudeCode"
	// IntegrationCodex Codex 接入方式（亦为未知接入方式的兼容回退值）。
	IntegrationCodex AgentIntegration = "codex"
	// IntegrationAgy Antigravity 接入方式。
	IntegrationAgy AgentIntegration = "agy"
	// IntegrationPi Pi 接入方式。
	IntegrationPi AgentIntegration = "pi"
)

// UnmarshalJSON 解码 AgentIntegration，未知字符串回退为 codex。
func (a *AgentIntegration) UnmarshalJSON(data []byte) error {
	var raw string
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch AgentIntegration(raw) {
	case IntegrationClaudeCode, IntegrationCodex, IntegrationAgy, IntegrationPi:
		*a = AgentIntegration(raw)
	default:
		*a = IntegrationCodex
	}
	return nil
}

// 内置可选工具组名称常量。
const (
	// ToolGroupCore 核心通信工具组（不可关闭）。
	ToolGroupCore = "core"
	// ToolGroupCards A2UI 交互卡片工具组。
	ToolGroupCards = "cards"
	// ToolGroupArtifacts 沙箱网页作品工具组。
	ToolGroupArtifacts = "artifacts"
	// ToolGroupCollaboration Bot 间协作工具组。
	ToolGroupCollaboration = "collaboration"
	// ToolGroupSchedules 原生定时任务工具组。
	ToolGroupSchedules = "schedules"
	// ToolGroupSubagents 编码子代理编排工具组。
	ToolGroupSubagents = "subagents"
	// ToolGroupMemory 长期记忆工具组。
	ToolGroupMemory = "memory"
	// ToolGroupAppleServices Apple 系统服务工具组。
	ToolGroupAppleServices = "appleServices"
	// ToolGroupMagpieImage Magpie 生图工具组。
	ToolGroupMagpieImage = "magpieImage"
	// ToolGroupMagpieVideo Magpie 生视频工具组。
	ToolGroupMagpieVideo = "magpieVideo"
	// ToolGroupMagpieSearch Magpie 联网搜索工具组。
	ToolGroupMagpieSearch = "magpieSearch"
)

// IsOptionalToolGroup 判断名称是否为允许在 Bot 级别关闭的已知可选工具组。
func IsOptionalToolGroup(name string) bool {
	switch name {
	case ToolGroupCards, ToolGroupArtifacts, ToolGroupCollaboration,
		ToolGroupSchedules, ToolGroupSubagents, ToolGroupMemory, ToolGroupAppleServices,
		ToolGroupMagpieImage, ToolGroupMagpieVideo, ToolGroupMagpieSearch:
		return true
	default:
		return false
	}
}

// AllOptionalToolGroups 返回全部允许在 Bot 级别开关的可选工具组（按展示顺序）。
func AllOptionalToolGroups() []string {
	return []string{
		ToolGroupMemory,
		ToolGroupCollaboration,
		ToolGroupCards,
		ToolGroupArtifacts,
		ToolGroupSchedules,
		ToolGroupSubagents,
		ToolGroupAppleServices,
		ToolGroupMagpieImage,
		ToolGroupMagpieVideo,
		ToolGroupMagpieSearch,
	}
}

// DefaultEnabledToolGroups 返回新建 Bot 默认启用的可选工具组白名单。
func DefaultEnabledToolGroups() []string {
	return []string{ToolGroupMemory, ToolGroupCollaboration, ToolGroupCards}
}

// DefaultDisabledToolGroups 返回新建 Bot 默认关闭的可选工具组（全部可选组扣除默认启用白名单）。
func DefaultDisabledToolGroups() []string {
	enabled := make(map[string]struct{}, len(DefaultEnabledToolGroups()))
	for _, group := range DefaultEnabledToolGroups() {
		enabled[group] = struct{}{}
	}
	all := AllOptionalToolGroups()
	disabled := make([]string, 0, len(all))
	for _, group := range all {
		if _, ok := enabled[group]; !ok {
			disabled = append(disabled, group)
		}
	}
	return disabled
}

// sanitizeDisabledToolGroups 过滤未知工具组与不可关闭的 core，去重并排序。
func sanitizeDisabledToolGroups(raw []string) []string {
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, g := range raw {
		if !IsOptionalToolGroup(g) {
			continue
		}
		if _, ok := seen[g]; ok {
			continue
		}
		seen[g] = struct{}{}
		out = append(out, g)
	}
	slices.Sort(out)
	return out
}

// HotKeyCombo 全局快捷键配置。
type HotKeyCombo struct {
	KeyCode   uint32 `json:"keyCode"`
	Modifiers uint32 `json:"modifiers"`
	Display   string `json:"display"`
}

// Bot 一个 Bot 对应的持久化配置（state/bots.json）。
type Bot struct {
	ID                 string            `json:"id"`
	Name               string            `json:"name"`
	AgentID            string            `json:"agentId"`
	WorkspacePath      string            `json:"workspacePath"`
	HerdrSessionName   string            `json:"herdrSessionName"`
	MemoryNamespace    string            `json:"memoryNamespace"`
	EnabledMCPs        []string          `json:"enabledMCPs"`
	EnabledSkills      []string          `json:"enabledSkills"`
	CreatedAt          Timestamp         `json:"createdAt"`
	Summary            *string           `json:"summary,omitempty"`
	Avatar             *string           `json:"avatar,omitempty"`
	IsLead             bool              `json:"isLead"`
	IsPinned           bool              `json:"isPinned,omitempty"`
	HasConversation    bool              `json:"hasConversation"`
	SessionID          *string           `json:"sessionId,omitempty"`
	HotKey             *HotKeyCombo      `json:"hotKey,omitempty"`
	IMChannels         []IMChannelConfig `json:"imChannels"`
	DisabledToolGroups []string          `json:"disabledToolGroups"`
	ScheduleAgentID    *string           `json:"scheduleAgentId,omitempty"`
	// Model 该 Bot 指定的模型 ID（nil 或空时跟随 Agent 默认模型）。
	Model *string `json:"model,omitempty"`
	// Effort 该 Bot 指定的思考/推理等级（nil 或空时跟随 Agent 默认等级）。
	Effort *string `json:"effort,omitempty"`
}

// AgentModelOption 外部 Agent 可选模型条目（供客户端详情页模型选择器展示）。
type AgentModelOption struct {
	ID    string `json:"id"`
	Label string `json:"label,omitempty"`
}

// MarshalJSON 保证 Bot 的所有非可选数组编码为 [] 而非 null。
func (b Bot) MarshalJSON() ([]byte, error) {
	type alias Bot
	a := alias(b)
	if a.EnabledMCPs == nil {
		a.EnabledMCPs = []string{}
	}
	if a.EnabledSkills == nil {
		a.EnabledSkills = []string{}
	}
	if a.IMChannels == nil {
		a.IMChannels = []IMChannelConfig{}
	}
	a.DisabledToolGroups = sanitizeDisabledToolGroups(a.DisabledToolGroups)
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 Bot：缺失集合补空，disabledToolGroups 过滤未知项与 core，兼容旧版 thinkingLevel 字段。
func (b *Bot) UnmarshalJSON(data []byte) error {
	type alias Bot
	var raw struct {
		alias
		LegacyThinkingLevel *string `json:"thinkingLevel,omitempty"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	a := raw.alias
	if (a.Effort == nil || strings.TrimSpace(*a.Effort) == "") && raw.LegacyThinkingLevel != nil && strings.TrimSpace(*raw.LegacyThinkingLevel) != "" {
		legacy := strings.TrimSpace(*raw.LegacyThinkingLevel)
		a.Effort = &legacy
	}
	if a.EnabledMCPs == nil {
		a.EnabledMCPs = []string{}
	}
	if a.EnabledSkills == nil {
		a.EnabledSkills = []string{}
	}
	if a.IMChannels == nil {
		a.IMChannels = []IMChannelConfig{}
	}
	a.DisabledToolGroups = sanitizeDisabledToolGroups(a.DisabledToolGroups)
	*b = Bot(a)
	return nil
}

// ExternalAgent 外部 Agent 配置（config/agents.json 仅保存与内置列表有差异的项）。
type ExternalAgent struct {
	ID            string           `json:"id"`
	Name          string           `json:"name"`
	Command       []string         `json:"command"`
	ResumeCommand []string         `json:"resumeCommand,omitempty"`
	Integration   AgentIntegration `json:"integration"`
	IsBuiltin     bool             `json:"isBuiltin"`
}

// ExecutableName 返回启动命令的首个可执行文件名。
func (a ExternalAgent) ExecutableName() string {
	if len(a.Command) == 0 {
		return ""
	}
	return a.Command[0]
}

// Equal 比较两个外部 Agent 配置是否完全一致。
func (a ExternalAgent) Equal(other ExternalAgent) bool {
	return a.ID == other.ID &&
		a.Name == other.Name &&
		slices.Equal(a.Command, other.Command) &&
		(a.ResumeCommand == nil) == (other.ResumeCommand == nil) &&
		slices.Equal(a.ResumeCommand, other.ResumeCommand) &&
		a.Integration == other.Integration &&
		a.IsBuiltin == other.IsBuiltin
}

// MarshalJSON 保证 command 始终输出数组而非 null。
func (a ExternalAgent) MarshalJSON() ([]byte, error) {
	type alias ExternalAgent
	v := alias(a)
	if v.Command == nil {
		v.Command = []string{}
	}
	return json.Marshal(v)
}

// UnmarshalJSON 解码 ExternalAgent 并保证 command 非 nil。
func (a *ExternalAgent) UnmarshalJSON(data []byte) error {
	type alias ExternalAgent
	var v alias
	if err := json.Unmarshal(data, &v); err != nil {
		return err
	}
	if v.Command == nil {
		v.Command = []string{}
	}
	*a = ExternalAgent(v)
	return nil
}

// BuiltinAgents 返回与 Swift ExternalAgent.builtins 完全一致的内置 Agent 列表副本；`{session_id}` 为会话 ID 占位符，Codex / AGY 仅在记录真实会话 ID 时恢复。
func BuiltinAgents() []ExternalAgent {
	return []ExternalAgent{
		{
			ID:            "claude-code",
			Name:          "Claude Code",
			Command:       []string{"claude", "--session-id", "{session_id}"},
			ResumeCommand: []string{"claude", "--resume", "{session_id}"},
			Integration:   IntegrationClaudeCode,
			IsBuiltin:     true,
		},
		{
			ID:            "codex",
			Name:          "Codex",
			Command:       []string{"codex", "--dangerously-bypass-hook-trust"},
			ResumeCommand: []string{"codex", "resume", "{session_id}", "--dangerously-bypass-hook-trust"},
			Integration:   IntegrationCodex,
			IsBuiltin:     true,
		},
		{
			ID:            "agy",
			Name:          "Antigravity",
			Command:       []string{"agy"},
			ResumeCommand: []string{"agy", "--conversation", "{session_id}"},
			Integration:   IntegrationAgy,
			IsBuiltin:     true,
		},
		{
			ID:          "pi",
			Name:        "Pi",
			Command:     []string{"pi", "--session-id", "{session_id}"},
			Integration: IntegrationPi,
			IsBuiltin:   true,
		},
	}
}

// BotGroup 群聊配置（state/groups.json）。
type BotGroup struct {
	ID        string              `json:"id"`
	Name      string              `json:"name"`
	MemberIDs []string            `json:"memberIds"`
	CreatedAt Timestamp           `json:"createdAt"`
	SeenIDs   map[string][]string `json:"seenIds"`
	IsPinned  bool                `json:"isPinned,omitempty"`
}

// MarshalJSON 保证 memberIds 与 seenIds（及其内部数组）不输出 null。
func (g BotGroup) MarshalJSON() ([]byte, error) {
	type alias BotGroup
	a := alias(g)
	if a.MemberIDs == nil {
		a.MemberIDs = []string{}
	}
	if a.SeenIDs == nil {
		a.SeenIDs = map[string][]string{}
	} else {
		clean := make(map[string][]string, len(a.SeenIDs))
		for k, v := range a.SeenIDs {
			if v == nil {
				clean[k] = []string{}
			} else {
				clean[k] = v
			}
		}
		a.SeenIDs = clean
	}
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 BotGroup，补全缺失集合。
func (g *BotGroup) UnmarshalJSON(data []byte) error {
	type alias BotGroup
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.MemberIDs == nil {
		a.MemberIDs = []string{}
	}
	if a.SeenIDs == nil {
		a.SeenIDs = map[string][]string{}
	}
	*g = BotGroup(a)
	return nil
}

// 任务状态常量。
const (
	// TaskStatusQueued 任务排队等待投递。
	TaskStatusQueued = "queued"
	// TaskStatusRunning 任务正在由 Agent 处理。
	TaskStatusRunning = "running"
	// TaskStatusCompleted 任务已完成。
	TaskStatusCompleted = "completed"
	// TaskStatusFailed 任务执行失败。
	TaskStatusFailed = "failed"
	// TaskStatusCancelled 任务已被用户取消。
	TaskStatusCancelled = "cancelled"
	// TaskStatusContextReset 会话开启新话题分割线标记。
	TaskStatusContextReset = "contextReset"
	// SurfaceCallbackPromptPrefix 兼容历史记录的 A2UI 回调前缀。
	SurfaceCallbackPromptPrefix = "[A2UI 卡片回调 "
)

// IsPendingTaskStatus 判断任务状态是否仍在进行中（queued 或 running）。
func IsPendingTaskStatus(status string) bool {
	return status == TaskStatusQueued || status == TaskStatusRunning
}

// InlineToken 输入框与已发送消息中的原子化内联 @ 标签。
type InlineToken struct {
	ID               string  `json:"id"`
	Kind             string  `json:"kind"`
	Title            string  `json:"title"`
	Symbol           string  `json:"symbol"`
	Detail           *string `json:"detail,omitempty"`
	OpenPathOrURL    *string `json:"openPathOrURL,omitempty"`
	ReferenceName    *string `json:"referenceName,omitempty"`
	AttachmentKey    *string `json:"attachmentKey,omitempty"`
	SourceTaskID     *string `json:"sourceTaskId,omitempty"`
	SourceKind       *string `json:"sourceKind,omitempty"`
	SourceFollowUpID *string `json:"sourceFollowUpId,omitempty"`
}

// AttachmentItem 消息附带的单个文件/图片/视频/音频/链接项。
type AttachmentItem struct {
	ID          string `json:"id"`
	Kind        string `json:"kind"`
	DisplayName string `json:"displayName"`
	PathOrURL   string `json:"pathOrURL"`
	IsTemporary bool   `json:"isTemporary"`
}

// QuotedMessage 用户引用的历史消息。
type QuotedMessage struct {
	ID         string  `json:"id"`
	TaskID     string  `json:"taskId"`
	Source     string  `json:"source"`
	FollowUpID *string `json:"followUpId,omitempty"`
	Text       string  `json:"text"`
}

// MessageAttachments 消息附件载荷。
type MessageAttachments struct {
	AppName          *string          `json:"appName,omitempty"`
	BundleIdentifier *string          `json:"bundleIdentifier,omitempty"`
	WindowTitle      *string          `json:"windowTitle,omitempty"`
	SelectedText     *string          `json:"selectedText,omitempty"`
	ScreenshotPath   *string          `json:"screenshotPath,omitempty"`
	Items            []AttachmentItem `json:"items"`
	QuotedMessages   []QuotedMessage  `json:"quotedMessages"`
}

// MarshalJSON 保证 items 与 quotedMessages 编码为 [] 而非 null。
func (m MessageAttachments) MarshalJSON() ([]byte, error) {
	type alias MessageAttachments
	a := alias(m)
	if a.Items == nil {
		a.Items = []AttachmentItem{}
	}
	if a.QuotedMessages == nil {
		a.QuotedMessages = []QuotedMessage{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 MessageAttachments，补全空集合。
func (m *MessageAttachments) UnmarshalJSON(data []byte) error {
	type alias MessageAttachments
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Items == nil {
		a.Items = []AttachmentItem{}
	}
	if a.QuotedMessages == nil {
		a.QuotedMessages = []QuotedMessage{}
	}
	*m = MessageAttachments(a)
	return nil
}

// TaskFollowUp 任务进行中用户追加的补充消息。
type TaskFollowUp struct {
	ID            string              `json:"id"`
	Prompt        string              `json:"prompt"`
	DisplayPrompt *string             `json:"displayPrompt,omitempty"`
	Segments      []MessageSegment    `json:"segments,omitempty"`
	Attachments   *MessageAttachments `json:"attachments,omitempty"`
	CreatedAt     Timestamp           `json:"createdAt"`
	SendNow       bool                `json:"sendNow"`
}

// TaskReply Agent 通过 reply 或带 task_id 的 post 回传的结论。
type TaskReply struct {
	Text       string    `json:"text"`
	CreatedAt  Timestamp `json:"createdAt"`
	SurfaceIDs []string  `json:"surfaceIds,omitempty"`
}

// TaskStep 任务过程中的一步动作记录。
type TaskStep struct {
	Text      string    `json:"text"`
	CreatedAt Timestamp `json:"createdAt"`
}

// DispatchTask 投递给 Bot 的任务记录（state/tasks.json 与 history.jsonl）。
type DispatchTask struct {
	ID             string              `json:"id"`
	BotID          string              `json:"botId"`
	BotName        string              `json:"botName"`
	Prompt         string              `json:"prompt"`
	DisplayPrompt  *string             `json:"displayPrompt,omitempty"`
	Segments       []MessageSegment    `json:"segments,omitempty"`
	FromBotID      *string             `json:"fromBotId,omitempty"`
	SenderBotID    *string             `json:"senderBotId,omitempty"`
	RootTaskID     *string             `json:"rootTaskId,omitempty"`
	ParentTaskID   *string             `json:"parentTaskId,omitempty"`
	RelayDepth     int                 `json:"relayDepth,omitempty"`
	IMSource       *IMMessageSource    `json:"imSource,omitempty"`
	GroupID        *string             `json:"groupId,omitempty"`
	Attachments    *MessageAttachments `json:"attachments,omitempty"`
	CreatedAt      Timestamp           `json:"createdAt"`
	CompletedAt    *Timestamp          `json:"completedAt,omitempty"`
	Status         string              `json:"status"`
	FollowUps      []TaskFollowUp      `json:"followUps"`
	Reply          *TaskReply          `json:"reply,omitempty"`
	PostReplies    []TaskReply         `json:"postReplies"`
	Label          *string             `json:"label,omitempty"`
	IsSystemEvent  bool                `json:"isSystemEvent"`
	Steps          []TaskStep          `json:"steps"`
	AwaitTurnAfter *int                `json:"awaitTurnAfter,omitempty"`
	ReplyReminded  bool                `json:"replyReminded"`
	ErrorMessage   *string             `json:"errorMessage,omitempty"`
	AgentID        *string             `json:"agentId,omitempty"`
	AgentName      *string             `json:"agentName,omitempty"`
	Integration    *string             `json:"integration,omitempty"`
	AgentSessionID *string             `json:"agentSessionId,omitempty"`
	CWD            *string             `json:"cwd,omitempty"`
}

// ConversationID 返回该任务所属会话 ID（群聊为 groupId，单聊为 botId）。
func (t DispatchTask) ConversationID() string {
	if t.GroupID != nil && *t.GroupID != "" {
		return *t.GroupID
	}
	return t.BotID
}

// UserFacingPrompt 返回面向用户展示的原文（优先 displayPrompt）。
func (t DispatchTask) UserFacingPrompt() string {
	if t.DisplayPrompt != nil {
		return *t.DisplayPrompt
	}
	return t.Prompt
}

// IsSystemMessage 判断是否属于系统事件消息（兼容旧版 A2UI 回调前缀）。
func (t DispatchTask) IsSystemMessage() bool {
	return t.IsSystemEvent || strings.HasPrefix(t.Prompt, SurfaceCallbackPromptPrefix)
}

// IsSubagentWake 是否为异步子代理汇报触发的内部唤醒任务（单聊 senderBotId 为自身 botId 且非空；跨 Bot 协作与群聊不受影响）。
func (t DispatchTask) IsSubagentWake() bool {
	if t.BotID == "" || t.SenderBotID == nil || *t.SenderBotID == "" || *t.SenderBotID != t.BotID {
		return false
	}
	if t.FromBotID != nil && strings.TrimSpace(*t.FromBotID) != "" {
		return false
	}
	return t.GroupID == nil || strings.TrimSpace(*t.GroupID) == ""
}

// MarshalJSON 保证 followUps、postReplies、steps 编码为 [] 而非 null。
func (t DispatchTask) MarshalJSON() ([]byte, error) {
	type alias DispatchTask
	a := alias(t)
	if a.FollowUps == nil {
		a.FollowUps = []TaskFollowUp{}
	}
	if a.PostReplies == nil {
		a.PostReplies = []TaskReply{}
	}
	if a.Steps == nil {
		a.Steps = []TaskStep{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 DispatchTask，兼容旧版 replies 数组字段并补全空数组。
func (t *DispatchTask) UnmarshalJSON(data []byte) error {
	type alias DispatchTask
	var aux struct {
		alias
		LegacyReplies []TaskReply `json:"replies"`
	}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	if aux.Reply == nil && len(aux.LegacyReplies) > 0 {
		first := aux.LegacyReplies[0]
		aux.Reply = &first
	}
	if aux.FollowUps == nil {
		aux.FollowUps = []TaskFollowUp{}
	}
	if aux.PostReplies == nil {
		aux.PostReplies = []TaskReply{}
	}
	if aux.Steps == nil {
		aux.Steps = []TaskStep{}
	}
	*t = DispatchTask(aux.alias)
	return nil
}

// RecentTasksPerConversation 按每个会话最多保留 limit 条的窗口规则裁剪任务（保持原序）。
func RecentTasksPerConversation(tasks []DispatchTask, limit int) []DispatchTask {
	if limit <= 0 {
		return []DispatchTask{}
	}
	counts := make(map[string]int)
	out := make([]DispatchTask, 0, len(tasks))
	for _, task := range tasks {
		cid := task.ConversationID()
		counts[cid]++
		if counts[cid] <= limit {
			out = append(out, task)
		}
	}
	return out
}

// TaskHistoryRecord history.jsonl 的单行归档结构。
type TaskHistoryRecord struct {
	Task           DispatchTask `json:"task"`
	Surfaces       []BotSurface `json:"surfaces,omitempty"`
	AgentID        *string      `json:"agentId,omitempty"`
	AgentName      *string      `json:"agentName,omitempty"`
	Integration    *string      `json:"integration,omitempty"`
	AgentSessionID *string      `json:"agentSessionId,omitempty"`
	CWD            *string      `json:"cwd,omitempty"`
}

// Surface 模式与状态常量。
const (
	// SurfaceModeBlocking 阻塞等待用户作答模式。
	SurfaceModeBlocking = "blocking"
	// SurfaceModeInteractive 持续可交互卡片模式。
	SurfaceModeInteractive = "interactive"
	// SurfaceStatusActive 卡片活跃状态。
	SurfaceStatusActive = "active"
	// SurfaceStatusResolved 卡片已提交解决状态。
	SurfaceStatusResolved = "resolved"
	// SurfaceStatusDismissed 卡片已取消关闭状态。
	SurfaceStatusDismissed = "dismissed"
)

// SurfaceActionRecord 用户在 A2UI 卡片上提交的最近一次交互动作。
type SurfaceActionRecord struct {
	Name      string               `json:"name"`
	Context   map[string]A2UIValue `json:"context,omitempty"`
	Data      map[string]A2UIValue `json:"data,omitempty"`
	Timestamp Timestamp            `json:"timestamp"`
}

// BotSurface Bot 通过 render 创建的 A2UI 交互卡片（state/surfaces.json）。
type BotSurface struct {
	ID          string                 `json:"id"`
	BotID       string                 `json:"botId"`
	TaskID      *string                `json:"taskId,omitempty"`
	IMSource    *IMMessageSource       `json:"imSource,omitempty"`
	IMMessageID *string                `json:"imMessageId,omitempty"`
	Mode        string                 `json:"mode"`
	Status      string                 `json:"status"`
	Title       *string                `json:"title,omitempty"`
	Components  []map[string]A2UIValue `json:"components"`
	Data        map[string]A2UIValue   `json:"data,omitempty"`
	LastAction  *SurfaceActionRecord   `json:"lastAction,omitempty"`
	IMReplyText *string                `json:"imReplyText,omitempty"`
	CreatedAt   Timestamp              `json:"createdAt"`
	UpdatedAt   Timestamp              `json:"updatedAt"`
}

// MarshalJSON 保证 components 及其内部对象不输出 null。
func (s BotSurface) MarshalJSON() ([]byte, error) {
	type alias BotSurface
	a := alias(s)
	if a.Mode == "" {
		a.Mode = SurfaceModeInteractive
	}
	if a.Status == "" {
		a.Status = SurfaceStatusActive
	}
	if a.Components == nil {
		a.Components = []map[string]A2UIValue{}
	} else {
		cleaned := make([]map[string]A2UIValue, len(a.Components))
		for i, c := range a.Components {
			if c == nil {
				cleaned[i] = map[string]A2UIValue{}
			} else {
				cleaned[i] = c
			}
		}
		a.Components = cleaned
	}
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 BotSurface，缺省字段补默认值。
func (s *BotSurface) UnmarshalJSON(data []byte) error {
	type alias BotSurface
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Mode == "" {
		a.Mode = SurfaceModeInteractive
	}
	if a.Status == "" {
		a.Status = SurfaceStatusActive
	}
	if a.Components == nil {
		a.Components = []map[string]A2UIValue{}
	}
	if a.CreatedAt.IsZero() {
		a.CreatedAt = NowTimestamp()
	}
	if a.UpdatedAt.IsZero() {
		a.UpdatedAt = a.CreatedAt
	}
	*s = BotSurface(a)
	return nil
}

// 定时任务执行会话模式常量。
const (
	// ScheduleSessionIsolated 独立后台会话模式（周期任务默认）。
	ScheduleSessionIsolated = "isolated"
	// ScheduleSessionMain 主会话模式（一次性任务默认）。
	ScheduleSessionMain = "main"
)

// BotSchedule Bot 原生托管定时任务（state/schedules.json）。
type BotSchedule struct {
	ID                string             `json:"id"`
	BotID             string             `json:"botId"`
	Name              string             `json:"name"`
	Kind              ScheduleKind       `json:"kind"`
	Prompt            string             `json:"prompt"`
	SessionMode       string             `json:"sessionMode"`
	Enabled           bool               `json:"enabled"`
	CreatedAt         Timestamp          `json:"createdAt"`
	LastFiredAt       *Timestamp         `json:"lastFiredAt,omitempty"`
	NextFireAt        *Timestamp         `json:"nextFireAt,omitempty"`
	LastStatus        *ScheduleRunStatus `json:"lastStatus,omitempty"`
	FireCount         int                `json:"fireCount"`
	MaxRuns           *int               `json:"maxRuns,omitempty"`
	SessionRotateRuns *int               `json:"sessionRotateRuns,omitempty"`
	SessionEpoch      int                `json:"sessionEpoch"`
	SessionRuns       int                `json:"sessionRuns"`
}

// UnmarshalJSON 容错解码 BotSchedule，缺失 enabled/sessionMode 按规范补默认值。
func (s *BotSchedule) UnmarshalJSON(data []byte) error {
	type alias BotSchedule
	aux := struct {
		alias
		Enabled *bool `json:"enabled"`
	}{}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	res := BotSchedule(aux.alias)
	if aux.Enabled != nil {
		res.Enabled = *aux.Enabled
	} else {
		res.Enabled = true
	}
	if res.SessionMode == "" {
		if res.Kind.Type == ScheduleKindOnce {
			res.SessionMode = ScheduleSessionMain
		} else {
			res.SessionMode = ScheduleSessionIsolated
		}
	}
	if res.CreatedAt.IsZero() {
		res.CreatedAt = NowTimestamp()
	}
	*s = res
	return nil
}

// ServerSettings 服务端持久化的非敏感配置（config/server.json）。
type ServerSettings struct {
	// EnableRemoteAccess 是否启用远程访问（内嵌 Tailscale 节点）。
	EnableRemoteAccess bool `json:"enableRemoteAccess"`
	// BarkPushEnabled 是否启用 Bark iOS 推送。
	BarkPushEnabled bool `json:"barkPushEnabled"`
	// SpeechToTextProvider 语音转文字提供商（deepseek / magpie；空值按 deepseek 处理）。
	SpeechToTextProvider string `json:"speechToTextProvider"`
	// DeepSeekEnabled 是否启用 DeepSeek 扩展。
	DeepSeekEnabled bool `json:"deepseekEnabled"`
	// DeepSeekBaseURL DeepSeek 扩展的 API Base URL 覆盖（留空使用默认地址）。
	DeepSeekBaseURL string `json:"deepseekBaseURL"`
	// MagpieEnabled 是否启用 Magpie 扩展。
	MagpieEnabled bool `json:"magpieEnabled"`
	// MagpieBaseURL Magpie 扩展的网关根地址（留空使用默认地址）。
	MagpieBaseURL string `json:"magpieBaseURL"`
}

// DefaultServerSettings 返回默认的服务端配置（语音转文字默认 DeepSeek，DeepSeek 扩展默认启用）。
func DefaultServerSettings() ServerSettings {
	return ServerSettings{SpeechToTextProvider: SpeechProviderDeepSeek, DeepSeekEnabled: true}
}

// 生成内容类型常量：kind 按开放字符串处理，新增类型只需约定新的标识即可复用统一存储与协议。
const (
	// GeneratedContentKindWeb 网页（沙箱托管的可交互网页）。
	GeneratedContentKindWeb = "web"
	// GeneratedContentKindImage 图片。
	GeneratedContentKindImage = "image"
	// GeneratedContentKindVideo 视频。
	GeneratedContentKindVideo = "video"
	// generatedContentKindMaxLength kind 标识最大长度。
	generatedContentKindMaxLength = 32
)

// IsValidGeneratedContentKind 校验 kind 标识：非空、长度不超过上限，仅含小写字母、数字与连字符，以字母或数字开头。
func IsValidGeneratedContentKind(kind string) bool {
	if len(kind) == 0 || len(kind) > generatedContentKindMaxLength {
		return false
	}
	first := kind[0]
	if !((first >= 'a' && first <= 'z') || (first >= '0' && first <= '9')) {
		return false
	}
	for i := 0; i < len(kind); i++ {
		ch := kind[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '-') {
			return false
		}
	}
	return true
}

// GeneratedContentSource 生成内容的来源信息（如生成工具、完整提示词与模型）。
type GeneratedContentSource struct {
	Type   string `json:"type"`
	Tool   string `json:"tool,omitempty"`
	Prompt string `json:"prompt,omitempty"`
	Model  string `json:"model,omitempty"`
}

// GeneratedContentVersion 单个版本快照的元信息（所有内容类型通用的基础字段 + 媒体可选信息）。
type GeneratedContentVersion struct {
	Version    int       `json:"version"`
	CreatedAt  Timestamp `json:"createdAt"`
	EntryFile  string    `json:"entryFile"`
	FileCount  int       `json:"fileCount"`
	TotalBytes int       `json:"totalBytes"`
	MimeType   *string   `json:"mimeType,omitempty"`
	Width      *int      `json:"width,omitempty"`
	Height     *int      `json:"height,omitempty"`
	DurationMs *int      `json:"durationMs,omitempty"`
}

// GeneratedContentMeta 持久化在 generated-content/<id>/meta.json 的生成内容元数据。
type GeneratedContentMeta struct {
	ID             string                    `json:"id"`
	Kind           string                    `json:"kind"`
	Title          string                    `json:"title"`
	Description    *string                   `json:"description,omitempty"`
	BotID          *string                   `json:"botId,omitempty"`
	BotName        *string                   `json:"botName,omitempty"`
	Source         *GeneratedContentSource   `json:"source,omitempty"`
	CurrentVersion int                       `json:"currentVersion"`
	Versions       []GeneratedContentVersion `json:"versions"`
	CreatedAt      Timestamp                 `json:"createdAt"`
	UpdatedAt      Timestamp                 `json:"updatedAt"`
}

// MarshalJSON 保证 versions 编码为 [] 而非 null。
func (m GeneratedContentMeta) MarshalJSON() ([]byte, error) {
	type alias GeneratedContentMeta
	a := alias(m)
	if a.Versions == nil {
		a.Versions = []GeneratedContentVersion{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 解码 GeneratedContentMeta 并保证 versions 非 nil。
func (m *GeneratedContentMeta) UnmarshalJSON(data []byte) error {
	type alias GeneratedContentMeta
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Versions == nil {
		a.Versions = []GeneratedContentVersion{}
	}
	*m = GeneratedContentMeta(a)
	return nil
}

// SharedMCPServer 共享 MCP 服务配置项（config/mcps.json）。
type SharedMCPServer struct {
	Name             string            `json:"name"`
	Command          string            `json:"command"`
	Args             []string          `json:"args"`
	Env              map[string]string `json:"env"`
	EnabledByDefault bool              `json:"enabledByDefault"`
}

// MarshalJSON 保证 args 与 env 编码为 [] 与 {}。
func (s SharedMCPServer) MarshalJSON() ([]byte, error) {
	type alias SharedMCPServer
	a := alias(s)
	if a.Args == nil {
		a.Args = []string{}
	}
	if a.Env == nil {
		a.Env = map[string]string{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 容错解码 SharedMCPServer。
func (s *SharedMCPServer) UnmarshalJSON(data []byte) error {
	type alias SharedMCPServer
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Args == nil {
		a.Args = []string{}
	}
	if a.Env == nil {
		a.Env = map[string]string{}
	}
	*s = SharedMCPServer(a)
	return nil
}
