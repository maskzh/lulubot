// Package magpie 提供 Magpie 网关地址推导等公共辅助。
package magpie

import "strings"

// 默认网关与 MCP 路径常量。
const (
	// DefaultBaseURL 本机 Magpie 网关默认地址。
	DefaultBaseURL = "http://127.0.0.1:3425"
	// APIPathPrefix OpenAI 兼容 API 路径前缀。
	APIPathPrefix = "/v1"
	// MCPServerImage 生图/生视频 MCP 服务名。
	MCPServerImage = "image"
	// MCPServerWebSearch 搜索 MCP 服务名。
	MCPServerWebSearch = "web-search"
)

// GatewayBaseURL 返回规范化后的 Magpie 网关根地址（去掉尾部斜杠与误填的 /v1）。
func GatewayBaseURL(override string) string {
	base := strings.TrimSpace(override)
	if base == "" {
		base = DefaultBaseURL
	}
	base = strings.TrimRight(base, "/")
	base = strings.TrimSuffix(base, APIPathPrefix)
	return strings.TrimRight(base, "/")
}

// APIBaseURL 返回 OpenAI 兼容 API 的 Base URL（网关根地址 + /v1）。
func APIBaseURL(override string) string {
	return GatewayBaseURL(override) + APIPathPrefix
}

// MCPURL 返回指定 MCP 服务的 Streamable HTTP 地址。
func MCPURL(override, server string) string {
	return GatewayBaseURL(override) + "/mcp/magpie/" + server
}
