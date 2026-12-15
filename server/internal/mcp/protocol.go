package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"strings"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// MCP 服务端基础信息常量。
const (
	// ServerName MCP 服务端名称标识。
	ServerName = "lulubot"
	// ServerVersion MCP 服务端版本号。
	ServerVersion = "1.0.0"
)

// ToolCallFunc 工具执行回调函数签名：工具名 + JSON 对象文本参数 → 返回给 Agent 的结果文本。
type ToolCallFunc func(ctx context.Context, name string, argumentsJSON string) (string, error)

// ServerSpec 描述单次 MCP 会话/请求对应的服务端名称、指令、工具清单 JSON 与调用回调。
type ServerSpec struct {
	Name         string
	Instructions string
	ToolsJSON    string
	Call         ToolCallFunc
}

// SessionResolver 按 botID 与 sessionKey 动态解析本次请求对应的 MCP 服务端规格；未找到 Bot 时返回 nil。
type SessionResolver func(ctx context.Context, botID, sessionKey string) *ServerSpec

// rawToolDefinition 用于从 Toolbox.ListingJSON() / MCPSession.Tools 解析工具元信息。
type rawToolDefinition struct {
	Name        string          `json:"name"`
	Description string          `json:"description"`
	InputSchema json.RawMessage `json:"inputSchema"`
}

// NewSDKServer 根据 ServerSpec 构造官方 modelcontextprotocol/go-sdk 的 *mcp.Server，
// 并按当前 Bot 的动态工具清单注册工具与调用处理器。
func NewSDKServer(spec ServerSpec) *sdkmcp.Server {
	name := strings.TrimSpace(spec.Name)
	if name == "" {
		name = ServerName
	}
	srv := sdkmcp.NewServer(
		&sdkmcp.Implementation{
			Name:    name,
			Version: ServerVersion,
		},
		&sdkmcp.ServerOptions{
			Instructions: spec.Instructions,
			Capabilities: &sdkmcp.ServerCapabilities{
				Tools: &sdkmcp.ToolCapabilities{},
			},
		},
	)

	var defs []rawToolDefinition
	if trimmed := strings.TrimSpace(spec.ToolsJSON); trimmed != "" {
		_ = json.Unmarshal([]byte(trimmed), &defs)
	}

	callFn := spec.Call
	for _, def := range defs {
		toolName := strings.TrimSpace(def.Name)
		if toolName == "" {
			continue
		}
		schema := def.InputSchema
		if len(bytes.TrimSpace(schema)) == 0 {
			schema = json.RawMessage(`{"type":"object","properties":{}}`)
		}
		srv.AddTool(
			&sdkmcp.Tool{
				Name:        toolName,
				Description: def.Description,
				InputSchema: schema,
			},
			func(ctx context.Context, req *sdkmcp.CallToolRequest) (*sdkmcp.CallToolResult, error) {
				argsJSON := "{}"
				if req != nil && req.Params != nil {
					if trimmed := bytes.TrimSpace(req.Params.Arguments); len(trimmed) > 0 && trimmed[0] == '{' {
						argsJSON = string(trimmed)
					}
				}
				var (
					text string
					err  error
				)
				if callFn != nil {
					text, err = callFn(ctx, toolName, argsJSON)
				} else {
					err = ToolError{Message: fmt.Sprintf("未知工具：%s", toolName)}
				}
				if err != nil {
					return &sdkmcp.CallToolResult{
						Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: err.Error()}},
						IsError: true,
					}, nil
				}
				return &sdkmcp.CallToolResult{
					Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: text}},
				}, nil
			},
		)
	}
	return srv
}

// marshalJSONNoEscape 编码 JSON 且不转义 < > &，与 Swift JSONSerialization 保持一致。
func marshalJSONNoEscape(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimRight(buf.Bytes(), "\n"), nil
}
