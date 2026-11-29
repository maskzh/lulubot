import Foundation

/// 把 Bot 配置幂等写入工作区：MCP / 钩子配置、共享 Skills 软链、指令块，并构造投递消息
public enum WorkspaceProvisioner {
    private static let managedBlockStart = "<!-- agentbot:begin -->"
    private static let managedBlockEnd = "<!-- agentbot:end -->"

    /// 准备 Bot 工作目录：创建目录、写 MCP 与钩子配置、软链共享 Skills、幂等更新指令块
    public static func prepareWorkspace(
        for bot: Bot,
        agent: ExternalAgent,
        helpers: AgentBotHelpers,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager = .default
    ) throws {
        let workspace = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)

        var servers = helpers.mcpServers(botId: bot.id)
        let enabled = Set(bot.enabledMCPs)
        for server in sharedMCPs where enabled.contains(server.name) {
            servers[server.name] = MCPServerSpec(command: server.command, args: server.args, env: server.env)
        }
        // 实时过程钩子：各 Agent 共用同一个入口脚本与解析器；只是锦上添花，失败不影响投递
        try? ProgressHookInstaller.writeScript(botId: bot.id, helpers: helpers, workspace: workspace, fileManager: fileManager)
        switch agent.integration {
        case .claudeCode:
            try writeJSON(["mcpServers": servers.mapValues(\.jsonObject)], to: workspace.appendingPathComponent(".mcp.json"), fileManager: fileManager)
            // 预先启用项目 MCP，避免启动时的确认弹窗；目录信任由运行时代为确认（不改用户配置）
            let localSettings = workspace.appendingPathComponent(".claude/settings.local.json")
            try mergeJSON(["enableAllProjectMcpServers": true], into: localSettings, fileManager: fileManager)
            try mergeProgressHooks(into: localSettings, workspace: workspace, fileManager: fileManager)
        case .codex:
            // MCP 通过启动参数传入，见 ExternalAgent.launchCommand；钩子与 Claude Code 同构，写在工作区（启动时打开 codex_hooks）
            try mergeProgressHooks(into: workspace.appendingPathComponent(".codex/hooks.json"), workspace: workspace, fileManager: fileManager)
        case .agy:
            // 工作区插件：只在该 Bot 的工作目录生效，不改 agy 自己的配置目录
            try installAgyPlugin(
                servers: servers,
                workspace: workspace,
                pluginsDir: workspace.appendingPathComponent(".agents/plugins"),
                fileManager: fileManager
            )
        }

        try linkSharedSkills(
            bot: bot,
            sharedSkillsDir: sharedSkillsDir,
            targetSkillsDir: workspace.appendingPathComponent(agent.integration.skillsRelativePath, isDirectory: true),
            fileManager: fileManager
        )

