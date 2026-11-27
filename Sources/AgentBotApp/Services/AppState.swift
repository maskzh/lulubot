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
        botStatuses[bot.id] ?? .offline
    }
    var tasks: [DispatchTask] = []
    var sharedSkills: [String] = []

    var currentContext = ContextEnvelope()
    var attachedMentions: [MentionItem] = []
    var draftPrompt: String = ""
    var isCapturingContext: Bool = false
    var isCapturingScreenshot: Bool = false
    var isDispatching: Bool = false
    var statusBanner: String?

    var featureSettings = FeatureSettings()
    var onPresentResult: ((DispatchTask) -> Void)?
    var panelFocusRevision: Int = 0
    /// 已投递任务的上下文缓存（读自 inbox/context.json，不参与界面观察）
    @ObservationIgnored private var taskContextCache: [String: ContextEnvelope] = [:]

    // MARK: - 派生状态

    var effectiveFeatures: EffectiveFeatures {
        EffectiveFeatures.evaluate(
            settings: featureSettings,
            prerequisites: FeaturePrerequisites(
                hasAccessibilityPermission: permissions.isGranted(.accessibility),
                hasScreenRecordingPermission: permissions.isGranted(.screenRecording)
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
        return Array(tasks.filter { $0.botId == botId }.prefix(Self.visibleHistoryLimit).reversed())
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
        // herdr 中 AgentBot 终端的状态变化
        eventsProcess = runtime.followEvents { [weak self] name in
            Task { @MainActor in await self?.refreshBotStates(terminalName: name) }
        }

        resultWatcher.start(
            onResultReady: { [weak self] task, text in self?.completeTask(task, resultText: text) },
            onTimeout: { [weak self] task in self?.failTask(task, error: TaskTimeoutError()) }
        )
        for task in tasks where task.status.isPending {
            resultWatcher.watch(task)
        }
    }

    func reloadFromStore() {
        bots = store.loadBots()
        agents = store.loadAgents()
        tasks = store.loadTasks()
        questions = store.loadQuestions()
        sharedSkills = store.listSharedSkills()
        featureSettings = store.loadFeatureSettings()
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

    /// 刷新 Bot 状态；给定终端名时只刷新对应 Bot
    func refreshBotStates(terminalName: String? = nil) async {
        let targets = terminalName.map { name in bots.filter { $0.herdrSessionName == name } } ?? bots
        for bot in targets.isEmpty ? bots : targets {
            let status = await runtime.queryStatus(for: bot)
            if botStatuses[bot.id] != status { botStatuses[bot.id] = status }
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

    func buildMentionCatalog() -> [MentionItem] {
        MentionParser.buildCatalog(
            features: effectiveFeatures,
            skills: store.discoverAvailableSkills(for: selectedBot),
            tools: ["memory"] + (selectedBot?.enabledMCPs ?? []),
            bots: bots.filter { $0.id != selectedBot?.id }.map { ($0.name, $0.summary) }
        )
    }

    func attachMentionReference(_ item: MentionItem) {
        if !attachedMentions.contains(where: { $0.id == item.id }) {
            attachedMentions.append(item)
        }
    }

    func removeMentionReference(id: String) {
        attachedMentions.removeAll { $0.id == id }
    }

    func beginQuickEntry() {
        statusBanner = nil
        isCapturingContext = effectiveFeatures.selectionCapture.isActive
    }

    func prepareQuickEntryContextAsync() async {
        defer { isCapturingContext = false }
        permissions.refresh()
        let captured = await captureService.captureSelection(features: effectiveFeatures)
        applyCapturedSelection(captured)
    }

    func captureSelectionManually() {
        guard effectiveFeatures.selectionCapture.isActive else {
            permissions.request(.accessibility)
            return
        }
        isCapturingContext = true
        statusBanner = nil
        let features = effectiveFeatures
        Task {
            let captured = await captureService.captureSelection(features: features)
            isCapturingContext = false
            if !applyCapturedSelection(captured) {
                statusBanner = "未检测到当前选中文字（请先在其他 App 选中文字后再试）"
            }
        }
    }

    @discardableResult
    private func applyCapturedSelection(_ captured: ContextEnvelope) -> Bool {
        guard let text = captured.selectedText, !text.isEmpty else { return false }
        currentContext.appName = captured.appName
        currentContext.bundleIdentifier = captured.bundleIdentifier
        currentContext.windowTitle = captured.windowTitle
        currentContext.selectedText = text
        return true
    }

    func captureRegionScreenshot(hidePanel: @escaping () -> Void, showPanel: @escaping () -> Void) {
        guard effectiveFeatures.screenshot.isActive else {
            permissions.request(.screenRecording)
            return
        }
        isCapturingScreenshot = true
        statusBanner = nil
        hidePanel()
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            if let path = await captureService.captureInteractiveRegion() {
                currentContext.screenshotTempPath = path
            }
            isCapturingScreenshot = false
            showPanel()
        }
    }

    @discardableResult
    func attachFromClipboard(includePlainText: Bool = true) -> Bool {
        statusBanner = nil
        switch captureService.readClipboard(includePlainText: includePlainText) {
        case .items(let items):
            appendAttachments(items)
            return true
        case .empty:
            statusBanner = "剪贴板为空"
            return false
        case .failure(let message):
            statusBanner = message
            return false
        }
    }

    func addDroppedURLs(_ urls: [URL]) {
        appendAttachments(captureService.attachments(from: urls))
    }

    private func appendAttachments(_ items: [ContextAttachment]) {
        for item in items where !currentContext.attachments.contains(where: { $0.pathOrURL == item.pathOrURL }) {
            currentContext.attachments.append(item)
        }
    }

    func prepareContextFromService(selectedText: String?, filePaths: [String]) {
        statusBanner = nil
        if let text = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            currentContext.selectedText = text
        }
        if !filePaths.isEmpty {
            addDroppedURLs(filePaths.map { URL(fileURLWithPath: $0) })
        }
    }

    // MARK: - 任务投递与回写

    func dispatchDraft() {
        guard let bot = selectedBot else {
            statusBanner = "请先创建一个 Bot"
            return
        }
        let prompt = draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || currentContext.hasPayload || !attachedMentions.isEmpty else {
            statusBanner = "请输入指令或附加内容"
            return
        }

        let prefixes = attachedMentions.compactMap { item -> String? in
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
                context: currentContext
            )
            draftPrompt = ""
            attachedMentions = []
            currentContext = ContextEnvelope()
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
    }

    private func deliver(task: DispatchTask, to bot: Bot, watchSince: Date? = nil) {
        var running = task
        running.status = .running
        try? store.upsertTask(running)
        reloadFromStore()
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
        onPresentResult?(updated)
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
