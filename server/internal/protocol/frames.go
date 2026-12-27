package protocol

import (
	"bytes"
	"encoding/json"
	"fmt"
)

// RPCError Protocol v10 标准错误对象。
type RPCError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// Error 实现 Go error 接口。
func (e *RPCError) Error() string {
	return fmt.Sprintf("%s: %s", e.Code, e.Message)
}

// NewRPCError 构造标准 RPC 错误对象。
func NewRPCError(code, message string) *RPCError {
	return &RPCError{Code: code, Message: message}
}

// ClientFrame 客户端发往服务端的请求帧（{"id": ..., "method": "...", "params": {...}}）。
type ClientFrame struct {
	ID     int             `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

// NewClientFrame 构造带扁平命名参数对象的请求帧（无参时 params 编码为 {}）。
func NewClientFrame(id int, method string, params any) (ClientFrame, error) {
	if params == nil {
		return ClientFrame{ID: id, Method: method, Params: json.RawMessage("{}")}, nil
	}
	raw, err := json.Marshal(params)
	if err != nil {
		return ClientFrame{}, err
	}
	if len(bytes.TrimSpace(raw)) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		raw = json.RawMessage("{}")
	}
	return ClientFrame{ID: id, Method: method, Params: raw}, nil
}

// MarshalJSON 保证无参或空 params 编码为 {}。
func (f ClientFrame) MarshalJSON() ([]byte, error) {
	params := f.Params
	trimmed := bytes.TrimSpace(params)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		params = json.RawMessage("{}")
	}
	return json.Marshal(struct {
		ID     int             `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}{
		ID:     f.ID,
		Method: f.Method,
		Params: params,
	})
}

// DecodeParams 将请求帧的 params 解码到目标结构体（缺省或 null 等价于 {}）。
func (f ClientFrame) DecodeParams(dst any) error {
	trimmed := bytes.TrimSpace(f.Params)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		trimmed = []byte("{}")
	}
	return json.Unmarshal(trimmed, dst)
}

// M1 请求参数结构体定义。

// HelloParams hello 握手请求参数。
type HelloParams struct {
	ProtocolVersion int        `json:"protocolVersion"`
	Build           string     `json:"build"`
	Client          ClientKind `json:"client"`
	Token           *string    `json:"token,omitempty"`
}

// ResumeParams resume 事件补发请求参数。
type ResumeParams struct {
	Epoch string `json:"epoch"`
	Seq   int    `json:"seq"`
}

// TaskHistoryParams taskHistory 分页查询请求参数（按话题寻址）。
type TaskHistoryParams struct {
	ThreadID     string  `json:"threadId"`
	BeforeTaskID *string `json:"beforeTaskId,omitempty"`
	Limit        int     `json:"limit"`
}

// SearchMessagesParams searchMessages 消息搜索请求参数（可按话题过滤）。
type SearchMessagesParams struct {
	Query    string `json:"query"`
	ThreadID string `json:"threadId,omitempty"`
	Limit    int    `json:"limit,omitempty"`
}

// ReadFileParams readFile 分块读文件请求参数。
type ReadFileParams struct {
	Path   string `json:"path"`
	Offset int    `json:"offset"`
	Length int    `json:"length"`
}

// UploadFileParams uploadFile 分块上传文件请求参数。
type UploadFileParams struct {
	UploadID string `json:"uploadId"`
	Name     string `json:"name"`
	Offset   int    `json:"offset"`
	Data     []byte `json:"data"`
	IsLast   bool   `json:"isLast"`
}

// MarshalJSON 保证空字节切片编码为空 Base64 字符串 "" 而非 null。
func (p UploadFileParams) MarshalJSON() ([]byte, error) {
	type alias UploadFileParams
	a := alias(p)
	if a.Data == nil {
		a.Data = []byte{}
	}
	return json.Marshal(a)
}

// MarkReadParams markRead 推进话题已读游标请求参数。
type MarkReadParams struct {
	ThreadID string    `json:"threadId"`
	At       Timestamp `json:"at"`
}

// MarkUnreadParams markUnread 标话题为未读请求参数。
type MarkUnreadParams struct {
	ThreadID string `json:"threadId"`
}

// SetConversationPinnedParams setConversationPinned 设置话题置顶状态请求参数。
type SetConversationPinnedParams struct {
	ThreadID string `json:"threadId"`
	Pinned   bool   `json:"pinned"`
}

// 应答结果载荷结构体定义（各分支特征键集合互不重叠）。

// EmptyResult 空成功应答（{}）。
type EmptyResult struct{}

