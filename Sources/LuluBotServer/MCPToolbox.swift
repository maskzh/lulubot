import Foundation
import LuluBotCore

/// 一个 MCP 工具的声明与实现
struct MCPTool {
    let name: String
    /// 所属能力分组（`.core` 为必需，其余可按 Bot 单独开关）
    let group: BotToolGroup
    let description: String
    /// JSON Schema 的 properties
    let properties: [String: [String: Any]]
    let required: [String]
    let handler: ([String: Any]) async throws -> String

    var listing: [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": ["type": "object", "properties": properties, "required": required]
        ]
    }
}

/// 工具执行时返回给 Agent 的错误
struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// lulubot-mcp 暴露给 Agent 的工具：由 server 以调用方 Bot 的身份执行，Mac 系统能力经 `invokeMac` 转给 App
struct MCPToolbox {
    let caller: Bot
    let instructions: String
    /// 当前 Bot 已启用的工具（供 `tools/list` 暴露）
    let tools: [MCPTool]
    /// 全量工具定义（用于区分「未知工具」与「工具组未开启」）
    private let allTools: [MCPTool]

    init(
        caller: Bot,
        dispatcher: BotDispatcher,
        agents: [ExternalAgent],
        artifactBaseURL: String? = nil,
        invokeMac: @escaping @Sendable (SystemActionRequest) async throws -> String
    ) {
        self.caller = caller
        let agentIds = agents.map(\.id)
        let installedAgents = agents.filter(\.isInstalled)
        let subagentAgentProperty: [String: Any] = installedAgents.isEmpty
            ? ["type": "string", "description": "可选，使用的外部 Agent；本机当前未检测到已安装的外部 Agent"]
            : [
                "type": "string",
                "enum": installedAgents.map(\.id),
                "description": "可选，使用的外部 Agent（本机已安装：\(installedAgents.map { "\($0.id)（\($0.name)）" }.joined(separator: "、"))）；留空默认使用当前 Bot 的 Agent"
            ]
        let collab = BotCollaboration(dispatcher: dispatcher, caller: caller)
        let subagents = SubagentCoordinator(store: dispatcher.store, runtime: dispatcher.runtime, caller: caller)
        func mac(_ action: String, _ arguments: [String: String] = [:]) async throws -> String {
            try await invokeMac(SystemActionRequest(action: action, arguments: arguments, botId: caller.id, botName: caller.name))
        }
        func text(_ args: [String: Any], _ key: String) -> String? {
            (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func requiredText(_ args: [String: Any], _ key: String) throws -> String {
            guard let value = text(args, key), !value.isEmpty else { throw ToolError("缺少参数 \(key)") }
            return value
        }
        func bridgeArgs(_ raw: [String: Any], keys: [String]) -> [String: String] {
            var result: [String: String] = [:]
            for key in keys {
                if let s = raw[key] as? String {
                    result[key] = s
                } else if let b = raw[key] as? Bool {
                    result[key] = b ? "true" : "false"
                } else if let i = raw[key] as? Int {
                    result[key] = String(i)
                } else if let n = raw[key] as? NSNumber {
                    result[key] = n.stringValue
                }
            }
            return result
        }
        func intArg(_ args: [String: Any], _ key: String) -> Int? {
            if let i = args[key] as? Int { return i }
            if let n = args[key] as? NSNumber { return n.intValue }
            if let s = args[key] as? String { return Int(s) }
            return nil
        }
        func boolArg(_ args: [String: Any], _ key: String) -> Bool? {
            if let b = args[key] as? Bool { return b }
            if let s = args[key] as? String {
                if s.lowercased() == "true" { return true }
                if s.lowercased() == "false" { return false }
            }
            return nil
        }
        let string = ["type": "string"]
        let boolean = ["type": "boolean"]
        let integer = ["type": "integer"]

        var allTools = [
            MCPTool(
                name: "reply",
                group: .core,
                description: "完成任务（<lulubot task=\"…\"> 消息）后回复结论（Markdown）：用户发的任务回复给用户，其他 Bot 发来的请求回传给那个 Bot。每个任务只回复一次，回复后任务即完成；其他 Bot 的请求之后需要更正或补充时，对同一任务再调用一次 reply。",
                properties: ["task_id": string, "text": string],
                required: ["task_id", "text"],
                handler: { try await collab.reply(taskId: try requiredText($0, "task_id"), text: try requiredText($0, "text")) }
            ),
            MCPTool(
                name: "post",
                group: .core,
                description: "不结束任务的消息。带 task_id：用户单聊开工前先简短说明打算怎么做，有阶段进展或收到「补充」时同步（一两句话，不写结论）。不带 task_id：主动推送（如定时任务，可带 label）。交付结论用 reply；群聊和其他 Bot 请求不要调。",
                properties: [
                    "task_id": string,
                    "text": string,
                    "label": string.merging(["description": "可选，仅在不传 task_id 的主动推送时生效，用于标明来源或定时任务名称（如「定时任务」「飞书轮询」）"]) { $1 }
                ],
                required: ["text"],
                handler: { args in
                    let taskId = text(args, "task_id").flatMap { $0.isEmpty ? nil : $0 }
                    let label = text(args, "label").flatMap { $0.isEmpty ? nil : $0 }
                    return try await collab.post(taskId: taskId, text: try requiredText(args, "text"), label: label)
                }
            ),
            MCPTool(
                name: "bot_profile_update",
                group: .core,
                description: "更新你自己的名字、一句话简介、头像或角色设定。头像可以是一个 emoji，也可以是图片文件的绝对路径（png/jpg，≤2 MB）；instructions 是你的长期角色设定，会整体替换原设定。只传需要修改的字段。",
                properties: ["name": string, "summary": string, "avatar": string, "instructions": string],
                required: [],
                handler: {
                    try collab.updateProfile(
                        name: text($0, "name"),
                        summary: text($0, "summary"),
                        avatar: text($0, "avatar"),
                        instructions: text($0, "instructions")
                    )
                }
            ),
            MCPTool(
                name: "render",
                group: .cards,
                description: "在 Lulu Bot 中渲染或原地更新一张 A2UI v1.0 卡片：向用户提问、收集表单（替代提问工具），或展示图表（Chart）及包含交互按钮的富卡片。纯文字表格、多项对比或清单请直接用 reply 中的 Markdown 表格，不要单独用本工具渲染纯表格卡片（Table 仅在搭配图表、表单/按钮等富卡片内容时结合使用）。支持两种模式：blocking（默认非此项，需显式传入）会在底部浮出并阻塞等待用户点击操作后返回动作与表单数据；interactive（默认）立即返回 surface_id 并在消息流中持续可交互，用户点击按钮后会回调给你，可传同一 surface_id 原地更新卡片。",
                properties: [
                    "surface_id": string.merging(["description": "可选。传入已有 surface_id 时原地更新该卡片；不传则自动生成新 ID"]) { $1 },
                    "task_id": string.merging(["description": "可选。关联的任务 ID，卡片会随该任务展示在对话流中"]) { $1 },
                    "title": string.merging(["description": "可选。卡片标题，用于面板头部与系统通知"]) { $1 },
                    "mode": [
                        "type": "string",
                        "enum": ["blocking", "interactive"],
                        "description": "交互模式：blocking 阻塞等待用户作答；interactive 立即返回并在消息流中展示（默认 interactive）"
                    ],
                    "components": [
                        "type": "array",
                        "description": "标准 A2UI v1.0 Basic Catalog 组件数组，必须包含 id=\"root\" 的根组件（支持 Column、Row、Card、Text、Button、ChoicePicker、TextField、CheckBox、Slider、DateTimeInput、Divider、Tabs、List、Icon、Image 等），另有 Lulu Bot 扩展的 Chart（type 为 bar / line / pie，chartData 为 {label, value, series?} 数组）与 Table（columns + rows；仅在搭配图表、交互表单/按钮等富卡片内容时使用，纯表格请直接用 Markdown）",
                        "items": ["type": "object"]
                    ],
                    "data": [
                        "type": "object",
                        "description": "可选。A2UI 初始数据模型（JSON 对象），供组件通过 {\"@path\": \"/key\"} 绑定读写"
                    ]
                ],
                required: ["components"],
                handler: { args in
                    guard let rawComponents = args["components"] as? [[String: Any]] else {
                        throw BotCollaboration.Failure.invalid("缺少必填参数 components（须为 A2UI 组件对象数组）")
                    }
                    let components: [[String: A2UIValue]] = try rawComponents.map { dict in
                        guard case .object(let converted) = A2UIValue(foundationObject: dict) else {
                            throw BotCollaboration.Failure.invalid("components 中包含无法序列化的字段")
                        }
                        return converted
                    }
                    let data: [String: A2UIValue]?
                    if let rawData = args["data"] as? [String: Any] {
                        guard case .object(let converted) = A2UIValue(foundationObject: rawData) else {
                            throw BotCollaboration.Failure.invalid("data 包含无法序列化的字段")
                        }
                        data = converted
                    } else {
                        data = nil
                    }
                    let modeRaw = text(args, "mode") ?? BotSurface.Mode.interactive.rawValue
                    guard let mode = BotSurface.Mode(rawValue: modeRaw) else {
                        throw BotCollaboration.Failure.invalid("不支持的 mode：\(modeRaw)，仅支持 blocking 或 interactive")
                    }
                    return try await collab.renderCard(
                        surfaceId: text(args, "surface_id"),
                        taskId: text(args, "task_id"),
                        title: text(args, "title"),
                        mode: mode,
                        components: components,
                        data: data
                    )
                }
            ),
            MCPTool(
                name: "bot_list",
                group: .collaboration,
                description: "列出 Lulu Bot 中的所有 Bot：名字、使用的 Agent、当前状态与职责简介。",
                properties: [:],
                required: [],
                handler: { _ in await collab.listBots() }
            ),
            MCPTool(
                name: "bot_message_send",
                group: .collaboration,
                description: "请另一个 Bot 处理一件事（异步）。对方完成后，它的结论会作为新消息自动转交给你，无需等待或轮询。长内容写共享目录传路径。",
                properties: ["bot": string.merging(["description": "对方 Bot 的名字"]) { $1 }, "message": string],
                required: ["bot", "message"],
                handler: { try await collab.sendMessage(to: try requiredText($0, "bot"), message: try requiredText($0, "message")) }
            ),
            // MARK: - 原生托管定时任务
            MCPTool(
                name: "schedule_create",
                group: .schedules,
                description: "为当前 Bot 创建一条 Lulu Bot 原生托管定时任务（跨 Agent 通用、重启持久化并在界面可见）。cron、delay_seconds、fire_at 三选一；触发时会发送 <lulubot schedule=\"…\" name=\"…\"> 消息，无须 reply，需要汇报时调用不带 task_id 的 post 并传入 label。",
                properties: [
                    "name": string.merging(["description": "任务名称（展示在界面和 post 的 label 中）"]) { $1 },
                    "prompt": string.merging(["description": "到期触发时发送给当前 Bot 的指令内容"]) { $1 },
                    "cron": string.merging(["description": "标准 5 段 Cron 表达式（分 时 日 月 周，按本机时区计算，如 \"0 9 * * 1-5\"）；与 delay_seconds / fire_at 三选一"]) { $1 },
                    "delay_seconds": integer.merging(["description": "相对当前时间的延迟秒数（一次性任务）；与 cron / fire_at 三选一"]) { $1 },
                    "fire_at": string.merging(["description": "一次性触发的绝对时间（ISO-8601，如 \"2026-12-05T09:00:00+08:00\"）；与 cron / delay_seconds 三选一"]) { $1 },
                    "session_mode": ["type": "string", "enum": ["isolated", "main"], "description": "可选，执行会话模式：isolated（独立后台会话，cron 默认，不干扰主会话）或 main（主会话，一次性任务默认，可感知当前对话上下文）"],
                    "max_runs": integer.merging(["description": "可选，最大触发次数，达到后自动暂停"]) { $1 },
                    "session_rotate_runs": integer.merging(["description": "可选，独立会话跑满多少轮后换新会话（默认 \(BotSchedule.defaultSessionRotateRuns)），控制上下文膨胀；跨轮需要保留的状态请写文件"]) { $1 }
                ],
                required: ["name", "prompt"],
                handler: { args in
                    try collab.scheduleCreate(
                        name: try requiredText(args, "name"),
                        prompt: try requiredText(args, "prompt"),
                        cron: text(args, "cron"),
                        delaySeconds: intArg(args, "delay_seconds"),
                        fireAt: text(args, "fire_at"),
                        sessionMode: text(args, "session_mode"),
                        maxRuns: intArg(args, "max_runs"),
                        sessionRotateRuns: intArg(args, "session_rotate_runs")
                    )
                }
            ),
            MCPTool(
                name: "schedule_list",
                group: .schedules,
                description: "列出当前 Bot 的全部 Lulu Bot 原生定时任务及其启用状态、触发规则、下次与上次执行时间；传入 id 可查看单个任务详情（含完整 prompt），或设 include_prompt=true 在列表中附带完整 prompt。",
                properties: [
                    "id": string.merging(["description": "可选，指定定时任务 ID，返回该任务详情与完整 prompt"]) { $1 },
                    "include_disabled": boolean.merging(["description": "是否包含已暂停的定时任务，默认 true（指定 id 时忽略）"]) { $1 },
                    "include_prompt": boolean.merging(["description": "是否在列表中附带每个任务的完整 prompt，默认 false（指定 id 时始终包含）"]) { $1 }
                ],
                required: [],
                handler: { args in
                    try collab.scheduleList(
                        id: text(args, "id"),
                        includeDisabled: boolArg(args, "include_disabled") ?? true,
                        includePrompt: boolArg(args, "include_prompt") ?? false
                    )
                }
            ),
            MCPTool(
                name: "schedule_update",
                group: .schedules,
                description: "修改当前 Bot 指定的原生定时任务（名称、指令、触发规则、启用/暂停状态或最大次数）；修改触发规则或重新启用时自动重算下次触发时间。",
                properties: [
                    "id": string.merging(["description": "定时任务 ID（如 sched-daily-a1b2）"]) { $1 },
                    "name": string.merging(["description": "可选，新的任务名称"]) { $1 },
                    "prompt": string.merging(["description": "可选，新的触发指令内容"]) { $1 },
                    "cron": string.merging(["description": "可选，新的 5 段 Cron 表达式（与 fire_at 互斥）"]) { $1 },
                    "fire_at": string.merging(["description": "可选，新的一次性触发时间 ISO-8601（与 cron 互斥）"]) { $1 },
                    "enabled": boolean.merging(["description": "可选，启用（true）或暂停（false）"]) { $1 },
                    "max_runs": integer.merging(["description": "可选，新的最大触发次数"]) { $1 },
                    "session_rotate_runs": integer.merging(["description": "可选，新的换会话轮数"]) { $1 }
                ],
                required: ["id"],
                handler: { args in
                    try collab.scheduleUpdate(
                        id: try requiredText(args, "id"),
                        name: text(args, "name"),
                        prompt: text(args, "prompt"),
                        cron: text(args, "cron"),
                        fireAt: text(args, "fire_at"),
                        enabled: boolArg(args, "enabled"),
                        maxRuns: intArg(args, "max_runs"),
                        sessionRotateRuns: intArg(args, "session_rotate_runs")
                    )
                }
            ),
            MCPTool(
                name: "schedule_delete",
                group: .schedules,
                description: "删除当前 Bot 指定的原生定时任务。",
                properties: [
                    "id": string.merging(["description": "定时任务 ID"]) { $1 }
                ],
                required: ["id"],
                handler: { args in
                    try collab.scheduleDelete(id: try requiredText(args, "id"))
                }
            ),
            // MARK: - 编码子代理编排（herdr-core）
            MCPTool(
                name: "subagent_start",
                group: .subagents,
                description: "通过 herdr-core 在指定代码仓库目录启动一个独立的编码子代理（claude-code / codex / agy 等），自动处理目录信任并投递初始任务（不会向目标仓库写入 Lulu Bot 配置文件）。启动后用 subagent_wait 等待其完成。",
                properties: [
                    "cwd": string.merging(["description": "目标代码仓库或工作目录路径（支持 ~）"]) { $1 },
                    "task": string.merging(["description": "派发给子代理的清晰编码/排查/评审任务说明（包含范围与验收标准）"]) { $1 },
                    "agent": subagentAgentProperty,
                    "name": string.merging(["description": "可选，简短任务标识（如 fix-scroll、review-ui），用于生成可读的子代理 ID"]) { $1 }
                ],
                required: ["cwd", "task"],
                handler: {
                    try await subagents.start(
                        agentId: text($0, "agent"),
                        cwd: try requiredText($0, "cwd"),
                        task: try requiredText($0, "task"),
                        name: text($0, "name")
                    )
                }
            ),
            MCPTool(
                name: "subagent_list",
                group: .subagents,
                description: "列出当前 Bot 启动的所有编码子代理（ID、所用 Agent、工作目录与实时状态）。",
                properties: [
                    "include_finished": boolean.merging(["description": "是否包含已结束的子代理，默认 true"]) { $1 }
                ],
                required: [],
                handler: { await subagents.list(includeFinished: boolArg($0, "include_finished") ?? true) }
            ),
            MCPTool(
                name: "subagent_wait",
                group: .subagents,
                description: "阻塞等待指定子代理（或当前 Bot 下的任意/全部子代理）完成本轮、进入阻塞或退出，并自动返回最新状态与终端尾部输出。请勿使用 sleep 轮询。",
                properties: [
                    "id": string.merging(["description": "可选，子代理 ID（如 sub-fix-a1b2）；留空则等待当前 Bot 的子代理"]) { $1 },
                    "mode": ["type": "string", "enum": ["any", "all"], "description": "未传 id 时的等待模式：any（任一子代理有进展即返回，默认）或 all（全部完成）"],
                    "timeout_seconds": integer.merging(["description": "单次等待超时秒数（5–600，默认 180；超时不是失败，可继续等待）"]) { $1 },
                    "tail_lines": integer.merging(["description": "返回附带的终端末尾行数（0–200，默认 60）"]) { $1 }
                ],
                required: [],
                handler: {
                    try await subagents.wait(
                        id: text($0, "id"),
                        mode: text($0, "mode") ?? "any",
                        timeoutSeconds: intArg($0, "timeout_seconds") ?? 180,
                        tailLines: intArg($0, "tail_lines") ?? 60
                    )
                }
            ),
            MCPTool(
                name: "subagent_read",
                group: .subagents,
                description: "读取指定子代理终端屏幕与历史输出，用于检查日志、测试结果或排查阻塞原因。",
                properties: [
                    "id": string.merging(["description": "子代理 ID"]) { $1 },
                    "lines": integer.merging(["description": "向上读取的历史行数（0–500，默认 120）"]) { $1 }
                ],
                required: ["id"],
                handler: {
                    try await subagents.read(
                        id: try requiredText($0, "id"),
                        lines: intArg($0, "lines") ?? 120
                    )
                }
            ),
            MCPTool(
                name: "subagent_send",
                group: .subagents,
                description: "向运行中的子代理发送追问、评审意见、纠偏指令或阻塞回答。",
                properties: [
                    "id": string.merging(["description": "子代理 ID"]) { $1 },
                    "message": string.merging(["description": "发送给子代理的文本内容"]) { $1 },
                    "force": boolean.merging(["description": "子代理处于 blocked 提问/授权态时设为 true 强制送入回答，默认 false"]) { $1 }
                ],
                required: ["id", "message"],
                handler: {
                    try await subagents.send(
                        id: try requiredText($0, "id"),
                        message: try requiredText($0, "message"),
                        force: boolArg($0, "force") ?? false
                    )
                }
            ),
            MCPTool(
                name: "subagent_interrupt",
                group: .subagents,
                description: "向运行中的子代理发送停止中断信号，终止其当前轮次但不退出进程，便于重定向任务。",
                properties: [
                    "id": string.merging(["description": "子代理 ID"]) { $1 }
                ],
                required: ["id"],
                handler: {
                    try await subagents.interrupt(id: try requiredText($0, "id"))
                }
            ),
            MCPTool(
                name: "subagent_stop",
                group: .subagents,
                description: "结束并清理指定子代理的 herdr 终端（任务验收闭环后调用，避免遗留后台进程）。",
                properties: [
                    "id": string.merging(["description": "子代理 ID"]) { $1 }
                ],
                required: ["id"],
                handler: {
                    try await subagents.stop(id: try requiredText($0, "id"))
                }
            ),
            // MARK: - Apple 提醒事项与日历（EventKit）
            MCPTool(
                name: "reminders_list",
                group: .appleServices,
                description: "列出 Apple 提醒事项。默认只返回未完成的待办；可按列表名、关键词或是否包含已完成项筛选。",
                properties: [
                    "list": string.merging(["description": "可选，提醒事项列表名称"]) { $1 },
                    "query": string.merging(["description": "可选，按标题或备注模糊搜索"]) { $1 },
                    "include_completed": boolean.merging(["description": "是否包含已完成的提醒，默认 false"]) { $1 }
                ],
                required: [],
                handler: {
                    try await mac("reminders_list", bridgeArgs($0, keys: ["list", "query", "include_completed"]))
                }
            ),
            MCPTool(
                name: "reminders_create",
                group: .appleServices,
                description: "在 Apple 提醒事项中新建一条待办提醒。",
                properties: [
                    "title": string.merging(["description": "提醒标题"]) { $1 },
                    "due_date": string.merging(["description": "可选，截止时间（如 2026-11-28 18:00 或 ISO-8601）"]) { $1 },
                    "list": string.merging(["description": "可选，目标列表名；留空使用默认列表"]) { $1 },
                    "notes": string.merging(["description": "可选，备注"]) { $1 },
                    "priority": ["type": "string", "enum": ["low", "medium", "high"], "description": "可选，优先级"]
                ],
                required: ["title"],
                handler: {
                    try await mac("reminders_create", bridgeArgs($0, keys: ["title", "due_date", "list", "notes", "priority"]))
                }
            ),
            MCPTool(
                name: "reminders_complete",
                group: .appleServices,
                description: "将 Apple 提醒事项中的某条待办标记为已完成（可通过 reminders_list 返回的 id 或标题匹配）。",
                properties: [
                    "id": string.merging(["description": "提醒事项的 id（优先匹配）"]) { $1 },
                    "title": string.merging(["description": "提醒事项标题（未传 id 时按标题匹配）"]) { $1 }
                ],
                required: [],
                handler: {
                    try await mac("reminders_complete", bridgeArgs($0, keys: ["id", "title"]))
                }
            ),
            MCPTool(
                name: "calendar_events_list",
                group: .appleServices,
                description: "查询 Apple 日历中的日程安排。默认返回今天起未来 7 天的日程。",
                properties: [
                    "start_date": string.merging(["description": "可选，起始时间（如 2026-11-28 或 today）"]) { $1 },
                    "end_date": string.merging(["description": "可选，结束时间（如 2026-12-05 或 tomorrow）"]) { $1 },
                    "calendar": string.merging(["description": "可选，指定日历名称"]) { $1 }
                ],
                required: [],
                handler: {
                    try await mac("calendar_events_list", bridgeArgs($0, keys: ["start_date", "end_date", "calendar"]))
                }
            ),
            MCPTool(
                name: "calendar_events_create",
                group: .appleServices,
                description: "在 Apple 日历中创建一条日程。",
                properties: [
                    "title": string.merging(["description": "日程标题"]) { $1 },
                    "start_date": string.merging(["description": "开始时间（如 2026-11-28 15:00 或 ISO-8601）"]) { $1 },
                    "end_date": string.merging(["description": "可选，结束时间；未传时默认持续 1 小时"]) { $1 },
                    "all_day": boolean.merging(["description": "是否全天日程，默认 false"]) { $1 },
                    "calendar": string.merging(["description": "可选，目标日历名；留空使用默认日历"]) { $1 },
                    "location": string.merging(["description": "可选，地点"]) { $1 },
                    "notes": string.merging(["description": "可选，备注"]) { $1 }
                ],
                required: ["title", "start_date"],
                handler: {
                    try await mac("calendar_events_create", bridgeArgs($0, keys: ["title", "start_date", "end_date", "all_day", "calendar", "location", "notes"]))
                }
            ),
            // MARK: - Apple 备忘录与快捷指令
            MCPTool(
                name: "notes_search",
                group: .appleServices,
                description: "列出或按关键词搜索 Apple 备忘录。",
                properties: [
                    "query": string.merging(["description": "可选，搜索关键词；留空返回最近备忘录"]) { $1 },
                    "folder": string.merging(["description": "可选，指定文件夹名称"]) { $1 },
                    "limit": integer.merging(["description": "最多返回条数，默认 10"]) { $1 }
                ],
                required: [],
                handler: {
                    try await mac("notes_search", bridgeArgs($0, keys: ["query", "folder", "limit"]))
                }
            ),
            MCPTool(
                name: "notes_create",
                group: .appleServices,
                description: "在 Apple 备忘录中新建一条笔记。",
                properties: [
                    "title": string.merging(["description": "备忘录标题"]) { $1 },
                    "body": string.merging(["description": "正文内容（纯文本，自动分段）"]) { $1 },
                    "folder": string.merging(["description": "可选，目标文件夹名"]) { $1 }
                ],
                required: ["title", "body"],
                handler: {
                    try await mac("notes_create", bridgeArgs($0, keys: ["title", "body", "folder"]))
                }
            ),
            MCPTool(
                name: "shortcuts_list",
                group: .appleServices,
                description: "列出本机所有 Apple 快捷指令名称。",
                properties: [:],
                required: [],
                handler: { _ in
                    try await mac("shortcuts_list")
                }
            ),
            MCPTool(
                name: "shortcuts_run",
                group: .appleServices,
                description: "运行指定名称的 Apple 快捷指令，并返回输出结果。",
                properties: [
                    "name": string.merging(["description": "快捷指令名称（先用 shortcuts_list 查看）"]) { $1 },
                    "input": string.merging(["description": "可选，传给快捷指令的文本输入"]) { $1 }
                ],
                required: ["name"],
                handler: {
                    try await mac("shortcuts_run", bridgeArgs($0, keys: ["name", "input"]))
                }
            ),
            // MARK: - macOS 剪贴板与打开应用/文件
            MCPTool(
                name: "clipboard_read",
                group: .appleServices,
                description: "读取当前 macOS 系统剪贴板中的纯文本内容。",
                properties: [:],
                required: [],
                handler: { _ in
                    try await mac("clipboard_read")
                }
            ),
            MCPTool(
                name: "clipboard_write",
                group: .appleServices,
                description: "将文本写入 macOS 系统剪贴板。",
                properties: ["text": string.merging(["description": "要写入剪贴板的文本"]) { $1 }],
                required: ["text"],
                handler: {
                    try await mac("clipboard_write", bridgeArgs($0, keys: ["text"]))
                }
            ),
            MCPTool(
                name: "system_open",
                group: .appleServices,
                description: "在 macOS 上打开指定链接（URL）、文件/目录路径或应用程序（如 Safari、Notes、Calendar、Reminders）。",
                properties: ["target": string.merging(["description": "URL、文件路径或应用名称"]) { $1 }],
                required: ["target"],
                handler: {
                    try await mac("system_open", bridgeArgs($0, keys: ["target"]))
                }
            )
        ]

        // MARK: - Artifacts 沙箱网页作品
        allTools += Self.artifactTools(
            caller: caller,
            store: ArtifactStore(store: dispatcher.store),
            baseURL: artifactBaseURL
        )

        // MARK: - 记忆（没有内置 ai-memory 时不提供）
        if let memoryPath = dispatcher.helpers.memoryPath {
            let backend = AIMemoryCLI(executable: memoryPath, database: dispatcher.store.memoryDatabaseURL, home: dispatcher.store.memoryHomeURL)
            allTools += Self.memoryTools(memory: BotMemory(backend: backend, caller: caller), isLead: caller.isLead)
        }

        if caller.isLead {
            allTools += [
                MCPTool(
                    name: "bot_create",
                    group: .core,
                    description: "创建一个新 Bot。instructions 是它的角色设定（会写入它工作目录的指令文件）。",
                    properties: [
                        "name": string,
                        "summary": string.merging(["description": "一句话职责"]) { $1 },
                        "agent": ["type": "string", "enum": agentIds, "description": "使用的外部 Agent"],
                        "instructions": string
                    ],
                    required: ["name", "summary", "agent"],
                    handler: {
                        try collab.createBot(
                            name: try requiredText($0, "name"),
                            summary: text($0, "summary"),
                            agentId: try requiredText($0, "agent"),
                            instructions: text($0, "instructions")
                        )
                    }
                ),
                MCPTool(
                    name: "bot_update",
                    group: .core,
                    description: "修改 Bot 的名字、简介或角色设定（instructions 会整体替换原设定）。",
                    properties: ["bot": string, "new_name": string, "summary": string, "instructions": string],
                    required: ["bot"],
                    handler: {
                        try collab.updateBot(
                            name: try requiredText($0, "bot"),
                            newName: text($0, "new_name"),
                            summary: text($0, "summary"),
                            instructions: text($0, "instructions")
                        )
                    }
                ),
                MCPTool(
                    name: "bot_delete",
                    group: .core,
                    description: "删除一个 Bot 并结束它的会话（工作目录保留）。删除前先向用户确认。",
                    properties: ["bot": string],
                    required: ["bot"],
                    handler: { try collab.deleteBot(name: try requiredText($0, "bot")) }
                )
            ]
        }
        self.allTools = allTools
        self.tools = allTools.filter { caller.isToolGroupEnabled($0.group) }

        var parts = ["你是 Lulu Bot 中的 Bot「\(caller.name)」。用户单聊开工前和阶段进展用 post 同步，最终结论用 reply 回传"]
        if caller.isToolGroupEnabled(.collaboration) {
            parts.append("用 bot_list / bot_message_send 与其他 Bot 协作")
        }
        if caller.isToolGroupEnabled(.artifacts) {
            parts.append("用 artifact_publish / artifact_list / artifact_read / artifact_delete 发布与管理沙箱网页作品")
        }
        if caller.isToolGroupEnabled(.schedules) {
            parts.append("用 schedule_create / schedule_list / schedule_update / schedule_delete 管理持久化定时任务")
        }
        if caller.isToolGroupEnabled(.subagents) {
            parts.append("需要到目标仓库编码或评审时，用 subagent_start / subagent_wait / subagent_send / subagent_read / subagent_interrupt / subagent_stop 编排子代理")
        }
        self.instructions = parts.joined(separator: "；") + "。"
    }

    /// tools/list 的 tools 数组（JSON 文本）
    var listingJSON: String {
        let data = (try? JSONSerialization.data(withJSONObject: tools.map(\.listing), options: [.withoutEscapingSlashes])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// 执行工具（arguments 为 JSON 对象文本）；未对该 Bot 开启的可选工具组直接拦截
    func call(_ name: String, arguments: String) async throws -> String {
        guard let tool = allTools.first(where: { $0.name == name }) else { throw ToolError("未知工具：\(name)") }
        guard caller.isToolGroupEnabled(tool.group) else {
            throw ToolError("能力「\(tool.group.title)」未对当前 Bot 开启")
        }
        let parsed = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        return try await tool.handler(parsed)
    }
}
