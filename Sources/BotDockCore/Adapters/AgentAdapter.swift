import Foundation

/// 屏蔽不同 Agent 引擎配置与调用差异的适配器协议
public protocol AgentAdapter: Sendable {
    var engine: AgentEngine { get }
    /// 启动持久化交互会话的命令行（供 herdr-core 执行）
    func interactiveLaunchCommand(for bot: Bot) -> [String]
    /// 无 herdr-core 时的单次执行命令（供本地兜底模式使用）
    func oneShotCommand(for bot: Bot, message: String) -> [String]?
    /// 将共享 MCP、共享 Skills 与记忆命名空间注入到 Bot 工作目录
    func prepareWorkspace(
        for bot: Bot,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager
    ) throws
    /// 生成投递给会话的一行短消息
    func formatDispatchMessage(for task: DispatchTask) -> String
}

public extension AgentAdapter {
    func formatDispatchMessage(for task: DispatchTask) -> String {
        let cleanedPrompt = task.prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "[botdock-inbox] 请读取 \(task.inboxDirPath)/context.json（如有 ax_tree.md、screenshot.png、ocr.txt 或 attachments 一并参考）处理请求，并将最终简明结论写入 \(task.resultFilePath)。用户指令：\(cleanedPrompt)"
    }

    /// 对话引导创建 Bot 的首条消息：由 agent 主导提问，确认后写回 profile.json
    func formatOnboardingMessage(for task: DispatchTask, bot: Bot) -> String {
        let profilePath = BotStore.onboardingProfilePath(for: bot).path
        return "[botdock-onboarding] 你是用户刚在 BotDock 中创建的新 Bot，工作目录 \(bot.workspacePath)。请用简短友好的对话引导用户确定：你的名字、你主要帮用户做什么、需要注意的偏好。每轮只问一个问题，把要对用户说的话写入当轮指定的 result.md（本轮是 \(task.resultFilePath)），用户回复会以 [botdock-inbox] 消息到达。确认完毕后：1) 把角色设定写入工作目录 AGENTS.md（不要改动 <!-- botdock:begin --> 与 <!-- botdock:end --> 之间的内容）；2) 写入 \(profilePath)，格式 {\"name\": \"名字\", \"summary\": \"一句话职责\"}；3) 在当轮 result.md 告诉用户创建完成。"
    }
}

/// 统一获取引擎适配器
public enum AgentAdapterRegistry {
    /// BotDock 注入指令文件的起止标记（用于幂等更新，不破坏用户自定义内容）
    private static let managedBlockStart = "<!-- botdock:begin -->"
    private static let managedBlockEnd = "<!-- botdock:end -->"

    public static func adapter(for engine: AgentEngine) -> any AgentAdapter {
        switch engine {
        case .claudeCode: return ClaudeCodeAdapter()
        case .agy: return AgyAdapter()
        case .codex: return CodexAdapter()
        case .hermes: return HermesAdapter()
        }
    }

    /// 写入共享 MCP 配置文件（标准 mcpServers JSON 结构）
    static func writeMCPConfig(
        to fileURL: URL,
        bot: Bot,
        sharedMCPs: [SharedMCPServer],
        fileManager: FileManager
    ) throws {
        let enabledSet = Set(bot.enabledMCPs)
        var mcpServers: [String: [String: Any]] = [:]
        for server in sharedMCPs where enabledSet.contains(server.name) {
            var env = server.env
            if server.name == BotStore.builtinMemoryMCPName {
                env["AI_MEMORY_NAMESPACE"] = bot.memoryNamespace
            }
            var entry: [String: Any] = [
                "command": server.command,
                "args": server.args
            ]
            if !env.isEmpty {
                entry["env"] = env
            }
            mcpServers[server.name] = entry
        }
        let payload: [String: Any] = ["mcpServers": mcpServers]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }

    /// 将启用的共享 Skills 软链到目标目录
    static func linkSharedSkills(
        bot: Bot,
        sharedSkillsDir: URL,
        targetSkillsDir: URL,
        fileManager: FileManager
    ) throws {
        try fileManager.createDirectory(at: targetSkillsDir, withIntermediateDirectories: true)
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

    /// 幂等更新工作区指令文件（CLAUDE.md / AGENTS.md）
    static func upsertInstructionsFile(
        at fileURL: URL,
        bot: Bot,
        fileManager: FileManager
    ) throws {
        let block = """
        \(managedBlockStart)
        # BotDock 运行约定

        - **Bot 名称**：\(bot.name)
        - **记忆命名空间**：`\(bot.memoryNamespace)`（优先读写该 namespace，跨 Bot 共享知识写 `global`）
        - **系统上下文收件箱**：收到 `[botdock-inbox]` 消息时，先读取指定的 `context.json`（及同目录的 `ax_tree.md`、`screenshot.png`），处理完成后将面向用户的最终简明结果写入指定的 `result.md`。
        \(managedBlockEnd)
        """

        let existing = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let updated: String
        if let startRange = existing.range(of: managedBlockStart),
           let endRange = existing.range(of: managedBlockEnd),
           startRange.lowerBound <= endRange.lowerBound {
            var mutable = existing
            mutable.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: block)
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

// MARK: - Claude Code 适配器

public struct ClaudeCodeAdapter: AgentAdapter {
    public let engine: AgentEngine = .claudeCode

    public init() {}

    public func interactiveLaunchCommand(for bot: Bot) -> [String] {
        ["claude"]
    }

    public func oneShotCommand(for bot: Bot, message: String) -> [String]? {
        ["claude", "-p", message]
    }

    public func prepareWorkspace(
        for bot: Bot,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager
    ) throws {
        let workspace = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)
        try AgentAdapterRegistry.writeMCPConfig(
            to: workspace.appendingPathComponent(".mcp.json"),
            bot: bot,
            sharedMCPs: sharedMCPs,
            fileManager: fileManager
        )
        try AgentAdapterRegistry.linkSharedSkills(
            bot: bot,
            sharedSkillsDir: sharedSkillsDir,
            targetSkillsDir: workspace.appendingPathComponent(".claude/skills", isDirectory: true),
            fileManager: fileManager
        )
        try AgentAdapterRegistry.upsertInstructionsFile(
            at: workspace.appendingPathComponent("CLAUDE.md"),
            bot: bot,
            fileManager: fileManager
        )
    }
}

// MARK: - Antigravity (agy) 适配器

public struct AgyAdapter: AgentAdapter {
    public let engine: AgentEngine = .agy

    public init() {}

    public func interactiveLaunchCommand(for bot: Bot) -> [String] {
        ["agy"]
    }

    public func oneShotCommand(for bot: Bot, message: String) -> [String]? {
        ["agy", "-p", message, "--continue"]
    }

    public func prepareWorkspace(
        for bot: Bot,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager
    ) throws {
        // agy 只读取全局或插件级 mcp_config.json，不支持工作区级 MCP，此处只注入 skills 与指令文件
        let workspace = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)
        try AgentAdapterRegistry.linkSharedSkills(
            bot: bot,
            sharedSkillsDir: sharedSkillsDir,
            targetSkillsDir: workspace.appendingPathComponent(".agents/skills", isDirectory: true),
            fileManager: fileManager
        )
        try AgentAdapterRegistry.upsertInstructionsFile(
            at: workspace.appendingPathComponent("AGENTS.md"),
            bot: bot,
            fileManager: fileManager
        )
    }
}

// MARK: - Codex / Hermes 预留适配器骨架

public struct CodexAdapter: AgentAdapter {
    public let engine: AgentEngine = .codex

    public init() {}

    public func interactiveLaunchCommand(for bot: Bot) -> [String] {
        ["codex"]
    }

    public func oneShotCommand(for bot: Bot, message: String) -> [String]? {
        ["codex", "exec", message]
    }

    public func prepareWorkspace(
        for bot: Bot,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager
    ) throws {
        let workspace = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)
        try AgentAdapterRegistry.writeMCPConfig(
            to: workspace.appendingPathComponent(".botdock/mcp.json"),
            bot: bot,
            sharedMCPs: sharedMCPs,
            fileManager: fileManager
        )
        try AgentAdapterRegistry.upsertInstructionsFile(
            at: workspace.appendingPathComponent("AGENTS.md"),
            bot: bot,
            fileManager: fileManager
        )
    }
}

public struct HermesAdapter: AgentAdapter {
    public let engine: AgentEngine = .hermes

    public init() {}

    public func interactiveLaunchCommand(for bot: Bot) -> [String] {
        ["hermes"]
    }

    public func oneShotCommand(for bot: Bot, message: String) -> [String]? {
        nil
    }

    public func prepareWorkspace(
        for bot: Bot,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager
    ) throws {
        let workspace = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)
        try AgentAdapterRegistry.writeMCPConfig(
            to: workspace.appendingPathComponent(".botdock/mcp.json"),
            bot: bot,
            sharedMCPs: sharedMCPs,
            fileManager: fileManager
        )
        try AgentAdapterRegistry.upsertInstructionsFile(
            at: workspace.appendingPathComponent("AGENTS.md"),
            bot: bot,
            fileManager: fileManager
        )
    }
}
