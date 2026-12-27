package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/a2ui"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Tool 单个 MCP 工具的声明与执行函数。
type Tool struct {
	Name        string
	Group       string
	AltGroups   []string
	Description string
	Properties  map[string]map[string]any
	Required    []string
	Handler     func(ctx context.Context, args map[string]any) (string, error)
}

// enabledFor 判断工具是否对调用方启用（主分组或任一备用分组开启即可）。
func (t Tool) enabledFor(caller protocol.Bot) bool {
	if IsToolGroupEnabled(caller, t.Group) {
		return true
	}
	for _, group := range t.AltGroups {
		if IsToolGroupEnabled(caller, group) {
			return true
		}
	}
	return false
}

// Listing 返回符合 MCP tools/list 规范的单个工具描述对象。
func (t Tool) Listing() map[string]any {
	props := t.Properties
	if props == nil {
		props = map[string]map[string]any{}
	}
	req := t.Required
	if req == nil {
		req = []string{}
	}
	return map[string]any{
		"name":        t.Name,
		"description": t.Description,
		"inputSchema": map[string]any{
			"type":       "object",
			"properties": props,
			"required":   req,
		},
	}
}

// Toolbox 以特定调用方 Bot 身份构建并执行 LuluBot 全部内置 MCP 工具。
type Toolbox struct {
	caller       protocol.Bot
	scope        Caller
	instructions string
	tools        []Tool
	allTools     []Tool
	byName       map[string]Tool
}

