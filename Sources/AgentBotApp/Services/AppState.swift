import AppKit
import AgentBotCore
import Foundation
import Observation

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
    /// 唤起快捷键注册失败（被系统或其他 App 占用）
    var isQuickEntryHotKeyUnavailable = false

    var quickEntryHotKey: HotKeyCombo {
        featureSettings.quickEntryHotKey ?? HotKeyManager.quickEntry
    }

    func updateQuickEntryHotKey(_ combo: HotKeyCombo?) {
        var updated = featureSettings
        updated.quickEntryHotKey = combo
        updateFeatureSettings(updated)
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
    var sharedSkills: [String] = []

    var draftsByBot: [String: String] = [:]
    var contextsByBot: [String: ContextEnvelope] = [:]
    var isCapturingContext: Bool = false
    var isCapturingScreenshot: Bool = false
    var isDispatching: Bool = false
    var statusBanner: String?

    var featureSettings = FeatureSettings()
    var onPresentResult: ((DispatchTask) -> Void)?
    var panelFocusRevision: Int = 0
    var focusRevisionsByBot: [String: Int] = [:]
    var moreMenuToggleRevision: Int = 0
    var moreMenuToggleByBot: [String: Int] = [:]
    var botInfoToggleRevision: Int = 0

    /// 兼容主窗口/深链访问当前选中 Bot 的草稿与上下文
    var draftPrompt: String {
        get {
            guard let id = selectedBot?.id else { return "" }
            return draftsByBot[id] ?? ""
        }
        set {
            guard let id = selectedBot?.id else { return }
            draftsByBot[id] = newValue
        }
    }

    var currentContext: ContextEnvelope {
        get {
            guard let id = selectedBot?.id else { return ContextEnvelope() }
            return contextsByBot[id] ?? ContextEnvelope()
        }
        set {
            guard let id = selectedBot?.id else { return }
            contextsByBot[id] = newValue
        }
    }

    func draftText(for botId: String?) -> String {
        guard let botId else { return "" }
        return draftsByBot[botId] ?? ""
    }

    func setDraftText(_ text: String, for botId: String?) {
        guard let botId else { return }
        if draftsByBot[botId] != text { draftsByBot[botId] = text }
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
    /// 已投递任务的上下文缓存（读自 inbox/context.json，不参与界面观察）
    @ObservationIgnored private var taskContextCache: [String: ContextEnvelope] = [:]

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

    /// 指定 Bot 的最近对话记录（供主窗口与独立 Bot 窗口各自独立渲染）
    func tasks(for botId: String) -> [DispatchTask] {
        Array(tasks.filter { $0.botId == botId }.prefix(Self.visibleHistoryLimit).reversed())
    }

    /// Bot 最近一条任务（侧边栏预览用）
    func latestTask(for botId: String) -> DispatchTask? {
        tasks.first { $0.botId == botId }
    }

    /// 任务投递时附带的上下文
    func context(for task: DispatchTask) -> ContextEnvelope? {
        if let cached = taskContextCache[task.id] { return cached }
        guard let loaded = task.loadContext() else { return nil }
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
        if bots != nextBots { bots = nextBots }
        let nextAgents = store.loadAgents()
        if agents != nextAgents { agents = nextAgents }
        let nextTasks = store.loadTasks()
        if tasks != nextTasks { tasks = nextTasks }
        let nextQuestions = store.loadQuestions()
        if questions != nextQuestions { questions = nextQuestions }
        let nextSkills = store.listSharedSkills()
        if sharedSkills != nextSkills { sharedSkills = nextSkills }
        let nextSettings = store.loadFeatureSettings()
        if featureSettings != nextSettings { featureSettings = nextSettings }
        if selectedBotId == nil || !bots.contains(where: { $0.id == selectedBotId }) {
            selectedBotId = bots.first?.id
        }
    }

    func updateFeatureSettings(_ settings: FeatureSettings) {
        featureSettings = settings
        try? store.saveFeatureSettings(settings)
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
        var builtinTools = ["memory"]
        if featureSettings.enableReminders { builtinTools.append("reminders") }
        if featureSettings.enableCalendar { builtinTools.append("calendar") }
        if featureSettings.enableNotes { builtinTools.append("notes") }
        if featureSettings.enableShortcuts { builtinTools.append("shortcuts") }
        return MentionParser.buildCatalog(
            features: effectiveFeatures,
            skills: store.discoverAvailableSkills(for: activeBot),
            tools: builtinTools + (activeBot?.enabledMCPs ?? []),
            bots: bots.filter { $0.id != activeBot?.id }.map { ($0.name, $0.summary) }
        )
    }

    /// 所有可高亮的内联 `@名称`（技能、工具、Bot）
    var knownMentionNames: [String] {
        let allBots = bots.map(\.name)
        let catalogNames = buildMentionCatalog().compactMap(\.referenceName)
        return Array(Set(allBots + catalogNames))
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

    /// 手动附加 Apple 提醒事项中未完成的待办作为上下文
    func attachPendingReminders(for botId: String? = nil) {
        guard featureSettings.enableReminders else {
            statusBanner = "已在设置中关闭「提醒事项」"
            return
        }
        statusBanner = nil
        let resolvedBotId = botId ?? selectedBot?.id
        Task {
            do {
                let text = try await systemService.listReminders(listName: nil, includeCompleted: false, query: nil)
                permissions.refresh()
                attachGeneratedContext(title: "待办提醒", filePrefix: "reminders", content: "# Apple 提醒事项（未完成）\n\n\(text)\n", for: resolvedBotId)
            } catch {
                permissions.refresh()
                statusBanner = error.localizedDescription
            }
        }
    }

    /// 手动附加 Apple 日历今明两天的日程作为上下文
    func attachUpcomingCalendarEvents(for botId: String? = nil) {
        guard featureSettings.enableCalendar else {
            statusBanner = "已在设置中关闭「日历」"
            return
        }
        statusBanner = nil
        let resolvedBotId = botId ?? selectedBot?.id
        Task {
            do {
                let text = try await systemService.listCalendarEvents(startDateString: "today", endDateString: "tomorrow", calendarName: nil)
                permissions.refresh()
                attachGeneratedContext(title: "近期日程", filePrefix: "calendar", content: "# Apple 日历（今明两天）\n\n\(text)\n", for: resolvedBotId)
            } catch {
                permissions.refresh()
                statusBanner = error.localizedDescription
            }
        }
    }

    private func attachGeneratedContext(title: String, filePrefix: String, content: String, for botId: String? = nil) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-\(filePrefix)-\(UUID().uuidString.prefix(6)).md")
        do {
            try content.write(to: tempURL, atomically: true, encoding: .utf8)
            appendAttachments([
                ContextAttachment(kind: .file, displayName: title, pathOrURL: tempURL.path, isTemporary: true)
            ], for: botId)
        } catch {
            statusBanner = "附加「\(title)」失败：\(error.localizedDescription)"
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
                statusBanner = "未检测到当前选中文字（请先在其他 App 选中文字后再试）"
            }
        }
    }

    @discardableResult
    private func applyCapturedSelection(_ captured: ContextEnvelope, for botId: String? = nil) -> Bool {
        guard let text = captured.selectedText, !text.isEmpty else { return false }
        updateContext(for: botId) { env in
            env.appName = captured.appName
            env.bundleIdentifier = captured.bundleIdentifier
            env.windowTitle = captured.windowTitle
            env.selectedText = text
        }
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

    private func appendAttachments(_ items: [ContextAttachment], for botId: String? = nil) {
        updateContext(for: botId) { env in
            for item in items where !env.attachments.contains(where: { $0.pathOrURL == item.pathOrURL }) {
                env.attachments.append(item)
            }
        }
    }

    func prepareContextFromService(selectedText: String?, filePaths: [String]) {
        statusBanner = nil
        if let text = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            updateContext(for: nil) { $0.selectedText = text }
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
        let rawDraft = draftText(for: bot.id)
        let prompt = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let envelope = contextEnvelope(for: bot.id)
        guard !prompt.isEmpty || envelope.hasPayload else {
            statusBanner = "请输入指令或附加内容"
            return
        }

        let inlineMentions = MentionParser.extractMentions(in: prompt, catalog: buildMentionCatalog(for: bot))
        let prefixes = inlineMentions.compactMap { item -> String? in
            guard let ref = item.referenceName else { return nil }
            switch item.category {
            case .skill: return "使用技能 \(ref)"
            case .tool: return "使用工具 \(ref)"
            case .bot: return "与 Bot「\(ref)」协作（send_message）"
            case .context: return nil
            }
        }
        let basePrompt = prompt.isEmpty ? "请分析附带的上下文内容并给出简明结论。" : prompt
        let effectivePrompt = prefixes.isEmpty ? basePrompt : "[\(prefixes.joined(separator: "、"))] \(basePrompt)"

        isDispatching = true
        statusBanner = nil
        do {
            let task = try store.writeInboxBundle(
                for: bot,
                prompt: effectivePrompt,
                displayPrompt: prompt,
                context: envelope
            )
            draftsByBot[bot.id] = ""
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
