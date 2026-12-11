import Foundation

/// 管理 ~/.lulubot 下的 Bot 配置、共享 MCP/Skills、任务收件箱与统一原子 JSON 持久化
public final class BotStore: @unchecked Sendable {
    private static let defaultRootFolderName = ".lulubot"
    public static let builtinInboxSkillName = "lulubot-inbox"
    /// 最多持久化的历史任务数
    private static let maxPersistedTasks = 200
    /// 最多持久化的历史交互卡片数（活跃卡片始终保留）
    private static let maxPersistedSurfaces = 200
    /// 自定义数据目录的环境变量
    public static let homeEnvName = "LULUBOT_HOME"

    public let rootURL: URL
    /// 运行状态 JSON（Bot、任务、定时任务、群聊等）所在目录
    public let stateDirURL: URL
    /// 记忆库与 ai-memory 独立 HOME 所在目录
    public let memoryDirURL: URL
    /// 运行时文件（socket、进程锁、MCP 令牌）所在目录
    public let runDirURL: URL
    /// 日志目录
    public let logsDirURL: URL
    public let botsFileURL: URL
    public let agentsFileURL: URL
    /// lulubot-mcp 与 App 并发读改写时使用的文件锁
    private let lockFileURL: URL
    /// 所有 Bot 共享的 memory 数据库
    public let memoryDatabaseURL: URL
    /// ai-memory 使用的独立 HOME（不读取用户自己的 ai-memory 配置）
    public let memoryHomeURL: URL
    /// Bot 图片头像目录
    public let avatarsDirURL: URL
    public let tasksFileURL: URL
    /// Bot 通过 render 创建的 A2UI 交互卡片表面
    public let surfacesFileURL: URL
    /// Bot 原生托管定时任务列表
    public let schedulesFileURL: URL
    public let featureSettingsFileURL: URL
    public let sharedDirURL: URL
    public let sharedMCPsFileURL: URL
    public let sharedSkillsDirURL: URL
    public let botsDataDirURL: URL
    /// 群聊列表
    public let groupsFileURL: URL
    /// 侧栏会话（Bot 与群聊混排）的显示顺序
    public let railOrderFileURL: URL
    /// 各会话的已读游标（conversationId → lastReadAt）
    public let readCursorsFileURL: URL
    /// 各 herdr 终端里 Agent 自己的会话 id（钩子上报，恢复时按 id 恢复）
    public let agentSessionsFileURL: URL
    /// 各群的数据目录（用户在群里发言的附件归档在 <群 id>/inbox）
    public let groupsDataDirURL: URL

    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// Bot 工具（reply / post / 定时任务 / 子 Agent 等）写入数据后的回调，server 据此刷新状态并推给客户端
    public var onChange: (@Sendable () -> Void)?

