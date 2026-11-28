import AgentBotCore
import Foundation

// agentbot-mcp：注入到每个 Bot 的 Agent 中
//   serve  — AgentBot 协作工具（reply / list_bots / send_message，lead 另有管理工具）
//   memory — 内置 memory（ai-memory，关键词检索，所有 Bot 共用一个库）

let store = BotStore()
let helpers = AgentBotHelpers.locate()
let caller = BotIdentity.resolve(in: store.loadBots())
let mode = CommandLine.arguments.dropFirst().first ?? "serve"

switch mode {
case "memory":
    guard let caller, let memory = helpers.memoryPath else {
        // 非 AgentBot 工作目录（如用户自己在用 agy）：不暴露任何工具
        await MCPServer(name: "memory", instructions: nil, tools: []).run()
        exit(0)
    }
    let home = store.rootURL.appendingPathComponent("memory-home").path
    try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    // 独立 HOME：不读取用户自己的 ai-memory 配置
    setenv("HOME", home, 1)
    let args = [memory, "mcp", "--tier", "keyword", "--db", store.memoryDatabaseURL.path, "--agent-id", caller.memoryNamespace]
    let cArgs = args.map { strdup($0) } + [nil]
    execv(memory, cArgs)
    FileHandle.standardError.write(Data("无法启动 memory：\(String(cString: strerror(errno)))\n".utf8))
    exit(1)

default:
    guard let caller else {
        await MCPServer(name: "agentbot", instructions: nil, tools: []).run()
        exit(0)
    }
    let collab = BotCollaboration(dispatcher: BotDispatcher(store: store, helpers: helpers), caller: caller)
    let systemBridge = SystemActionBridge(store: store)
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
    let string = ["type": "string"]
    let boolean = ["type": "boolean"]
    let integer = ["type": "integer"]

    var tools = [
        MCPTool(
            name: "reply",
            description: "回传 [agentbot-inbox task=…] 任务给用户的最终结论（Markdown，只写结论，不要过程日志）。每个任务完成时调用一次。",
            properties: ["task_id": string, "text": string],
            required: ["task_id", "text"],
            handler: { try collab.reply(taskId: try requiredText($0, "task_id"), text: try requiredText($0, "text")) }
        ),
        MCPTool(
            name: "update_profile",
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
            name: "ask_user",
            description: "需要用户做决定或补充信息时向用户提问（替代你自带的提问工具）。问题会显示在 AgentBot 对话中，可提供选项（用户也可以自由输入）；调用会等待用户作答后返回答案。一次可问多个相关问题。",
            properties: [
                "questions": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "question": ["type": "string", "description": "完整的问题"],
                            "header": ["type": "string", "description": "很短的标签，如「频道」"],
                            "options": [
                                "type": "array",
                                "description": "2–4 个可选项",
                                "items": [
                                    "type": "object",
                                    "properties": ["label": ["type": "string"], "description": ["type": "string"]],
                                    "required": ["label"]
                                ]
                            ],
                            "multiSelect": ["type": "boolean", "description": "是否可多选"]
                        ],
                        "required": ["question"]
                    ]
                ]
            ],
            required: ["questions"],
            handler: { args in
                let raw = args["questions"] as? [[String: Any]] ?? []
                let items = raw.compactMap { item -> BotQuestion.Item? in
                    guard let question = (item["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else { return nil }
                    let options = (item["options"] as? [[String: Any]] ?? []).compactMap { option -> BotQuestion.Option? in
                        guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                        return BotQuestion.Option(label: label, description: option["description"] as? String)
                    }
                    return BotQuestion.Item(question: question, header: item["header"] as? String, options: options, multiSelect: item["multiSelect"] as? Bool ?? false)
                }
                return try await collab.askUser(items: items)
            }
        ),
        MCPTool(
            name: "list_bots",
            description: "列出 AgentBot 中的所有 Bot：名字、使用的 Agent、当前状态与职责简介。",
            properties: [:],
            required: [],
            handler: { _ in await collab.listBots() }
        ),
        MCPTool(
            name: "send_message",
            description: "请另一个 Bot 处理一件事（异步）。对方完成后，它的结论会作为新消息自动转交给你，无需等待或轮询。",
            properties: ["bot": string.merging(["description": "对方 Bot 的名字"]) { $1 }, "message": string],
            required: ["bot", "message"],
            handler: { try await collab.sendMessage(to: try requiredText($0, "bot"), message: try requiredText($0, "message")) }
        ),
        // MARK: - Apple 提醒事项与日历（EventKit）
        MCPTool(
            name: "reminders_list",
            description: "列出 Apple 提醒事项。默认只返回未完成的待办；可按列表名、关键词或是否包含已完成项筛选。",
            properties: [
                "list": string.merging(["description": "可选，提醒事项列表名称"]) { $1 },
                "query": string.merging(["description": "可选，按标题或备注模糊搜索"]) { $1 },
                "include_completed": boolean.merging(["description": "是否包含已完成的提醒，默认 false"]) { $1 }
            ],
            required: [],
            handler: {
                try await systemBridge.invoke(
                    action: "reminders_list",
                    arguments: bridgeArgs($0, keys: ["list", "query", "include_completed"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "reminders_create",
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
                try await systemBridge.invoke(
                    action: "reminders_create",
                    arguments: bridgeArgs($0, keys: ["title", "due_date", "list", "notes", "priority"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "reminders_complete",
            description: "将 Apple 提醒事项中的某条待办标记为已完成（可通过 reminders_list 返回的 id 或标题匹配）。",
            properties: [
                "id": string.merging(["description": "提醒事项的 id（优先匹配）"]) { $1 },
                "title": string.merging(["description": "提醒事项标题（未传 id 时按标题匹配）"]) { $1 }
            ],
            required: [],
            handler: {
                try await systemBridge.invoke(
                    action: "reminders_complete",
                    arguments: bridgeArgs($0, keys: ["id", "title"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "calendar_list_events",
            description: "查询 Apple 日历中的日程安排。默认返回今天起未来 7 天的日程。",
            properties: [
                "start_date": string.merging(["description": "可选，起始时间（如 2026-11-28 或 today）"]) { $1 },
                "end_date": string.merging(["description": "可选，结束时间（如 2026-12-05 或 tomorrow）"]) { $1 },
                "calendar": string.merging(["description": "可选，指定日历名称"]) { $1 }
            ],
            required: [],
            handler: {
                try await systemBridge.invoke(
                    action: "calendar_list_events",
                    arguments: bridgeArgs($0, keys: ["start_date", "end_date", "calendar"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "calendar_create_event",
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
                try await systemBridge.invoke(
                    action: "calendar_create_event",
                    arguments: bridgeArgs($0, keys: ["title", "start_date", "end_date", "all_day", "calendar", "location", "notes"]),
                    bot: caller
                )
            }
        ),
        // MARK: - Apple 备忘录与快捷指令
        MCPTool(
            name: "notes_search",
            description: "列出或按关键词搜索 Apple 备忘录。",
            properties: [
                "query": string.merging(["description": "可选，搜索关键词；留空返回最近备忘录"]) { $1 },
                "folder": string.merging(["description": "可选，指定文件夹名称"]) { $1 },
                "limit": integer.merging(["description": "最多返回条数，默认 10"]) { $1 }
            ],
            required: [],
            handler: {
                try await systemBridge.invoke(
                    action: "notes_search",
                    arguments: bridgeArgs($0, keys: ["query", "folder", "limit"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "notes_create",
            description: "在 Apple 备忘录中新建一条笔记。",
            properties: [
                "title": string.merging(["description": "备忘录标题"]) { $1 },
                "body": string.merging(["description": "正文内容（纯文本，自动分段）"]) { $1 },
                "folder": string.merging(["description": "可选，目标文件夹名"]) { $1 }
            ],
            required: ["title", "body"],
            handler: {
                try await systemBridge.invoke(
                    action: "notes_create",
                    arguments: bridgeArgs($0, keys: ["title", "body", "folder"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "shortcuts_list",
            description: "列出本机所有 Apple 快捷指令名称。",
            properties: [:],
            required: [],
            handler: { _ in
                try await systemBridge.invoke(action: "shortcuts_list", bot: caller)
            }
        ),
        MCPTool(
            name: "shortcuts_run",
            description: "运行指定名称的 Apple 快捷指令，并返回输出结果。",
            properties: [
                "name": string.merging(["description": "快捷指令名称（先用 shortcuts_list 查看）"]) { $1 },
                "input": string.merging(["description": "可选，传给快捷指令的文本输入"]) { $1 }
            ],
            required: ["name"],
            handler: {
                try await systemBridge.invoke(
                    action: "shortcuts_run",
                    arguments: bridgeArgs($0, keys: ["name", "input"]),
                    bot: caller
                )
            }
        ),
        // MARK: - macOS 系统通知、剪贴板与打开应用/文件
        MCPTool(
            name: "system_notify",
            description: "发送一条 macOS 系统通知提醒用户（点击通知会打开你的对话窗口）。",
            properties: [
                "title": string.merging(["description": "通知标题，默认使用你的 Bot 名称"]) { $1 },
                "subtitle": string.merging(["description": "可选，副标题"]) { $1 },
                "body": string.merging(["description": "通知正文"]) { $1 }
            ],
            required: ["body"],
            handler: {
                try await systemBridge.invoke(
                    action: "system_notify",
                    arguments: bridgeArgs($0, keys: ["title", "subtitle", "body"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "clipboard_read",
            description: "读取当前 macOS 系统剪贴板中的纯文本内容。",
            properties: [:],
            required: [],
            handler: { _ in
                try await systemBridge.invoke(action: "clipboard_read", bot: caller)
            }
        ),
        MCPTool(
            name: "clipboard_write",
            description: "将文本写入 macOS 系统剪贴板。",
            properties: ["text": string.merging(["description": "要写入剪贴板的文本"]) { $1 }],
            required: ["text"],
            handler: {
                try await systemBridge.invoke(
                    action: "clipboard_write",
                    arguments: bridgeArgs($0, keys: ["text"]),
                    bot: caller
                )
            }
        ),
        MCPTool(
            name: "system_open",
            description: "在 macOS 上打开指定链接（URL）、文件/目录路径或应用程序（如 Safari、Notes、Calendar、Reminders）。",
            properties: ["target": string.merging(["description": "URL、文件路径或应用名称"]) { $1 }],
            required: ["target"],
            handler: {
                try await systemBridge.invoke(
                    action: "system_open",
                    arguments: bridgeArgs($0, keys: ["target"]),
                    bot: caller
                )
            }
        )
    ]

    if caller.isLead {
        let agentIds = store.loadAgents().map(\.id)
        tools += [
            MCPTool(
                name: "create_bot",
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
                name: "update_bot",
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
                name: "delete_bot",
                description: "删除一个 Bot 并结束它的会话（工作目录保留）。删除前先向用户确认。",
                properties: ["bot": string],
                required: ["bot"],
                handler: { try collab.deleteBot(name: try requiredText($0, "bot")) }
            )
        ]
    }

    await MCPServer(
        name: "agentbot",
        instructions: "你是 AgentBot 中的 Bot「\(caller.name)」。用 reply 回传任务结论；用 list_bots / send_message 与其他 Bot 协作。",
        tools: tools
    ).run()
}