// HelloResult hello 握手成功应答。
type HelloResult struct {
	ProtocolVersion int    `json:"protocolVersion"`
	Build           string `json:"build"`
}

// SnapshotResult snapshot 成功应答。
type SnapshotResult struct {
	Snapshot EngineSnapshot `json:"snapshot"`
	Cursor   EventCursor    `json:"cursor"`
}

// FileChunkResult readFile 成功应答。
type FileChunkResult struct {
	Data      []byte `json:"data"`
	TotalSize int    `json:"totalSize"`
}

// MarshalJSON 保证空文件块编码为 "" 而非 null。
func (r FileChunkResult) MarshalJSON() ([]byte, error) {
	type alias FileChunkResult
	a := alias(r)
	if a.Data == nil {
		a.Data = []byte{}
	}
	return json.Marshal(a)
}

// BotResult 返回单个 Bot 的成功应答。
type BotResult struct {
	Bot Bot `json:"bot"`
}

// ThreadResult 返回单个话题的成功应答。
type ThreadResult struct {
	Thread Thread `json:"thread"`
}

// ClosedThreadsResult listClosedThreads 分页应答：按 (updatedAt desc, id asc) 返回一页已关闭话题。
type ClosedThreadsResult struct {
	ClosedThreads []Thread `json:"closedThreads"`
	NextCursor    *string  `json:"nextCursor,omitempty"`
}

// MarshalJSON 保证 closedThreads 恒为数组。
func (r ClosedThreadsResult) MarshalJSON() ([]byte, error) {
	type alias ClosedThreadsResult
	a := alias(r)
	if a.ClosedThreads == nil {
		a.ClosedThreads = []Thread{}
	}
	return json.Marshal(a)
}

// ClosedThreadsReply 构造 listClosedThreads 成功应答。
func ClosedThreadsReply(result ClosedThreadsResult) EngineReply {
	return EngineReply{Kind: ReplyKindClosedThreads, ClosedThreads: &result}
}

type ProjectResult struct {
	Project      Project  `json:"project"`
	Blockers     []string `json:"blockers"`
	NeedsConfirm bool     `json:"needsConfirm"`
	Archived     bool     `json:"archived"`
}

func (r ProjectResult) MarshalJSON() ([]byte, error) {
	type alias ProjectResult
	a := alias(r)
	if a.Blockers == nil {
		a.Blockers = []string{}
	}
	return json.Marshal(a)
}

// IMTestReplyResult IM 连通性测试成功应答。
type IMTestReplyResult struct {
	IMTest IMTestResult `json:"imTest"`
}

// MCPSessionResult mcpSession 成功应答（即使为 nil 也必须保留 "mcpSession": null）。
type MCPSessionResult struct {
	MCPSession *MCPSession `json:"mcpSession"`
}

// TextResult 返回文本结果的成功应答（如 uploadFile 末块路径、mcpCall、transcribeAudio）。
type TextResult struct {
	Text string `json:"text"`
}

// TailnetStatusResult tailnetStatus 成功应答。
type TailnetStatusResult struct {
	TailnetStatus TailnetStatus `json:"tailnetStatus"`
}

// SecretStatusResult secretStatus / setSecret 成功应答。
type SecretStatusResult struct {
	SecretStatus SecretStatus `json:"secretStatus"`
}

// TailnetPeersResult tailnetPeers 成功应答。
type TailnetPeersResult struct {
	Peers []TailnetPeer `json:"peers"`
}

// MarshalJSON 保证 peers 编码为 [] 而非 null。
func (r TailnetPeersResult) MarshalJSON() ([]byte, error) {
	if r.Peers == nil {
		r.Peers = []TailnetPeer{}
	}
	type alias TailnetPeersResult
	return json.Marshal(alias(r))
}

// ReplyKind 标识无状态解码出的 EngineReply 分支类型。
type ReplyKind string

