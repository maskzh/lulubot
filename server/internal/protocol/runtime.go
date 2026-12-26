package protocol

import "encoding/json"

// Bot 运行状态常量。
const (
	// BotStateIdle Bot 空闲状态。
	BotStateIdle = "idle"
	// BotStateWorking Bot 正在工作状态。
	BotStateWorking = "working"
	// BotStateBlocked Bot 阻塞等待用户确认状态。
	BotStateBlocked = "blocked"
	// BotStateRunning Bot 运行中但未上报细粒度状态。
	BotStateRunning = "running"
	// BotStateOffline Bot 未启动离线状态。
	BotStateOffline = "offline"
)

// Bot 阻塞提示种类常量（与 Swift BotBlockedPrompt.Kind 一致）。
const (
	// BlockedKindPermission 等待用户批准权限操作。
	BlockedKindPermission = "permission"
	// BlockedKindAuth 需要用户登录或授权。
	BlockedKindAuth = "auth"
	// BlockedKindQuestion 等待用户回答提问。
	BlockedKindQuestion = "question"
	// BlockedKindUnknown 其他未知阻塞状态。
	BlockedKindUnknown = "unknown"
)

// BotBlockedPrompt Bot 阻塞时需要用户处理的事项。
type BotBlockedPrompt struct {
	Kind    string  `json:"kind"`
	Message *string `json:"message,omitempty"`
}

// BotRuntimeStatus 单个 Bot 或定时后台会话的运行态快照。
type BotRuntimeStatus struct {
	Address           *string           `json:"address,omitempty"`
	State             string            `json:"state"`
	Blocked           *BotBlockedPrompt `json:"blocked,omitempty"`
	Message           *string           `json:"message,omitempty"`
	Turn              *int              `json:"turn,omitempty"`
	Title             *string           `json:"title,omitempty"`
	StatusSince       *Timestamp        `json:"statusSince,omitempty"`
	CreatedAt         *Timestamp        `json:"createdAt,omitempty"`
	Progress          *int              `json:"progress,omitempty"`
	ForegroundCommand *string           `json:"foregroundCommand,omitempty"`
	ForegroundCwd     *string           `json:"foregroundCwd,omitempty"`
	ExitCode          *int32            `json:"exitCode,omitempty"`
	ExitReason        *string           `json:"exitReason,omitempty"`
	ErrorMessage      *string           `json:"errorMessage,omitempty"`
	BuildID           *string           `json:"buildId,omitempty"`
	ActiveScheduleID  *string           `json:"activeScheduleId,omitempty"`
}

// BotActivity Bot 实时过程活动快照（仅存于引擎内存，不落盘）。
type BotActivity struct {
	BotID          string    `json:"botId"`
	Kind           string    `json:"kind"`
	Detail         *string   `json:"detail,omitempty"`
	Step           *int      `json:"step,omitempty"`
	PreviousKind   *string   `json:"previousKind,omitempty"`
	PreviousDetail *string   `json:"previousDetail,omitempty"`
	UpdatedAt      Timestamp `json:"updatedAt"`
}

// SubagentTerminalInfo 编码子代理终端快照。
type SubagentTerminalInfo struct {
	Elapsed           *SubagentElapsed `json:"elapsed,omitempty"`
	Name              string           `json:"name"`
	Address           *string          `json:"address,omitempty"`
	AgentID           string           `json:"agentId"`
	ParentSessionName *string          `json:"parentSessionName,omitempty"`
	CWD               string           `json:"cwd"`
	IsLive            bool             `json:"isLive"`
	Status            BotRuntimeStatus `json:"status"`
	Reason            *string          `json:"reason,omitempty"`
	Turn              *int             `json:"turn,omitempty"`
}

// BotUsage Bot 当前上下文与配额用量快照。
type BotUsage struct {
	ContextUsedPercent  *int       `json:"contextUsedPercent,omitempty"`
	FiveHourUsedPercent *int       `json:"fiveHourUsedPercent,omitempty"`
	SevenDayUsedPercent *int       `json:"sevenDayUsedPercent,omitempty"`
	FiveHourResetsAt    *Timestamp `json:"fiveHourResetsAt,omitempty"`
	SevenDayResetsAt    *Timestamp `json:"sevenDayResetsAt,omitempty"`
	UpdatedAt           *Timestamp `json:"updatedAt,omitempty"`
}