    public init(rootURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        // LULUBOT_HOME 用于开发验收时隔离真实数据
        let envRoot = ProcessInfo.processInfo.environment[Self.homeEnvName].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let resolvedRoot = rootURL
            ?? envRoot
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(Self.defaultRootFolderName, isDirectory: true)
        self.rootURL = resolvedRoot
        let stateDir = resolvedRoot.appendingPathComponent("state", isDirectory: true)
        self.stateDirURL = stateDir
        self.memoryDirURL = resolvedRoot.appendingPathComponent("memory", isDirectory: true)
        self.runDirURL = resolvedRoot.appendingPathComponent("run", isDirectory: true)
        self.logsDirURL = resolvedRoot.appendingPathComponent("logs", isDirectory: true)
        self.botsFileURL = stateDir.appendingPathComponent("bots.json")
        self.agentsFileURL = stateDir.appendingPathComponent("agents.json")
        self.lockFileURL = runDirURL.appendingPathComponent("store.lock")
        self.memoryDatabaseURL = memoryDirURL.appendingPathComponent("memory.db")
        self.memoryHomeURL = memoryDirURL.appendingPathComponent("home", isDirectory: true)
        self.avatarsDirURL = resolvedRoot.appendingPathComponent("avatars", isDirectory: true)
        self.tasksFileURL = stateDir.appendingPathComponent("tasks.json")
        self.surfacesFileURL = stateDir.appendingPathComponent("surfaces.json")
        self.schedulesFileURL = stateDir.appendingPathComponent("schedules.json")
        self.featureSettingsFileURL = stateDir.appendingPathComponent("features.json")
        self.sharedDirURL = resolvedRoot.appendingPathComponent("shared", isDirectory: true)
        self.sharedMCPsFileURL = sharedDirURL.appendingPathComponent("mcps.json")
        self.sharedSkillsDirURL = sharedDirURL.appendingPathComponent("skills", isDirectory: true)
        self.botsDataDirURL = resolvedRoot.appendingPathComponent("bots", isDirectory: true)
        self.groupsFileURL = stateDir.appendingPathComponent("groups.json")
        self.railOrderFileURL = stateDir.appendingPathComponent("rail-order.json")
        self.readCursorsFileURL = stateDir.appendingPathComponent("read-cursors.json")
        self.agentSessionsFileURL = stateDir.appendingPathComponent("agent-sessions.json")
        self.groupsDataDirURL = resolvedRoot.appendingPathComponent("groups", isDirectory: true)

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

    /// 在跨进程排他锁内执行读改写，避免 App 与 lulubot-mcp 互相覆盖
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try fileManager.createDirectory(at: runDirURL, withIntermediateDirectories: true)
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// 通知数据已变化
    public func notifyChanged() {
        onChange?()
    }

    /// 确保基础目录结构与默认共享能力已初始化
    public func bootstrap() throws {
        for dir in [rootURL, stateDirURL, runDirURL, logsDirURL, sharedDirURL, sharedSkillsDirURL, botsDataDirURL] {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let builtinSkillDir = sharedSkillsDirURL.appendingPathComponent(Self.builtinInboxSkillName, isDirectory: true)
        let builtinSkillFile = builtinSkillDir.appendingPathComponent("SKILL.md")
        if !fileManager.fileExists(atPath: builtinSkillFile.path) {
            try fileManager.createDirectory(at: builtinSkillDir, withIntermediateDirectories: true)
            let skillContent = """
            ---
            name: lulubot-inbox
            description: 处理来自 LuluBot 系统入口投递的上下文信封并回写最终结果
            ---

            当你收到以 `[lulubot-inbox task=<id>]` 开头的消息时：
            1. 若消息包含 `(context: inbox/<id>)`，读取该目录下的 `context.json` 获取前台 App、窗口标题、选中文本与附件列表；同目录如有 `screenshot.png` 一并查看。未包含则无额外上下文。
            2. 需要排查或耗时处理时，先用 `post`（传入 `task_id`）简短告知计划。
            3. 完成后调用 `reply`（传入 `task_id`）回传最终结论（简明 Markdown）。
            """
            try skillContent.write(to: builtinSkillFile, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Bot 与外部 Agent

    public func loadBots() -> [Bot] {
        readJSON([Bot].self, from: botsFileURL, default: [])
    }

    public func saveBots(_ bots: [Bot]) throws {
        try withLock { try writeJSON(bots, to: botsFileURL) }
    }

    public func upsertBot(_ bot: Bot) throws {
        try withLock {
            var bots = loadBots()
            if let idx = bots.firstIndex(where: { $0.id == bot.id }) {
                if bots[idx].avatar != bot.avatar { removeAvatarFile(bots[idx].avatar) }
                bots[idx] = bot
            } else {
                bots.append(bot)
            }
            try writeJSON(bots, to: botsFileURL)
        }
    }

    public func deleteBot(id: String) throws {
        try withLock {
            let bots = loadBots()
            bots.first { $0.id == id }.map { removeAvatarFile($0.avatar) }
            try writeJSON(bots.filter { $0.id != id }, to: botsFileURL)
            let remainingSurfaces = loadSurfaces().filter { $0.botId != id }
            if fileManager.fileExists(atPath: surfacesFileURL.path) {
                try writeJSON(remainingSurfaces, to: surfacesFileURL)
            }
            let remainingSchedules = loadSchedules().filter { $0.botId != id }
            if fileManager.fileExists(atPath: schedulesFileURL.path) {
                try writeJSON(remainingSchedules, to: schedulesFileURL)
            }
            if var cursors = readReadCursorsUnlocked(), cursors.removeValue(forKey: id) != nil {
                try writeReadCursorsUnlocked(cursors)
            }
        }
    }

    /// 删除不再使用的头像图片：只删头像目录里的文件，emoji 与目录外的路径不动
    private func removeAvatarFile(_ avatar: String?) {
        guard let avatar else { return }
        let url = URL(fileURLWithPath: avatar).standardizedFileURL
        guard url.deletingLastPathComponent().path == avatarsDirURL.standardizedFileURL.path else { return }
        try? fileManager.removeItem(at: url)
    }

    /// 按给定顺序重排 Bot：未列出的 Bot 按原顺序留在末尾
    public func arrangeBots(order: [String]) throws {
        try withLock {
            let bots = loadBots()
            let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            let arranged = bots.enumerated()
                .sorted { (rank[$0.element.id] ?? order.count + $0.offset) < (rank[$1.element.id] ?? order.count + $1.offset) }
                .map { $0.element }
            try writeJSON(arranged, to: botsFileURL)
        }
    }

    /// 各终端记下的 Agent 会话 id（键为 herdr 终端名）
    public func loadAgentSessions() -> [String: String] {
        readJSON([String: String].self, from: agentSessionsFileURL, default: [:])
    }

    /// 记下终端里的 Agent 会话 id（钩子进程调用；没变化时不写盘）
    public func recordAgentSession(terminal: String, conversationId: String) throws {
        guard loadAgentSessions()[terminal] != conversationId else { return }
        try withLock {
            var sessions = loadAgentSessions()
            sessions[terminal] = conversationId
            try writeJSON(sessions, to: agentSessionsFileURL)
        }
    }

    /// 忘掉终端的 Agent 会话（开启新话题、换 Agent、删群时），下次全新启动
    public func removeAgentSessions(where shouldRemove: (String) -> Bool) throws {
        try withLock {
            let sessions = loadAgentSessions()
            let kept = sessions.filter { !shouldRemove($0.key) }
            guard kept.count != sessions.count else { return }
            try writeJSON(kept, to: agentSessionsFileURL)
        }
    }

    /// 侧栏会话的保存顺序（会话 id：Bot id 或群 id）
    public func loadRailOrder() -> [String] {
        readJSON([String].self, from: railOrderFileURL, default: [])
    }

    // MARK: - 会话已读游标

    /// 读取各会话已读游标；磁盘文件尚不存在时返回 nil（用于区分首次升级初始化）
    public func loadReadCursors() -> [String: Date]? {
        readReadCursorsUnlocked()
    }

    /// 原子持久化各会话已读游标（保留亚秒精度，确保手动标未读的毫秒回退跨重启不丢）
    public func saveReadCursors(_ cursors: [String: Date]) throws {
        try withLock {
            try writeReadCursorsUnlocked(cursors)
        }
    }

    private func readReadCursorsUnlocked() -> [String: Date]? {
        guard fileManager.fileExists(atPath: readCursorsFileURL.path),
              let data = try? Data(contentsOf: readCursorsFileURL) else {
            return nil
        }
        let cursorDecoder = JSONDecoder()
        cursorDecoder.dateDecodingStrategy = .secondsSince1970
        return try? cursorDecoder.decode([String: Date].self, from: data)
    }

    private func writeReadCursorsUnlocked(_ cursors: [String: Date]) throws {
        try fileManager.createDirectory(at: readCursorsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cursorEncoder = JSONEncoder()
        cursorEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        cursorEncoder.dateEncodingStrategy = .secondsSince1970
        let data = try cursorEncoder.encode(cursors)
        try data.write(to: readCursorsFileURL, options: .atomic)
    }

    /// 按给定顺序重排侧栏里的 Bot 与群聊：Bot 的相对顺序照旧写回 Bot 列表（⌘ 数字快捷键等沿用），混排顺序单独保存
    public func arrangeConversations(order: [String]) throws {
        try arrangeBots(order: order)
        try withLock {
            try writeJSON(order, to: railOrderFileURL)
        }
    }

    /// 侧栏会话的显示顺序：按保存的顺序；没保存过的 Bot 按 Bot 列表顺序、群按创建顺序排在末尾
    public static func railOrder(bots: [Bot], groups: [BotGroup], saved: [String]) -> [String] {
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = bots.map(\.id) + groups.map(\.id)
        return ids.enumerated()
            .map { index, id in (rank[id] ?? saved.count + index, id) }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
    }

    /// 指定唯一的 lead（其余 Bot 取消 lead）
    public func setLead(botId: String) throws {
        try withLock {
            let bots = loadBots().map { bot -> Bot in
                var updated = bot
                updated.isLead = bot.id == botId
                return updated
            }
            try writeJSON(bots, to: botsFileURL)
        }
    }

    /// 没有 lead 时让最早创建的 Bot 成为 lead
    @discardableResult
    public func ensureLead() throws -> Bool {
        let bots = loadBots()
        guard !bots.isEmpty, !bots.contains(where: \.isLead),
              let oldest = bots.min(by: { $0.createdAt < $1.createdAt }) else { return false }
        try setLead(botId: oldest.id)
        return true
    }

    /// 外部 Agent 列表：内置 + 用户添加；同 id 时用户配置覆盖内置
    public func loadAgents() -> [ExternalAgent] {
        let custom = readJSON([ExternalAgent].self, from: agentsFileURL, default: [])
        // 内置 Agent 按内置顺序（改过的原位替换），自定义 Agent 按名字排在后面
        let builtinIds = Set(ExternalAgent.builtins.map(\.id))
        return ExternalAgent.builtins.map { builtin in custom.first { $0.id == builtin.id } ?? builtin }
            + custom.filter { !builtinIds.contains($0.id) }.sorted { $0.name < $1.name }
    }

    /// 只持久化与内置不同的配置
    public func saveAgents(_ agents: [ExternalAgent]) throws {
        let changed = agents.filter { agent in !ExternalAgent.builtins.contains(agent) }
        try withLock { try writeJSON(changed, to: agentsFileURL) }
    }

    public func agent(for bot: Bot) -> ExternalAgent? {
        loadAgents().first { $0.id == bot.agentId }
    }

    // MARK: - 共享 MCP、Skills 与设置持久化

    public func loadSharedMCPs() -> [SharedMCPServer] {
        readJSON([SharedMCPServer].self, from: sharedMCPsFileURL, default: [])
    }

    public func saveSharedMCPs(_ servers: [SharedMCPServer]) throws {
        try writeJSON(servers, to: sharedMCPsFileURL)
    }

    public func loadFeatureSettings() -> FeatureSettings {
        readJSON(FeatureSettings.self, from: featureSettingsFileURL, default: FeatureSettings())
    }

    public func saveFeatureSettings(_ settings: FeatureSettings) throws {
        try writeJSON(settings, to: featureSettingsFileURL)
    }

    public func listSharedSkills() -> [String] {
        listSubdirectories(in: sharedSkillsDirURL)
    }

    /// 用户级 Skills 目录：Claude Code 读取 ~/.claude/skills，其余 Agent 读取 ~/.agents/skills
    public static func userSkillsDir(for agent: ExternalAgent?) -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let relative = agent?.integration == .claudeCode ? ".claude/skills" : ".agents/skills"
        return home.appendingPathComponent(relative, isDirectory: true)
    }

    /// 聚合用户级、LuluBot 共享与当前 Bot 工作区下的可用 Skills（只列出该 Bot 的 Agent 实际能加载的目录）
    public func discoverAvailableSkills(for bot: Bot?) -> [String] {
        let agent = bot.flatMap(agent(for:))
        var dirs: [URL] = [Self.userSkillsDir(for: agent), sharedSkillsDirURL]
        if let bot, let agent {
            dirs.append(
                URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
                    .appendingPathComponent(agent.integration.skillsRelativePath, isDirectory: true)
            )
        }
        return Array(Set(dirs.flatMap(listSubdirectories))).sorted()
    }

    private func listSubdirectories(in directory: URL) -> [String] {
        // 根目录本身可能是（多层）软链，不先解析会枚举失败而返回空
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory.resolvingSymlinksInPath(),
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
        segments: [MessageSegment]? = nil,
        fromBotId: String? = nil,
        senderBotId: String? = nil,
        imSource: IMMessageSource? = nil,
        groupId: String? = nil,
        isSystemEvent: Bool = false,
        context: ContextEnvelope
    ) throws -> DispatchTask {
        let taskId = DispatchTask.makeTaskId()
        let (inboxDir, persistedSegments) = try writeInbox(id: taskId, baseDir: bot.workspacePath, prompt: prompt, segments: segments, context: context)
        let task = DispatchTask(
            id: taskId,
            botId: bot.id,
            botName: bot.name,
            prompt: prompt,
            displayPrompt: displayPrompt,
            segments: persistedSegments,
            fromBotId: fromBotId,
            senderBotId: senderBotId,
            imSource: imSource,
            groupId: groupId,
            inboxDirPath: inboxDir.path,
            status: .queued,
            isSystemEvent: isSystemEvent
        )
        try upsertTask(task)
        return task
    }

    /// 用户在群里发言：以 botId 为群 id 的已完成任务落盘（上下文归档到群目录），作为群消息与成员投递的来源
    public func writeGroupPost(
        for group: BotGroup,
        prompt: String,
        displayPrompt: String? = nil,
        segments: [MessageSegment]? = nil,
        context: ContextEnvelope
    ) throws -> DispatchTask {
        let taskId = DispatchTask.makeTaskId()
        let baseDir = groupsDataDirURL.appendingPathComponent(group.id, isDirectory: true).path
        let (inboxDir, persistedSegments) = try writeInbox(id: taskId, baseDir: baseDir, prompt: prompt, segments: segments, context: context)
        let now = Date()
        let task = DispatchTask(
            id: taskId,
            botId: group.id,
            botName: group.name,
            prompt: prompt,
            displayPrompt: displayPrompt,
            segments: persistedSegments,
            groupId: group.id,
            inboxDirPath: inboxDir.path,
            createdAt: now,
            completedAt: now,
            status: .completed
        )
        try upsertTask(task)
        return task
    }

    /// 给进行中的任务追加一条用户补充（自带上下文单独归档到 inbox/<补充 id>）；任务已回复或不再进行中时返回 nil 且不落盘
    public func appendFollowUp(
        toTask taskId: String,
        for bot: Bot,
        prompt: String,
        displayPrompt: String? = nil,
        segments: [MessageSegment]? = nil,
        context: ContextEnvelope
    ) throws -> (DispatchTask, TaskFollowUp)? {
        try withLock {
            var tasks = loadTasks()
            guard let idx = tasks.firstIndex(where: { $0.id == taskId }),
                  tasks[idx].status == .running,
                  tasks[idx].reply == nil else {
                return nil
            }
            let followUpId = DispatchTask.makeTaskId()
            let (inboxDir, persistedSegments) = try writeInbox(
                id: followUpId,
                baseDir: bot.workspacePath,
                prompt: prompt,
                segments: segments,
                context: context
            )
            let followUp = TaskFollowUp(
                id: followUpId,
                prompt: prompt,
                displayPrompt: displayPrompt,
                segments: persistedSegments,
                inboxDirPath: inboxDir.path
            )
            tasks[idx].followUps.append(followUp)
            do {
                try writeJSON(Self.pruned(tasks), to: tasksFileURL)
            } catch {
                try? fileManager.removeItem(at: inboxDir)
                throw error
            }
            return (tasks[idx], followUp)
        }
    }

    /// 写入任务的回复（MCP 进程调用；与 App 的状态更新共用跨进程锁，互不覆盖）。已有回复时不覆盖，返回 false
    @discardableResult
    public func setReply(toTask taskId: String, text: String) throws -> Bool {
        var didSet = false
        try updateTask(id: taskId) { task in
            guard task.reply == nil else { return }
            let linkedSurfaceIds = loadSurfaces()
                .filter { $0.taskId == taskId && $0.mode == .interactive }
                .map(\.id)
            task.reply = TaskReply(
                text: text,
                surfaceIds: linkedSurfaceIds.isEmpty ? nil : linkedSurfaceIds
            )
            didSet = true
        }
        return didSet
    }

    /// 追加一条带 task_id 的 post 过程说明；单聊用户任务已有补充且已回复时也允许追加（迟到补充兜底），其余已回复或已结束任务返回 false
    public func appendPost(toTask taskId: String, text: String) throws -> Bool {
        var didAppend = false
        try updateTask(id: taskId) { task in
            let canAppendNormal = task.reply == nil && task.status.isPending
            let canAppendLateFollowUp = task.groupId == nil && task.fromBotId == nil && task.reply != nil && !task.followUps.isEmpty
            guard canAppendNormal || canAppendLateFollowUp else { return }
            task.postReplies.append(TaskReply(text: text))
            didAppend = true
        }
        return didAppend
    }

    /// 追加一步过程动作（与上一步相同时不重复记录，超出上限丢弃最早的），返回锁内写入后的最新任务
    @discardableResult
    public func appendStep(toTask taskId: String, text: String) throws -> DispatchTask? {
        try updateTask(id: taskId) { task in
            guard task.steps.last?.text != text else { return }
            task.steps.append(TaskStep(text: text))
            if task.steps.count > DispatchTask.maxSteps {
                task.steps.removeFirst(task.steps.count - DispatchTask.maxSteps)
            }
        }
    }

    /// 在锁内读取最新记录再修改，避免拿旧副本整条写回覆盖其他进程刚写入的内容
    @discardableResult
    public func updateTask(id: String, _ mutate: (inout DispatchTask) -> Void) throws -> DispatchTask? {
        try withLock {
            var tasks = loadTasks()
            guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return nil }
            mutate(&tasks[idx])
            try writeJSON(Self.pruned(tasks), to: tasksFileURL)
            return tasks[idx]
        }
    }

    /// 归档一条消息的上下文（截图、附件、prompt）到 inbox/<id>，返回目录与重映射到持久路径的消息片段
    private func writeInbox(
        id: String,
        baseDir: String,
        prompt: String,
        segments: [MessageSegment]?,
        context: ContextEnvelope
    ) throws -> (URL, [MessageSegment]?) {
        let inboxDir = URL(fileURLWithPath: baseDir, isDirectory: true)
            .appendingPathComponent("inbox/\(id)", isDirectory: true)
        try fileManager.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        var persistedContext = context
        var persistedPathsByKey: [String: String] = [:]

        if let screenshotPath = context.screenshotTempPath,
           fileManager.fileExists(atPath: screenshotPath) {
            let dest = inboxDir.appendingPathComponent("screenshot.png")
            try replaceItem(at: dest, copyingFrom: URL(fileURLWithPath: screenshotPath))
            persistedContext.screenshotTempPath = dest.path
            persistedPathsByKey["screenshot"] = dest.path
        }

        if !context.attachments.isEmpty {
            let attachmentsDir = inboxDir.appendingPathComponent("attachments", isDirectory: true)
            let maxArchiveBytes: Int64 = 50 * 1024 * 1024
            persistedContext.attachments = try context.attachments.map { item in
                let shouldArchive: Bool = {
                    guard item.kind != .url, fileManager.fileExists(atPath: item.pathOrURL) else { return false }
                    if item.isTemporary { return true }
                    // 图片（如桌面截屏）同步归档副本到 inbox，避免原文件移走或删除后历史对话无法预览
                    guard item.kind == .image else { return false }
                    let size = (try? fileManager.attributesOfItem(atPath: item.pathOrURL)[.size] as? Int64) ?? 0
                    return size > 0 && size <= maxArchiveBytes
                }()
                guard shouldArchive else {
                    persistedPathsByKey[item.id] = item.pathOrURL
                    return item
                }
                try fileManager.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
                let sourceURL = URL(fileURLWithPath: item.pathOrURL)
                let originalName = sourceURL.lastPathComponent
                let fallbackExt = sourceURL.pathExtension
                let preferredName = originalName.isEmpty
                    ? (fallbackExt.isEmpty ? item.id : "\(item.id).\(fallbackExt)")
                    : originalName
                var dest = attachmentsDir.appendingPathComponent(preferredName)
                if fileManager.fileExists(atPath: dest.path) {
                    dest = attachmentsDir.appendingPathComponent("\(item.id)-\(preferredName)")
                }
                try replaceItem(at: dest, copyingFrom: sourceURL)
                var copied = item
                copied.pathOrURL = dest.path
                copied.isTemporary = false
                persistedPathsByKey[item.id] = dest.path
                return copied
            }
        }

        // 将临时路径重映射为 inbox 持久路径，确保历史气泡里的标签随时可点击打开且悬停详情一致
        let persistedSegments: [MessageSegment]? = segments?.map { segment in
            guard case .token(var token) = segment else { return segment }
            if let key = token.contextKey, let permanentPath = persistedPathsByKey[key] {
                if token.detail == token.openPathOrURL {
                    token.detail = permanentPath
                }
                token.openPathOrURL = permanentPath
            }
            return .token(token)
        }

        try writeJSON(persistedContext, to: inboxDir.appendingPathComponent("context.json"))
        try prompt.write(to: inboxDir.appendingPathComponent("prompt.md"), atomically: true, encoding: .utf8)
        return (inboxDir, persistedSegments)
    }

    private func replaceItem(at destination: URL, copyingFrom source: URL) throws {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
    }

    // MARK: - A2UI 交互卡片（BotSurface）

    /// 逐条解码持久化卡片列表，避免单条损坏影响整体读取
    public func loadSurfaces() -> [BotSurface] {
        readJSON(LossyArray<BotSurface>.self, from: surfacesFileURL, default: LossyArray(elements: [])).elements
    }

    public func surface(id: String) -> BotSurface? {
        loadSurfaces().first { $0.id == id }
    }

    public func upsertSurface(_ surface: BotSurface) throws {
        try withLock {
            var surfaces = loadSurfaces()
            if let index = surfaces.firstIndex(where: { $0.id == surface.id }) {
                surfaces[index] = surface
            } else {
                surfaces.append(surface)
            }
            try writeJSON(Self.prunedSurfaces(surfaces), to: surfacesFileURL)
        }
    }

    /// 在文件锁内读取最新卡片并原地修改，返回更新后的卡片
    @discardableResult
    /// touch 为 false 时不刷新 updatedAt（只改 IM 附加信息，客户端不应显示「已更新」）
    public func updateSurface(id: String, touch: Bool = true, _ mutate: (inout BotSurface) -> Void) throws -> BotSurface? {
        try withLock {
            var surfaces = loadSurfaces()
            guard let index = surfaces.firstIndex(where: { $0.id == id }) else { return nil }
            mutate(&surfaces[index])
            if touch { surfaces[index].updatedAt = Date() }
            try writeJSON(Self.prunedSurfaces(surfaces), to: surfacesFileURL)
            return surfaces[index]
        }
    }

    /// 批量将满足条件的活跃 blocking 卡片标记为已取消（仅在确实修改了记录时落盘并返回 true）
    @discardableResult
    public func dismissActiveBlockingSurfaces(where predicate: (BotSurface) -> Bool) throws -> Bool {
        try withLock {
            var surfaces = loadSurfaces()
            let now = Date()
            var changed = false
            for index in surfaces.indices
                where surfaces[index].mode == .blocking && surfaces[index].status == .active && predicate(surfaces[index]) {
                surfaces[index].status = .dismissed
                surfaces[index].updatedAt = now
                changed = true
            }
            guard changed else { return false }
            try writeJSON(Self.prunedSurfaces(surfaces), to: surfacesFileURL)
            return true
        }
    }

    public func removeSurface(id: String) throws {
        try withLock {
            try writeJSON(loadSurfaces().filter { $0.id != id }, to: surfacesFileURL)
        }
    }

    /// 保留所有活跃卡片，已结束卡片按更新时间保留最近上限条
    private static func prunedSurfaces(_ surfaces: [BotSurface]) -> [BotSurface] {
        guard surfaces.count > maxPersistedSurfaces else { return surfaces }
        let activeIds = Set(surfaces.filter { $0.status == .active }.map(\.id))
        let sortedFinishedIds = Set(
            surfaces
                .filter { $0.status != .active }
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(max(0, maxPersistedSurfaces - activeIds.count))
                .map(\.id)
        )
        let keepIds = activeIds.union(sortedFinishedIds)
        return surfaces.filter { keepIds.contains($0.id) }
    }

    /// 逐条解码：单条记录损坏只跳过它，不会让整个历史读成空（随后的写入会把历史清空）
    public func loadTasks() -> [DispatchTask] {
        readJSON(LossyArray<DispatchTask>.self, from: tasksFileURL, default: LossyArray(elements: [])).elements
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func upsertTask(_ task: DispatchTask) throws {
        try withLock {
            var tasks = loadTasks()
            if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
                tasks[idx] = task
            } else {
                tasks.insert(task, at: 0)
            }
            try writeJSON(Self.pruned(tasks), to: tasksFileURL)
        }
    }

    /// 按创建时间倒序保留：单聊任务共用一份上限，每个群的任务各自一份上限
    static func pruned(_ tasks: [DispatchTask]) -> [DispatchTask] {
        var counts: [String: Int] = [:]
        return tasks.filter { task in
            let key = task.groupId ?? ""
            counts[key, default: 0] += 1
            return counts[key]! <= maxPersistedTasks
        }
    }

    public func deleteTask(id: String) throws {
        try withLock { try writeJSON(loadTasks().filter { $0.id != id }, to: tasksFileURL) }
    }

    // MARK: - 群聊

    public func loadGroups() -> [BotGroup] {
        readJSON([BotGroup].self, from: groupsFileURL, default: [])
    }

    public func upsertGroup(_ group: BotGroup) throws {
        try withLock {
            var groups = loadGroups()
            if let idx = groups.firstIndex(where: { $0.id == group.id }) {
                groups[idx] = group
            } else {
                groups.append(group)
            }
            try writeJSON(groups, to: groupsFileURL)
        }
    }

    /// 在锁内读取最新的群再修改（成员与投递进度可能刚被更新）
    @discardableResult
    public func updateGroup(id: String, _ mutate: (inout BotGroup) -> Void) throws -> BotGroup? {
        try withLock {
            var groups = loadGroups()
            guard let idx = groups.firstIndex(where: { $0.id == id }) else { return nil }
            mutate(&groups[idx])
            try writeJSON(groups, to: groupsFileURL)
            return groups[idx]
        }
    }

    /// 删除群及其全部消息（群任务记录与群目录）
    public func deleteGroup(id: String) throws {
        try withLock {
            try writeJSON(loadGroups().filter { $0.id != id }, to: groupsFileURL)
            try writeJSON(loadTasks().filter { $0.groupId != id }, to: tasksFileURL)
            if var cursors = readReadCursorsUnlocked(), cursors.removeValue(forKey: id) != nil {
                try writeReadCursorsUnlocked(cursors)
            }
            try? fileManager.removeItem(at: groupsDataDirURL.appendingPathComponent(id, isDirectory: true))
        }
    }

    // MARK: - 原生定时任务（BotSchedule）

    /// 逐条解码持久化定时任务列表，避免单条损坏影响整体读取
    public func loadSchedules() -> [BotSchedule] {
        readJSON(LossyArray<BotSchedule>.self, from: schedulesFileURL, default: LossyArray(elements: [])).elements
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func schedules(for botId: String) -> [BotSchedule] {
        loadSchedules().filter { $0.botId == botId }
    }

    public func schedule(id: String) -> BotSchedule? {
        loadSchedules().first { $0.id == id }
    }

    public func upsertSchedule(_ schedule: BotSchedule) throws {
        try withLock {
            var schedules = loadSchedules()
            if let idx = schedules.firstIndex(where: { $0.id == schedule.id }) {
                schedules[idx] = schedule
            } else {
                schedules.append(schedule)
            }
            try writeJSON(schedules, to: schedulesFileURL)
        }
    }

    /// 在文件锁内读取最新定时任务并原地修改，返回更新后的记录
    @discardableResult
    public func updateSchedule(id: String, _ mutate: (inout BotSchedule) -> Void) throws -> BotSchedule? {
        try withLock {
            var schedules = loadSchedules()
            guard let idx = schedules.firstIndex(where: { $0.id == id }) else { return nil }
            mutate(&schedules[idx])
            try writeJSON(schedules, to: schedulesFileURL)
            return schedules[idx]
        }
    }

    @discardableResult
    public func deleteSchedule(id: String) throws -> Bool {
        try withLock {
            let schedules = loadSchedules()
            let remaining = schedules.filter { $0.id != id }
            guard remaining.count != schedules.count else { return false }
            try writeJSON(remaining, to: schedulesFileURL)
            return true
        }
    }
}

/// 逐条解码的数组：无法解码的元素被跳过，其余照常返回
struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    init(elements: [Element]) {
        self.elements = elements
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                // 解码失败不会推进游标，用空结构消费掉这一条；连这样也读不了（非对象）时停止，避免死循环
                guard (try? container.decode(SkippedElement.self)) != nil else { break }
            }
        }
        self.elements = elements
    }

    private struct SkippedElement: Decodable {}
}