// EngineReply 分支种类常量。
const (
	// ReplyKindOK 空对象成功应答。
	ReplyKindOK ReplyKind = "ok"
	// ReplyKindHello 握手应答。
	ReplyKindHello ReplyKind = "hello"
	// ReplyKindSnapshot 全量快照应答。
	ReplyKindSnapshot ReplyKind = "snapshot"
	// ReplyKindFileChunk 文件分块应答。
	ReplyKindFileChunk ReplyKind = "fileChunk"
	// ReplyKindBot Bot 应答。
	ReplyKindBot ReplyKind = "bot"
	// ReplyKindThread 话题应答。
	ReplyKindThread ReplyKind = "thread"
	// ReplyKindClosedThreads 已关闭话题分页应答。
	ReplyKindClosedThreads ReplyKind = "closedThreads"
	// ReplyKindProject 项目操作应答。
	ReplyKindProject ReplyKind = "project"
	// ReplyKindIMTest IM 连通性测试应答。
	ReplyKindIMTest ReplyKind = "imTest"
	// ReplyKindMCPSession MCP 会话识别应答（可含显式 null）。
	ReplyKindMCPSession ReplyKind = "mcpSession"
	// ReplyKindText 文本结果应答。
	ReplyKindText ReplyKind = "text"
	// ReplyKindTailnetStatus Tailscale 节点状态应答。
	ReplyKindTailnetStatus ReplyKind = "tailnetStatus"
	// ReplyKindTailnetPeers tailnet 其他设备列表应答。
	ReplyKindTailnetPeers ReplyKind = "tailnetPeers"
	// ReplyKindTaskHistory 历史任务分页应答。
	ReplyKindTaskHistory ReplyKind = "taskHistory"
	// ReplyKindSearchMessages 会话消息搜索应答。
	ReplyKindSearchMessages ReplyKind = "searchMessages"
	// ReplyKindSecretStatus 密钥状态应答。
	ReplyKindSecretStatus ReplyKind = "secretStatus"
	// ReplyKindFailure 失败错误应答。
	ReplyKindFailure ReplyKind = "failure"
)

// EngineReply 服务端对单个请求的完整应答。
type EngineReply struct {
	Kind           ReplyKind
	Hello          *HelloResult
	Snapshot       *SnapshotResult
	FileChunk      *FileChunkResult
	Bot            *Bot
	Thread         *Thread
	ClosedThreads  *ClosedThreadsResult
	Project        *ProjectResult
	IMTest         *IMTestResult
	MCPSession     *MCPSession
	Text           *string
	TailnetStatus  *TailnetStatus
	TailnetPeers   *TailnetPeersResult
	TaskHistory    *TaskHistoryPage
	SearchMessages *SearchMessagesPage
	SecretStatus   *SecretStatus
	Error          *RPCError
}

// OKReply 构造空成功应答。
func OKReply() EngineReply { return EngineReply{Kind: ReplyKindOK} }

// ErrorReply 构造带错误码和描述的失败应答。
func ErrorReply(code, message string) EngineReply {
	return EngineReply{Kind: ReplyKindFailure, Error: NewRPCError(code, message)}
}

// HelloReply 构造握手成功应答。
func HelloReply(protocolVersion int, build string) EngineReply {
	return EngineReply{Kind: ReplyKindHello, Hello: &HelloResult{ProtocolVersion: protocolVersion, Build: build}}
}

// SnapshotReply 构造快照成功应答。
func SnapshotReply(snapshot EngineSnapshot, cursor EventCursor) EngineReply {
	return EngineReply{Kind: ReplyKindSnapshot, Snapshot: &SnapshotResult{Snapshot: snapshot, Cursor: cursor}}
}

// FileChunkReply 构造文件分块成功应答。
func FileChunkReply(data []byte, totalSize int) EngineReply {
	if data == nil {
		data = []byte{}
	}
	return EngineReply{Kind: ReplyKindFileChunk, FileChunk: &FileChunkResult{Data: data, TotalSize: totalSize}}
}

// TextReply 构造文本成功应答。
func TextReply(text string) EngineReply {
	return EngineReply{Kind: ReplyKindText, Text: &text}
}

// TaskHistoryReply 构造历史任务分页成功应答。
func TaskHistoryReply(page TaskHistoryPage) EngineReply {
	return EngineReply{Kind: ReplyKindTaskHistory, TaskHistory: &page}
}

// SearchMessagesReply 构造会话消息搜索成功应答。
func SearchMessagesReply(page SearchMessagesPage) EngineReply {
	return EngineReply{Kind: ReplyKindSearchMessages, SearchMessages: &page}
}

// TailnetPeersReply 构造 tailnet 设备列表成功应答（nil 编码为 []）。
func TailnetPeersReply(peers []TailnetPeer) EngineReply {
	if peers == nil {
		peers = []TailnetPeer{}
	}
	return EngineReply{Kind: ReplyKindTailnetPeers, TailnetPeers: &TailnetPeersResult{Peers: peers}}
}

// MCPSessionReply 构造 MCP 会话应答（session 为 nil 时显式输出 {"mcpSession": null}）。
func MCPSessionReply(session *MCPSession) EngineReply {
	return EngineReply{Kind: ReplyKindMCPSession, MCPSession: session}
}

