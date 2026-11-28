import AppKit
import AgentBotCore
import Foundation
import Observation

/// 单个 Bot 输入框的结构化草稿（纯文本与原子化内联标签按顺序交替；revision 仅在程序化改写时递增，打字不触发重排）
struct ComposerDraft: Equatable, Sendable {
    var botKey: String = ""
    var segments: [MessageSegment] = []
    var revision: Int = 0

    /// 光标在末尾时的活跃 `@query`（仅检查最后一段纯文本）
    var activeMentionQuery: (range: Range<String.Index>, query: String)? {
        guard case .text(let tail) = segments.last else { return nil }
        return MentionParser.activeQuery(in: tail)
    }
}

/// 全局状态协调器：只持有视图所需状态并编排 BotStore、ContextCaptureService 与 herdr-core
@MainActor
@Observable
final class AppState {
    /// 聊天窗口中每个 Bot 展示的最近消息条数
    private static let visibleHistoryLimit = 50

    let store: BotStore
    let captureService: ContextCaptureService
    let permissions = PermissionCenter()
    let systemService = MacSystemService()
    private let systemBridge: SystemActionBridge

    let dispatcher: BotDispatcher
    private var runtime: HerdrCoreRuntime { dispatcher.runtime }
    private let resultWatcher = ResultWatcher()
    @ObservationIgnored private var eventsProcess: Process?

    var bots: [Bot] = []
    var agents: [ExternalAgent] = []
    var selectedBotId: String?
    /// 正在录制快捷键（期间暂停全局快捷键）
    var isRecordingHotKey = false
    /// 注册失败的全局快捷键集合（被系统或其他 App 占用）
    var unavailableHotKeys: Set<HotKeyCombo> = []

    var isQuickEntryHotKeyUnavailable: Bool {
        unavailableHotKeys.contains(quickEntryHotKey)
    }

    var quickEntryHotKey: HotKeyCombo {
        featureSettings.quickEntryHotKey ?? HotKeyManager.quickEntry
    }

    func updateQuickEntryHotKey(_ combo: HotKeyCombo?) {
        var updated = featureSettings
        updated.quickEntryHotKey = combo
        updateFeatureSettings(updated)
    }

    func updateBotHotKey(_ combo: HotKeyCombo?, for bot: Bot) {
        var updated = bot
        updated.hotKey = combo
        updateBot(updated)
    }

    /// 检查即将录制的全局快捷键是否与主窗口或其他 Bot 冲突，返回冲突项名称
    func hotKeyConflictName(for combo: HotKeyCombo, excludingMain: Bool = false, excludingBotId: String? = nil) -> String? {
        if !excludingMain, quickEntryHotKey.conflicts(with: combo) {
            return "打开聊天窗口"
        }
        for bot in bots where bot.id != excludingBotId {
            if let existing = bot.hotKey, existing.conflicts(with: combo) {
                return bot.name
            }
        }
        return nil
    }
    /// herdr 上报的各 Bot 会话状态
    var botStatuses: [String: BotRuntimeStatus] = [:]
    /// Bot 通过 ask_user 发起、等待作答的问卷
    var questions: [BotQuestion] = []

    func pendingQuestions(for bot: Bot) -> [BotQuestion] {
        questions.filter { $0.botId == bot.id && $0.answers == nil }
    }

    func status(of bot: Bot) -> BotRuntimeStatus {
        let reported = botStatuses[bot.id] ?? .offline
        if reported.state == .blocked { return reported }
        // 只要存在进行中的任务，立即反映为 working（0ms 响应，不等 herdr 轮询回传）
        if tasks.contains(where: { $0.botId == bot.id && $0.status.isPending }) {
            let message = reported.state == .offline
                ? "正在启动 \(agent(for: bot)?.name ?? "Agent")…"
                : reported.message
            return BotRuntimeStatus(state: .working, message: message)
        }
        return reported
    }
    var tasks: [DispatchTask] = []
    /// 按 Bot 预索引的最近历史记录（O(1) 查询，避免滚动/打字时反复过滤反转）
    private(set) var tasksByBot: [String: [DispatchTask]] = [:]
    var sharedSkills: [String] = []
    /// 缓存各 Bot 的可用技能列表（仅在 reloadFromStore 时刷新，视图渲染期零磁盘 I/O）
    @ObservationIgnored private var cachedSkillsByBot: [String: [String]] = [:]
    /// 缓存可高亮的 `@名称` 列表（供旧记录兜底高亮使用，零磁盘 I/O）
    private(set) var knownMentionNames: [String] = []

    var draftsByBot: [String: ComposerDraft] = [:]
    var contextsByBot: [String: ContextEnvelope] = [:]
    var isCapturingContext: Bool = false
    var isCapturingScreenshot: Bool = false
    var isDispatching: Bool = false
    /// 轻量瞬态提示（Toast）：赋值后自动淡出消失，不常驻界面
    var statusBanner: String? {
        didSet { scheduleToastDismissIfNeeded() }
    }
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?

