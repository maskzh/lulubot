import Foundation

/// 把 Bot 配置幂等写入工作区：MCP / 钩子配置、共享 Skills 软链、指令块，并构造投递消息
public enum WorkspaceProvisioner {
    private static let managedBlockStart = "<!-- lulubot:begin -->"
    private static let managedBlockEnd = "<!-- lulubot:end -->"
    /// Claude Code 指令加载模式：没有 CLAUDE.md 时读取 AGENTS.md（写在工作区设置里，不依赖用户全局设置）
    private static let claudeInstructionFilesMode = "claude-md-or-agents-md"

    /// 准备 Bot 工作目录：创建目录、写 MCP 与钩子配置、软链共享 Skills、幂等更新指令块
    public static func prepareWorkspace(
        for bot: Bot,
        agent: ExternalAgent,
        helpers: LuluBotHelpers,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        memory: MemoryBootHook.Location? = nil,
        sharedWorkspacePath: String? = nil,
        instructionsTemplate: String = BotInstructions.defaultTemplate,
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
        // 会话开始召回记忆：有内置 ai-memory 时才写脚本并挂钩子；失败只是少了召回，不影响投递
        var recallsMemory = false
        if let memoryPath = helpers.memoryPath, let memory, bot.isToolGroupEnabled(.memory) {
            recallsMemory = (try? MemoryBootHook.writeScript(
                namespace: bot.memoryNamespace, memoryPath: memoryPath, location: memory, workspace: workspace, fileManager: fileManager
            )) != nil
        }
        switch agent.integration {
        case .claudeCode:
            var claudeServers = servers
            claudeServers.merge(helpers.mcpServers(botId: bot.id, sessionKey: LuluBotHelpers.claudeSessionHeaderValue)) { _, own in own }
            try mergeMCPServers(
                claudeServers,
                managedNames: Set(helpers.mcpServers(botId: bot.id).keys).union(sharedMCPs.map(\.name)).union(LuluBotHelpers.retiredMCPServerNames),
                into: workspace.appendingPathComponent(".mcp.json"),
                fileManager: fileManager
            )
            // 预先启用项目 MCP，避免启动时的确认弹窗；目录信任由运行时代为确认（不改用户配置）
            let localSettings = workspace.appendingPathComponent(".claude/settings.local.json")
            try mergeJSON(
                ["enableAllProjectMcpServers": true, "instructionFiles": claudeInstructionFilesMode],
                into: localSettings,
                fileManager: fileManager
            )
            let statusLineCommand = try? ProgressHookInstaller.writeStatusLineScript(
                in: workspace,
                botId: bot.id,
                mcpBinary: helpers.mcpPath,
                homePath: ProcessInfo.processInfo.environment[BotStore.homeEnvName],
                fileManager: fileManager
            )
            try mergeProgressHooks(
                into: localSettings,
                workspace: workspace,
                recallsMemory: recallsMemory,
                statusLineCommand: statusLineCommand,
                fileManager: fileManager
            )
        case .codex:
            // MCP 通过启动参数传入，见 ExternalAgent.launchCommand；钩子与 Claude Code 同构，写在工作区（启动时打开 codex_hooks）
            try mergeProgressHooks(into: workspace.appendingPathComponent(".codex/hooks.json"), workspace: workspace, recallsMemory: recallsMemory, fileManager: fileManager)
        case .agy:
            // 工作区插件：只在该 Bot 的工作目录生效，不改 agy 自己的配置目录；
            // agy 的配置不展开环境变量，lulubot 改用 stdio 进程，由它带上所在会话的标识
            var agyServers = servers
            agyServers.merge(helpers.stdioMCPServers(botId: bot.id)) { _, own in own }
            try installAgyPlugin(
                servers: agyServers,
                workspace: workspace,
                recallsMemory: recallsMemory,
                pluginsDir: workspace.appendingPathComponent(".agents/plugins"),
                fileManager: fileManager
            )
        case .pi:
            // 鹿鹿的工具直接暴露给模型（默认的 codemode 要写脚本才能调用），并放宽超时以等 render 作答
            let ownNames = Set(helpers.mcpServers(botId: bot.id).keys)
            let timeoutSeconds = Int(BotCollaboration.renderCardTimeout.components.seconds)
            var piServers = servers
            piServers.merge(helpers.mcpServers(botId: bot.id, sessionKey: LuluBotHelpers.piSessionHeaderValue)) { _, own in own }
            try mergeMCPServers(
                piServers,
                managedNames: ownNames.union(sharedMCPs.map(\.name)).union(LuluBotHelpers.retiredMCPServerNames),
                into: workspace.appendingPathComponent(".pi/mcp.json"),
                fileManager: fileManager
            ) { name, spec in
                var entry = spec.jsonObject
                if ownNames.contains(name) {
                    entry["exposure"] = "direct"
                    entry["timeout"] = timeoutSeconds
                }
                return entry
            }
            try ProgressHookInstaller.writePiExtension(workspace: workspace, fileManager: fileManager)
        }

        try linkSharedSkills(
            bot: bot,
            sharedSkillsDir: sharedSkillsDir,
            targetSkillsDir: workspace.appendingPathComponent(agent.integration.skillsRelativePath, isDirectory: true),
            fileManager: fileManager
        )

        try upsertInstructionsFile(
            at: workspace.appendingPathComponent(agent.integration.instructionsFileName),
            block: BotInstructions.render(instructionsTemplate, for: bot, sharedWorkspacePath: sharedWorkspacePath),
            fileManager: fileManager
        )
    }