// marshalResultPayload 将成功应答编码为 JSON result 字段载荷。
func (r EngineReply) marshalResultPayload() (json.RawMessage, error) {
	var payload any
	switch r.Kind {
	case ReplyKindOK, "":
		payload = EmptyResult{}
	case ReplyKindHello:
		payload = r.Hello
	case ReplyKindSnapshot:
		payload = r.Snapshot
	case ReplyKindFileChunk:
		payload = r.FileChunk
	case ReplyKindBot:
		payload = BotResult{Bot: *r.Bot}
	case ReplyKindThread:
		payload = ThreadResult{Thread: *r.Thread}
	case ReplyKindClosedThreads:
		payload = *r.ClosedThreads
	case ReplyKindProject:
		payload = *r.Project
	case ReplyKindIMTest:
		payload = IMTestReplyResult{IMTest: *r.IMTest}
	case ReplyKindMCPSession:
		payload = MCPSessionResult{MCPSession: r.MCPSession}
	case ReplyKindText:
		text := ""
		if r.Text != nil {
			text = *r.Text
		}
		payload = TextResult{Text: text}
	case ReplyKindTailnetStatus:
		payload = TailnetStatusResult{TailnetStatus: *r.TailnetStatus}
	case ReplyKindTailnetPeers:
		if r.TailnetPeers != nil {
			payload = *r.TailnetPeers
		} else {
			payload = TailnetPeersResult{Peers: []TailnetPeer{}}
		}
	case ReplyKindTaskHistory:
		payload = r.TaskHistory
	case ReplyKindSearchMessages:
		payload = r.SearchMessages
	case ReplyKindSecretStatus:
		payload = SecretStatusResult{SecretStatus: *r.SecretStatus}
	default:
		return nil, fmt.Errorf("未知的 EngineReply 类型：%q", r.Kind)
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	return raw, nil
}

// decodeReplyResult 根据互不重叠的特征键无状态反序列化 result JSON 对象。
func decodeReplyResult(raw json.RawMessage) (EngineReply, error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		return EngineReply{}, err
	}
	switch {
	case hasKey(fields, "protocolVersion"):
		var v HelloResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindHello, Hello: &v}, nil
	case hasKey(fields, "snapshot"):
		var v SnapshotResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindSnapshot, Snapshot: &v}, nil
	case hasKey(fields, "data") && hasKey(fields, "totalSize"):
		var v FileChunkResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindFileChunk, FileChunk: &v}, nil
	case hasKey(fields, "bot"):
		var v BotResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindBot, Bot: &v.Bot}, nil
	case hasKey(fields, "thread"):
		var v ThreadResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindThread, Thread: &v.Thread}, nil
	case hasKey(fields, "closedThreads"):
		var v ClosedThreadsResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindClosedThreads, ClosedThreads: &v}, nil
	case hasKey(fields, "project"):
		var v ProjectResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindProject, Project: &v}, nil
	case hasKey(fields, "imTest"):
		var v IMTestReplyResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindIMTest, IMTest: &v.IMTest}, nil
	case hasKey(fields, "mcpSession"):
		var v MCPSessionResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindMCPSession, MCPSession: v.MCPSession}, nil
	case hasKey(fields, "text"):
		var v TextResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindText, Text: &v.Text}, nil
	case hasKey(fields, "tailnetStatus"):
		var v TailnetStatusResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindTailnetStatus, TailnetStatus: &v.TailnetStatus}, nil
	case hasKey(fields, "peers"):
		var v TailnetPeersResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindTailnetPeers, TailnetPeers: &v}, nil
	case hasKey(fields, "tasks"):
		var v TaskHistoryPage
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindTaskHistory, TaskHistory: &v}, nil
	case hasKey(fields, "conversations"):
		var v SearchMessagesPage
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindSearchMessages, SearchMessages: &v}, nil
	case hasKey(fields, "secretStatus"):
		var v SecretStatusResult
		if err := json.Unmarshal(raw, &v); err != nil {
			return EngineReply{}, err
		}
		return EngineReply{Kind: ReplyKindSecretStatus, SecretStatus: &v.SecretStatus}, nil
	default:
		return OKReply(), nil
	}
}

func hasKey(m map[string]json.RawMessage, k string) bool {
	_, ok := m[k]
	return ok
}

// EngineEvent 服务端广播给订阅客户端的增量事件。
type EngineEvent struct {
	Event string          `json:"event"`
	Data  json.RawMessage `json:"data"`
}

