package protocol

import (
	"encoding/json"
)

const (
	// ProjectIDPrefix 自动生成项目 ID 的前缀（store 据此区分项目看板与旧按根任务看板路径）。
	ProjectIDPrefix = "prj-"
	// ProjectStatusActive 项目活跃，可派单与写看板。
	ProjectStatusActive = "active"
	// ProjectStatusArchiving 项目归档中，拒绝新派单与延迟唤醒。
	ProjectStatusArchiving = "archiving"
	// ProjectStatusArchived 项目已归档，看板冻结、项目角色停服。
	ProjectStatusArchived = "archived"
	// ProjectMemoryNamespacePrefix 项目共享记忆命名空间前缀（project-<id>）。
	ProjectMemoryNamespacePrefix = "project-"
	// BoardUserActorID 用户作为看板操作者的保留 BotID。
	BoardUserActorID = "user"
	// BoardCircuitBreakDedupPrefix 熔断系统条目的去重键前缀（后接 turnId 或看板键）。
	BoardCircuitBreakDedupPrefix = "circuit-break:"
)

type Project struct {
	ID           string     `json:"id"`
	Name         string     `json:"name"`
	Dir          *string    `json:"dir,omitempty"`
	LeadBotID    string     `json:"leadBotId"`
	MemberBotIDs []string   `json:"memberBotIds"`
	Status       string     `json:"status"`
	CreatedAt    Timestamp  `json:"createdAt"`
	ArchivedAt   *Timestamp `json:"archivedAt,omitempty"`
}

func (p Project) MarshalJSON() ([]byte, error) {
	type alias Project
	a := alias(p)
	if a.MemberBotIDs == nil {
		a.MemberBotIDs = []string{}
	}
	return json.Marshal(a)
}

func (p *Project) Normalize() {
	if p.Status == "" {
		p.Status = ProjectStatusActive
	}
	if p.MemberBotIDs == nil {
		p.MemberBotIDs = []string{}
	}
}

func (p Project) MemoryNamespace() string { return ProjectMemoryNamespacePrefix + p.ID }
