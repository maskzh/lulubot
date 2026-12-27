package mcp

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 记忆命名空间语义别名（项目话题下供 Agent 直接传 bot / project / shared）。
const (
	// MemoryScopeBot 当前 Bot 私有记忆的语义别名。
	MemoryScopeBot = "bot"
	// MemoryScopeProject 当前项目共享记忆的语义别名。
	MemoryScopeProject = "project"
	// MemoryScopeShared 跨项目共享记忆的语义别名。
	MemoryScopeShared = "shared"
)

// buildMemoryTools 构造记忆工具集，并在项目话题下支持 bot / project / shared 三级别名。
func buildMemoryTools(caller protocol.Bot, memory MemoryBackend, projectNS string, projectWritable bool) []Tool {
	isLead := caller.IsLead
	hasProject := projectNS != ""
	shared := SharedMemoryNamespace
	// 活跃项目所有成员都可写项目记忆；归档项目只读，不暴露 save 的 namespace 参数
	exposeSaveNamespace := isLead || (hasProject && projectWritable)

	tagsProp := map[string]any{
		"type":        "array",
		"items":       map[string]any{"type": "string"},
		"description": "可选标签",
	}

	limitArg := func(args map[string]any) int {
		if v, ok := intArg(args, "limit"); ok && v > 0 {
			return v
		}
		return DefaultMemoryLimit
	}

	searchDesc := fmt.Sprintf("按关键词（空格分隔，中文也可）搜索你自己的（bot）与共享（%s）的记忆。", shared)
	listDesc := fmt.Sprintf("列出你自己的记忆，用于整理（合并重复、更新过时、删掉没用的）。namespace 传 %s 可查看共享记忆。", shared)
	saveDesc := "保存一条你自己的记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。共享记忆只有 lead 能写，对所有 Bot 都适用的事实请告诉 lead。"
	updateDesc := "修改你自己的一条记忆（按 id，只传要改的字段）。"
	deleteDesc := "删除你自己的一条记忆（按 id）。"
	if isLead {
		searchDesc = fmt.Sprintf("按关键词（空格分隔，中文也可）搜索记忆。默认搜你自己的与共享（%s）的；可用 namespace 指定某个 Bot 的或 all。", shared)
		listDesc = fmt.Sprintf("列出记忆，用于整理（合并重复、更新过时、删掉没用的）。默认列你自己的；namespace 可指定共享（%s）、某个 Bot 的或 all。", shared)
		saveDesc = fmt.Sprintf("保存一条记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。默认存到你自己的；对所有 Bot 都适用的事实存到共享（namespace 传 %s），只有你能写共享记忆。", shared)
		updateDesc = "修改一条记忆（按 id，只传要改的字段）。"
		deleteDesc = "删除一条记忆（按 id）。"
	}
	if hasProject {
		if isLead {
			searchDesc = fmt.Sprintf("按关键词（空格分隔，中文也可）搜索记忆。默认搜你自己的（bot）、本项目（project）与共享（%s）的；可用 namespace 指定 project、bot、shared、某个 Bot 的或 all。", shared)
			listDesc = fmt.Sprintf("列出记忆，用于整理（合并重复、更新过时、删掉没用的）。默认列你自己的；namespace 可指定 project（本项目）、bot（自己）、shared（%s）、某个 Bot 的或 all。", shared)
		} else {
			searchDesc = fmt.Sprintf("按关键词（空格分隔，中文也可）搜索记忆。默认搜本项目（project）、你自己的（bot）与共享（%s）的；可用 namespace 指定 project、bot 或 shared。", shared)
			listDesc = fmt.Sprintf("列出记忆，用于整理（合并重复、更新过时、删掉没用的）。默认列你自己的（bot）；namespace 可传 project 查看本项目共享记忆，或 shared 查看共享（%s）记忆。", shared)
		}
		if isLead {
			if projectWritable {
				saveDesc = fmt.Sprintf("保存一条记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。默认存到你自己的（bot）；namespace 可传 project（本项目决策、架构拍板与踩坑，供全体成员共享）、shared（%s，跨项目通用事实）或某个 Bot 的。", shared)
				updateDesc = "修改一条记忆（按 id，只传要改的字段）：你自己的、本项目共享记忆（project）或其他 Bot 的记忆。"
				deleteDesc = "删除一条记忆（按 id）：你自己的、本项目共享记忆（project）或其他 Bot 的记忆。"
			} else {
				saveDesc = fmt.Sprintf("保存一条记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。默认存到你自己的（bot）；当前项目记忆只读，不能写入 project；可传 shared（%s，跨项目通用事实）或某个 Bot 的。", shared)
				updateDesc = "修改一条记忆（按 id，只传要改的字段）；当前项目记忆只读，不能修改 project。"
				deleteDesc = "删除一条记忆（按 id）；当前项目记忆只读，不能删除 project。"
			}
		} else if projectWritable {
			saveDesc = fmt.Sprintf("保存一条记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。默认存到你自己的（bot）；本项目决策、架构拍板与踩坑可传 namespace=\"project\" 写入项目记忆，供全体成员共享；%s 只有 lead 能写，跨项目通用事实请告诉 lead。", shared)
			updateDesc = "修改一条记忆（按 id，只传要改的字段）：你自己的记忆或本项目共享记忆（project）。"
			deleteDesc = "删除一条记忆（按 id）：你自己的记忆或本项目共享记忆（project）。"
		} else {
			saveDesc = fmt.Sprintf("保存一条你自己的记忆（用户偏好、项目背景、做过的决定、踩过的坑），长期保存。当前项目记忆只读，不能写入 project；共享记忆（%s）只有 lead 能写，跨项目通用事实请告诉 lead。", shared)
			updateDesc = "修改你自己的一条记忆（按 id，只传要改的字段）；当前项目记忆只读。"
			deleteDesc = "删除你自己的一条记忆（按 id）；当前项目记忆只读。"
		}
	}

	searchNamespaceHint := "可选：某个 namespace，或 all 搜全部"
	if hasProject {
		searchNamespaceHint = fmt.Sprintf("可选：%s（本项目）、%s（自己）、%s（共享）、某个 namespace，或 all 搜全部", MemoryScopeProject, MemoryScopeBot, shared)
	}
	saveNamespaceHint := fmt.Sprintf("可选：%s 或某个 Bot 的 namespace", shared)
	if hasProject {
		if isLead {
			if projectWritable {
				saveNamespaceHint = fmt.Sprintf("可选：%s（本项目）、%s（共享）或某个 Bot 的 namespace", MemoryScopeProject, shared)
			} else {
				saveNamespaceHint = fmt.Sprintf("可选：%s（共享）或某个 Bot 的 namespace（当前项目记忆只读）", shared)
			}
		} else if projectWritable {
			saveNamespaceHint = fmt.Sprintf("可选：%s（本项目共享记忆）或 %s（你自己的）", MemoryScopeProject, MemoryScopeBot)
		} else {
			saveNamespaceHint = fmt.Sprintf("可选：%s（你自己的；当前项目记忆只读）", MemoryScopeBot)
		}
	}

	return []Tool{
		{
			Name:        "bot_memory_search",
			Group:       protocol.ToolGroupMemory,
			Description: searchDesc,
			Properties: func() map[string]map[string]any {
				props := map[string]map[string]any{
					"query": {"type": "string"},
					"limit": {"type": "integer"},
				}
				if isLead || hasProject {
					props["namespace"] = strProp(searchNamespaceHint)
				}
				return props
			}(),
			Required: []string{"query"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				query, err := requiredTextArg(args, "query")
				if err != nil {
					return "", err
				}
				namespace, err := resolveMemoryNamespace(optionalTextArg(args, "namespace"), caller, projectNS)
				if err != nil {
					return "", err
				}
				records, err := memory.Search(ctx, caller, query, namespace, limitArg(args))
				if err != nil {
					return "", err
				}
				return FormatMemoryRecords(records), nil
			},
		},
		{
			Name:        "bot_memory_list",
			Group:       protocol.ToolGroupMemory,
			Description: listDesc,
			Properties: map[string]map[string]any{
				"namespace": strProp(searchNamespaceHint),
				"limit":     {"type": "integer"},
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				namespace, err := resolveMemoryNamespace(optionalTextArg(args, "namespace"), caller, projectNS)
				if err != nil {
					return "", err
				}
				records, err := memory.List(ctx, caller, namespace, limitArg(args))
				if err != nil {
					return "", err
				}
				return FormatMemoryRecords(records), nil
			},
		},
		{
			Name:        "bot_memory_save",
			Group:       protocol.ToolGroupMemory,
			Description: saveDesc,
			Properties: func() map[string]map[string]any {
				props := map[string]map[string]any{
					"title":   {"type": "string"},
					"content": {"type": "string"},
					"tags":    tagsProp,
				}
				if exposeSaveNamespace {
					props["namespace"] = strProp(saveNamespaceHint)
				}
				return props
			}(),
			Required: []string{"title", "content"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				title, err := requiredTextArg(args, "title")
				if err != nil {
					return "", err
				}
				content, err := requiredTextArg(args, "content")
				if err != nil {
					return "", err
				}
				namespace, err := resolveMemoryNamespace(optionalTextArg(args, "namespace"), caller, projectNS)
				if err != nil {
					return "", err
				}
				rec, err := memory.Save(ctx, caller, title, content, tagListArg(args), namespace)
				if err != nil {
					return "", err
				}
				return fmt.Sprintf("已保存：%s（%s）", rec.ID, rec.Namespace), nil
			},
		},
		{
			Name:        "bot_memory_update",
			Group:       protocol.ToolGroupMemory,
			Description: updateDesc,
			Properties: map[string]map[string]any{
				"id":      {"type": "string"},
				"title":   {"type": "string"},
				"content": {"type": "string"},
				"tags":    tagsProp,
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				rec, err := memory.Update(ctx, caller, id, optionalTextArg(args, "title"), optionalTextArg(args, "content"), tagListArg(args))
				if err != nil {
					return "", err
				}
				return fmt.Sprintf("已更新：%s", rec.ID), nil
			},
		},
		{
			Name:        "bot_memory_delete",
			Group:       protocol.ToolGroupMemory,
			Description: deleteDesc,
			Properties: map[string]map[string]any{
				"id": {"type": "string"},
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				if err := memory.Delete(ctx, caller, id); err != nil {
					return "", err
				}
				return fmt.Sprintf("已删除：%s", id), nil
			},
		},
	}
}