// NewEngineEvent 构造指定事件名与扁平数据载荷的 EngineEvent。
func NewEngineEvent(name string, data any) (EngineEvent, error) {
	raw, err := json.Marshal(data)
	if err != nil {
		return EngineEvent{}, err
	}
	return EngineEvent{Event: name, Data: raw}, nil
}

// 常用事件载荷结构体定义（保证所有非可选集合编码为 [] 或 {}）。

// BotsEventData bots 事件载荷。
type BotsEventData struct {
	Bots []Bot `json:"bots"`
}

// MarshalJSON 保证 bots 编码为 []。
func (d BotsEventData) MarshalJSON() ([]byte, error) {
	if d.Bots == nil {
		d.Bots = []Bot{}
	}
	type alias BotsEventData
	return json.Marshal(alias(d))
}

// AgentsEventData agents 事件载荷。
type AgentsEventData struct {
	Agents []ExternalAgent `json:"agents"`
}

// MarshalJSON 保证 agents 编码为 []。
func (d AgentsEventData) MarshalJSON() ([]byte, error) {
	if d.Agents == nil {
		d.Agents = []ExternalAgent{}
	}
	type alias AgentsEventData
	return json.Marshal(alias(d))
}

// InstalledAgentsEventData installedAgents 事件载荷。
type InstalledAgentsEventData struct {
	AgentIDs []string `json:"agentIds"`
}

// MarshalJSON 保证 agentIds 编码为 []。
func (d InstalledAgentsEventData) MarshalJSON() ([]byte, error) {
	if d.AgentIDs == nil {
		d.AgentIDs = []string{}
	}
	type alias InstalledAgentsEventData
	return json.Marshal(alias(d))
}

// ThreadsEventData threads 增量事件载荷：upserted 为新增或更新的话题，removedIds 为关闭后移除的话题 ID。
type ThreadsEventData struct {
	Upserted   []Thread `json:"upserted"`
	RemovedIDs []string `json:"removedIds"`
}

// MarshalJSON 保证 upserted 与 removedIds 均编码为 []。
func (d ThreadsEventData) MarshalJSON() ([]byte, error) {
	if d.Upserted == nil {
		d.Upserted = []Thread{}
	}
	if d.RemovedIDs == nil {
		d.RemovedIDs = []string{}
	}
	type alias ThreadsEventData
	return json.Marshal(alias(d))
}

// TasksEventData tasks 事件载荷。
type TasksEventData struct {
	Tasks []DispatchTask `json:"tasks"`
}

// MarshalJSON 保证 tasks 编码为 []。
func (d TasksEventData) MarshalJSON() ([]byte, error) {
	if d.Tasks == nil {
		d.Tasks = []DispatchTask{}
	}
	type alias TasksEventData
	return json.Marshal(alias(d))
}

// TaskStepsEventData taskSteps 事件载荷。
type TaskStepsEventData struct {
	Task DispatchTask `json:"task"`
}

// SurfacesEventData surfaces 事件载荷。
type SurfacesEventData struct {
	Surfaces []BotSurface `json:"surfaces"`
}

// MarshalJSON 保证 surfaces 编码为 []。
func (d SurfacesEventData) MarshalJSON() ([]byte, error) {
	if d.Surfaces == nil {
		d.Surfaces = []BotSurface{}
	}
	type alias SurfacesEventData
	return json.Marshal(alias(d))
}

// SchedulesEventData schedules 事件载荷。
type SchedulesEventData struct {
	Schedules []BotSchedule `json:"schedules"`
}

// MarshalJSON 保证 schedules 编码为 []。
func (d SchedulesEventData) MarshalJSON() ([]byte, error) {
	if d.Schedules == nil {
		d.Schedules = []BotSchedule{}
	}
	type alias SchedulesEventData
	return json.Marshal(alias(d))
}

// ThreadStatusesEventData threadStatuses 事件载荷（按话题 ID 索引）。
type ThreadStatusesEventData struct {
	ThreadStatuses map[string]BotRuntimeStatus `json:"threadStatuses"`
}

// MarshalJSON 保证 threadStatuses 编码为 {}。
func (d ThreadStatusesEventData) MarshalJSON() ([]byte, error) {
	if d.ThreadStatuses == nil {
		d.ThreadStatuses = map[string]BotRuntimeStatus{}
	}
	type alias ThreadStatusesEventData
	return json.Marshal(alias(d))
}

// SessionTitlesEventData sessionTitles 事件载荷。
type SessionTitlesEventData struct {
	SessionTitles map[string]string `json:"sessionTitles"`
}

