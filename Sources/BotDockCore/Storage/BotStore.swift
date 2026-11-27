import Foundation

/// 管理 ~/.botdock 下的 Bot 配置、共享 MCP/Skills 与任务收件箱
public final class BotStore: @unchecked Sendable {
    /// 默认根目录名称
    private static let defaultRootFolderName = ".botdock"
    /// 内置收件箱规范 Skill 名称
    public static let builtinInboxSkillName = "botdock-inbox"
    /// 内置共享记忆 MCP 名称
    public static let builtinMemoryMCPName = "ai-memory"
    /// 最大保留的历史任务条数
    private static let maxPersistedTasks = 200

    public let rootURL: URL
    public let botsFileURL: URL
    public let tasksFileURL: URL
    public let featureSettingsFileURL: URL
    public let deepSeekConfigFileURL: URL
    public let sharedDirURL: URL
    public let sharedMCPsFileURL: URL
    public let sharedSkillsDirURL: URL
    public let botsDataDirURL: URL

    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(rootURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        let resolvedRoot = rootURL
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(Self.defaultRootFolderName, isDirectory: true)
        self.rootURL = resolvedRoot
        self.botsFileURL = resolvedRoot.appendingPathComponent("bots.json")
        self.tasksFileURL = resolvedRoot.appendingPathComponent("tasks.json")
        self.featureSettingsFileURL = resolvedRoot.appendingPathComponent("features.json")
        self.deepSeekConfigFileURL = resolvedRoot.appendingPathComponent("deepseek.json")
        self.sharedDirURL = resolvedRoot.appendingPathComponent("shared", isDirectory: true)
        self.sharedMCPsFileURL = sharedDirURL.appendingPathComponent("mcps.json")
        self.sharedSkillsDirURL = sharedDirURL.appendingPathComponent("skills", isDirectory: true)
        self.botsDataDirURL = resolvedRoot.appendingPathComponent("bots", isDirectory: true)

        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601

        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    /// 确保基础目录结构与默认共享能力已初始化
    public func bootstrap() throws {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: sharedDirURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: sharedSkillsDirURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: botsDataDirURL, withIntermediateDirectories: true)

        if !fileManager.fileExists(atPath: sharedMCPsFileURL.path) {
            let defaults = [
                SharedMCPServer(
                    name: Self.builtinMemoryMCPName,
                    command: "ai-memory-mcp",
                    args: [],
                    env: [:],
                    enabledByDefault: true
                )
            ]
            try saveSharedMCPs(defaults)
        }

        let builtinSkillDir = sharedSkillsDirURL.appendingPathComponent(Self.builtinInboxSkillName, isDirectory: true)
        let builtinSkillFile = builtinSkillDir.appendingPathComponent("SKILL.md")
        if !fileManager.fileExists(atPath: builtinSkillFile.path) {
            try fileManager.createDirectory(at: builtinSkillDir, withIntermediateDirectories: true)
            let skillContent = """
            ---
            name: botdock-inbox
            description: 处理来自 BotDock 系统入口投递的上下文信封并回写最终结果
            ---

            当你收到以 `[botdock-inbox]` 开头的消息时：
            1. 读取消息中指定的 `context.json` 获取前台 App、窗口标题、选中文本、浏览器 URL、选中文件路径与附件列表。
            2. 如果同目录存在 `ax_tree.md`，结合窗口界面结构理解用户正在看的内容。
            3. 如果同目录存在 `screenshot.png` 或 `ocr.txt`，结合截图与本地 OCR 文本理解界面视觉内容。
            4. 完成处理后，将面向用户的最终简明结论写入消息中指定的 `result.md` 文件（纯 Markdown，不包含多余的过程日志）。
            """
            try skillContent.write(to: builtinSkillFile, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Bot 读写

    public func loadBots() -> [Bot] {
        guard let data = try? Data(contentsOf: botsFileURL),
              let bots = try? decoder.decode([Bot].self, from: data) else {
            return []
        }
        return bots
    }

    public func saveBots(_ bots: [Bot]) throws {
        try bootstrap()
        let data = try encoder.encode(bots)
        try data.write(to: botsFileURL, options: .atomic)
    }

    public func upsertBot(_ bot: Bot) throws {
        var bots = loadBots()
        if let idx = bots.firstIndex(where: { $0.id == bot.id }) {
            bots[idx] = bot
        } else {
            bots.append(bot)
        }
        try saveBots(bots)
    }

    public func deleteBot(id: String) throws {
        var bots = loadBots()
        bots.removeAll { $0.id == id }
        try saveBots(bots)
    }

    /// 对话引导创建：只确定引擎，名称与职责由 agent 与用户对话后写回 profile.json
    public func makeDraftBot(engine: AgentEngine) -> Bot {
        let id = UUID().uuidString.lowercased()
        let slug = "bot-\(id.prefix(6))"
        return Bot(
            id: id,
            name: "新 Bot",
            engine: engine,
            workspacePath: botsDataDirURL.appendingPathComponent(slug, isDirectory: true).path,
            herdrSessionName: slug,
            memoryNamespace: slug,
            isOnboarding: true
        )
    }

    /// agent 在对话引导结束时写回的 Bot 档案路径
    public static func onboardingProfilePath(for bot: Bot) -> URL {
        URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
            .appendingPathComponent(".botdock/profile.json")
    }

    /// 若 agent 已写回 profile.json，则据此完成 Bot 创建并返回更新后的 Bot；会话名保持不变
    public func applyOnboardingProfile(botId: String) throws -> Bot? {
        guard var bot = loadBots().first(where: { $0.id == botId }), bot.isOnboarding,
              let data = try? Data(contentsOf: Self.onboardingProfilePath(for: bot)) else {
            return nil
        }
        struct Profile: Decodable {
            var name: String
            var summary: String?
            var memoryNamespace: String?
        }
        let profile = try JSONDecoder().decode(Profile.self, from: data)
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        bot.name = name
        bot.summary = profile.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ns = profile.memoryNamespace?.trimmingCharacters(in: .whitespacesAndNewlines), !ns.isEmpty {
            bot.memoryNamespace = ns
        }
        bot.isOnboarding = false
        try upsertBot(bot)
        return bot
    }

    /// 为新 Bot 生成默认工作区路径
    public func defaultWorkspaceURL(forBotName name: String) -> URL {
        let slug = name
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let folder = slug.isEmpty ? "bot-\(Int(Date().timeIntervalSince1970))" : slug
        return botsDataDirURL.appendingPathComponent(folder, isDirectory: true)
    }

    // MARK: - 共享 MCP & Skills

    public func loadSharedMCPs() -> [SharedMCPServer] {
        guard let data = try? Data(contentsOf: sharedMCPsFileURL),
              let items = try? decoder.decode([SharedMCPServer].self, from: data) else {
            return []
        }
        return items
    }

    public func saveSharedMCPs(_ servers: [SharedMCPServer]) throws {
        let data = try encoder.encode(servers)
        try data.write(to: sharedMCPsFileURL, options: .atomic)
    }

    // MARK: - 功能开关与外部 API 配置

    public func loadFeatureSettings() -> FeatureSettings {
        guard let data = try? Data(contentsOf: featureSettingsFileURL),
              let settings = try? decoder.decode(FeatureSettings.self, from: data) else {
            return FeatureSettings()
        }
        return settings
    }

    public func saveFeatureSettings(_ settings: FeatureSettings) throws {
        try bootstrap()
        let data = try encoder.encode(settings)
        try data.write(to: featureSettingsFileURL, options: .atomic)
    }

    public func saveDeepSeekConfig(_ config: DeepSeekToolsConfig) throws {
        try bootstrap()
        let data = try encoder.encode(config)
        try data.write(to: deepSeekConfigFileURL, options: .atomic)
    }

    public func listSharedSkills() -> [String] {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: sharedSkillsDirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return contents
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .sorted()
    }

    // MARK: - 收件箱 Context Bundle 与任务历史

    /// 将本次采集的上下文落盘为独立任务目录，并创建对应 DispatchTask
    public func writeInboxBundle(
        for bot: Bot,
        prompt: String,
        context: ContextEnvelope
    ) throws -> DispatchTask {
        let taskId = DispatchTask.makeTaskId()
        let botWorkspaceURL = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
        let inboxDir = botWorkspaceURL
            .appendingPathComponent("inbox", isDirectory: true)
            .appendingPathComponent(taskId, isDirectory: true)
        try fileManager.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        var persistedContext = context
        if let axTree = context.axTreeMarkdown, !axTree.isEmpty {
            let axFile = inboxDir.appendingPathComponent("ax_tree.md")
            try axTree.write(to: axFile, atomically: true, encoding: .utf8)
            // context.json 中只保留相对引用，避免 JSON 过大
            persistedContext.axTreeMarkdown = "ax_tree.md"
        }

        if let screenshotPath = context.screenshotTempPath,
           fileManager.fileExists(atPath: screenshotPath) {
            let dest = inboxDir.appendingPathComponent("screenshot.png")
            if fileManager.fileExists(atPath: dest.path) {
                try fileManager.removeItem(at: dest)
            }
            try fileManager.copyItem(at: URL(fileURLWithPath: screenshotPath), to: dest)
            persistedContext.screenshotTempPath = dest.path
        }

        if let ocrText = context.screenshotOCRText, !ocrText.isEmpty {
            let ocrFile = inboxDir.appendingPathComponent("ocr.txt")
            try ocrText.write(to: ocrFile, atomically: true, encoding: .utf8)
            persistedContext.screenshotOCRText = "ocr.txt"
        }

        if !context.attachments.isEmpty {
            let attachmentsDir = inboxDir.appendingPathComponent("attachments", isDirectory: true)
            var persistedAttachments: [ContextAttachment] = []
            for item in context.attachments {
                if item.isTemporary, fileManager.fileExists(atPath: item.pathOrURL) {
                    try fileManager.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
                    let ext = URL(fileURLWithPath: item.pathOrURL).pathExtension
                    let fileName = ext.isEmpty ? item.id : "\(item.id).\(ext)"
                    let dest = attachmentsDir.appendingPathComponent(fileName)
                    if fileManager.fileExists(atPath: dest.path) {
                        try fileManager.removeItem(at: dest)
                    }
                    try fileManager.copyItem(at: URL(fileURLWithPath: item.pathOrURL), to: dest)
                    var copied = item
                    copied.pathOrURL = dest.path
                    copied.isTemporary = false
                    persistedAttachments.append(copied)
                } else {
                    persistedAttachments.append(item)
                }
            }
            persistedContext.attachments = persistedAttachments
        }

        let contextFile = inboxDir.appendingPathComponent("context.json")
        let contextData = try encoder.encode(persistedContext)
        try contextData.write(to: contextFile, options: .atomic)

        let promptFile = inboxDir.appendingPathComponent("prompt.md")
        try prompt.write(to: promptFile, atomically: true, encoding: .utf8)

        let resultFile = inboxDir.appendingPathComponent("result.md")
        let task = DispatchTask(
            id: taskId,
            botId: bot.id,
            botName: bot.name,
            prompt: prompt,
            inboxDirPath: inboxDir.path,
            resultFilePath: resultFile.path,
            status: .queued
        )
        try upsertTask(task)
        return task
    }

    public func loadTasks() -> [DispatchTask] {
        guard let data = try? Data(contentsOf: tasksFileURL),
              let tasks = try? decoder.decode([DispatchTask].self, from: data) else {
            return []
        }
        return tasks.sorted { $0.createdAt > $1.createdAt }
    }

    public func upsertTask(_ task: DispatchTask) throws {
        var tasks = loadTasks()
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        } else {
            tasks.insert(task, at: 0)
        }
        if tasks.count > Self.maxPersistedTasks {
            tasks = Array(tasks.prefix(Self.maxPersistedTasks))
        }
        try bootstrap()
        let data = try encoder.encode(tasks)
        try data.write(to: tasksFileURL, options: .atomic)
    }
}
