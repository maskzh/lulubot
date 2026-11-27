import Foundation

/// 管理 ~/.botdock 下的 Bot 配置、共享 MCP/Skills、任务收件箱与统一原子 JSON 持久化
public final class BotStore: @unchecked Sendable {
    private static let defaultRootFolderName = ".botdock"
    public static let builtinInboxSkillName = "botdock-inbox"
    public static let builtinMemoryMCPName = "ai-memory"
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
        // BOTDOCK_HOME 用于开发验收时隔离真实数据
        let envRoot = ProcessInfo.processInfo.environment["BOTDOCK_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let resolvedRoot = rootURL
            ?? envRoot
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

    // MARK: - 通用 JSON 原子读写

    private func readJSON<T: Decodable>(_ type: T.Type, from url: URL, default defaultValue: T) -> T {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(T.self, from: data) else {
            return defaultValue
        }
        return decoded
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(value)
        try data.write(to: url, options: .atomic)
    }

    /// 确保基础目录结构与默认共享能力已初始化
    public func bootstrap() throws {
        for dir in [rootURL, sharedDirURL, sharedSkillsDirURL, botsDataDirURL] {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if !fileManager.fileExists(atPath: sharedMCPsFileURL.path) {
            try writeJSON(
                [SharedMCPServer(name: Self.builtinMemoryMCPName, command: "ai-memory-mcp")],
                to: sharedMCPsFileURL
            )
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
            1. 读取消息中指定的 `context.json` 获取前台 App、窗口标题、选中文本与附件列表。
            2. 如果同目录存在 `screenshot.png` 或 `ocr.txt`，结合截图与本地 OCR 文本理解界面视觉内容。
            3. 完成处理后，将面向用户的最终简明结论写入消息中指定的 `result.md` 文件（纯 Markdown，不包含多余的过程日志）。
            """
            try skillContent.write(to: builtinSkillFile, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Bot 读写与对话引导创建

    public func loadBots() -> [Bot] {
        readJSON([Bot].self, from: botsFileURL, default: [])
    }

    public func saveBots(_ bots: [Bot]) throws {
        try bootstrap()
        try writeJSON(bots, to: botsFileURL)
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
        try saveBots(loadBots().filter { $0.id != id })
    }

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

    public static func onboardingProfilePath(for bot: Bot) -> URL {
        URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
            .appendingPathComponent(".botdock/profile.json")
    }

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

    public func defaultWorkspaceURL(forBotName name: String) -> URL {
        let folder = name.botDockSlug(fallback: "bot-\(Int(Date().timeIntervalSince1970))")
        return botsDataDirURL.appendingPathComponent(folder, isDirectory: true)
    }

    // MARK: - 共享 MCP、Skills 与设置持久化

    public func loadSharedMCPs() -> [SharedMCPServer] {
        readJSON([SharedMCPServer].self, from: sharedMCPsFileURL, default: [])
    }

    public func saveSharedMCPs(_ servers: [SharedMCPServer]) throws {
        try bootstrap()
        try writeJSON(servers, to: sharedMCPsFileURL)
    }

    public func loadFeatureSettings() -> FeatureSettings {
        readJSON(FeatureSettings.self, from: featureSettingsFileURL, default: FeatureSettings())
    }

    public func saveFeatureSettings(_ settings: FeatureSettings) throws {
        try bootstrap()
        try writeJSON(settings, to: featureSettingsFileURL)
    }

    public func loadDeepSeekConfig() -> DeepSeekToolsConfig {
        if let envKey = ProcessInfo.processInfo.environment[DeepSeekToolsConfig.apiKeyEnvName],
           !envKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let envBase = ProcessInfo.processInfo.environment["DEEPSEEK_BASE_URL"] ?? DeepSeekToolsConfig.defaultBaseURL
            return DeepSeekToolsConfig(apiKey: envKey, baseURL: envBase)
        }
        return readJSON(DeepSeekToolsConfig.self, from: deepSeekConfigFileURL, default: DeepSeekToolsConfig())
    }

    public func saveDeepSeekConfig(_ config: DeepSeekToolsConfig) throws {
        try bootstrap()
        try writeJSON(config, to: deepSeekConfigFileURL)
    }

    public func listSharedSkills() -> [String] {
        listSubdirectories(in: sharedSkillsDirURL)
    }

    /// 聚合用户全局、BotDock 共享与当前 Bot 工作区下的可用 Skills
    public func discoverAvailableSkills(for bot: Bot?) -> [String] {
        var dirs: [URL] = [
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".agents/skills", isDirectory: true),
            sharedSkillsDirURL
        ]
        if let bot {
            dirs.append(
                URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
                    .appendingPathComponent(bot.engine.skillsRelativePath, isDirectory: true)
            )
        }
        return Array(Set(dirs.flatMap(listSubdirectories))).sorted()
    }

    private func listSubdirectories(in directory: URL) -> [String] {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter {
                var isDir: ObjCBool = false
                return fileManager.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue
            }
            .map(\.lastPathComponent)
            .sorted()
    }

    // MARK: - 收件箱 Context Bundle 与任务历史

    public func writeInboxBundle(
        for bot: Bot,
        prompt: String,
        displayPrompt: String? = nil,
        context: ContextEnvelope
    ) throws -> DispatchTask {
        let taskId = DispatchTask.makeTaskId()
        let inboxDir = URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
            .appendingPathComponent("inbox/\(taskId)", isDirectory: true)
        try fileManager.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        var persistedContext = context

        if let screenshotPath = context.screenshotTempPath,
           fileManager.fileExists(atPath: screenshotPath) {
            let dest = inboxDir.appendingPathComponent("screenshot.png")
            try replaceItem(at: dest, copyingFrom: URL(fileURLWithPath: screenshotPath))
            persistedContext.screenshotTempPath = dest.path
        }

        if let ocrText = context.screenshotOCRText, !ocrText.isEmpty {
            try ocrText.write(to: inboxDir.appendingPathComponent("ocr.txt"), atomically: true, encoding: .utf8)
            persistedContext.screenshotOCRText = "ocr.txt"
        }

        if !context.attachments.isEmpty {
            let attachmentsDir = inboxDir.appendingPathComponent("attachments", isDirectory: true)
            persistedContext.attachments = try context.attachments.map { item in
                guard item.isTemporary, fileManager.fileExists(atPath: item.pathOrURL) else { return item }
                try fileManager.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
                let ext = URL(fileURLWithPath: item.pathOrURL).pathExtension
                let fileName = ext.isEmpty ? item.id : "\(item.id).\(ext)"
                let dest = attachmentsDir.appendingPathComponent(fileName)
                try replaceItem(at: dest, copyingFrom: URL(fileURLWithPath: item.pathOrURL))
                var copied = item
                copied.pathOrURL = dest.path
                copied.isTemporary = false
                return copied
            }
        }

        try writeJSON(persistedContext, to: inboxDir.appendingPathComponent("context.json"))
        try prompt.write(to: inboxDir.appendingPathComponent("prompt.md"), atomically: true, encoding: .utf8)

        let task = DispatchTask(
            id: taskId,
            botId: bot.id,
            botName: bot.name,
            prompt: prompt,
            displayPrompt: displayPrompt,
            inboxDirPath: inboxDir.path,
            resultFilePath: inboxDir.appendingPathComponent("result.md").path,
            status: .queued
        )
        try upsertTask(task)
        return task
    }

    private func replaceItem(at destination: URL, copyingFrom source: URL) throws {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
    }

    public func loadTasks() -> [DispatchTask] {
        readJSON([DispatchTask].self, from: tasksFileURL, default: [])
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func upsertTask(_ task: DispatchTask) throws {
        var tasks = loadTasks()
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        } else {
            tasks.insert(task, at: 0)
        }
        try bootstrap()
        try writeJSON(Array(tasks.prefix(Self.maxPersistedTasks)), to: tasksFileURL)
    }
}