// MarshalJSON 保证 sessionTitles 编码为 {}。
func (d SessionTitlesEventData) MarshalJSON() ([]byte, error) {
	if d.SessionTitles == nil {
		d.SessionTitles = map[string]string{}
	}
	type alias SessionTitlesEventData
	return json.Marshal(alias(d))
}

// ThreadActivitiesEventData threadActivities 事件载荷（按话题 ID 索引）。
type ThreadActivitiesEventData struct {
	ThreadActivities map[string]BotActivity `json:"threadActivities"`
}

// MarshalJSON 保证 threadActivities 编码为 {}。
func (d ThreadActivitiesEventData) MarshalJSON() ([]byte, error) {
	if d.ThreadActivities == nil {
		d.ThreadActivities = map[string]BotActivity{}
	}
	type alias ThreadActivitiesEventData
	return json.Marshal(alias(d))
}

// SubagentsEventData subagents 事件载荷（按父话题 ID 索引）。
type SubagentsEventData struct {
	SubagentsByThread map[string][]SubagentTerminalInfo `json:"subagentsByThread"`
}

// MarshalJSON 保证 subagentsByThread 编码为 {} 且内部切片为 []。
func (d SubagentsEventData) MarshalJSON() ([]byte, error) {
	sanitized := make(map[string][]SubagentTerminalInfo, len(d.SubagentsByThread))
	for k, v := range d.SubagentsByThread {
		if v == nil {
			sanitized[k] = []SubagentTerminalInfo{}
		} else {
			sanitized[k] = v
		}
	}
	d.SubagentsByThread = sanitized
	type alias SubagentsEventData
	return json.Marshal(alias(d))
}

// IMStatusesEventData imStatuses 事件载荷。
type IMStatusesEventData struct {
	IMStatuses []IMChannelStatusEntry `json:"imStatuses"`
}

// MarshalJSON 保证 imStatuses 编码为 []。
func (d IMStatusesEventData) MarshalJSON() ([]byte, error) {
	if d.IMStatuses == nil {
		d.IMStatuses = []IMChannelStatusEntry{}
	}
	type alias IMStatusesEventData
	return json.Marshal(alias(d))
}

// ServerSettingsEventData serverSettings 事件载荷。
type ServerSettingsEventData struct {
	ServerSettings ServerSettings `json:"serverSettings"`
}

// SharedSkillsEventData sharedSkills 事件载荷。
type SharedSkillsEventData struct {
	SharedSkills []string `json:"sharedSkills"`
}

// MarshalJSON 保证 sharedSkills 编码为 []。
func (d SharedSkillsEventData) MarshalJSON() ([]byte, error) {
	if d.SharedSkills == nil {
		d.SharedSkills = []string{}
	}
	type alias SharedSkillsEventData
	return json.Marshal(alias(d))
}

// ReadCursorsEventData readCursors 事件载荷。
type ReadCursorsEventData struct {
	ReadCursors map[string]Timestamp `json:"readCursors"`
}

// MarshalJSON 保证 readCursors 编码为 {}。
func (d ReadCursorsEventData) MarshalJSON() ([]byte, error) {
	if d.ReadCursors == nil {
		d.ReadCursors = map[string]Timestamp{}
	}
	type alias ReadCursorsEventData
	return json.Marshal(alias(d))
}

// RexInstalledEventData rexInstalled 事件载荷。
type RexInstalledEventData struct {
	IsRexInstalled bool `json:"isRexInstalled"`
}

// SpeechRecognitionAvailableEventData speechRecognitionAvailable 事件载荷。
type SpeechRecognitionAvailableEventData struct {
	SpeechRecognitionAvailable bool `json:"speechRecognitionAvailable"`
}

type ProjectsEventData struct {
	Projects      []Project                      `json:"projects"`
	ProjectBoards map[string]ProjectBoardSummary `json:"projectBoards"`
}

func (d ProjectsEventData) MarshalJSON() ([]byte, error) {
	type alias ProjectsEventData
	a := alias(d)
	if a.Projects == nil {
		a.Projects = []Project{}
	}
	if a.ProjectBoards == nil {
		a.ProjectBoards = map[string]ProjectBoardSummary{}
	}
	return json.Marshal(a)
}

// GeneratedContentsEventData generatedContents 事件载荷（全量生成内容列表替换）。
type GeneratedContentsEventData struct {
	GeneratedContents []GeneratedContentMeta `json:"generatedContents"`
}