    /// 安装 agy 工作区插件：提供 lulubot / memory 等 MCP 及统一的实时过程钩子（hooks.json）
    static func installAgyPlugin(
        servers: [String: MCPServerSpec],
        workspace: URL,
        recallsMemory: Bool = false,
        pluginsDir: URL,
        fileManager: FileManager = .default
    ) throws {
        let dir = pluginsDir.appendingPathComponent(LuluBotHelpers.agyPluginName, isDirectory: true)
        try writeJSON(
            ["name": LuluBotHelpers.agyPluginName, "version": "1.0.0", "description": "Lulu Bot：Bot 协作、回传结果、过程状态与 memory"],
            to: dir.appendingPathComponent("plugin.json"),
            fileManager: fileManager
        )
        try writeJSON(
            ["mcpServers": servers.mapValues(\.agyJSONObject)],
            to: dir.appendingPathComponent("mcp_config.json"),
            fileManager: fileManager
        )
        var hooks = ProgressHookInstaller.agyHooksConfig(workspace: workspace)
        if recallsMemory, var progress = hooks[ProgressHookInstaller.agyHookName] as? [String: Any] {
            var sessionStart = progress["SessionStart"] as? [[String: Any]] ?? []
            sessionStart.append(MemoryBootHook.agyHandler(workspace: workspace))
            progress["SessionStart"] = sessionStart
            hooks[ProgressHookInstaller.agyHookName] = progress
        }
        try writeJSON(
            hooks,
            to: dir.appendingPathComponent("hooks.json"),
            fileManager: fileManager
        )
    }

    /// 投递给会话的任务消息（回应规则已写入工作区指令文件，消息只带属性与正文）
    public static func formatDispatchMessage(for task: DispatchTask, origin: [(String, String?)]) -> String {
        BotMessageEnvelope.wrap(
            [("task", task.id)] + origin + [
                ("kind", BotMessageEnvelope.isForwardedReply(task) ? BotMessageEnvelope.Kind.reply.rawValue : nil)
            ],
            body: withAttachments(task.prompt, task.attachments)
        )
    }

    /// 插话：沿用原任务的 task_id，标明是对进行中任务的补充
    public static func formatFollowUpMessage(_ followUp: TaskFollowUp, of task: DispatchTask, origin: [(String, String?)]) -> String {
        BotMessageEnvelope.wrap(
            [("task", task.id)] + origin + [
                ("kind", BotMessageEnvelope.Kind.followup.rawValue)
            ],
            body: withAttachments(followUp.prompt, followUp.attachments)
        )
    }

    /// 本轮结束却没有调用 reply 时的提醒（沿用原 task_id）
    public static func formatReplyReminder(for task: DispatchTask, origin: [(String, String?)]) -> String {
        BotMessageEnvelope.wrap(
            [("task", task.id)] + origin + [("kind", BotMessageEnvelope.Kind.reminder.rawValue)],
            body: "你结束了本轮工作，但没有调用 reply，对方看不到你的任何回复。"
        )
    }

    /// 消息带的截图、附件、引用以子标签内联在正文前，Agent 拿到路径即可直接读取
    private static func withAttachments(_ prompt: String, _ attachments: MessageAttachments?) -> String {
        let elements = attachments?.agentElements ?? ""
        return elements.isEmpty ? prompt : elements + "\n" + prompt
    }

    /// 读取指令文件中 LuluBot 托管块之外、由用户或 lead 编写的角色设定
    public static func customInstructions(for bot: Bot, agent: ExternalAgent) -> String {
        let url = URL(fileURLWithPath: bot.workspacePath).appendingPathComponent(agent.integration.instructionsFileName)
        return withoutManagedBlock((try? String(contentsOf: url, encoding: .utf8)) ?? "")
    }

