package mcp

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func buildMemoryTools(caller protocol.Bot, memory MemoryBackend) []Tool {
	isLead := caller.IsLead
	shared := SharedMemoryNamespace

	tagsProp := map[string]any{
		"type":        "array",
		"items":       map[string]any{"type": "string"},
		"description": "可选标签",
	}

	withNamespace := func(props map[string]map[string]any, hint string) map[string]map[string]any {
		if !isLead {
			return props
		}
		props["namespace"] = strProp(hint)
		return props
	}

	limitArg := func(args map[string]any) int {
		if v, ok := intArg(args, "limit"); ok && v > 0 {
			return v
		}
		return DefaultMemoryLimit
	}

	searchDesc := fmt.Sprintf("按关键词（空格分隔，中文也可）搜索你自己的与共享（%s）的记忆。", shared)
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

	return []Tool{
		{
			Name:        "bot_memory_search",
			Group:       protocol.ToolGroupMemory,
			Description: searchDesc,
			Properties: withNamespace(map[string]map[string]any{
				"query": {"type": "string"},
				"limit": {"type": "integer"},
			}, "可选：某个 namespace，或 all 搜全部"),
			Required: []string{"query"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				query, err := requiredTextArg(args, "query")
				if err != nil {
					return "", err
				}
				records, err := memory.Search(ctx, caller, query, optionalTextArg(args, "namespace"), limitArg(args))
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
				"namespace": {"type": "string"},
				"limit":     {"type": "integer"},
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				records, err := memory.List(ctx, caller, optionalTextArg(args, "namespace"), limitArg(args))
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
			Properties: withNamespace(map[string]map[string]any{
				"title":   {"type": "string"},
				"content": {"type": "string"},
				"tags":    tagsProp,
			}, fmt.Sprintf("可选：%s 或某个 Bot 的 namespace", shared)),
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
				rec, err := memory.Save(ctx, caller, title, content, tagListArg(args), optionalTextArg(args, "namespace"))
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
