package mcp

import (
	"context"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// SearchProvider 联网搜索与网页抓取能力提供者接口：新增搜索服务只需实现该接口并注入 ToolboxConfig。
type SearchProvider interface {
	// Name 返回提供者名称。
	Name() string
	// Search 执行联网搜索并返回文本结果。
	Search(ctx context.Context, args map[string]any) (string, error)
	// Fetch 抓取 http(s) 网页并返回文本结果。
	Fetch(ctx context.Context, args map[string]any) (string, error)
}

// buildSearchTools 构造 LuluBot 自身的搜索工具（web_search / web_fetch）。
func buildSearchTools(provider SearchProvider) []Tool {
	if provider == nil {
		return nil
	}
	return []Tool{
		{
			Name:        "web_search",
			Group:       protocol.ToolGroupMagpieSearch,
			Description: "联网搜索最新信息，返回相关页面内容与 URL；引用时请注明来源 URL。",
			Properties: map[string]map[string]any{
				"query":               strProp("搜索关键词"),
				"count":               {"type": "integer", "minimum": 1, "maximum": 20, "description": "返回条数（默认 6）"},
				"allowed_domains":     {"type": "array", "items": map[string]any{"type": "string"}, "description": "只返回这些站点的结果"},
				"blocked_domains":     {"type": "array", "items": map[string]any{"type": "string"}, "description": "排除这些站点"},
				"recency_days":        {"type": "integer", "minimum": 1, "description": "只返回最近 N 天的页面"},
				"images":              boolProp("true 表示搜索图片"),
				"search_context_size": {"type": "string", "enum": []string{"low", "medium", "high"}, "description": "每个结果返回多少内容"},
			},
			Required: []string{"query"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return provider.Search(ctx, args)
			},
		},
		{
			Name:        "web_fetch",
			Group:       protocol.ToolGroupMagpieSearch,
			Description: "抓取 http(s) 网页并转为 Markdown 文本。",
			Properties: map[string]map[string]any{
				"url":       strProp("网页 http:// 或 https:// 地址"),
				"max_chars": intProp("最多返回的字符数（默认 20000，最大 100000）"),
				"offset":    intProp("从第几个字符开始（默认 0）"),
			},
			Required: []string{"url"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return provider.Fetch(ctx, args)
			},
		},
	}
}