// IM 渠道默认配置值常量。
const (
	// FeishuDomainChina 中国版飞书域名标识。
	FeishuDomainChina = "feishu"
	// IMScopeDirectAndGroupMention 默认单聊及群聊 @ 触发策略。
	IMScopeDirectAndGroupMention = "directAndGroupMention"
)

// FeishuChannelConfig 飞书渠道凭据与区域配置。
type FeishuChannelConfig struct {
	AppID     string `json:"appId"`
	AppSecret string `json:"appSecret"`
	Domain    string `json:"domain"`
}

// UnmarshalJSON 容错解码 FeishuChannelConfig，缺失 domain 补 feishu。
func (c *FeishuChannelConfig) UnmarshalJSON(data []byte) error {
	type alias FeishuChannelConfig
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Domain == "" {
		a.Domain = FeishuDomainChina
	}
	*c = FeishuChannelConfig(a)
	return nil
}

// IMChannelPolicy 单个 IM 渠道的行为策略。
type IMChannelPolicy struct {
	ChatScope               string `json:"chatScope"`
	ShowInDesktopTranscript bool   `json:"showInDesktopTranscript"`
	ReceiveImages           bool   `json:"receiveImages"`
}

// DefaultIMChannelPolicy 返回默认 IM 渠道策略。
func DefaultIMChannelPolicy() IMChannelPolicy {
	return IMChannelPolicy{
		ChatScope:               IMScopeDirectAndGroupMention,
		ShowInDesktopTranscript: true,
		ReceiveImages:           true,
	}
}

// UnmarshalJSON 容错解码 IMChannelPolicy，缺省字段补默认值。
func (p *IMChannelPolicy) UnmarshalJSON(data []byte) error {
	type alias IMChannelPolicy
	a := alias(DefaultIMChannelPolicy())
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.ChatScope == "" {
		a.ChatScope = IMScopeDirectAndGroupMention
	}
	*p = IMChannelPolicy(a)
	return nil
}

// IMChannelConfig 挂载在单个 Bot 上的 IM 渠道配置项。
type IMChannelConfig struct {
	ID      string               `json:"id"`
	Kind    string               `json:"kind"`
	Enabled bool                 `json:"enabled"`
	Policy  IMChannelPolicy      `json:"policy"`
	Feishu  *FeishuChannelConfig `json:"feishu,omitempty"`
}

// UnmarshalJSON 容错解码 IMChannelConfig，缺失 id/enabled/policy 补默认值。
func (c *IMChannelConfig) UnmarshalJSON(data []byte) error {
	type alias IMChannelConfig
	aux := struct {
		alias
		Enabled *bool            `json:"enabled"`
		Policy  *IMChannelPolicy `json:"policy"`
	}{}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	res := IMChannelConfig(aux.alias)
	if res.ID == "" {
		res.ID = res.Kind
	}
	if aux.Enabled != nil {
		res.Enabled = *aux.Enabled
	} else {
		res.Enabled = true
	}
	if aux.Policy != nil {
		res.Policy = *aux.Policy
	} else {
		res.Policy = DefaultIMChannelPolicy()
	}
	*c = res
	return nil
}

// IMMessageSource 记录一条任务或卡片的外部 IM 来源。
type IMMessageSource struct {
	ChannelID               string  `json:"channelId"`
	ChannelKind             string  `json:"channelKind"`
	ChatID                  string  `json:"chatId"`
	MessageID               string  `json:"messageId"`
	ChatType                string  `json:"chatType"`
	SenderName              *string `json:"senderName,omitempty"`
	ShowInDesktopTranscript bool    `json:"showInDesktopTranscript"`
}

// UnmarshalJSON 容错解码 IMMessageSource，缺失 showInDesktopTranscript 默认为 true。
func (s *IMMessageSource) UnmarshalJSON(data []byte) error {
	type alias IMMessageSource
	aux := struct {
		alias
		ShowInDesktopTranscript *bool `json:"showInDesktopTranscript"`
	}{}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	res := IMMessageSource(aux.alias)
	if aux.ShowInDesktopTranscript != nil {
		res.ShowInDesktopTranscript = *aux.ShowInDesktopTranscript
	} else {
		res.ShowInDesktopTranscript = true
	}
	*s = res
	return nil
}