// resolveMemoryNamespace 将 bot / project / shared 语义别名映射为真实记忆命名空间，其余值原样透传。
func resolveMemoryNamespace(raw *string, caller protocol.Bot, projectNS string) (*string, error) {
	if raw == nil {
		return nil, nil
	}
	trimmed := strings.TrimSpace(*raw)
	if trimmed == "" {
		return nil, nil
	}
	switch trimmed {
	case MemoryScopeBot:
		ns := caller.MemoryNamespace
		return &ns, nil
	case MemoryScopeProject:
		if projectNS == "" {
			return nil, ToolError{Message: "当前话题不属于项目，无法使用 project 记忆"}
		}
		ns := projectNS
		return &ns, nil
	case MemoryScopeShared:
		ns := SharedMemoryNamespace
		return &ns, nil
	}
	return &trimmed, nil
}

func tagListArg(args map[string]any) []string {
	raw, ok := args["tags"]
	if !ok || raw == nil {
		return nil
	}
	switch v := raw.(type) {
	case []any:
		out := make([]string, 0, len(v))
		for _, item := range v {
			if s, ok := item.(string); ok {
				out = append(out, s)
			}
		}
		return out
	case []string:
		return append([]string{}, v...)
	case string:
		trimmed := strings.TrimSpace(v)
		if trimmed == "" {
			return nil
		}
		parts := strings.Split(trimmed, ",")
		out := make([]string, 0, len(parts))
		for _, p := range parts {
			if t := strings.TrimSpace(p); t != "" {
				out = append(out, t)
			}
		}
		return out
	default:
		return nil
	}
}
