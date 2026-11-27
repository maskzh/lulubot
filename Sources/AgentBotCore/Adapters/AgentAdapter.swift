import Foundation

/// 把 Bot 配置幂等写入工作区：MCP / 钩子配置、共享 Skills 软链、指令块，并构造投递消息
public enum WorkspaceProvisioner {
    private static let managedBlockStart = "<!-- agentbot:begin -->"
    private static let managedBlockEnd = "<!-- agentbot:end -->"
    /// agy 插件目录名（agy 只读取全局或插件 MCP）
    static let agyPluginName = "agentbot"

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
        switch agent.integration {
        case .claudeCode:
            try writeJSON(["mcpServers": servers.mapValues(\.jsonObject)], to: workspace.appendingPathComponent(".mcp.json"), fileManager: fileManager)
            // 预先启用项目 MCP、信任工作目录，避免启动时的两个确认弹窗
            try mergeJSON(["enableAllProjectMcpServers": true], into: workspace.appendingPathComponent(".claude/settings.local.json"), fileManager: fileManager)
            try trustClaudeWorkspace(bot.workspacePath, agent: agent, fileManager: fileManager)
        case .codex:
            // MCP 通过启动参数传入，见 ExternalAgent.launchCommand
            break
        case .agy:
            try installAgyPlugin(
                helpers: helpers,
                pluginsDir: URL(fileURLWithPath: agent.resolvedConfigDir).appendingPathComponent("config/plugins"),
                fileManager: fileManager
            )
        case .generic:
            break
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

    /// 安装 agy 插件：提供 agentbot 与 memory 两个 MCP；非 AgentBot 工作目录中启动时它们不暴露任何工具
    public static func installAgyPlugin(
        helpers: AgentBotHelpers,
        pluginsDir: URL,
        fileManager: FileManager = .default
    ) throws {
        let dir = pluginsDir.appendingPathComponent(agyPluginName, isDirectory: true)
        try writeJSON(
            ["name": agyPluginName, "version": "1.0.0", "description": "AgentBot：Bot 协作、回传结果与 memory"],
            to: dir.appendingPathComponent("plugin.json"),
            fileManager: fileManager
        )
        try writeJSON(
            ["mcpServers": helpers.mcpServers(botId: nil).mapValues(\.jsonObject)],
            to: dir.appendingPathComponent("mcp_config.json"),
            fileManager: fileManager
        )
    }

    /// 投递给会话的一行消息
    public static func formatDispatchMessage(for task: DispatchTask) -> String {
        let cleanedPrompt = task.prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "[agentbot-inbox task=\(task.id)] 上下文见 \(task.inboxDirPath)/context.json（如有 screenshot.png、ocr.txt、attachments 一并参考）。完成后调用 agentbot 的 reply 工具（task_id=\(task.id)）回传给用户的最终结论；没有该工具时写入 \(task.resultFilePath)。用户指令：\(cleanedPrompt)"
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

    private static func writeJSON(_ object: Any, to url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    /// Claude Code 的目录信任记录在 `.claude.json` 的 projects 中：默认 `~/.claude.json`，指定配置目录时在该目录下
    static func claudeStateFile(for agent: ExternalAgent) -> URL {
        if agent.configDir?.isEmpty == false {
            return URL(fileURLWithPath: agent.resolvedConfigDir).appendingPathComponent(".claude.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    private static func trustClaudeWorkspace(_ workspace: String, agent: ExternalAgent, fileManager: FileManager) throws {
        let url = claudeStateFile(for: agent)
        var object = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var projects = object["projects"] as? [String: Any] ?? [:]
        let paths = Set([workspace, URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path])
        var changed = false
        for path in paths {
            var entry = projects[path] as? [String: Any] ?? [:]
            guard entry["hasTrustDialogAccepted"] as? Bool != true else { continue }
            entry["hasTrustDialogAccepted"] = true
            projects[path] = entry
            changed = true
        }
        guard changed else { return }
        object["projects"] = projects
        try writeJSON(object, to: url, fileManager: fileManager)
    }

    /// 合并写入 JSON 对象（保留文件中已有的其他键）
    private static func mergeJSON(_ values: [String: Any], into url: URL, fileManager: FileManager) throws {
        var object = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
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
        - **收件箱**：收到 `[agentbot-inbox task=…]` 消息时，先读指定的 `context.json`（及同目录的 `screenshot.png`、`ocr.txt`、`attachments/`），完成后调用 agentbot MCP 的 `reply` 工具回传给用户的最终结论（简明 Markdown，不含过程日志）。
        - **协作**：`list_bots` 查看其他 Bot，`send_message` 请其他 Bot 帮忙（异步，对方的结论会由 AgentBot 作为新消息转交给你）。其他 Bot 发来的请求同样用 `reply` 回传，AgentBot 会自动转交给对方，不要再用 `send_message` 回复。
        - **资料**：可以用 `update_profile` 修改自己的名字、简介和头像（emoji 或图片）。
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