// MarshalJSON 保证 generatedContents 编码为 []。
func (d GeneratedContentsEventData) MarshalJSON() ([]byte, error) {
	if d.GeneratedContents == nil {
		d.GeneratedContents = []GeneratedContentMeta{}
	}
	type alias GeneratedContentsEventData
	return json.Marshal(alias(d))
}

// BotModelsEventData botModels 事件载荷。
type BotModelsEventData struct {
	BotModels map[string]string `json:"botModels"`
}

// MarshalJSON 保证 botModels 编码为 {}。
func (d BotModelsEventData) MarshalJSON() ([]byte, error) {
	if d.BotModels == nil {
		d.BotModels = map[string]string{}
	}
	type alias BotModelsEventData
	return json.Marshal(alias(d))
}

// AgentModelsEventData agentModels 事件载荷。
type AgentModelsEventData struct {
	AgentModels map[string][]AgentModelOption `json:"agentModels"`
}

// MarshalJSON 保证 agentModels 编码为 {} 且各数组非 null。
func (d AgentModelsEventData) MarshalJSON() ([]byte, error) {
	clean := make(map[string][]AgentModelOption, len(d.AgentModels))
	for k, v := range d.AgentModels {
		if v == nil {
			clean[k] = []AgentModelOption{}
		} else {
			clean[k] = v
		}
	}
	type alias AgentModelsEventData
	return json.Marshal(alias(AgentModelsEventData{AgentModels: clean}))
}

// BotUsagesEventData botUsages 事件载荷。
type BotUsagesEventData struct {
	BotUsages map[string]BotUsage `json:"botUsages"`
}

// MarshalJSON 保证 botUsages 编码为 {}。
func (d BotUsagesEventData) MarshalJSON() ([]byte, error) {
	if d.BotUsages == nil {
		d.BotUsages = map[string]BotUsage{}
	}
	type alias BotUsagesEventData
	return json.Marshal(alias(d))
}

// NotifyEventData notify 事件载荷。
type NotifyEventData struct {
	BotID          string              `json:"botId"`
	ConversationID *string             `json:"conversationId,omitempty"`
	Notification   BotNotificationKind `json:"notification"`
}

// ClearNotificationsEventData clearNotifications 事件载荷。
type ClearNotificationsEventData struct {
	BotID string `json:"botId"`
}

// ToastEventData toast 事件载荷。
type ToastEventData struct {
	Message        string  `json:"message"`
	ConversationID *string `json:"conversationId,omitempty"`
}

// IsKnownEventName 判断事件名是否属于 Protocol v10 已知事件全集。
func IsKnownEventName(name string) bool {
	switch name {
	case EventBots, EventAgents, EventInstalledAgents, EventThreads,
		EventTasks, EventTasksChanged, EventTaskSteps, EventSurfaces, EventSchedules,
		EventThreadStatuses, EventSessionTitles, EventThreadActivities, EventSubagents,
		EventIMStatuses, EventServerSettings, EventSharedSkills,
		EventReadCursors, EventRexInstalled, EventSpeechRecognitionAvailable, EventBotModels,
		EventAgentModels, EventBotUsages, EventNotify, EventClearNotifications, EventToast,
		EventGeneratedContents, EventProjects:
		return true
	default:
		return false
	}
}

// ServerFrameKind 标识服务端发往客户端的顶层帧类型。
type ServerFrameKind string

// ServerFrame 顶层帧类型常量。
const (
	// ServerFrameReply 请求应答帧。
	ServerFrameReply ServerFrameKind = "reply"
	// ServerFrameEvent 广播事件帧。
	ServerFrameEvent ServerFrameKind = "event"
	// ServerFrameInvoke Mac 系统能力反向调用帧。
	ServerFrameInvoke ServerFrameKind = "invoke"
)

// ServerFrame 服务端发往客户端的顶层帧。
type ServerFrame struct {
	Kind    ServerFrameKind
	ReplyID int
	Reply   *EngineReply
	Event   *EngineEvent
	Seq     *int
	Invoke  *SystemActionRequest
}

// NewReplyFrame 构造应答顶层帧。
func NewReplyFrame(id int, reply EngineReply) ServerFrame {
	return ServerFrame{Kind: ServerFrameReply, ReplyID: id, Reply: &reply}
}

// NewEventFrame 构造带可选 seq 的事件顶层帧。
func NewEventFrame(event EngineEvent, seq *int) ServerFrame {
	return ServerFrame{Kind: ServerFrameEvent, Event: &event, Seq: seq}
}

// NewInvokeFrame 构造 Mac 反向调用顶层帧。
func NewInvokeFrame(req SystemActionRequest) ServerFrame {
	return ServerFrame{Kind: ServerFrameInvoke, Invoke: &req}
}