// NewToolbox 根据调用方 Bot、话题绑定与后端配置构造工具箱（自动应用工具组开关与定时话题白名单）。
func NewToolbox(cfg ToolboxConfig) *Toolbox {
	caller := EffectiveCaller(cfg.Caller, cfg.ThreadKind)
	backend := cfg.Backend
	scope := Caller{
		Bot:          caller,
		ThreadID:     cfg.ThreadID,
		TerminalName: cfg.TerminalName,
		Generation:   cfg.Generation,
	}

	agentIDs := make([]string, 0, len(cfg.Agents))
	installedIDs := make([]string, 0, len(cfg.Agents))
	for _, ag := range cfg.Agents {
		agentIDs = append(agentIDs, ag.ID)
		if ag.IsInstalled {
			installedIDs = append(installedIDs, ag.ID)
		}
	}

	subagentAgentProp := map[string]any{
		"type":        "string",
		"description": "可选，使用的外部 Agent；本机当前未检测到已安装的外部 Agent",
	}
	subagentRequiredAgentProp := map[string]any{
		"type":        "string",
		"description": "目标外部 Agent ID；本机当前未检测到已安装的外部 Agent",
	}
	if len(installedIDs) > 0 {
		subagentAgentProp = map[string]any{
			"type":        "string",
			"enum":        installedIDs,
			"description": "可选，使用的外部 Agent；留空默认继承当前 Bot 的 Agent",
		}
		subagentRequiredAgentProp = map[string]any{
			"type":        "string",
			"enum":        installedIDs,
			"description": "要查询可用模型与 effort 档位的外部 Agent ID",
		}
	}

	subagentModelProp := strProp("可选，指定子代理使用的模型 ID（需查看可用模型时先调用 subagent_models）；未传且与当前 Bot 使用同一 Agent 时默认继承当前 Bot 的模型")
	subagentEffortProp := strProp("可选，指定子代理的思考等级（effort，如 low / medium / high / xhigh / max，AGY 模型已自带等级会忽略）；未传且与当前 Bot 使用同一 Agent 时默认继承当前 Bot 的 effort")

	requireBackend := func() error {
		if backend == nil {
			return ToolError{Message: "后端服务未就绪"}
		}
		return nil
	}

	allTools := []Tool{
		{
			Name:        "reply",
			Group:       protocol.ToolGroupCore,
			Description: "完成任务（<lulubot task=\"…\"> 消息）后回复结论（Markdown）：用户发的任务回复给用户，其他 Bot 发来的请求回传给那个 Bot。每个任务只回复一次，回复后任务即完成；其他 Bot 的请求之后需要更正或补充时，对同一任务再调用一次 reply。",
			Properties: map[string]map[string]any{
				"task_id": {"type": "string"},
				"text":    {"type": "string"},
				"title":   strProp("可选，非默认新话题首次回复时可提供一个 6–12 字简短标题自动命名该话题"),
			},
			Required: []string{"task_id", "text"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				taskID, err := requiredTextArg(args, "task_id")
				if err != nil {
					return "", err
				}
				text, err := requiredTextArg(args, "text")
				if err != nil {
					return "", err
				}
				title := ""
				if p := optionalTextArg(args, "title"); p != nil {
					title = *p
				}
				return backend.Reply(ctx, scope, taskID, text, title)
			},
		},
		{
			Name:        "post",
			Group:       protocol.ToolGroupCore,
			Description: "不结束任务的消息。带 task_id：用户单聊开工前先简短说明打算怎么做，有阶段进展或收到「补充」时同步（一两句话，不写结论）。不带 task_id：主动推送（如定时任务，可带 label）。交付结论用 reply；其他 Bot 请求不要调。",
			Properties: map[string]map[string]any{
				"task_id": {"type": "string"},
				"text":    {"type": "string"},
				"label":   strProp("可选，仅在不传 task_id 的主动推送时生效，用于标明来源或定时任务名称（如「定时任务」「飞书轮询」）"),
			},
			Required: []string{"text"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				text, err := requiredTextArg(args, "text")
				if err != nil {
					return "", err
				}
				taskID := ""
				if p := optionalTextArg(args, "task_id"); p != nil {
					taskID = *p
				}
				label := ""
				if p := optionalTextArg(args, "label"); p != nil {
					label = *p
				}
				return backend.Post(ctx, scope, taskID, text, label)
			},
		},
		{
			Name:        "bot_profile_update",
			Group:       protocol.ToolGroupCore,
			Description: "更新你自己的名字、一句话简介、头像或角色设定。头像可以是一个 emoji，也可以是图片文件的绝对路径（png/jpg，≤2 MB）；instructions 是你的长期角色设定，会整体替换原设定。只传需要修改的字段。",
			Properties: map[string]map[string]any{
				"name":         {"type": "string"},
				"summary":      {"type": "string"},
				"avatar":       {"type": "string"},
				"instructions": {"type": "string"},
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				return backend.UpdateProfile(ctx, scope, ProfileUpdateParams{
					Name:         optionalTextArg(args, "name"),
					Summary:      optionalRawTextArg(args, "summary"),
					Avatar:       optionalTextArg(args, "avatar"),
					Instructions: optionalRawTextArg(args, "instructions"),
				})
			},
		},
		{
			Name:        "render",
			Group:       protocol.ToolGroupCards,
			Description: "在 Lulu Bot 中渲染或原地更新一张 A2UI v1.0 卡片：向用户提问、收集表单（替代提问工具），或展示图表（Chart）及包含交互按钮的富卡片。纯文字表格、多项对比或清单请直接用 reply 中的 Markdown 表格，不要单独用本工具渲染纯表格卡片（Table 仅在搭配图表、表单/按钮等富卡片内容时结合使用）。支持两种模式：blocking（默认非此项，需显式传入）会在底部浮出并阻塞等待用户点击操作后返回动作与表单数据；interactive（默认）立即返回 surface_id 并在消息流中持续可交互，用户点击按钮后会回调给你，可传同一 surface_id 原地更新卡片。",
			Properties: map[string]map[string]any{
				"surface_id": strProp("可选。传入已有 surface_id 时原地更新该卡片；不传则自动生成新 ID"),
				"task_id":    strProp("可选。关联的任务 ID，卡片会随该任务展示在对话流中"),
				"title":      strProp("可选。卡片标题，用于面板头部与系统通知"),
				"mode": {
					"type":        "string",
					"enum":        []string{protocol.SurfaceModeBlocking, protocol.SurfaceModeInteractive},
					"description": "交互模式：blocking 阻塞等待用户作答；interactive 立即返回并在消息流中展示（默认 interactive）",
				},
				"components": {
					"type":        "array",
					"description": "标准 A2UI v1.0 Basic Catalog 组件数组，必须包含 id=\"root\" 的根组件（支持 Column、Row、Card、Text、Button、ChoicePicker、TextField、CheckBox、Slider、DateTimeInput、Divider、Tabs、List、Icon、Image 等），另有 Lulu Bot 扩展的 Chart（type 为 bar / line / pie，chartData 为 {label, value, series?} 数组）与 Table（columns + rows；仅在搭配图表、交互表单/按钮等富卡片内容时使用，纯表格请直接用 Markdown）",
					"items":       map[string]any{"type": "object"},
				},
				"data": {
					"type":        "object",
					"description": "可选。A2UI 初始数据模型（JSON 对象），供组件通过 {\"@path\": \"/key\"} 绑定读写",
				},
			},
			Required: []string{"components"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				components, err := parseA2UIComponents(args["components"])
				if err != nil {
					return "", err
				}
				var data map[string]protocol.A2UIValue
				if rawData, exists := args["data"]; exists && rawData != nil {
					data, err = parseA2UIObject(rawData)
					if err != nil {
						return "", ToolError{Message: "data 必须为合法的 JSON 对象"}
					}
				}
				mode := protocol.SurfaceModeInteractive
				if m := optionalTextArg(args, "mode"); m != nil {
					mode = *m
				}
				if mode != protocol.SurfaceModeBlocking && mode != protocol.SurfaceModeInteractive {
					return "", ToolError{Message: fmt.Sprintf("不支持的 mode：%s，仅支持 blocking 或 interactive", mode)}
				}

				prepared := a2ui.PrepareComponents(components)
				if err := a2ui.ValidateSurface(prepared, data); err != nil {
					return "", ToolError{Message: err.Error()}
				}

				return backend.RenderCard(ctx, scope, RenderCardParams{
					SurfaceID:  optionalTextArg(args, "surface_id"),
					TaskID:     optionalTextArg(args, "task_id"),
					Title:      optionalTextArg(args, "title"),
					Mode:       mode,
					Components: prepared,
					Data:       data,
				})
			},
		},
		{
			Name:        "bot_list",
			Group:       protocol.ToolGroupCollaboration,
			Description: "列出 Lulu Bot 中的所有 Bot：名字、使用的 Agent、当前状态与职责简介。",
			Properties:  map[string]map[string]any{},
			Required:    []string{},
			Handler: func(ctx context.Context, _ map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				return backend.ListBots(ctx, scope)
			},
		},
		{
			Name:        "bot_message_send",
			Group:       protocol.ToolGroupCollaboration,
			Description: "请另一个 Bot（也可以是自己）处理一件事（异步）。对方完成后，结论会作为新消息自动转交给你，无需等待或轮询。可传 thread 指定已有话题（同一话题内纠偏会并入排队任务或作为追问），默认新建话题。返回 {taskId, threadId}。长内容写共享目录传路径。",
			Properties: map[string]map[string]any{
				"bot":     strProp("对方 Bot 的名字"),
				"message": {"type": "string"},
				"task_id": strProp("可选，当前正在处理的任务 ID，用于关联协作任务链与共享板"),
				"thread":  strProp("可选，目标话题：\"new\" 或不传表示新建话题；传已有 threadId 表示投递到该话题"),
			},
			Required: []string{"bot", "message"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				target, err := requiredTextArg(args, "bot")
				if err != nil {
					return "", err
				}
				msg, err := requiredTextArg(args, "message")
				if err != nil {
					return "", err
				}
				parentTaskID := ""
				if tid := optionalTextArg(args, "task_id"); tid != nil {
					parentTaskID = *tid
				}
				thread := ""
				if th := optionalTextArg(args, "thread"); th != nil {
					thread = *th
				}
				return backend.SendBotMessage(ctx, scope, target, msg, parentTaskID, thread)
			},
		},
		{
			Name:        "bot_message_cancel",
			Group:       protocol.ToolGroupCollaboration,
			Description: "取消自己发起的一条 Bot 派单（排队中直接移除；运行中中断目标话题当前执行并标记取消）。只有发起方或用户可以取消。",
			Properties: map[string]map[string]any{
				"task_id": {"type": "string"},
				"reason":  strProp("可选，取消原因"),
			},
			Required: []string{"task_id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				taskID, err := requiredTextArg(args, "task_id")
				if err != nil {
					return "", err
				}
				reason := ""
				if r := optionalTextArg(args, "reason"); r != nil {
					reason = *r
				}
				return backend.CancelBotMessage(ctx, scope, taskID, reason)
			},
		},
		// 原生托管定时任务
		{
			Name:        "schedule_create",
			Group:       protocol.ToolGroupSchedules,
			Description: "为当前 Bot 创建一条 Lulu Bot 原生托管定时任务（跨 Agent 通用、重启持久化并在界面可见）。cron、delay_seconds、fire_at 三选一；触发时会发送 <lulubot schedule=\"…\" name=\"…\"> 消息，无须 reply，需要汇报时调用不带 task_id 的 post 并传入 label。",
			Properties: map[string]map[string]any{
				"name":          strProp("任务名称（展示在界面和 post 的 label 中）"),
				"prompt":        strProp("到期触发时发送给当前 Bot 的指令内容"),
				"cron":          strProp("标准 5 段 Cron 表达式（分 时 日 月 周，按本机时区计算，如 \"0 9 * * 1-5\"）；与 delay_seconds / fire_at 三选一"),
				"delay_seconds": intProp("相对当前时间的延迟秒数（一次性任务）；与 cron / fire_at 三选一"),
				"fire_at":       strProp("一次性触发的绝对时间（ISO-8601，如 \"2026-12-05T09:00:00+08:00\"）；与 cron / delay_seconds 三选一"),
				"session_mode": {
					"type":        "string",
					"enum":        []string{protocol.ScheduleSessionIsolated, protocol.ScheduleSessionMain},
					"description": "可选，执行会话模式：isolated（独立后台会话，cron 默认，不干扰主会话）或 main（主会话，一次性任务默认，可感知当前对话上下文）",
				},
				"max_runs":            intProp("可选，最大触发次数，达到后自动暂停"),
				"session_rotate_runs": intProp(fmt.Sprintf("可选，独立会话跑满多少轮后换新会话（默认 %d），控制上下文膨胀；跨轮需要保留的状态请写文件", DefaultScheduleRotateRuns)),
				"delivery_thread":     strProp("可选，主动 post 的投递目标话题 ID（仅 session_mode=isolated 支持；须为当前 Bot 下的开放用户话题或活跃项目话题，不传默认投递到 Bot 默认话题）"),
			},
			Required: []string{"name", "prompt"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				name, err := requiredTextArg(args, "name")
				if err != nil {
					return "", err
				}
				prompt, err := requiredTextArg(args, "prompt")
				if err != nil {
					return "", err
				}
				deliveryThreadID := ""
				if v := optionalRawTextArg(args, "delivery_thread"); v != nil {
					deliveryThreadID = *v
				}
				return backend.ScheduleCreate(ctx, scope, ScheduleCreateParams{
					Name:              name,
					Prompt:            prompt,
					Cron:              optionalTextArg(args, "cron"),
					DelaySeconds:      optionalIntArg(args, "delay_seconds"),
					FireAt:            optionalTextArg(args, "fire_at"),
					SessionMode:       optionalTextArg(args, "session_mode"),
					MaxRuns:           optionalIntArg(args, "max_runs"),
					SessionRotateRuns: optionalIntArg(args, "session_rotate_runs"),
					DeliveryThreadID:  deliveryThreadID,
				})
			},
		},
		{
			Name:        "schedule_list",
			Group:       protocol.ToolGroupSchedules,
			Description: "列出当前 Bot 的全部 Lulu Bot 原生定时任务及其启用状态、触发规则、下次与上次执行时间；传入 id 可查看单个任务详情（含完整 prompt），或设 include_prompt=true 在列表中附带完整 prompt。",
			Properties: map[string]map[string]any{
				"id":               strProp("可选，指定定时任务 ID，返回该任务详情与完整 prompt"),
				"include_disabled": boolProp("是否包含已暂停的定时任务，默认 true（指定 id 时忽略）"),
				"include_prompt":   boolProp("是否在列表中附带每个任务的完整 prompt，默认 false（指定 id 时始终包含）"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				includeDisabled := true
				if b, ok := boolArg(args, "include_disabled"); ok {
					includeDisabled = b
				}
				includePrompt := false
				if b, ok := boolArg(args, "include_prompt"); ok {
					includePrompt = b
				}
				return backend.ScheduleList(ctx, scope, ScheduleListParams{
					ID:              optionalTextArg(args, "id"),
					IncludeDisabled: includeDisabled,
					IncludePrompt:   includePrompt,
				})
			},
		},
		{
			Name:        "schedule_update",
			Group:       protocol.ToolGroupSchedules,
			Description: "修改当前 Bot 指定的原生定时任务（名称、指令、触发规则、启用/暂停状态或最大次数）；修改触发规则或重新启用时自动重算下次触发时间。",
			Properties: map[string]map[string]any{
				"id":                  strProp("定时任务 ID（如 sched-daily-a1b2）"),
				"name":                strProp("可选，新的任务名称"),
				"prompt":              strProp("可选，新的触发指令内容"),
				"cron":                strProp("可选，新的 5 段 Cron 表达式（与 fire_at 互斥）"),
				"fire_at":             strProp("可选，新的一次性触发时间 ISO-8601（与 cron 互斥）"),
				"enabled":             boolProp("可选，启用（true）或暂停（false）"),
				"max_runs":            intProp("可选，新的最大触发次数"),
				"session_rotate_runs": intProp("可选，新的换会话轮数"),
				"delivery_thread":     strProp("可选，主动 post 的投递目标话题 ID（仅 isolated 任务支持，传空字符串清除并恢复默认投递到 Bot 默认话题）"),
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				return backend.ScheduleUpdate(ctx, scope, ScheduleUpdateParams{
					ID:                id,
					Name:              optionalTextArg(args, "name"),
					Prompt:            optionalTextArg(args, "prompt"),
					Cron:              optionalTextArg(args, "cron"),
					FireAt:            optionalTextArg(args, "fire_at"),
					Enabled:           optionalBoolArg(args, "enabled"),
					MaxRuns:           optionalIntArg(args, "max_runs"),
					SessionRotateRuns: optionalIntArg(args, "session_rotate_runs"),
					DeliveryThreadID:  optionalRawTextArg(args, "delivery_thread"),
				})
			},
		},
		{
			Name:        "schedule_delete",
			Group:       protocol.ToolGroupSchedules,
			Description: "删除当前 Bot 指定的原生定时任务。",
			Properties: map[string]map[string]any{
				"id": strProp("定时任务 ID"),
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				return backend.ScheduleDelete(ctx, scope, id)
			},
		},
		// 编码子代理编排（herdr-core）
		{
			Name:        "subagent_start",
			Group:       protocol.ToolGroupSubagents,
			Description: "通过 herdr-core 在指定代码仓库目录启动一个独立的编码子代理（claude-code / codex / agy 等），自动处理目录信任并投递初始任务（不会向目标仓库写入 Lulu Bot 配置文件）。短任务可用 subagent_wait 等待；耗时任务建议传 async=true 与 task_id，启动后即可 reply 释放主会话，子代理完成、阻塞或退出时会自动写入共享板并唤醒你。",
			Properties: map[string]map[string]any{
				"cwd":     strProp("目标代码仓库或工作目录路径（支持 ~）"),
				"task":    strProp("派发给子代理的清晰编码/排查/评审任务说明（包含范围与验收标准）"),
				"agent":   subagentAgentProp,
				"name":    strProp("可选，简短任务标识（如 fix-scroll、review-ui），用于生成可读的子代理 ID"),
				"model":   subagentModelProp,
				"effort":  subagentEffortProp,
				"task_id": strProp("可选，当前正在处理的任务 ID，用于将异步子代理挂接到对应共享协作板"),
				"async":   boolProp("可选，设为 true 开启异步托管：启动后无需阻塞等待，子代理完成本轮、进入阻塞或退出时会自动上板并唤醒你（默认 false）"),
			},
			Required: []string{"cwd", "task"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				cwd, err := requiredTextArg(args, "cwd")
				if err != nil {
					return "", err
				}
				task, err := requiredTextArg(args, "task")
				if err != nil {
					return "", err
				}
				asyncMode := false
				if b, ok := boolArg(args, "async"); ok {
					asyncMode = b
				}
				return backend.SubagentStart(ctx, scope, SubagentStartParams{
					CWD:     cwd,
					Task:    task,
					AgentID: optionalTextArg(args, "agent"),
					Name:    optionalTextArg(args, "name"),
					Model:   optionalTextArg(args, "model"),
					Effort:  optionalTextArg(args, "effort"),
					TaskID:  optionalTextArg(args, "task_id"),
					Async:   asyncMode,
				})
			},
		},
		{
			Name:        "subagent_models",
			Group:       protocol.ToolGroupSubagents,
			Description: "按需查询指定外部 Agent 当前可用的模型 ID、名称及支持的 effort 档位（在 subagent_start 需要显式指定非默认模型或 effort 前调用）。",
			Properties: map[string]map[string]any{
				"agent": subagentRequiredAgentProp,
			},
			Required: []string{"agent"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				agentID, err := requiredTextArg(args, "agent")
				if err != nil {
					return "", err
				}
				return backend.SubagentModels(ctx, scope, agentID)
			},
		},
		{
			Name:        "subagent_list",
			Group:       protocol.ToolGroupSubagents,
			Description: "列出当前 Bot 启动的所有编码子代理（ID、所用 Agent、工作目录与实时状态）。",
			Properties: map[string]map[string]any{
				"include_finished": boolProp("是否包含已结束的子代理，默认 true"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				includeFinished := true
				if b, ok := boolArg(args, "include_finished"); ok {
					includeFinished = b
				}
				return backend.SubagentList(ctx, scope, includeFinished)
			},
		},
		{
			Name:        "subagent_wait",
			Group:       protocol.ToolGroupSubagents,
			Description: "阻塞等待指定子代理（或当前 Bot 下的任意/全部子代理）完成本轮、进入阻塞或退出，并自动返回最新状态与终端尾部输出。请勿使用 sleep 轮询。",
			Properties: map[string]map[string]any{
				"id": strProp("可选，子代理 ID（如 sub-fix-a1b2）；留空则等待当前 Bot 的子代理"),
				"mode": {
					"type":        "string",
					"enum":        []string{"any", "all"},
					"description": "未传 id 时的等待模式：any（任一子代理有进展即返回，默认）或 all（全部完成）",
				},
				"timeout_seconds": intProp("单次等待超时秒数（5–600，默认 180；超时不是失败，可继续等待）"),
				"tail_lines":      intProp("返回附带的终端末尾行数（0–200，默认 60）"),
			},
			Required: []string{},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				mode := "any"
				if m := optionalTextArg(args, "mode"); m != nil {
					mode = *m
				}
				timeoutSec := DefaultSubagentWaitTimeoutSeconds
				if v, ok := intArg(args, "timeout_seconds"); ok {
					timeoutSec = v
				}
				tailLines := DefaultSubagentWaitTailLines
				if v, ok := intArg(args, "tail_lines"); ok {
					tailLines = v
				}
				return backend.SubagentWait(ctx, scope, SubagentWaitParams{
					ID:             optionalTextArg(args, "id"),
					Mode:           mode,
					TimeoutSeconds: timeoutSec,
					TailLines:      tailLines,
				})
			},
		},
		{
			Name:        "subagent_read",
			Group:       protocol.ToolGroupSubagents,
			Description: "读取指定子代理终端屏幕与历史输出，用于检查日志、测试结果或排查阻塞原因。",
			Properties: map[string]map[string]any{
				"id":    strProp("子代理 ID"),
				"lines": intProp("向上读取的历史行数（0–500，默认 120）"),
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				lines := DefaultSubagentReadLines
				if v, ok := intArg(args, "lines"); ok {
					lines = v
				}
				return backend.SubagentRead(ctx, scope, id, lines)
			},
		},
		{
			Name:        "subagent_send",
			Group:       protocol.ToolGroupSubagents,
			Description: "向运行中的子代理发送追问、评审意见、纠偏指令或阻塞回答。",
			Properties: map[string]map[string]any{
				"id":      strProp("子代理 ID"),
				"message": strProp("发送给子代理的文本内容"),
				"force":   boolProp("子代理处于 blocked 提问/授权态时设为 true 强制送入回答，默认 false"),
			},
			Required: []string{"id", "message"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				msg, err := requiredTextArg(args, "message")
				if err != nil {
					return "", err
				}
				force := false
				if b, ok := boolArg(args, "force"); ok {
					force = b
				}
				return backend.SubagentSend(ctx, scope, id, msg, force)
			},
		},
		{
			Name:        "subagent_interrupt",
			Group:       protocol.ToolGroupSubagents,
			Description: "向运行中的子代理发送停止中断信号，终止其当前轮次但不退出进程，便于重定向任务。",
			Properties: map[string]map[string]any{
				"id": strProp("子代理 ID"),
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				return backend.SubagentInterrupt(ctx, scope, id)
			},
		},
		{
			Name:        "subagent_stop",
			Group:       protocol.ToolGroupSubagents,
			Description: "结束并清理指定子代理的 herdr 终端（任务验收闭环后调用，避免遗留后台进程）。",
			Properties: map[string]map[string]any{
				"id": strProp("子代理 ID"),
			},
			Required: []string{"id"},
			Handler: func(ctx context.Context, args map[string]any) (string, error) {
				if err := requireBackend(); err != nil {
					return "", err
				}
				id, err := requiredTextArg(args, "id")
				if err != nil {
					return "", err
				}
				return backend.SubagentStop(ctx, scope, id)
			},
		},
	}

	if cfg.ProjectID != "" {
		allTools = append(allTools,
			Tool{
				Name:        "board_post",
				Group:       protocol.ToolGroupCollaboration,
				Description: "项目共享看板唯一写工具：写说明，或带 card 创建/更新任务卡（新卡 rev=1 仅 lead 或用户可建；更新必须 rev=当前 rev+1 且写者为当前负责人/lead/用户，旧负责人迟到更新会被拒绝并降级为 note 保留历史）。",
				Properties: map[string]map[string]any{
					"text": {"type": "string"},
					"card": {
						"type":        "object",
						"description": "可选卡片：{id, rev, title, status: todo|doing|blocked|done, ownerBotId, threadId, result, artifacts}",
					},
				},
				Required: []string{"text"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					body := ""
					if text := optionalRawTextArg(args, "text"); text != nil {
						body = *text
					}
					card, err := parseBoardCardArg(args["card"])
					if err != nil {
						return "", err
					}
					return backend.BoardPost(ctx, scope, body, card)
				},
			},
			Tool{
				Name:        "board_snapshot",
				Group:       protocol.ToolGroupCollaboration,
				Description: "读取项目共享看板快照（按调用者裁剪）：成员只看到自己的卡与相关未读，lead 看到所有未完成卡一行摘要与未读。",
				Properties:  map[string]map[string]any{},
				Required:    []string{},
				Handler: func(ctx context.Context, _ map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					return backend.BoardSnapshot(ctx, scope)
				},
			},
		)
	}

	// Apple / macOS 系统能力工具组
	allTools = append(allTools, buildAppleServiceTools(caller, backend)...)

	// 生成内容（网页）工具组
	allTools = append(allTools, buildGeneratedContentTools(caller, cfg.GeneratedContents, cfg.GeneratedContentBaseURL, cfg.OnGeneratedContentsChanged)...)

	// 长期记忆工具组（仅在提供 MemoryBackend 时暴露）
	if cfg.Memory != nil {
		allTools = append(allTools, buildMemoryTools(caller, cfg.Memory)...)
	}

	// Lead 专属 Bot 管理工具（归属 core 工具组）：全局 Lead 或项目 lead
	if caller.IsLead || cfg.IsProjectLead {
		agentProp := map[string]any{
			"type":        "string",
			"enum":        agentIDs,
			"description": "使用的外部 Agent",
		}
		allTools = append(allTools,
			Tool{
				Name:        "bot_create",
				Group:       protocol.ToolGroupCore,
				Description: "创建一个新 Bot。persona/instructions 是它的角色设定（会写入它工作目录的指令文件）。传入 project 时创建项目角色（仅该项目 lead 可调用）；template_bot 只复制人设与默认引擎配置快照，不复制记忆、历史、IM 与 Lead 权限。",
				Properties: map[string]map[string]any{
					"name":         {"type": "string"},
					"summary":      strProp("一句话职责"),
					"persona":      strProp("人设文本（可选，等价于 instructions）"),
					"agent":        agentProp,
					"instructions": {"type": "string"},
					"project":      strProp("可选，项目 ID 或名称；传入时创建项目角色（仅该项目 lead 可调用）"),
					"template_bot": strProp("可选，模板 Bot 名称或 ID；仅复制人设与默认引擎配置快照"),
				},
				Required: []string{"name"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					name, err := requiredTextArg(args, "name")
					if err != nil {
						return "", err
					}
					agentID := ""
					if a := optionalTextArg(args, "agent"); a != nil {
						agentID = *a
					}
					return backend.CreateBot(ctx, scope, CreateBotParams{
						Name:         name,
						Summary:      optionalTextArg(args, "summary"),
						Persona:      optionalRawTextArg(args, "persona"),
						AgentID:      agentID,
						Instructions: optionalRawTextArg(args, "instructions"),
						ProjectID:    optionalTextArg(args, "project"),
						TemplateBot:  optionalTextArg(args, "template_bot"),
					})
				},
			},
			Tool{
				Name:        "bot_update",
				Group:       protocol.ToolGroupCore,
				Description: "修改 Bot 的名字、简介或角色设定（instructions 会整体替换原设定）。",
				Properties: map[string]map[string]any{
					"bot":          {"type": "string"},
					"new_name":     {"type": "string"},
					"summary":      {"type": "string"},
					"instructions": {"type": "string"},
				},
				Required: []string{"bot"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					botName, err := requiredTextArg(args, "bot")
					if err != nil {
						return "", err
					}
					return backend.UpdateBot(ctx, scope, UpdateBotParams{
						BotName:      botName,
						NewName:      optionalTextArg(args, "new_name"),
						Summary:      optionalRawTextArg(args, "summary"),
						Instructions: optionalRawTextArg(args, "instructions"),
					})
				},
			},
			Tool{
				Name:        "bot_delete",
				Group:       protocol.ToolGroupCore,
				Description: "删除一个 Bot 并结束它的会话。默认保留工作目录与长期记忆；传入 purge_data=true 时一并删除它的托管工作目录与专属长期记忆。删除前先向用户确认。",
				Properties: map[string]map[string]any{
					"bot":        {"type": "string"},
					"purge_data": {"type": "boolean", "description": "是否一并清理该 Bot 的工作目录与专属长期记忆，默认 false"},
				},
				Required: []string{"bot"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					botName, err := requiredTextArg(args, "bot")
					if err != nil {
						return "", err
					}
					purgeData, _ := boolArg(args, "purge_data")
					return backend.DeleteBot(ctx, scope, botName, purgeData)
				},
			},
		)

		projectMemberTool := func(name, desc string, remove bool) Tool {
			return Tool{
				Name:        name,
				Group:       protocol.ToolGroupCore,
				Description: desc,
				Properties: map[string]map[string]any{
					"project": strProp("项目 ID 或名称"),
					"bot":     strProp("长期 Bot 的名称或 ID"),
				},
				Required: []string{"project", "bot"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					project, err := requiredTextArg(args, "project")
					if err != nil {
						return "", err
					}
					bot, err := requiredTextArg(args, "bot")
					if err != nil {
						return "", err
					}
					params := ProjectMemberParams{
						Project: project,
						Bot:     bot,
					}
					if remove {
						return backend.RemoveProjectMember(ctx, scope, params)
					}
					return backend.InviteProjectMember(ctx, scope, params)
				},
			}
		}
		projectTools := []Tool{
			{
				Name:        "project_list",
				Group:       protocol.ToolGroupCore,
				Description: "列出可见项目：全局 Lead 可看全部项目，项目 Lead 只看自己担任 Lead 的项目。返回项目 ID、名称、状态、Lead、成员、绑定目录、开放话题数与看板卡片统计。",
				Properties:  map[string]map[string]any{},
				Required:    []string{},
				Handler: func(ctx context.Context, _ map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					return backend.ListProjects(ctx, scope)
				},
			},
			{
				Name:        "project_update",
				Group:       protocol.ToolGroupCore,
				Description: "修改项目属性（名称、绑定目录、Lead）；全局 Lead 或该项目 Lead 可调用。只传需要修改的字段。",
				Properties: map[string]map[string]any{
					"project":   strProp("项目 ID 或名称"),
					"name":      strProp("可选，新项目名称"),
					"dir":       strProp("可选，新绑定目录（真实路径）"),
					"clear_dir": boolProp("可选，设为 true 清除绑定目录"),
					"lead":      strProp("可选，新 Lead 的 Bot 名称或 ID（须为项目成员）"),
				},
				Required: []string{"project"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					project, err := requiredTextArg(args, "project")
					if err != nil {
						return "", err
					}
					return backend.UpdateProject(ctx, scope, ProjectUpdateParams{
						Project:  project,
						Name:     optionalTextArg(args, "name"),
						Dir:      optionalTextArg(args, "dir"),
						ClearDir: optionalBoolArg(args, "clear_dir"),
						Lead:     optionalTextArg(args, "lead"),
					})
				},
			},
			projectMemberTool("project_invite_member", "邀请一个长期 Bot 作为受邀成员加入项目；全局 Lead 或该项目 Lead 可调用。", false),
			projectMemberTool("project_remove_member", "将受邀成员从项目中移除（不可移除项目 Lead）；全局 Lead 或该项目 Lead 可调用。", true),
			{
				Name:        "project_archive",
				Group:       protocol.ToolGroupCore,
				Description: "归档项目；全局 Lead 或该项目 Lead 可调用。默认 confirm=false 仅返回预检结果与阻塞项，必须先向用户确认后再传 confirm=true 执行归档。",
				Properties: map[string]map[string]any{
					"project": strProp("项目 ID 或名称"),
					"confirm": boolProp("可选，默认 false 只预检；用户确认后传 true 执行归档"),
				},
				Required: []string{"project"},
				Handler: func(ctx context.Context, args map[string]any) (string, error) {
					if err := requireBackend(); err != nil {
						return "", err
					}
					project, err := requiredTextArg(args, "project")
					if err != nil {
						return "", err
					}
					confirm := false
					if raw, exists := args["confirm"]; exists {
						b, ok := raw.(bool)
						if !ok {
							return "", ToolError{Message: "参数 confirm 必须为布尔值"}
						}
						confirm = b
					}
					return backend.ArchiveProject(ctx, scope, ProjectArchiveParams{
						Project: project,
						Confirm: confirm,
					})
				},
			},
		}
		if caller.IsLead {
			projectTools = append([]Tool{
				{
					Name:        "project_create",
					Group:       protocol.ToolGroupCore,
					Description: "创建一个新项目（仅全局 Lead 可调用）。lead 默认为调用方自己。",
					Properties: map[string]map[string]any{
						"name": strProp("项目名称"),
						"dir":  strProp("可选，项目绑定的真实目录路径"),
						"lead": strProp("可选，项目 Lead 的 Bot 名称或 ID；默认调用方自己"),
					},
					Required: []string{"name"},
					Handler: func(ctx context.Context, args map[string]any) (string, error) {
						if err := requireBackend(); err != nil {
							return "", err
						}
						name, err := requiredTextArg(args, "name")
						if err != nil {
							return "", err
						}
						return backend.CreateProject(ctx, scope, ProjectCreateParams{
							Name: name,
							Dir:  optionalTextArg(args, "dir"),
							Lead: optionalTextArg(args, "lead"),
						})
					},
				},
			}, projectTools...)
		}
		allTools = append(allTools, projectTools...)
	}
	if cfg.Providers != nil {
		if generation := cfg.Providers.Generation(); generation != nil {
			allTools = append(allTools, buildGenerationTools(caller, cfg.GeneratedContents, cfg.OnGeneratedContentsChanged, generation)...)
		}
		if search := cfg.Providers.Search(); search != nil {
			allTools = append(allTools, buildSearchTools(search)...)
		}
	}

	enabled := make([]Tool, 0, len(allTools))
	byName := make(map[string]Tool, len(allTools))
	for _, t := range allTools {
		byName[t.Name] = t
		if t.enabledFor(caller) {
			enabled = append(enabled, t)
		}
	}

	parts := []string{fmt.Sprintf("你是 Lulu Bot 中的 Bot「%s」。用户单聊开工前和阶段进展用 post 同步，最终结论用 reply 回传", caller.Name)}
	if IsToolGroupEnabled(caller, protocol.ToolGroupCollaboration) {
		parts = append(parts, "用 bot_list / bot_message_send 与其他 Bot 协作")
	}
	if IsToolGroupEnabled(caller, protocol.ToolGroupArtifacts) {
		parts = append(parts, "用 artifact_publish / artifact_list / artifact_read / artifact_delete 发布与管理生成网页")
	}
	if IsToolGroupEnabled(caller, protocol.ToolGroupSchedules) {
		parts = append(parts, "用 schedule_create / schedule_list / schedule_update / schedule_delete 管理持久化定时任务")
	}
	if IsToolGroupEnabled(caller, protocol.ToolGroupSubagents) {
		parts = append(parts, "需要到目标仓库编码或评审时，用 subagent_start / subagent_wait / subagent_send / subagent_read / subagent_interrupt / subagent_stop 编排子代理")
	}
	if cfg.Providers != nil {
		var capabilityParts []string
		if cfg.Providers.Generation() != nil && (IsToolGroupEnabled(caller, protocol.ToolGroupMagpieImage) || IsToolGroupEnabled(caller, protocol.ToolGroupMagpieVideo)) {
			capabilityParts = append(capabilityParts, "用 generate_image / generate_video 生成图片与视频，未就绪时用 generation_result 取结果")
		}
		if cfg.Providers.Search() != nil && IsToolGroupEnabled(caller, protocol.ToolGroupMagpieSearch) {
			capabilityParts = append(capabilityParts, "用 web_search / web_fetch 联网搜索与抓取网页")
		}
		if len(capabilityParts) > 0 {
			parts = append(parts, strings.Join(capabilityParts, "，"))
		}
	}

	return &Toolbox{
		caller:       caller,
		scope:        scope,
		instructions: strings.Join(parts, "；") + "。",
		tools:        enabled,
		allTools:     allTools,
		byName:       byName,
	}
}

// Caller 返回应用了会话裁剪规则后的调用方 Bot 快照。
func (tb *Toolbox) Caller() protocol.Bot {
	return tb.caller
}

// Instructions 返回 initialize 应答携带的 MCP instructions 提示文案。
func (tb *Toolbox) Instructions() string {
	return tb.instructions
}

// Tools 返回当前 Bot 已启用的工具切片副本。
func (tb *Toolbox) Tools() []Tool {
	return append([]Tool(nil), tb.tools...)
}

// ListingJSON 返回供 MCP tools/list 使用的 tools 数组 JSON 文本。
func (tb *Toolbox) ListingJSON() string {
	listings := make([]map[string]any, len(tb.tools))
	for i, t := range tb.tools {
		listings[i] = t.Listing()
	}
	data, err := marshalJSONNoEscape(listings)
	if err != nil {
		return "[]"
	}
	return string(data)
}

// Call 执行指定名称的 MCP 工具（argumentsJSON 为 JSON 对象文本）；未开启的可选工具组直接拦截。
func (tb *Toolbox) Call(ctx context.Context, name, argumentsJSON string) (string, error) {
	tool, ok := tb.byName[name]
	if !ok {
		return "", ToolError{Message: fmt.Sprintf("未知工具：%s", name)}
	}
	if !tool.enabledFor(tb.caller) {
		return "", ToolError{Message: fmt.Sprintf("能力「%s」未对当前 Bot 开启", ToolGroupTitle(tool.Group))}
	}
	args := parseArguments(argumentsJSON)
	return tool.Handler(ctx, args)
}

func parseBoardCardArg(raw any) (*protocol.BoardCard, error) {
	if raw == nil {
		return nil, nil
	}
	m, ok := raw.(map[string]any)
	if !ok {
		return nil, ToolError{Message: "card 必须为 JSON 对象"}
	}
	buf, err := json.Marshal(m)
	if err != nil {
		return nil, ToolError{Message: "card 无法序列化"}
	}
	var card protocol.BoardCard
	if err := json.Unmarshal(buf, &card); err != nil {
		return nil, ToolError{Message: "card 字段格式不正确"}
	}
	// note 与 updatedAt 由看板投影派生，显式忽略 Agent 传入值防止伪造
	card.Note, card.UpdatedAt = "", ""
	return &card, nil
}

func parseArguments(argumentsJSON string) map[string]any {
	trimmed := strings.TrimSpace(argumentsJSON)
	if trimmed == "" {
		return map[string]any{}
	}
	dec := json.NewDecoder(strings.NewReader(trimmed))
	dec.UseNumber()
	var parsed map[string]any
	if err := dec.Decode(&parsed); err != nil || parsed == nil {
		return map[string]any{}
	}
	return parsed
}

func strProp(desc string) map[string]any {
	return map[string]any{"type": "string", "description": desc}
}

func boolProp(desc string) map[string]any {
	return map[string]any{"type": "boolean", "description": desc}
}

func intProp(desc string) map[string]any {
	return map[string]any{"type": "integer", "description": desc}
}

func optionalTextArg(args map[string]any, key string) *string {
	raw, ok := args[key].(string)
	if !ok {
		return nil
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	return &trimmed
}

// optionalRawTextArg 保留存在但可能为空字符串的字段（如显式清空 summary 或多行 instructions）。
func optionalRawTextArg(args map[string]any, key string) *string {
	raw, ok := args[key].(string)
	if !ok {
		return nil
	}
	trimmed := strings.TrimSpace(raw)
	return &trimmed
}

func requiredTextArg(args map[string]any, key string) (string, error) {
	v := optionalTextArg(args, key)
	if v == nil {
		return "", ToolError{Message: fmt.Sprintf("缺少参数 %s", key)}
	}
	return *v, nil
}

func intArg(args map[string]any, key string) (int, bool) {
	val, exists := args[key]
	if !exists || val == nil {
		return 0, false
	}
	switch v := val.(type) {
	case json.Number:
		if i, err := v.Int64(); err == nil {
			return int(i), true
		}
		if f, err := v.Float64(); err == nil {
			return int(f), true
		}
	case int:
		return v, true
	case int64:
		return int(v), true
	case float64:
		return int(v), true
	case string:
		if i, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
			return i, true
		}
	}
	return 0, false
}

func optionalIntArg(args map[string]any, key string) *int {
	if v, ok := intArg(args, key); ok {
		return &v
	}
	return nil
}

func boolArg(args map[string]any, key string) (bool, bool) {
	val, exists := args[key]
	if !exists || val == nil {
		return false, false
	}
	switch v := val.(type) {
	case bool:
		return v, true
	case string:
		lower := strings.ToLower(strings.TrimSpace(v))
		if lower == "true" {
			return true, true
		}
		if lower == "false" {
			return false, true
		}
	}
	return false, false
}

func optionalBoolArg(args map[string]any, key string) *bool {
	if v, ok := boolArg(args, key); ok {
		return &v
	}
	return nil
}

func parseA2UIComponents(raw any) ([]map[string]protocol.A2UIValue, error) {
	if raw == nil {
		return nil, ToolError{Message: "缺少必填参数 components（须为 A2UI 组件对象数组）"}
	}
	items, ok := raw.([]any)
	if !ok {
		return nil, ToolError{Message: "缺少必填参数 components（须为 A2UI 组件对象数组）"}
	}
	out := make([]map[string]protocol.A2UIValue, len(items))
	for i, item := range items {
		obj, err := parseA2UIObject(item)
		if err != nil {
			return nil, ToolError{Message: "components 中包含无法序列化的字段"}
		}
		out[i] = obj
	}
	return out, nil
}

func parseA2UIObject(raw any) (map[string]protocol.A2UIValue, error) {
	m, ok := raw.(map[string]any)
	if !ok {
		return nil, ToolError{Message: "必须为 JSON 对象"}
	}
	buf, err := json.Marshal(m)
	if err != nil {
		return nil, err
	}
	var out map[string]protocol.A2UIValue
	if err := json.Unmarshal(bytes.TrimSpace(buf), &out); err != nil {
		return nil, err
	}
	return out, nil
}
