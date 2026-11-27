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
    func text(_ args: [String: Any], _ key: String) -> String? {
        (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func requiredText(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = text(args, key), !value.isEmpty else { throw ToolError("缺少参数 \(key)") }
        return value
    }
    let string = ["type": "string"]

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
