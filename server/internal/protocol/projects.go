package protocol

import (
	"encoding/json"
	"strings"
)

// Project 状态与记忆命名空间常量。
const (
	// ProjectStatusActive 项目活跃，可派单与写看板。
	ProjectStatusActive = "active"
	// ProjectStatusArchiving 项目归档中，拒绝新派单与延迟唤醒。
	ProjectStatusArchiving = "archiving"
	// ProjectStatusArchived 项目已归档，看板冻结、项目角色停服。
	ProjectStatusArchived = "archived"
	// ProjectMemoryNamespacePrefix 项目共享记忆命名空间前缀（project-<id>）。
	ProjectMemoryNamespacePrefix = "project-"
)

// Project 看板事件种类常量。
const (
	// BoardEntryKindRoot 用户根请求事件。
	BoardEntryKindRoot = "root"
	// BoardEntryKindDispatch Bot 间派单事件。
	BoardEntryKindDispatch = "dispatch"
	// BoardEntryKindReply 任务回复事件。
	BoardEntryKindReply = "reply"
	// BoardEntryKindNote 普通说明或拒绝记录事件。
	BoardEntryKindNote = "note"
	// BoardEntryKindCard 卡片创建/更新事件（唯一改变卡片投影的事件）。
	BoardEntryKindCard = "card"
	// BoardEntryKindFeedback 用户反馈事件。
	BoardEntryKindFeedback = "feedback"
	// BoardEntryKindSubagent 异步子代理汇报事件。
	BoardEntryKindSubagent = "subagent"
	// BoardEntryKindRead 话题已读水位推进事件。
	BoardEntryKindRead = "read"
	// BoardEntryKindWake 自动唤醒扣次事件。
	BoardEntryKindWake = "wake"
	// BoardEntryKindSystem 引擎系统事件（含熔断）。
	BoardEntryKindSystem = "system"
)

// 卡片状态常量。
const (
	// BoardCardTodo 待办。
	BoardCardTodo = "todo"
	// BoardCardDoing 进行中。
	BoardCardDoing = "doing"
	// BoardCardBlocked 阻塞。
	BoardCardBlocked = "blocked"
	// BoardCardDone 已完成。
	BoardCardDone = "done"
	// BoardUserActorID 用户作为看板操作者的保留 BotID。
	BoardUserActorID = "user"
	// BoardCircuitBreakDedupPrefix 熔断系统条目的去重键前缀（后接 turnId）。
	BoardCircuitBreakDedupPrefix = "circuit-break:"
)

// Project 项目实体（state/projects.json）。
type Project struct {
	ID           string     `json:"id"`
	Name         string     `json:"name"`
	Dir          *string    `json:"dir,omitempty"`
	LeadBotID    string     `json:"leadBotId"`
	MemberBotIDs []string   `json:"memberBotIds"`
	Status       string     `json:"status"`
	Implicit     bool       `json:"implicit,omitempty"`
	RootTaskID   *string    `json:"rootTaskId,omitempty"`
	CreatedAt    Timestamp  `json:"createdAt"`
	ArchivedAt   *Timestamp `json:"archivedAt,omitempty"`
}

// MarshalJSON 保证 memberBotIds 编码为 []。
func (p Project) MarshalJSON() ([]byte, error) {
	type alias Project
	a := alias(p)
	if a.MemberBotIDs == nil {
		a.MemberBotIDs = []string{}
	}
	return json.Marshal(a)
}

// Normalize 补齐项目默认状态与成员列表。
func (p *Project) Normalize() {
	if p.Status == "" {
		p.Status = ProjectStatusActive
	}
	if p.MemberBotIDs == nil {
		p.MemberBotIDs = []string{}
	}
}

// MemoryNamespace 返回项目共享记忆命名空间 project-<id>。
func (p Project) MemoryNamespace() string {
	return ProjectMemoryNamespacePrefix + p.ID
}

// BoardActor 看板事件参与方（Bot 或用户）。
type BoardActor struct {
	BotID    string `json:"botId,omitempty"`
	ThreadID string `json:"threadId,omitempty"`
	Name     string `json:"name,omitempty"`
}

// BoardCard 看板任务卡。
type BoardCard struct {
	ID         string   `json:"id"`
	Rev        int      `json:"rev"`
	Title      string   `json:"title"`
	Status     string   `json:"status"`
	OwnerBotID string   `json:"ownerBotId"`
	ThreadID   string   `json:"threadId,omitempty"`
	Result     string   `json:"result,omitempty"`
	Artifacts  []string `json:"artifacts"`
}

// MarshalJSON 保证 artifacts 编码为 []。
func (c BoardCard) MarshalJSON() ([]byte, error) {
	type alias BoardCard
	a := alias(c)
	if a.Artifacts == nil {
		a.Artifacts = []string{}
	}
	return json.Marshal(a)
}

// IsValidBoardCardStatus 判断卡片状态是否为合法枚举值。
func IsValidBoardCardStatus(status string) bool {
	switch status {
	case BoardCardTodo, BoardCardDoing, BoardCardBlocked, BoardCardDone:
		return true
	default:
		return false
	}
}

// BoardEntry 项目共享看板单条日志记录（projects/<id>/board.jsonl）。
type BoardEntry struct {
	Seq          int         `json:"seq"`
	Timestamp    Timestamp   `json:"ts"`
	Kind         string      `json:"kind"`
	TurnID       string      `json:"turnId,omitempty"`
	From         *BoardActor `json:"from,omitempty"`
	To           *BoardActor `json:"to,omitempty"`
	TaskID       string      `json:"taskId,omitempty"`
	ParentTaskID string      `json:"parentTaskId,omitempty"`
	Text         string      `json:"text,omitempty"`
	Card         *BoardCard  `json:"card,omitempty"`
	Depth        int         `json:"depth,omitempty"`
	DedupKey     string      `json:"dedupKey,omitempty"`
	ReadSeq      int         `json:"readSeq,omitempty"`
}

// ProjectBoardSummary 面向客户端的轻量看板派生摘要（不推送 board.jsonl 条目流）。
type ProjectBoardSummary struct {
	ProjectID      string                      `json:"projectId"`
	Cards          []BoardCard                 `json:"cards"`
	ThreadStatuses map[string]BotRuntimeStatus `json:"threadStatuses"`
}

// MarshalJSON 保证 cards 与 threadStatuses 非 null。
func (s ProjectBoardSummary) MarshalJSON() ([]byte, error) {
	type alias ProjectBoardSummary
	a := alias(s)
	if a.Cards == nil {
		a.Cards = []BoardCard{}
	}
	if a.ThreadStatuses == nil {
		a.ThreadStatuses = map[string]BotRuntimeStatus{}
	}
	return json.Marshal(a)
}

// IsExplicitProject 判断是否为对客户端展示的项目（排除隐式项目）。
func IsExplicitProject(p Project) bool {
	return !p.Implicit && strings.TrimSpace(p.ID) != ""
}