// IMTestResult IM 渠道凭据连通性测试结果。
type IMTestResult struct {
	BotDisplayName *string `json:"botDisplayName,omitempty"`
	Detail         string  `json:"detail"`
}

// IMChannelStatusEntry 线协议中扁平化的 IM 渠道状态条目。
type IMChannelStatusEntry struct {
	BotID     string            `json:"botId"`
	ChannelID string            `json:"channelId"`
	Status    IMConnectionState `json:"status"`
}

// SystemActionRequest 服务端反向调用在线 Mac App 执行系统能力的请求。
type SystemActionRequest struct {
	ID        string            `json:"id"`
	Action    string            `json:"action"`
	Arguments map[string]string `json:"arguments"`
	BotID     *string           `json:"botId,omitempty"`
	BotName   *string           `json:"botName,omitempty"`
	CreatedAt Timestamp         `json:"createdAt"`
}

// MarshalJSON 保证 arguments 编码为 {} 而非 null。
func (r SystemActionRequest) MarshalJSON() ([]byte, error) {
	type alias SystemActionRequest
	a := alias(r)
	if a.Arguments == nil {
		a.Arguments = map[string]string{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 解码 SystemActionRequest 并保证 arguments 非 nil。
func (r *SystemActionRequest) UnmarshalJSON(data []byte) error {
	type alias SystemActionRequest
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Arguments == nil {
		a.Arguments = map[string]string{}
	}
	*r = SystemActionRequest(a)
	return nil
}

// SystemActionResponse Mac App 回传的系统能力执行结果。
type SystemActionResponse struct {
	ID     string `json:"id"`
	OK     bool   `json:"ok"`
	Output string `json:"output"`
}

// MCPSession MCP 工具调用方识别结果。
type MCPSession struct {
	Caller       Bot    `json:"caller"`
	Instructions string `json:"instructions"`
	Tools        string `json:"tools"`
}

// SecretStatus 密钥配置状态（永不包含明文）。
type SecretStatus struct {
	IsConfigured bool    `json:"isConfigured"`
	Source       *string `json:"source,omitempty"`
}

// EventCursor 事件流位置游标（epoch 标识进程实例，seq 为单调递增事件序号）。
type EventCursor struct {
	Epoch string `json:"epoch"`
	Seq   int    `json:"seq"`
}

// TaskDelta 任务列表窗口增量变更。
type TaskDelta struct {
	Upserted   []DispatchTask `json:"upserted"`
	RemovedIDs []string       `json:"removedIds"`
}

// MarshalJSON 保证 upserted 与 removedIds 编码为 [] 而非 null。
func (d TaskDelta) MarshalJSON() ([]byte, error) {
	type alias TaskDelta
	a := alias(d)
	if a.Upserted == nil {
		a.Upserted = []DispatchTask{}
	}
	if a.RemovedIDs == nil {
		a.RemovedIDs = []string{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 解码 TaskDelta 并保证集合非 nil。
func (d *TaskDelta) UnmarshalJSON(data []byte) error {
	type alias TaskDelta
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Upserted == nil {
		a.Upserted = []DispatchTask{}
	}
	if a.RemovedIDs == nil {
		a.RemovedIDs = []string{}
	}
	*d = TaskDelta(a)
	return nil
}

// TaskHistoryPage 历史任务分页结果。
type TaskHistoryPage struct {
	Tasks    []DispatchTask `json:"tasks"`
	Surfaces []BotSurface   `json:"surfaces"`
	HasMore  bool           `json:"hasMore"`
}

// MarshalJSON 保证 tasks 与 surfaces 编码为 [] 而非 null。
func (p TaskHistoryPage) MarshalJSON() ([]byte, error) {
	type alias TaskHistoryPage
	a := alias(p)
	if a.Tasks == nil {
		a.Tasks = []DispatchTask{}
	}
	if a.Surfaces == nil {
		a.Surfaces = []BotSurface{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 解码 TaskHistoryPage 并保证数组非 nil。
func (p *TaskHistoryPage) UnmarshalJSON(data []byte) error {
	type alias TaskHistoryPage
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Tasks == nil {
		a.Tasks = []DispatchTask{}
	}
	if a.Surfaces == nil {
		a.Surfaces = []BotSurface{}
	}
	*p = TaskHistoryPage(a)
	return nil
}

// SearchMessageHit 会话消息搜索命中的单条消息。
type SearchMessageHit struct {
	TaskID     string    `json:"taskId"`
	FollowUpID *string   `json:"followUpId,omitempty"`
	PostIndex  *int      `json:"postIndex,omitempty"`
	Role       string    `json:"role"`
	Kind       string    `json:"kind"`
	Sender     string    `json:"sender,omitempty"`
	Text       string    `json:"text"`
	CreatedAt  Timestamp `json:"createdAt"`
}

// SearchConversationGroup 按会话聚合的命中消息。
type SearchConversationGroup struct {
	ConversationID string             `json:"conversationId"`
	Name           string             `json:"name"`
	TotalHits      int                `json:"totalHits"`
	Hits           []SearchMessageHit `json:"hits"`
}

// SearchMessagesPage 会话消息搜索结果：会话按最近命中时间倒序，组内命中按时间倒序。
type SearchMessagesPage struct {
	Conversations []SearchConversationGroup `json:"conversations"`
	TotalHits     int                       `json:"totalHits"`
	HasMore       bool                      `json:"hasMore"`
}

// MarshalJSON 保证 conversations 与各会话 hits 编码为 [] 而非 null。
func (p SearchMessagesPage) MarshalJSON() ([]byte, error) {
	type alias SearchMessagesPage
	a := alias(p)
	if a.Conversations == nil {
		a.Conversations = []SearchConversationGroup{}
	} else {
		conversations := make([]SearchConversationGroup, len(a.Conversations))
		for i, group := range a.Conversations {
			if group.Hits == nil {
				group.Hits = []SearchMessageHit{}
			}
			conversations[i] = group
		}
		a.Conversations = conversations
	}
	return json.Marshal(a)
}

// UnmarshalJSON 解码 SearchMessagesPage 并保证数组非 nil。
func (p *SearchMessagesPage) UnmarshalJSON(data []byte) error {
	type alias SearchMessagesPage
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Conversations == nil {
		a.Conversations = []SearchConversationGroup{}
	} else {
		for i := range a.Conversations {
			if a.Conversations[i].Hits == nil {
				a.Conversations[i].Hits = []SearchMessageHit{}
			}
		}
	}
	*p = SearchMessagesPage(a)
	return nil
}

// EngineSnapshot 引擎全量状态快照。
type EngineSnapshot struct {
	Bots                       []Bot                             `json:"bots"`
	Agents                     []ExternalAgent                   `json:"agents"`
	Threads                    []Thread                          `json:"threads"`
	Projects                   []Project                         `json:"projects"`
	ProjectBoards              map[string]ProjectBoardSummary    `json:"projectBoards"`
	Tasks                      []DispatchTask                    `json:"tasks"`
	Surfaces                   []BotSurface                      `json:"surfaces"`
	Schedules                  []BotSchedule                     `json:"schedules"`
	ThreadStatuses             map[string]BotRuntimeStatus       `json:"threadStatuses"`
	SessionTitles              map[string]string                 `json:"sessionTitles"`
	ThreadActivities           map[string]BotActivity            `json:"threadActivities"`
	SubagentsByThread          map[string][]SubagentTerminalInfo `json:"subagentsByThread"`
	IMStatuses                 []IMChannelStatusEntry            `json:"imStatuses"`
	ServerSettings             ServerSettings                    `json:"serverSettings"`
	SharedSkills               []string                          `json:"sharedSkills"`
	InstalledAgentIDs          []string                          `json:"installedAgentIds"`
	ReadCursors                map[string]Timestamp              `json:"readCursors"`
	IsRexInstalled             bool                              `json:"isRexInstalled"`
	BotModels                  map[string]string                 `json:"botModels"`
	AgentModels                map[string][]AgentModelOption     `json:"agentModels,omitempty"`
	BotUsages                  map[string]BotUsage               `json:"botUsages"`
	HomeDirectory              string                            `json:"homeDirectory"`
	SpeechRecognitionAvailable bool                              `json:"speechRecognitionAvailable"`
	GeneratedContents          []GeneratedContentMeta            `json:"generatedContents"`
}

// MarshalJSON 保证快照中所有非可选集合编码为 [] 或 {}，永不输出 null。
func (s EngineSnapshot) MarshalJSON() ([]byte, error) {
	type alias EngineSnapshot
	a := alias(s)
	if a.Bots == nil {
		a.Bots = []Bot{}
	}
	if a.Agents == nil {
		a.Agents = []ExternalAgent{}
	}
	if a.Threads == nil {
		a.Threads = []Thread{}
	}
	if a.Projects == nil {
		a.Projects = []Project{}
	}
	if a.ProjectBoards == nil {
		a.ProjectBoards = map[string]ProjectBoardSummary{}
	}
	if a.Tasks == nil {
		a.Tasks = []DispatchTask{}
	}
	if a.Surfaces == nil {
		a.Surfaces = []BotSurface{}
	}
	if a.Schedules == nil {
		a.Schedules = []BotSchedule{}
	}
	if a.ThreadStatuses == nil {
		a.ThreadStatuses = map[string]BotRuntimeStatus{}
	}
	if a.SessionTitles == nil {
		a.SessionTitles = map[string]string{}
	}
	if a.ThreadActivities == nil {
		a.ThreadActivities = map[string]BotActivity{}
	}
	if a.SubagentsByThread == nil {
		a.SubagentsByThread = map[string][]SubagentTerminalInfo{}
	} else {
		clean := make(map[string][]SubagentTerminalInfo, len(a.SubagentsByThread))
		for k, v := range a.SubagentsByThread {
			if v == nil {
				clean[k] = []SubagentTerminalInfo{}
			} else {
				clean[k] = v
			}
		}
		a.SubagentsByThread = clean
	}
	if a.IMStatuses == nil {
		a.IMStatuses = []IMChannelStatusEntry{}
	}
	if a.SharedSkills == nil {
		a.SharedSkills = []string{}
	}
	if a.InstalledAgentIDs == nil {
		a.InstalledAgentIDs = []string{}
	}
	if a.ReadCursors == nil {
		a.ReadCursors = map[string]Timestamp{}
	}
	if a.BotModels == nil {
		a.BotModels = map[string]string{}
	}
	if a.BotUsages == nil {
		a.BotUsages = map[string]BotUsage{}
	}
	if a.GeneratedContents == nil {
		a.GeneratedContents = []GeneratedContentMeta{}
	}
	return json.Marshal(a)
}

// UnmarshalJSON 解码 EngineSnapshot 并补全空集合。
func (s *EngineSnapshot) UnmarshalJSON(data []byte) error {
	type alias EngineSnapshot
	var a alias
	if err := json.Unmarshal(data, &a); err != nil {
		return err
	}
	if a.Bots == nil {
		a.Bots = []Bot{}
	}
	if a.Agents == nil {
		a.Agents = []ExternalAgent{}
	}
	if a.Threads == nil {
		a.Threads = []Thread{}
	}
	if a.Projects == nil {
		a.Projects = []Project{}
	}
	if a.ProjectBoards == nil {
		a.ProjectBoards = map[string]ProjectBoardSummary{}
	}
	if a.Tasks == nil {
		a.Tasks = []DispatchTask{}
	}
	if a.Surfaces == nil {
		a.Surfaces = []BotSurface{}
	}
	if a.Schedules == nil {
		a.Schedules = []BotSchedule{}
	}
	if a.ThreadStatuses == nil {
		a.ThreadStatuses = map[string]BotRuntimeStatus{}
	}
	if a.SessionTitles == nil {
		a.SessionTitles = map[string]string{}
	}
	if a.ThreadActivities == nil {
		a.ThreadActivities = map[string]BotActivity{}
	}
	if a.SubagentsByThread == nil {
		a.SubagentsByThread = map[string][]SubagentTerminalInfo{}
	}
	if a.IMStatuses == nil {
		a.IMStatuses = []IMChannelStatusEntry{}
	}
	if a.SharedSkills == nil {
		a.SharedSkills = []string{}
	}
	if a.InstalledAgentIDs == nil {
		a.InstalledAgentIDs = []string{}
	}
	if a.ReadCursors == nil {
		a.ReadCursors = map[string]Timestamp{}
	}
	if a.BotModels == nil {
		a.BotModels = map[string]string{}
	}
	if a.BotUsages == nil {
		a.BotUsages = map[string]BotUsage{}
	}
	if a.GeneratedContents == nil {
		a.GeneratedContents = []GeneratedContentMeta{}
	}
	*s = EngineSnapshot(a)
	return nil
}