    private func scheduleToastDismissIfNeeded() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        guard let message = statusBanner else { return }
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled, self?.statusBanner == message else { return }
            self?.statusBanner = nil
        }
    }

    var featureSettings = FeatureSettings()
    var onPresentResult: ((DispatchTask) -> Void)?
    var panelFocusRevision: Int = 0
    var focusRevisionsByBot: [String: Int] = [:]
    var moreMenuToggleRevision: Int = 0
    var moreMenuToggleByBot: [String: Int] = [:]
    var botInfoToggleRevision: Int = 0
    var addMenuToggleRevision: Int = 0
    var addMenuToggleByBot: [String: Int] = [:]
    var shortcutsToggleRevision: Int = 0
    var shortcutsToggleByBot: [String: Int] = [:]
    /// 已置顶的独立 Bot 窗口集合（仅作用于独立窗口，主窗口不置顶）
    var pinnedBotIds: Set<String> = []

    /// 兼容主窗口/深链访问当前选中 Bot 的纯文本草稿
    var draftPrompt: String {
        get {
            draft(for: selectedBot?.id).segments.plainText
        }
        set {
            setDraftPlainText(newValue, for: selectedBot?.id)
        }
    }

    var currentContext: ContextEnvelope {
        get {
            contextEnvelope(for: selectedBot?.id)
        }
        set {
            guard let id = selectedBot?.id else { return }
            contextsByBot[id] = newValue
        }
    }

    func draft(for botId: String?) -> ComposerDraft {
        guard let botId else { return ComposerDraft() }
        return draftsByBot[botId] ?? ComposerDraft(botKey: botId)
    }

    func setDraftPlainText(_ text: String, for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        var current = draftsByBot[id] ?? ComposerDraft(botKey: id)
        current.botKey = id
        current.segments = text.isEmpty ? [] : [.text(text)]
        current.revision += 1
        draftsByBot[id] = current
        pruneUnusedContext(keeping: [], for: id)
    }

    /// 编辑器打字或 Backspace 删除后回写片段（不递增 revision 避免光标跳动；同步清理已被删掉的内联上下文）
    func syncDraftFromEditor(_ segments: [MessageSegment], for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        var current = draftsByBot[id] ?? ComposerDraft(botKey: id)
        current.botKey = id
        if current.segments != segments {
            current.segments = segments
            draftsByBot[id] = current
        }
        let activeKeys = Set(segments.inlineTokens.compactMap(\.contextKey))
        pruneUnusedContext(keeping: activeKeys, for: id)
    }

    /// 在末尾插入纯文本触发符（如点击「+ → 技能、工具与 Bot…」插入 `@`）
    func appendTextTrigger(_ text: String, for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        var current = draftsByBot[id] ?? ComposerDraft(botKey: id)
        current.botKey = id
        let needsSpace: Bool = {
            guard let last = current.segments.last else { return false }
            switch last {
            case .token: return true
            case .text(let s): return !s.isEmpty && !s.hasSuffix(" ") && !s.hasSuffix("\n")
            }
        }()
        current.segments = Self.coalesced(current.segments + [.text((needsSpace ? " " : "") + text)])
        current.revision += 1
        draftsByBot[id] = current
    }

    /// 移除末尾正在输入的 `@query`（在执行框选截图/日程/提醒等上下文采集前调用）
    func removeActiveMentionQuery(for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        var current = draftsByBot[id] ?? ComposerDraft(botKey: id)
        guard case .text(var tail) = current.segments.last,
              let match = MentionParser.activeQuery(in: tail) else { return }
        tail.removeSubrange(match.range)
        current.segments.removeLast()
        if !tail.isEmpty { current.segments.append(.text(tail)) }
        current.botKey = id
        current.revision += 1
        draftsByBot[id] = current
    }

    /// 插入原子化内联 `@` 胶囊（同 contextKey 已存在时原地替换，避免重复叠加）
    func insertInlineToken(_ token: InlineToken, replacingActiveQuery: Bool = false, for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        var current = draftsByBot[id] ?? ComposerDraft(botKey: id)
        current.botKey = id

        if replacingActiveQuery, case .text(var tail) = current.segments.last,
           let match = MentionParser.activeQuery(in: tail) {
            tail.removeSubrange(match.range)
            current.segments.removeLast()
            if !tail.isEmpty { current.segments.append(.text(tail)) }
        }

        // 若同一 contextKey（如重复截图/选区）已在输入框内，直接就地更新
        if let key = token.contextKey,
           let existingIndex = current.segments.firstIndex(where: {
               if case .token(let existing) = $0 { return existing.contextKey == key }
               return false
           }) {
            current.segments[existingIndex] = .token(token)
            current.revision += 1
            draftsByBot[id] = current
            return
        }

        var next = current.segments
        if let last = next.last {
            switch last {
            case .token:
                next.append(.text(" "))
            case .text(let s) where !s.isEmpty && !s.hasSuffix(" ") && !s.hasSuffix("\n"):
                next.append(.text(" "))
            default:
                break
            }
        }
        next.append(.token(token))
        next.append(.text(" "))
        current.segments = Self.coalesced(next)
        current.revision += 1
        draftsByBot[id] = current
    }

    private func pruneUnusedContext(keeping activeKeys: Set<String>, for botId: String) {
        guard var env = contextsByBot[botId], env.hasPayload else { return }
        var changed = false
        if env.selectedText != nil && !activeKeys.contains("selection") {
            env.clearSelection()
            changed = true
        }
        if env.screenshotTempPath != nil && !activeKeys.contains("screenshot") {
            env.clearScreenshot()
            changed = true
        }
        let beforeCount = env.attachments.count
        env.attachments.removeAll { !activeKeys.contains($0.id) }
        if env.attachments.count != beforeCount { changed = true }
        if changed { contextsByBot[botId] = env }
    }

    private static func coalesced(_ segments: [MessageSegment]) -> [MessageSegment] {
        var result: [MessageSegment] = []
        for segment in segments {
            switch segment {
            case .text(let s):
                guard !s.isEmpty else { continue }
                if case .text(let prev) = result.last {
                    result[result.count - 1] = .text(prev + s)
                } else {
                    result.append(.text(s))
                }
            case .token(let t):
                result.append(.token(t))
            }
        }
        return result
    }

    private static func trimmedSegments(_ segments: [MessageSegment]) -> [MessageSegment] {
        var list = coalesced(segments)
        while case .text(let first) = list.first {
            let trimmed = String(first.drop(while: { $0.isWhitespace || $0.isNewline }))
            if trimmed.isEmpty {
                list.removeFirst()
            } else {
                list[0] = .text(trimmed)
                break
            }
        }
        while case .text(let last) = list.last {
            let trimmed = String(last.reversed().drop(while: { $0.isWhitespace || $0.isNewline }).reversed())
            if trimmed.isEmpty {
                list.removeLast()
            } else {
                list[list.count - 1] = .text(trimmed)
                break
            }
        }
        return list
    }

    func contextEnvelope(for botId: String?) -> ContextEnvelope {
        guard let botId else { return ContextEnvelope() }
        return contextsByBot[botId] ?? ContextEnvelope()
    }

    func updateContext(for botId: String?, _ mutate: (inout ContextEnvelope) -> Void) {
        guard let id = botId ?? selectedBot?.id else { return }
        var env = contextsByBot[id] ?? ContextEnvelope()
        mutate(&env)
        contextsByBot[id] = env
    }

    func focusRevision(for botId: String?) -> Int {
        panelFocusRevision + (botId.flatMap { focusRevisionsByBot[$0] } ?? 0)
    }

    func bumpFocus(for botId: String?) {
        if let botId {
            focusRevisionsByBot[botId, default: 0] += 1
        } else {
            panelFocusRevision += 1
        }
    }
    /// 已投递任务的上下文缓存（含 nil 缓存，彻底避免旧记录重复读盘）
    @ObservationIgnored private var taskContextCache: [String: ContextEnvelope?] = [:]

    // MARK: - 派生状态

    var effectiveFeatures: EffectiveFeatures {
        EffectiveFeatures.evaluate(
            settings: featureSettings,
            prerequisites: FeaturePrerequisites(
                hasAccessibilityPermission: permissions.isGranted(.accessibility),
                hasScreenRecordingPermission: permissions.isGranted(.screenRecording),
                hasRemindersPermission: permissions.isGranted(.reminders),
                hasCalendarsPermission: permissions.isGranted(.calendars)
            )
        )
    }

    var missingPermissions: [SystemPermission] {
        effectiveFeatures.missingPermissions
    }

    var selectedBot: Bot? {
        bots.first { $0.id == selectedBotId } ?? bots.first
    }

    var currentBotTasks: [DispatchTask] {
        guard let botId = selectedBot?.id else { return [] }
        return tasks(for: botId)
    }

    /// 指定 Bot 的最近对话记录（O(1) 预索引读取，供主窗口与独立 Bot 窗口各自独立渲染）
    func tasks(for botId: String) -> [DispatchTask] {
        tasksByBot[botId] ?? []
    }

    /// Bot 最近一条任务（侧边栏预览用）
    func latestTask(for botId: String) -> DispatchTask? {
        tasksByBot[botId]?.last
    }

    /// 任务投递时附带的上下文（仅旧记录无 segments 时兜底读盘，且缓存 nil 结果）
    func context(for task: DispatchTask) -> ContextEnvelope? {
        if task.segments != nil { return nil }
        if let cached = taskContextCache[task.id] { return cached }
        let loaded = task.loadContext()
        taskContextCache[task.id] = loaded
        return loaded
    }

    var isHerdrAvailable: Bool { runtime.isAvailable() }

    var leadBot: Bot? { bots.first(where: \.isLead) }

    func agent(for bot: Bot) -> ExternalAgent? {
        agents.first { $0.id == bot.agentId }
    }

    var activeTaskCount: Int {
        tasks.filter { $0.status.isPending }.count
    }

    var bundledHerdrCoreVersion: String? {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Herdr Core.app/Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"]) as? String
    }

    // MARK: - 初始化

    init(
        store: BotStore = BotStore(),
        captureService: ContextCaptureService = ContextCaptureService()
    ) {
        self.store = store
        self.captureService = captureService
        self.dispatcher = BotDispatcher(store: store)
        self.systemBridge = SystemActionBridge(store: store)

        try? store.bootstrap()
        reloadFromStore()
        if bots.isEmpty {
            // 首个 Bot 即 lead：优先使用本机已安装的 Agent
            let agent = agents.first(where: \.isInstalled) ?? ExternalAgent.agy
            if let lead = try? dispatcher.createBot(name: "Assistant", summary: "你的主助手，也负责创建和管理其他 Bot", agentId: agent.id, instructions: nil) {
                try? store.setLead(botId: lead.id)
                try? dispatcher.prepareWorkspace(for: store.loadBots().first { $0.id == lead.id } ?? lead)
            }
        } else if (try? store.ensureLead()) == true, let lead = store.loadBots().first(where: \.isLead) {
            try? dispatcher.prepareWorkspace(for: lead)
        }
        reloadFromStore()
        selectedBotId = bots.first?.id

        // agentbot-mcp 在其他进程中写入任务或 Bot 时同步刷新
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(BotStore.changedNotificationName), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncFromStore() }
        }
        // agentbot-mcp 请求执行 Mac 系统能力（日历 / 提醒事项 / 备忘录 / 快捷指令 / 通知 / 剪贴板 / 打开应用）
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(SystemActionBridge.requestNotificationName), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.processPendingSystemActions() }
        }
        // herdr 中 AgentBot 终端的状态变化（守护进程重启或断开后自动重连）
        startFollowingEvents()

        resultWatcher.start(
            onResultReady: { [weak self] task, text in self?.completeTask(task, resultText: text) },
            onTimeout: { [weak self] task in self?.failTask(task, error: TaskTimeoutError()) }
        )
        for task in tasks where task.status.isPending {
            resultWatcher.watch(task)
        }
    }

    func reloadFromStore() {
        let nextBots = store.loadBots()
        let botsChanged = bots != nextBots
        if botsChanged { bots = nextBots }
        let nextAgents = store.loadAgents()
        if agents != nextAgents { agents = nextAgents }
        let nextTasks = store.loadTasks()
        if tasks != nextTasks {
            tasks = nextTasks
            rebuildTaskIndex(from: nextTasks)
        }
        let nextQuestions = store.loadQuestions()
        if questions != nextQuestions { questions = nextQuestions }
        let nextSkills = store.listSharedSkills()
        let skillsChanged = sharedSkills != nextSkills
        if skillsChanged { sharedSkills = nextSkills }
        let nextSettings = store.loadFeatureSettings()
        let settingsChanged = featureSettings != nextSettings
        if settingsChanged { featureSettings = nextSettings }
        if selectedBotId == nil || !bots.contains(where: { $0.id == selectedBotId }) {
            selectedBotId = bots.first?.id
        }
        if botsChanged || skillsChanged || settingsChanged || cachedSkillsByBot.isEmpty {
            rebuildMentionCaches()
        }
    }

    private func rebuildTaskIndex(from allTasks: [DispatchTask]) {
        var grouped: [String: [DispatchTask]] = [:]
        for task in allTasks {
            var bucket = grouped[task.botId] ?? []
            if bucket.count < Self.visibleHistoryLimit {
                bucket.append(task)
                grouped[task.botId] = bucket
            }
        }
        for (botId, list) in grouped {
            grouped[botId] = list.reversed()
        }
        tasksByBot = grouped
    }

    private func rebuildMentionCaches() {
        var skillMap: [String: [String]] = [:]
        var allNames = Set<String>(bots.map(\.name))
        allNames.formUnion(["记忆", "memory"])
        if featureSettings.enableReminders { allNames.formUnion(["提醒事项", "reminders"]) }
        if featureSettings.enableCalendar { allNames.formUnion(["日历", "calendar"]) }
        if featureSettings.enableNotes { allNames.formUnion(["备忘录", "notes"]) }
        if featureSettings.enableShortcuts { allNames.formUnion(["快捷指令", "shortcuts"]) }
        for bot in bots {
            let skills = store.discoverAvailableSkills(for: bot)
                .filter { !MentionParser.hiddenInternalSkills.contains($0) }
            skillMap[bot.id] = skills
            allNames.formUnion(skills)
            allNames.formUnion(bot.enabledMCPs)
        }
        cachedSkillsByBot = skillMap
        let sorted = allNames.sorted()
        if knownMentionNames != sorted { knownMentionNames = sorted }
    }

    func updateFeatureSettings(_ settings: FeatureSettings) {
        featureSettings = settings
        try? store.saveFeatureSettings(settings)
        rebuildMentionCaches()
    }

    /// 其他进程改动后：刷新数据并开始监听新出现的进行中任务
    private func syncFromStore() {
        reloadFromStore()
        for task in tasks where task.status.isPending {
            resultWatcher.watch(task)
        }
        Task { await refreshBotStates() }
    }

    // MARK: - Bot 生命周期

    func updateBot(_ bot: Bot) {
        try? store.upsertBot(bot)
        try? dispatcher.prepareWorkspace(for: bot)
        reloadFromStore()
    }

    func deleteBot(_ bot: Bot) {
        guard !bot.isLead else { return }
        runtime.stop(bot: bot)
        try? store.deleteBot(id: bot.id)
        reloadFromStore()
    }

    /// 把 lead 转交给指定 Bot（重写两边的指令与工具）
    func makeLead(_ bot: Bot) {
        try? store.setLead(botId: bot.id)
        reloadFromStore()
        for updated in bots { try? dispatcher.prepareWorkspace(for: updated) }
    }

    /// 新建 Bot：交给 lead 通过对话完成
    /// 新 Bot 的默认名字（重名时追加序号）
    private static let newBotBaseName = "新 Bot"

    /// 用选中的 Agent 直接创建 Bot 并切换过去；名字、头像、角色之后在对话中由 Bot 自己设置
    func createBot(agent: ExternalAgent) {
        let names = Set(bots.map(\.name))
        let name = ([Self.newBotBaseName] + (2...99).map { "\(Self.newBotBaseName) \($0)" }).first { !names.contains($0) }
            ?? "\(Self.newBotBaseName) \(bots.count + 1)"
        do {
            let bot = try dispatcher.createBot(name: name, summary: nil, agentId: agent.id, instructions: nil)
            reloadFromStore()
            selectBot(bot)
        } catch {
            statusBanner = "创建失败：\(error.localizedDescription)"
        }
    }

    func selectBot(_ bot: Bot) {
        guard bot.id != selectedBotId else { return }
        selectedBotId = bot.id
        statusBanner = nil
        panelFocusRevision += 1
    }

    func updateAgent(_ agent: ExternalAgent) {
        var all = agents
        if let index = all.firstIndex(where: { $0.id == agent.id }) {
            all[index] = agent
        } else {
            all.append(agent)
        }
        try? store.saveAgents(all)
        reloadFromStore()
    }

    func removeAgent(_ agent: ExternalAgent) {
        guard !agent.isBuiltin, !bots.contains(where: { $0.agentId == agent.id }) else { return }
        try? store.saveAgents(agents.filter { $0.id != agent.id })
        reloadFromStore()
    }

    private func startFollowingEvents() {
        eventsProcess?.terminate()
        eventsProcess = runtime.followEvents(
            onEvent: { [weak self] name in
                Task { @MainActor in await self?.refreshBotStates(terminalName: name) }
            },
            onTermination: { [weak self] in
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    self?.startFollowingEvents()
                }
            }
        )
    }

    /// 并发异步刷新 Bot 状态（脱离主线程执行，不卡界面）
    func refreshBotStates(terminalName: String? = nil) async {
        let matched = terminalName.map { name in bots.filter { $0.herdrSessionName == name } } ?? bots
        let targets = matched.isEmpty ? bots : matched
        let runtime = runtime
        await withTaskGroup(of: (String, BotRuntimeStatus).self) { group in
            for bot in targets {
                group.addTask {
                    let status = await runtime.queryStatus(for: bot)
                    return (bot.id, status)
                }
            }
            for await (botId, status) in group {
                if botStatuses[botId] != status { botStatuses[botId] = status }
            }
        }
    }

    // MARK: - 处理 Bot 的提问与授权

    /// 提交 ask_user 问卷的回答（等待中的 agentbot-mcp 读取后返回给 Agent）
    func answerQuestion(_ question: BotQuestion, answers: [[String]]) {
        do {
            try store.answerQuestion(id: question.id, answers: answers)
            questions = store.loadQuestions()
        } catch {
            statusBanner = "提交失败：\(error.localizedDescription)"
        }
    }

    /// 不回答，关闭问卷（Agent 会收到「用户没有回答」）
    func dismissQuestion(_ question: BotQuestion) {
        try? store.removeQuestion(id: question.id)
        questions = store.loadQuestions()
    }

    /// 回答 Bot 的提问
    func answerBlocked(_ bot: Bot, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try runtime.answer(bot: bot, text: trimmed)
        } catch {
            statusBanner = "发送失败：\(error.localizedDescription)"
        }
        Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
    }

    /// 批准（回车确认当前选项）或拒绝（Esc）
    func respondToPermission(_ bot: Bot, allow: Bool) {
        try? runtime.pressKeys(bot: bot, keys: [allow ? "enter" : "esc"])
        Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
    }

    func focusConversation(for botId: String) {
        selectedBotId = botId
        statusBanner = nil
    }

    // MARK: - `@` 能力与上下文操作

    func buildMentionCatalog(for targetBot: Bot? = nil) -> [MentionItem] {
        let activeBot = targetBot ?? selectedBot
        let skills = activeBot.flatMap { cachedSkillsByBot[$0.id] }
            ?? sharedSkills.filter { !MentionParser.hiddenInternalSkills.contains($0) }
        return MentionParser.buildCatalog(
            settings: featureSettings,
            skills: skills,
            extraTools: activeBot?.enabledMCPs ?? [],
            bots: bots.filter { $0.id != activeBot?.id }.map { ($0.name, $0.summary) }
        )
    }

    /// 并发执行来自 agentbot-mcp 的 Mac 系统能力调用（避免单个权限弹窗阻塞其他工具）
    func processPendingSystemActions() async {
        let requests = systemBridge.consumePendingRequests()
        for request in requests {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let response = await self.systemService.execute(request: request, settings: self.featureSettings)
                self.systemBridge.writeResponse(response)
                self.permissions.refresh()
            }
        }
    }

    /// 通过原生系统文件选择器添加文件、图片或目录到当前对话输入框
    func chooseFilesToAttach(for botId: String? = nil) {
        let resolvedBotId = botId ?? selectedBot?.id
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.addDroppedURLs(panel.urls, for: resolvedBotId)
                self?.bumpFocus(for: resolvedBotId)
            }
        }
    }

    func beginQuickEntry() {
        statusBanner = nil
        // 不立即显示「正在读取选中的文字…」占位条，避免每次唤起底部高度先涨 32pt 又缩回导致抖动
        isCapturingContext = false
    }

    func prepareQuickEntryContextAsync() async {
        // 仅当采集耗时超过 250ms 才展示轻提示，正常 60ms 内完成时不触发底部高度跳动
        let indicatorTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            if effectiveFeatures.selectionCapture.isActive {
                isCapturingContext = true
            }
        }
        defer {
            indicatorTask.cancel()
            if isCapturingContext { isCapturingContext = false }
        }
        permissions.refresh()
        let captured = await captureService.captureSelection(features: effectiveFeatures)
        applyCapturedSelection(captured)
    }

    func captureSelectionManually(for botId: String? = nil) {
        guard effectiveFeatures.selectionCapture.isActive else {
            permissions.request(.accessibility)
            return
        }
        isCapturingContext = true
        statusBanner = nil
        let features = effectiveFeatures
        let resolvedBotId = botId ?? selectedBot?.id
        Task {
            let captured = await captureService.captureSelection(features: features)
            isCapturingContext = false
            if !applyCapturedSelection(captured, for: resolvedBotId) {
                statusBanner = "未检测到选中内容"
            }
        }
    }

    @discardableResult
    private func applyCapturedSelection(_ captured: ContextEnvelope, for botId: String? = nil) -> Bool {
        let resolvedBotId = botId ?? selectedBot?.id
        // 优先处理在访达等应用中选中的图片 / 视频 / 音频 / 文件
        if !captured.attachments.isEmpty {
            updateContext(for: resolvedBotId) { env in
                env.appName = captured.appName
                env.bundleIdentifier = captured.bundleIdentifier
                env.windowTitle = captured.windowTitle
                env.attachments.append(contentsOf: captured.attachments)
            }
            for item in captured.attachments {
                insertInlineToken(InlineToken.fromAttachment(item), for: resolvedBotId)
            }
            return true
        }
        guard let text = captured.selectedText, !text.isEmpty else { return false }
        updateContext(for: resolvedBotId) { env in
            env.appName = captured.appName
            env.bundleIdentifier = captured.bundleIdentifier
            env.windowTitle = captured.windowTitle
            env.selectedText = text
        }
        let source = captured.appName.map { "\($0) 选中" } ?? "选中文本"
        let token = InlineToken(
            kind: .selection,
            title: "\(source) (\(text.count)字)",
            symbol: "text.quote",
            detail: String(text.prefix(1200)),
            contextKey: "selection"
        )
        insertInlineToken(token, for: resolvedBotId)
        return true
    }

    func captureRegionScreenshot(for botId: String? = nil, hidePanel: @escaping () -> Void, showPanel: @escaping () -> Void) {
        guard effectiveFeatures.screenshot.isActive else {
            permissions.request(.screenRecording)
            return
        }
        isCapturingScreenshot = true
        statusBanner = nil
        let resolvedBotId = botId ?? selectedBot?.id
        hidePanel()
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            if let path = await captureService.captureInteractiveRegion() {
                updateContext(for: resolvedBotId) { $0.screenshotTempPath = path }
                let token = InlineToken(
                    kind: .screenshot,
                    title: "框选截图",
                    symbol: "crop",
                    detail: path,
                    openPathOrURL: path,
                    contextKey: "screenshot"
                )
                insertInlineToken(token, for: resolvedBotId)
            }
            isCapturingScreenshot = false
            showPanel()
        }
    }

    @discardableResult
    func attachFromClipboard(for botId: String? = nil, includePlainText: Bool = true) -> Bool {
        statusBanner = nil
        switch captureService.readClipboard(includePlainText: includePlainText) {
        case .items(let items):
            appendAttachments(items, for: botId)
            return true
        case .empty:
            statusBanner = "剪贴板为空"
            return false
        case .failure(let message):
            statusBanner = message
            return false
        }
    }

    func addDroppedURLs(_ urls: [URL], for botId: String? = nil) {
        appendAttachments(captureService.attachments(from: urls), for: botId)
    }

    private func appendAttachments(
        _ items: [ContextAttachment],
        kindOverride: InlineToken.Kind? = nil,
        symbolOverride: String? = nil,
        detailOverride: String? = nil,
        for botId: String? = nil
    ) {
        let resolvedBotId = botId ?? selectedBot?.id
        var newlyAdded: [ContextAttachment] = []
        updateContext(for: resolvedBotId) { env in
            for item in items where !env.attachments.contains(where: { $0.pathOrURL == item.pathOrURL }) {
                env.attachments.append(item)
                newlyAdded.append(item)
            }
        }
        for item in newlyAdded {
            let token = InlineToken.fromAttachment(
                item,
                kindOverride: kindOverride,
                symbolOverride: symbolOverride,
                detailOverride: detailOverride
            )
            insertInlineToken(token, for: resolvedBotId)
        }
    }

    func prepareContextFromService(selectedText: String?, filePaths: [String]) {
        statusBanner = nil
        if let text = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            let env = ContextEnvelope(selectedText: text)
            applyCapturedSelection(env)
        }
        if !filePaths.isEmpty {
            addDroppedURLs(filePaths.map { URL(fileURLWithPath: $0) })
        }
    }

    // MARK: - 任务投递与回写

    func dispatchDraft(for targetBot: Bot? = nil) {
        guard let bot = targetBot ?? selectedBot else {
            statusBanner = "请先创建一个 Bot"
            return
        }
        let currentDraft = draft(for: bot.id)
        let trimmed = Self.trimmedSegments(currentDraft.segments)
        let envelope = contextEnvelope(for: bot.id)
        guard trimmed.hasContent || envelope.hasPayload else {
            statusBanner = "请输入指令或附加内容"
            return
        }

        let displayPrompt = trimmed.plainText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 汇总内联能力/技能/Bot 标签（以及手动敲入的纯文本 @ 引用），生成结构化能力提示
        let catalog = buildMentionCatalog(for: bot)
        let hintByRef = Dictionary(catalog.compactMap { item in item.agentHint.map { (item.referenceName, $0) } }, uniquingKeysWith: { first, _ in first })
        var seenHints = Set<String>()
        var prefixes: [String] = []
        func appendHint(_ hint: String) {
            if seenHints.insert(hint).inserted { prefixes.append(hint) }
        }
        for token in trimmed.inlineTokens {
            guard let ref = token.referenceName else { continue }
            if let custom = hintByRef[ref] {
                appendHint(custom)
            } else {
                switch token.kind {
                case .skill: appendHint("使用技能 \(ref)")
                case .bot: appendHint("与 Bot「\(ref)」协作（send_message）")
                case .reminders, .calendar, .notes, .shortcuts, .memory, .tool:
                    appendHint("使用工具 \(ref)")
                default: break
                }
            }
        }
        let plainMentions = MentionParser.extractMentions(in: displayPrompt, catalog: catalog)
        for item in plainMentions {
            if let custom = item.agentHint {
                appendHint(custom)
            } else {
                switch item.category {
                case .skill: appendHint("使用技能 \(item.referenceName)")
                case .tool: appendHint("使用工具 \(item.referenceName)")
                case .bot: appendHint("与 Bot「\(item.referenceName)」协作（send_message）")
                }
            }
        }

        let basePrompt = displayPrompt.isEmpty ? "请分析附带的上下文内容并给出简明结论。" : displayPrompt
        let effectivePrompt = prefixes.isEmpty ? basePrompt : "[\(prefixes.joined(separator: "、"))] \(basePrompt)"

        isDispatching = true
        statusBanner = nil
        do {
            let task = try store.writeInboxBundle(
                for: bot,
                prompt: effectivePrompt,
                displayPrompt: displayPrompt,
                segments: trimmed.isEmpty ? nil : trimmed,
                context: envelope
            )
            var cleared = ComposerDraft(botKey: bot.id, segments: [], revision: currentDraft.revision + 1)
            cleared.botKey = bot.id
            draftsByBot[bot.id] = cleared
            contextsByBot[bot.id] = ContextEnvelope()
            isDispatching = false
            deliver(task: task, to: bot)
        } catch {
            isDispatching = false
            statusBanner = "投递失败：\(error.localizedDescription)"
        }
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    func retryTask(_ task: DispatchTask) {
        guard let bot = bots.first(where: { $0.id == task.botId }) else { return }
        var retried = task
        retried.errorMessage = nil
        retried.completedAt = nil
        deliver(task: retried, to: bot, watchSince: Date())
    }

    /// 停止等待结果（agent 会话本身不受影响，可在终端中继续查看）
    func cancelTask(_ task: DispatchTask) {
        resultWatcher.stopWatching(taskId: task.id)
        var updated = task
        updated.status = .cancelled
        updated.completedAt = Date()
        try? store.upsertTask(updated)
        reloadFromStore()
        clearWorkingBadgeIfIdle(botId: task.botId)
    }

    private func deliver(task: DispatchTask, to bot: Bot, watchSince: Date? = nil) {
        var running = task
        running.status = .running
        try? store.upsertTask(running)
        reloadFromStore()
        // 投递瞬间立即点亮状态点，避免等待终端启动与 OSC 7501 延迟
        if botStatuses[bot.id]?.state != .working {
            botStatuses[bot.id] = BotRuntimeStatus(state: .working)
        }
        resultWatcher.watch(running, since: watchSince)

        let dispatcher = dispatcher
        Task.detached { [weak self] in
            do {
                try await dispatcher.deliver(task: running, to: bot)
            } catch {
                await MainActor.run { self?.failTask(running, error: error) }
            }
            await self?.refreshBotStates(terminalName: bot.herdrSessionName)
        }
    }

    private func completeTask(_ task: DispatchTask, resultText: String) {
        var updated = task
        updated.status = .completed
        updated.completedAt = Date()
        updated.resultSummary = resultText
        try? store.upsertTask(updated)
        reloadFromStore()
        clearWorkingBadgeIfIdle(botId: task.botId)
        forwardReplyIfNeeded(updated)
        onPresentResult?(updated)
    }

    /// 其他 Bot 发起的请求完成后，把结论作为新消息转交给发起方（转交的消息本身不再转交，避免往返循环）
    private func forwardReplyIfNeeded(_ task: DispatchTask) {
        guard let fromId = task.fromBotId,
              let requester = bots.first(where: { $0.id == fromId }),
              let summary = task.resultSummary else { return }
        do {
            let forwarded = try store.writeInboxBundle(
                for: requester,
                prompt: "[来自 Bot \(task.botName) 的回复] \(summary)",
                displayPrompt: "「\(task.botName)」回复：\(summary)",
                context: ContextEnvelope()
            )
            deliver(task: forwarded, to: requester)
        } catch {
            statusBanner = "转交「\(task.botName)」的回复失败：\(error.localizedDescription)"
        }
    }

    private func failTask(_ task: DispatchTask, error: Error) {
        resultWatcher.stopWatching(taskId: task.id)
        var updated = task
        updated.status = .failed
        updated.completedAt = Date()
        updated.errorMessage = error.localizedDescription
        try? store.upsertTask(updated)
        reloadFromStore()
        clearWorkingBadgeIfIdle(botId: task.botId)
        onPresentResult?(updated)
    }

    /// 任务结束或取消后若该 Bot 无其他进行中任务，立即把状态点切回 idle，不等终端延迟上报
    private func clearWorkingBadgeIfIdle(botId: String) {
        guard !tasks.contains(where: { $0.botId == botId && $0.status.isPending }) else { return }
        if botStatuses[botId]?.state == .working {
            botStatuses[botId] = BotRuntimeStatus(state: .idle)
        }
        if let bot = bots.first(where: { $0.id == botId }) {
            Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
        }
    }

    // MARK: - 快捷输出动作

    func copyText(_ text: String) {
        captureService.copyText(text)
    }

    func pasteBackToLastApp(_ text: String) {
        captureService.pasteBackToLastApp(text)
    }

    func openAttachInTerminal(for bot: Bot) {
        captureService.openTerminal(running: runtime.attachShellCommand(for: bot))
    }
}

private struct TaskTimeoutError: LocalizedError {
    var errorDescription: String? {
        "等待结果超过 \(Int(ResultWatcher.resultTimeoutSeconds / 60)) 分钟，任务已标记为失败（可打开终端查看会话）"
    }
}
