package mcp

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strconv"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// SystemActionRequest 随机 ID 字节长度常量。
const (
	// systemActionIDBytes 系统能力请求随机 ID 的字节数（16 字节 = 32 位十六进制）。
	systemActionIDBytes = 16
)

func buildAppleServiceTools(caller protocol.Bot, backend Backend) []Tool {
	mac := func(ctx context.Context, action string, args map[string]any, keys ...string) (string, error) {
		if backend == nil {
			return "", ToolError{Message: "后端服务未就绪"}
		}
		botID := caller.ID
		botName := caller.Name
		req := protocol.SystemActionRequest{
			ID:        newActionRequestID(),
			Action:    action,
			Arguments: bridgeArgs(args, keys),
			BotID:     &botID,
			BotName:   &botName,
			CreatedAt: protocol.NowTimestamp(),
		}
		return backend.InvokeMac(ctx, req)
	}

	return []Tool{
		{
			Name:        "reminders_list",
			Group:       protocol.ToolGroupAppleServices,
			Description: "列出 Apple 提醒事项。默认只返回未完成的待办；可按列表名、关键词或是否包含已完成项筛选。",
			Properties: map[string]map[string]any{
				"list":              strProp("可选，提醒事项列表名称"),
				"query":             strProp("可选，按标题或备注模糊搜索"),
				"include_completed": boolProp("是否包含已完成的提醒，默认 false"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return mac(ctx, "reminders_list", args, "list", "query", "include_completed")
			},
		},
		{
			Name:        "reminders_create",
			Group:       protocol.ToolGroupAppleServices,
			Description: "在 Apple 提醒事项中新建一条待办提醒。",
			Properties: map[string]map[string]any{
				"title":    strProp("提醒标题"),
				"due_date": strProp("可选，截止时间（如 2026-11-28 18:00 或 ISO-8601）"),
				"list":     strProp("可选，目标列表名；留空使用默认列表"),
				"notes":    strProp("可选，备注"),
				"priority": {
					"type":        "string",
					"enum":        []string{"low", "medium", "high"},
					"description": "可选，优先级",
				},
			},
			Required: []string{"title"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if _, err := requiredTextArg(args, "title"); err != nil {
					return "", err
				}
				return mac(ctx, "reminders_create", args, "title", "due_date", "list", "notes", "priority")
			},
		},
		{
			Name:        "reminders_complete",
			Group:       protocol.ToolGroupAppleServices,
			Description: "将 Apple 提醒事项中的某条待办标记为已完成（可通过 reminders_list 返回的 id 或标题匹配）。",
			Properties: map[string]map[string]any{
				"id":    strProp("提醒事项的 id（优先匹配）"),
				"title": strProp("提醒事项标题（未传 id 时按标题匹配）"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return mac(ctx, "reminders_complete", args, "id", "title")
			},
		},
		{
			Name:        "calendar_events_list",
			Group:       protocol.ToolGroupAppleServices,
			Description: "查询 Apple 日历中的日程安排。默认返回今天起未来 7 天的日程。",
			Properties: map[string]map[string]any{
				"start_date": strProp("可选，起始时间（如 2026-11-28 或 today）"),
				"end_date":   strProp("可选，结束时间（如 2026-12-05 或 tomorrow）"),
				"calendar":   strProp("可选，指定日历名称"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return mac(ctx, "calendar_events_list", args, "start_date", "end_date", "calendar")
			},
		},
		{
			Name:        "calendar_events_create",
			Group:       protocol.ToolGroupAppleServices,
			Description: "在 Apple 日历中创建一条日程。",
			Properties: map[string]map[string]any{
				"title":      strProp("日程标题"),
				"start_date": strProp("开始时间（如 2026-11-28 15:00 或 ISO-8601）"),
				"end_date":   strProp("可选，结束时间；未传时默认持续 1 小时"),
				"all_day":    boolProp("是否全天日程，默认 false"),
				"calendar":   strProp("可选，目标日历名；留空使用默认日历"),
				"location":   strProp("可选，地点"),
				"notes":      strProp("可选，备注"),
			},
			Required: []string{"title", "start_date"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if _, err := requiredTextArg(args, "title"); err != nil {
					return "", err
				}
				if _, err := requiredTextArg(args, "start_date"); err != nil {
					return "", err
				}
				return mac(ctx, "calendar_events_create", args, "title", "start_date", "end_date", "all_day", "calendar", "location", "notes")
			},
		},
		{
			Name:        "notes_search",
			Group:       protocol.ToolGroupAppleServices,
			Description: "列出或按关键词搜索 Apple 备忘录。",
			Properties: map[string]map[string]any{
				"query":  strProp("可选，搜索关键词；留空返回最近备忘录"),
				"folder": strProp("可选，指定文件夹名称"),
				"limit":  intProp("最多返回条数，默认 10"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return mac(ctx, "notes_search", args, "query", "folder", "limit")
			},
		},
		{
			Name:        "notes_create",
			Group:       protocol.ToolGroupAppleServices,
			Description: "在 Apple 备忘录中新建一条笔记。",
			Properties: map[string]map[string]any{
				"title":  strProp("备忘录标题"),
				"body":   strProp("正文内容（纯文本，自动分段）"),
				"folder": strProp("可选，目标文件夹名"),
			},
			Required: []string{"title", "body"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if _, err := requiredTextArg(args, "title"); err != nil {
					return "", err
				}
				if _, err := requiredTextArg(args, "body"); err != nil {
					return "", err
				}
				return mac(ctx, "notes_create", args, "title", "body", "folder")
			},
		},
		{
			Name:        "shortcuts_list",
			Group:       protocol.ToolGroupAppleServices,
			Description: "列出本机所有 Apple 快捷指令名称。",
			Properties:  map[string]map[string]any{},
			Required:    []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return mac(ctx, "shortcuts_list", args)
			},
		},
		{
			Name:        "shortcuts_run",
			Group:       protocol.ToolGroupAppleServices,
			Description: "运行指定名称的 Apple 快捷指令，并返回输出结果。",
			Properties: map[string]map[string]any{
				"name":  strProp("快捷指令名称（先用 shortcuts_list 查看）"),
				"input": strProp("可选，传给快捷指令的文本输入"),
			},
			Required: []string{"name"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if _, err := requiredTextArg(args, "name"); err != nil {
					return "", err
				}
				return mac(ctx, "shortcuts_run", args, "name", "input")
			},
		},
		{
			Name:        "clipboard_read",
			Group:       protocol.ToolGroupAppleServices,
			Description: "读取当前 macOS 系统剪贴板中的纯文本内容。",
			Properties:  map[string]map[string]any{},
			Required:    []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				return mac(ctx, "clipboard_read", args)
			},
		},
		{
			Name:        "clipboard_write",
			Group:       protocol.ToolGroupAppleServices,
			Description: "将文本写入 macOS 系统剪贴板。",
			Properties: map[string]map[string]any{
				"text": strProp("要写入剪贴板的文本"),
			},
			Required: []string{"text"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if _, err := requiredTextArg(args, "text"); err != nil {
					return "", err
				}
				return mac(ctx, "clipboard_write", args, "text")
			},
		},
		{
			Name:        "system_open",
			Group:       protocol.ToolGroupAppleServices,
			Description: "在 macOS 上打开指定链接（URL）、文件/目录路径或应用程序（如 Safari、Notes、Calendar、Reminders）。",
			Properties: map[string]map[string]any{
				"target": strProp("URL、文件路径或应用名称"),
			},
			Required: []string{"target"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if _, err := requiredTextArg(args, "target"); err != nil {
					return "", err
				}
				return mac(ctx, "system_open", args, "target")
			},
		},
	}
}

func bridgeArgs(raw map[string]any, keys []string) map[string]string {
	out := make(map[string]string, len(keys))
	for _, key := range keys {
		val, ok := raw[key]
		if !ok || val == nil {
			continue
		}
		switch v := val.(type) {
		case string:
			out[key] = v
		case bool:
			if v {
				out[key] = "true"
			} else {
				out[key] = "false"
			}
		case json.Number:
			out[key] = v.String()
		case int:
			out[key] = strconv.Itoa(v)
		case int64:
			out[key] = strconv.FormatInt(v, 10)
		case float64:
			out[key] = strconv.FormatFloat(v, 'f', -1, 64)
		}
	}
	return out
}

func newActionRequestID() string {
	var buf [systemActionIDBytes]byte
	_, _ = rand.Read(buf[:])
	return fmt.Sprintf("%s-%s-%s-%s-%s",
		hex.EncodeToString(buf[0:4]),
		hex.EncodeToString(buf[4:6]),
		hex.EncodeToString(buf[6:8]),
		hex.EncodeToString(buf[8:10]),
		hex.EncodeToString(buf[10:16]),
	)
}
