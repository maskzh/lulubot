import Foundation

/// 统一负责将 Bot 配置、共享 MCP/Skills 软链与指令块幂等写入工作区，并构造投递消息
/// （由 AgentEngine 的声明式属性驱动，替代原先 4 个重复的 Adapter 结构体）
public enum WorkspaceProvisioner {
    private static let managedBlockStart = "<!-- botdock:begin -->"
    private static let managedBlockEnd = "<!-- botdock:end -->"

    /// 准备 Bot 工作目录：创建目录、可选写入 MCP 配置、软链共享 Skills、幂等更新指令文档
    public static func prepareWorkspace(
        for bot: Bot,
        sharedMCPs: [SharedMCPServer],
        sharedSkillsDir: URL,
        fileManager: FileManager = .default
    ) throws {
        let workspace = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)

        if let mcpSubpath = bot.engine.mcpConfigRelativePath {
            try writeMCPConfig(
                to: workspace.appendingPathComponent(mcpSubpath),
                bot: bot,
                sharedMCPs: sharedMCPs,
                fileManager: fileManager
            )
        }

        try linkSharedSkills(
            bot: bot,
            sharedSkillsDir: sharedSkillsDir,
            targetSkillsDir: workspace.appendingPathComponent(bot.engine.skillsRelativePath, isDirectory: true),
            fileManager: fileManager
        )

        try upsertInstructionsFile(
            at: workspace.appendingPathComponent(bot.engine.instructionsFileName),
            bot: bot,
            fileManager: fileManager
        )
    }

    /// 生成投递给会话的一行短消息
    public static func formatDispatchMessage(for task: DispatchTask) -> String {
        let cleanedPrompt = task.prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "[botdock-inbox] 请读取 \(task.inboxDirPath)/context.json（如有 screenshot.png、ocr.txt 或 attachments 一并参考）处理请求，并将最终简明结论写入 \(task.resultFilePath)。用户指令：\(cleanedPrompt)"
    }

    /// 对话引导创建 Bot 的首条消息：由 agent 主导提问，确认后写回 profile.json
    public static func formatOnboardingMessage(for task: DispatchTask, bot: Bot) -> String {
        let profilePath = BotStore.onboardingProfilePath(for: bot).path
        return "[botdock-onboarding] 你是用户刚在 BotDock 中创建的新 Bot，工作目录 \(bot.workspacePath)。请用简短友好的对话引导用户确定：你的名字、你主要帮用户做什么、需要注意的偏好。每轮只问一个问题，把要对用户说的话写入当轮指定的 result.md（本轮是 \(task.resultFilePath)），用户回复会以 [botdock-inbox] 消息到达。确认完毕后：1) 把角色设定写入工作目录 \(bot.engine.instructionsFileName)（不要改动 \(managedBlockStart) 与 \(managedBlockEnd) 之间的内容）；2) 写入 \(profilePath)，格式 {\"name\": \"名字\", \"summary\": \"一句话职责\"}；3) 在当轮 result.md 告诉用户创建完成。"
    }

    private static func writeMCPConfig(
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
            var entry: [String: Any] = ["command": server.command, "args": server.args]
            if !env.isEmpty { entry["env"] = env }
            mcpServers[server.name] = entry
        }
        let data = try JSONSerialization.data(
            withJSONObject: ["mcpServers": mcpServers],
            options: [.prettyPrinted, .sortedKeys]
        )
        try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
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
        let block = """
        \(managedBlockStart)
        # BotDock 运行约定

        - **Bot 名称**：\(bot.name)
        - **记忆命名空间**：`\(bot.memoryNamespace)`（优先读写该 namespace，跨 Bot 共享知识写 `global`）
        - **系统上下文收件箱**：收到 `[botdock-inbox]` 消息时，先读取指定的 `context.json`（及同目录的 `screenshot.png`、`ocr.txt`、`attachments/`），处理完成后将面向用户的最终简明结果写入指定的 `result.md`。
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