        try upsertInstructionsFile(
            at: workspace.appendingPathComponent(agent.integration.instructionsFileName),
            bot: bot,
            fileManager: fileManager
        )
    }

    /// 安装 agy 工作区插件：提供 agentbot / memory 等 MCP 及统一的实时过程钩子（hooks.json）
    static func installAgyPlugin(
        servers: [String: MCPServerSpec],
        workspace: URL,
        pluginsDir: URL,
        fileManager: FileManager = .default
    ) throws {
        let dir = pluginsDir.appendingPathComponent(AgentBotHelpers.agyPluginName, isDirectory: true)
        try writeJSON(
            ["name": AgentBotHelpers.agyPluginName, "version": "1.0.0", "description": "AgentBot：Bot 协作、回传结果、过程状态与 memory"],
            to: dir.appendingPathComponent("plugin.json"),
            fileManager: fileManager
        )
        try writeJSON(
            ["mcpServers": servers.mapValues(\.jsonObject)],
            to: dir.appendingPathComponent("mcp_config.json"),
            fileManager: fileManager
        )
        try writeJSON(
            ProgressHookInstaller.agyHooksConfig(workspace: workspace),
            to: dir.appendingPathComponent("hooks.json"),
            fileManager: fileManager
        )
    }

    /// 投递给会话的一行精简消息（协议约定已写入工作区指令文件，避免每条重复冗长说明与无效读文件）
    public static func formatDispatchMessage(for task: DispatchTask) -> String {
        inboxLine(header: "[agentbot-inbox task=\(task.id)]", contextId: task.id, inboxDirPath: task.inboxDirPath, prompt: task.prompt)
    }

    /// 插话：沿用原任务的 task_id，标明是对进行中任务的补充
    public static func formatFollowUpMessage(_ followUp: TaskFollowUp, of task: DispatchTask) -> String {
        inboxLine(header: "[agentbot-inbox task=\(task.id) 补充]", contextId: followUp.id, inboxDirPath: followUp.inboxDirPath, prompt: followUp.prompt)
    }

    /// 本轮结束却没有调用 reply 时的提醒（沿用原 task_id）
    public static func formatReplyReminder(for task: DispatchTask) -> String {
        "[agentbot-inbox task=\(task.id) 提醒] 你结束了本轮工作，但没有调用 reply，用户看不到你的任何回复。请用 agentbot 的 reply 工具（task_id=\(task.id)）把结论回复给用户；如果需要用户决定，用 ask_user 提问。"
    }

    private static func inboxLine(header: String, contextId: String, inboxDirPath: String, prompt: String) -> String {
        let cleanedPrompt = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ContextEnvelope.load(inboxDirPath: inboxDirPath)?.hasPayload == true
            ? "\(header) (context: inbox/\(contextId)) \(cleanedPrompt)"
            : "\(header) \(cleanedPrompt)"
    }

    /// 读取指令文件中 AgentBot 托管块之外、由用户或 lead 编写的角色设定
    public static func customInstructions(for bot: Bot, agent: ExternalAgent) -> String {
        let url = URL(fileURLWithPath: bot.workspacePath).appendingPathComponent(agent.integration.instructionsFileName)
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard let start = existing.range(of: managedBlockStart), let end = existing.range(of: managedBlockEnd) else {
            return existing.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (String(existing[..<start.lowerBound]) + String(existing[end.upperBound...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 覆盖角色设定（保留托管块）
    public static func writeCustomInstructions(_ text: String, for bot: Bot, agent: ExternalAgent, fileManager: FileManager = .default) throws {
        let url = URL(fileURLWithPath: bot.workspacePath).appendingPathComponent(agent.integration.instructionsFileName)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (trimmed.isEmpty ? "" : trimmed + "\n\n").write(to: url, atomically: true, encoding: .utf8)
        try upsertInstructionsFile(at: url, bot: bot, fileManager: fileManager)
    }

    /// 把过程钩子合并进 Claude Code / Codex 的钩子配置文件（保留用户自己的钩子，重复准备不叠加）。
    /// 文件无法解析时不覆盖也不报错：跳过钩子，照常投递
    private static func mergeProgressHooks(into url: URL, workspace: URL, fileManager: FileManager) throws {
        guard let current = try? readJSONObject(at: url, fileManager: fileManager) else { return }
        let merged = ProgressHookInstaller.mergeClaudeHooks(into: current, workspace: workspace)
        if !NSDictionary(dictionary: current).isEqual(to: merged) {
            try? writeJSON(merged, to: url, fileManager: fileManager)
        }
    }

    /// 读取已有 JSON 对象；文件存在但无法解析时报错，绝不覆盖用户配置
    private static func readJSONObject(at url: URL, fileManager: FileManager) throws -> [String: Any] {
        guard fileManager.fileExists(atPath: url.path) else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        return object
    }

    private static func writeJSON(_ object: Any, to url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    /// 合并写入 JSON 对象（保留文件中已有的其他键）
    private static func mergeJSON(_ values: [String: Any], into url: URL, fileManager: FileManager) throws {
        var object = try readJSONObject(at: url, fileManager: fileManager)
        guard values.contains(where: { object[$0.key] == nil }) else { return }
        for (key, value) in values where object[key] == nil { object[key] = value }
        try writeJSON(object, to: url, fileManager: fileManager)
    }

    private static func linkSharedSkills(
        bot: Bot,
        sharedSkillsDir: URL,
        targetSkillsDir: URL,
        fileManager: FileManager
    ) throws {
        try fileManager.createDirectory(at: targetSkillsDir, withIntermediateDirectories: true)
        let enabled = Set(bot.enabledSkills)
        // 清理已取消勾选的旧软链
        if let existing = try? fileManager.contentsOfDirectory(at: targetSkillsDir, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for url in existing where !enabled.contains(url.lastPathComponent) {
                if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
        for skillName in bot.enabledSkills {
            let source = sharedSkillsDir.appendingPathComponent(skillName, isDirectory: true)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let destination = targetSkillsDir.appendingPathComponent(skillName, isDirectory: true)
            if fileManager.fileExists(atPath: destination.path) {
                try? fileManager.removeItem(at: destination)
            }
            try fileManager.createSymbolicLink(at: destination, withDestinationURL: source)
        }
    }

    private static func upsertInstructionsFile(
        at fileURL: URL,
        bot: Bot,
        fileManager: FileManager
    ) throws {
        let leadSection = bot.isLead ? """

        - **你是 lead**：只有你能用 `create_bot` / `update_bot` / `delete_bot` 创建和管理其他 Bot。用户想新建 Bot 时，先用一两个问题弄清名字、职责和使用的 Agent（claude-code / codex / agy），再调用 `create_bot`。
        """ : ""
        let block = """
        \(managedBlockStart)
        # AgentBot 运行约定

        - **Bot 名称**：\(bot.name)
        - **收件箱**：每条用户消息以 `[agentbot-inbox task=<id>]` 开头。若附带 `(context: inbox/<id>)`，先读取该目录下的 `context.json`（及同目录的 `screenshot.png`、`attachments/`）；未附带则无额外上下文，无需读文件。完成后用 agentbot MCP 的 `reply` 工具（传入 `task_id`）回复一次结论（简明 Markdown，不含过程日志），用户看不到你的终端输出。带「补充」标记的消息是对同一任务的追加要求，合并处理，仍只回复一次。
        - **协作**：`list_bots` 查看其他 Bot，`send_message` 请其他 Bot 帮忙（异步，对方的结论会由 AgentBot 作为新消息转交给你）。其他 Bot 发来的请求同样用 `reply` 回传，AgentBot 会自动转交给对方，不要再用 `send_message` 回复。
        - **编码子 Agent（herdr-core）**：需要到目标代码仓库完成编码、调试、测试或评审任务时，用 `subagent_start` 在指定仓库目录启动独立子 Agent（可选 `claude-code` / `codex` / `agy` 等本机已安装 Agent，不污染目标仓库配置），用 `subagent_wait` 阻塞等待其完成或阻塞并自动获取尾部输出，必要时用 `subagent_send` 追问纠偏、`subagent_read` 查看更多输出、`subagent_interrupt` 打断当前轮；任务闭环验收完成后调用 `subagent_stop` 清理子 Agent，再通过 `reply` 向用户汇报最终结论。
        - **提问**：需要用户做决定或补充信息时，调用 agentbot 的 `ask_user`（不要用自带的提问工具），它会等用户在 AgentBot 中作答后返回答案。用户看不到你的终端，不要运行需要交互输入的命令（如 `sudo`、交互式脚手架），改用非交互参数或先用 `ask_user` 确认。
        - **资料**：可以用 `update_profile` 修改自己的名字、简介、头像（emoji 或图片）和角色设定。用户新建你之后会在对话里告诉你该做什么，按要求把这些设置好。
        - **Mac 系统工具**：agentbot MCP 内置了 Apple 提醒事项（`reminders_*`）、日历（`calendar_*`）、备忘录（`notes_*`）、快捷指令（`shortcuts_*`）以及剪贴板/打开应用（`clipboard_*` / `system_open`），用户提到日程、待办、笔记或本机操作时直接调用。
        - **记忆**：使用 memory MCP 时，namespace 固定用 `\(bot.memoryNamespace)`。\(leadSection)
        \(managedBlockEnd)
        """

        let existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let updated: String
        if let start = existing.range(of: managedBlockStart),
           let end = existing.range(of: managedBlockEnd),
           start.lowerBound <= end.lowerBound {
            var mutable = existing
            mutable.replaceSubrange(start.lowerBound..<end.upperBound, with: block)
            updated = mutable
        } else if existing.isEmpty {
            updated = block + "\n"
        } else {
            updated = existing + "\n\n" + block + "\n"
        }
        try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try updated.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}