    /// 去掉托管块，只留用户或 lead 编写的角色设定
    private static func withoutManagedBlock(_ text: String) -> String {
        guard let start = text.range(of: managedBlockStart), let end = text.range(of: managedBlockEnd) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (String(text[..<start.lowerBound]) + String(text[end.upperBound...]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 覆盖角色设定（保留托管块，托管块由 prepareWorkspace 按模板生成）
    public static func writeCustomInstructions(_ text: String, for bot: Bot, agent: ExternalAgent, fileManager: FileManager = .default) throws {
        let url = URL(fileURLWithPath: bot.workspacePath).appendingPathComponent(agent.integration.instructionsFileName)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 保留现有托管块；调用方随后 prepareWorkspace 会按模板重新生成
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var block = ""
        if let start = existing.range(of: managedBlockStart), let end = existing.range(of: managedBlockEnd), start.lowerBound <= end.lowerBound {
            block = String(existing[start.lowerBound..<end.upperBound]) + "\n"
        }
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ((trimmed.isEmpty ? "" : trimmed + "\n\n") + block).write(to: url, atomically: true, encoding: .utf8)
    }

    /// 把过程钩子与记忆召回钩子合并进 Claude Code / Codex 的钩子配置文件（保留用户自己的钩子，重复准备不叠加）。
    /// 文件无法解析时不覆盖也不报错：跳过钩子，照常投递
    private static func mergeProgressHooks(
        into url: URL,
        workspace: URL,
        recallsMemory: Bool,
        statusLineCommand: String? = nil,
        fileManager: FileManager
    ) throws {
        guard let current = try? readJSONObject(at: url, fileManager: fileManager) else { return }
        var merged = MemoryBootHook.merge(
            into: ProgressHookInstaller.mergeClaudeHooks(into: current, workspace: workspace),
            workspace: workspace,
            enabled: recallsMemory
        )
        if let statusLineCommand {
            ProgressHookInstaller.mergeClaudeStatusLine(into: &merged, command: statusLineCommand)
        }
        if !NSDictionary(dictionary: current).isEqual(to: merged) {
            try? writeJSON(merged, to: url, fileManager: fileManager)
        }
    }

    /// 合并 Claude Code 的 .mcp.json / Pi 的 .pi/mcp.json：只替换鹿鹿管理的服务（内置与共享 MCP，取消勾选的移除），用户自己加的服务与其他字段原样保留
    private static func mergeMCPServers(
        _ servers: [String: MCPServerSpec],
        managedNames: Set<String>,
        into url: URL,
        fileManager: FileManager,
        entry: (String, MCPServerSpec) -> [String: Any] = { $1.jsonObject }
    ) throws {
        var config = (try? readJSONObject(at: url, fileManager: fileManager)) ?? [:]
        var merged = (config["mcpServers"] as? [String: Any] ?? [:]).filter { !managedNames.contains($0.key) }
        for (name, spec) in servers { merged[name] = entry(name, spec) }
        config["mcpServers"] = merged
        try writeJSON(config, to: url, fileManager: fileManager)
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
        // 只认指向共享技能目录的软链是鹿鹿建的；用户自己放进来的目录和软链一律不动
        let sharedPrefix = sharedSkillsDir.standardizedFileURL.path + "/"
        func isSharedLink(_ url: URL) -> Bool {
            guard let target = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else { return false }
            return URL(fileURLWithPath: target, relativeTo: url.deletingLastPathComponent()).standardizedFileURL.path.hasPrefix(sharedPrefix)
        }
        // 清理已取消勾选、或指向的共享技能已不存在的软链
        if let existing = try? fileManager.contentsOfDirectory(at: targetSkillsDir, includingPropertiesForKeys: nil) {
            for url in existing where isSharedLink(url) && (!enabled.contains(url.lastPathComponent) || !fileManager.fileExists(atPath: url.path)) {
                try? fileManager.removeItem(at: url)
            }
        }
        for skillName in bot.enabledSkills {
            let source = sharedSkillsDir.appendingPathComponent(skillName, isDirectory: true)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let destination = targetSkillsDir.appendingPathComponent(skillName, isDirectory: true)
            let occupied = (try? fileManager.destinationOfSymbolicLink(atPath: destination.path)) != nil
                || fileManager.fileExists(atPath: destination.path)
            if occupied {
                // 用户自己的同名技能优先，不覆盖
                guard isSharedLink(destination) else { continue }
                try? fileManager.removeItem(at: destination)
            }
            try fileManager.createSymbolicLink(at: destination, withDestinationURL: source)
        }
    }

    /// 把渲染好的运行约定写进指令文件的托管块（块外的角色设定原样保留）
    private static func upsertInstructionsFile(
        at fileURL: URL,
        block body: String,
        fileManager: FileManager
    ) throws {
        let block = "\(managedBlockStart)\n\(body)\n\(managedBlockEnd)"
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