// MarshalJSON 将 ServerFrame 编码为 Protocol v10 顶层 JSON 帧。
func (f ServerFrame) MarshalJSON() ([]byte, error) {
	switch f.Kind {
	case ServerFrameReply:
		if f.Reply == nil {
			return nil, fmt.Errorf("reply 帧缺少 Reply 载荷")
		}
		if f.Reply.Kind == ReplyKindFailure || f.Reply.Error != nil {
			rpcErr := f.Reply.Error
			if rpcErr == nil {
				rpcErr = NewRPCError(ErrCodeFailed, "failed")
			}
			return json.Marshal(struct {
				ID    int       `json:"id"`
				Error *RPCError `json:"error"`
			}{
				ID:    f.ReplyID,
				Error: rpcErr,
			})
		}
		res, err := f.Reply.marshalResultPayload()
		if err != nil {
			return nil, err
		}
		return json.Marshal(struct {
			ID     int             `json:"id"`
			Result json.RawMessage `json:"result"`
		}{
			ID:     f.ReplyID,
			Result: res,
		})
	case ServerFrameEvent:
		if f.Event == nil {
			return nil, fmt.Errorf("event 帧缺少 Event 载荷")
		}
		data := f.Event.Data
		if len(bytes.TrimSpace(data)) == 0 {
			data = json.RawMessage("{}")
		}
		return json.Marshal(struct {
			Event string          `json:"event"`
			Seq   *int            `json:"seq,omitempty"`
			Data  json.RawMessage `json:"data"`
		}{
			Event: f.Event.Event,
			Seq:   f.Seq,
			Data:  data,
		})
	case ServerFrameInvoke:
		if f.Invoke == nil {
			return nil, fmt.Errorf("invoke 帧缺少 Invoke 载荷")
		}
		return json.Marshal(struct {
			Invoke *SystemActionRequest `json:"invoke"`
		}{
			Invoke: f.Invoke,
		})
	default:
		return nil, fmt.Errorf("未知的 ServerFrame 类型：%q", f.Kind)
	}
}

// InboundServerFrame 客户端解码服务端入站帧的结果（对未知事件静默降级并保留 seq）。
type InboundServerFrame struct {
	Frame            *ServerFrame
	UnknownEventName string
	UnknownEventSeq  *int
}

// DecodeServerFrame 解码服务端发来的 JSON 帧，遇到不认识的事件名时静默返回 UnknownEventName 与 seq。
func DecodeServerFrame(data []byte) (InboundServerFrame, error) {
	var envelope struct {
		ID     *int                 `json:"id"`
		Result json.RawMessage      `json:"result"`
		Error  *RPCError            `json:"error"`
		Event  *string              `json:"event"`
		Seq    *int                 `json:"seq"`
		Data   json.RawMessage      `json:"data"`
		Invoke *SystemActionRequest `json:"invoke"`
	}
	if err := json.Unmarshal(data, &envelope); err != nil {
		return InboundServerFrame{}, err
	}
	if envelope.Invoke != nil {
		f := NewInvokeFrame(*envelope.Invoke)
		return InboundServerFrame{Frame: &f}, nil
	}
	if envelope.Event != nil {
		name := *envelope.Event
		if !IsKnownEventName(name) {
			return InboundServerFrame{UnknownEventName: name, UnknownEventSeq: envelope.Seq}, nil
		}
		evData := envelope.Data
		if len(bytes.TrimSpace(evData)) == 0 {
			evData = json.RawMessage("{}")
		}
		f := NewEventFrame(EngineEvent{Event: name, Data: evData}, envelope.Seq)
		return InboundServerFrame{Frame: &f}, nil
	}
	if envelope.ID != nil {
		if envelope.Error != nil {
			r := EngineReply{Kind: ReplyKindFailure, Error: envelope.Error}
			f := NewReplyFrame(*envelope.ID, r)
			return InboundServerFrame{Frame: &f}, nil
		}
		if len(bytes.TrimSpace(envelope.Result)) > 0 {
			r, err := decodeReplyResult(envelope.Result)
			if err != nil {
				return InboundServerFrame{}, err
			}
			f := NewReplyFrame(*envelope.ID, r)
			return InboundServerFrame{Frame: &f}, nil
		}
		f := NewReplyFrame(*envelope.ID, OKReply())
		return InboundServerFrame{Frame: &f}, nil
	}
	return InboundServerFrame{}, fmt.Errorf("无法识别的 ServerFrame")
}
