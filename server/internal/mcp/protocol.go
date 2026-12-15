package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"strings"
)

// MCP JSON-RPC 2.0 协议基础常量。
const (
	// ServerName MCP 服务端名称标识。
	ServerName = "lulubot"
	// ServerVersion MCP 服务端版本号。
	ServerVersion = "1.0.0"
	// DefaultProtocolVersion 客户端未传 protocolVersion 时使用的默认 MCP 协议版本。
	DefaultProtocolVersion = "2025-06-18"
	// JSONRPCVersion JSON-RPC 协议版本号。
	JSONRPCVersion = "2.0"
	// MethodNotFoundCode JSON-RPC「方法不存在」标准错误码。
	MethodNotFoundCode = -32601
)

// MCP 支持的 JSON-RPC 方法名常量。
const (
	// MethodInitialize 初始化握手方法。
	MethodInitialize = "initialize"
	// MethodNotificationsInitialized 客户端初始化完成通知方法。
	MethodNotificationsInitialized = "notifications/initialized"
	// MethodToolsList 查询可用工具列表方法。
	MethodToolsList = "tools/list"
	// MethodToolsCall 执行指定工具方法。
	MethodToolsCall = "tools/call"
	// MethodPing 心跳探测方法。
	MethodPing = "ping"
)

// ToolCallFunc 工具执行回调函数签名：工具名 + JSON 对象文本参数 → 返回给 Agent 的结果文本。
type ToolCallFunc func(ctx context.Context, name string, argumentsJSON string) (string, error)

// Protocol MCP JSON-RPC 2.0 协议处理器（本机 HTTP 入口与 stdio 代理共用）。
type Protocol struct {
	name         string
	instructions string
	tools        json.RawMessage
	call         ToolCallFunc
}

// NewProtocol 创建 MCP 协议处理器（toolsJSON 须为 tools 数组 JSON 文本，非法或空时回退为 []）。
func NewProtocol(name, instructions, toolsJSON string, call ToolCallFunc) *Protocol {
	if strings.TrimSpace(name) == "" {
		name = ServerName
	}
	trimmed := strings.TrimSpace(toolsJSON)
	var rawTools json.RawMessage
	if trimmed != "" && json.Valid([]byte(trimmed)) && strings.HasPrefix(trimmed, "[") {
		rawTools = json.RawMessage(trimmed)
	} else {
		rawTools = json.RawMessage("[]")
	}
	return &Protocol{
		name:         name,
		instructions: instructions,
		tools:        rawTools,
		call:         call,
	}
}

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcErrorObject `json:"error,omitempty"`
}

type rpcErrorObject struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// Respond 处理单条 JSON-RPC 消息并返回响应字节；通知（无 id）或无法解析的消息返回 nil。
func (p *Protocol) Respond(ctx context.Context, message []byte) []byte {
	var req rpcRequest
	if err := json.Unmarshal(message, &req); err != nil {
		return nil
	}
	// 没有 id 或 method 为空视为通知/无效请求，无需返回响应。
	if req.Method == "" || isAbsentID(req.ID) {
		return nil
	}

	switch req.Method {
	case MethodInitialize:
		var params struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &params)
		}
		protoVer := params.ProtocolVersion
		if protoVer == "" {
			protoVer = DefaultProtocolVersion
		}
		result := map[string]any{
			"protocolVersion": protoVer,
			"capabilities":    map[string]any{"tools": map[string]any{}},
			"serverInfo":      map[string]any{"name": p.name, "version": ServerVersion},
		}
		if p.instructions != "" {
			result["instructions"] = p.instructions
		}
		return encodeRPC(rpcResponse{JSONRPC: JSONRPCVersion, ID: req.ID, Result: result})

	case MethodToolsList:
		result := struct {
			Tools json.RawMessage `json:"tools"`
		}{Tools: p.tools}
		return encodeRPC(rpcResponse{JSONRPC: JSONRPCVersion, ID: req.ID, Result: result})

	case MethodToolsCall:
		var params struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if len(req.Params) > 0 {
			_ = json.Unmarshal(req.Params, &params)
		}
		argsJSON := "{}"
		trimmedArgs := bytes.TrimSpace(params.Arguments)
		if len(trimmedArgs) > 0 && trimmedArgs[0] == '{' {
			argsJSON = string(trimmedArgs)
		}
		var (
			text string
			err  error
		)
		if p.call != nil {
			text, err = p.call(ctx, params.Name, argsJSON)
		} else {
			err = ToolError{Message: fmt.Sprintf("未知工具：%s", params.Name)}
		}
		var result map[string]any
		if err != nil {
			result = toolCallResult(err.Error(), true)
		} else {
			result = toolCallResult(text, false)
		}
		return encodeRPC(rpcResponse{JSONRPC: JSONRPCVersion, ID: req.ID, Result: result})

	case MethodPing:
		return encodeRPC(rpcResponse{JSONRPC: JSONRPCVersion, ID: req.ID, Result: map[string]any{}})

	default:
		return encodeRPC(rpcResponse{
			JSONRPC: JSONRPCVersion,
			ID:      req.ID,
			Error: &rpcErrorObject{
				Code:    MethodNotFoundCode,
				Message: fmt.Sprintf("Method not found: %s", req.Method),
			},
		})
	}
}

func isAbsentID(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null"))
}

func toolCallResult(text string, isError bool) map[string]any {
	return map[string]any{
		"content": []map[string]any{
			{"type": "text", "text": text},
		},
		"isError": isError,
	}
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

func encodeRPC(resp rpcResponse) []byte {
	data, err := marshalJSONNoEscape(resp)
	if err != nil {
		return nil
	}
	return data
}
