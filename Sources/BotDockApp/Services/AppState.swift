import AppKit
import BotDockCore
import Foundation
import Observation

/// 全局状态协调器：只持有视图所需状态并编排 BotStore、ContextCaptureService 与 SessionRuntime
@MainActor
@Observable
final class AppState {
    static let creatableEngines: Set<AgentEngine> = [.agy]
    /// 聊天窗口中每个 Bot 展示的最近消息条数
    private static let visibleHistoryLimit = 50

    let store: BotStore
    let captureService: ContextCaptureService
    let permissions = PermissionCenter()

    private let herdrRuntime: HerdrCoreRuntime
    private let fallbackRuntime: LocalFallbackRuntime
    private let resultWatcher = ResultWatcher()

    var bots: [Bot] = []
    var selectedBotId: String?
    var botStates: [String: BotRuntimeState] = [:]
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
    var deepSeekConfig = DeepSeekToolsConfig()
    var onPresentResult: ((DispatchTask) -> Void)?
    var panelFocusRevision: Int = 0
    /// 已投递任务的上下文缓存（读自 inbox/context.json，不参与界面观察）
    @ObservationIgnored private var taskContextCache: [String: ContextEnvelope] = [:]

    // MARK: - 派生状态

    var effectiveFeatures: EffectiveFeatures {
        EffectiveFeatures.evaluate(
            settings: featureSettings,
            prerequisites: FeaturePrerequisites(
                hasDeepSeekAPIKey: deepSeekConfig.isConfigured,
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

    var activeRuntime: any SessionRuntime {
        herdrRuntime.isAvailable() ? herdrRuntime : fallbackRuntime
    }

    var isHerdrAvailable: Bool { herdrRuntime.isAvailable() }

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
        captureService: ContextCaptureService = ContextCaptureService(),
        herdrRuntime: HerdrCoreRuntime = HerdrCoreRuntime(),
        fallbackRuntime: LocalFallbackRuntime = LocalFallbackRuntime()
    ) {
        self.store = store
        self.captureService = captureService
        self.herdrRuntime = herdrRuntime
        self.fallbackRuntime = fallbackRuntime

        try? store.bootstrap()
        reloadFromStore()
        if bots.isEmpty {
            let starter = Bot(
                name: "Assistant",
                engine: .agy,
                workspacePath: store.defaultWorkspaceURL(forBotName: "assistant").path,
                memoryNamespace: "bot-assistant"
            )
            try? createBot(starter)
        }
        selectedBotId = bots.first?.id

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
        tasks = store.loadTasks()
        sharedSkills = store.listSharedSkills()
        featureSettings = store.loadFeatureSettings()
        deepSeekConfig = store.loadDeepSeekConfig()
        if selectedBotId == nil || !bots.contains(where: { $0.id == selectedBotId }) {
            selectedBotId = bots.first?.id
        }
    }

    func updateFeatureSettings(_ settings: FeatureSettings) {
        featureSettings = settings
        try? store.saveFeatureSettings(settings)
    }

    func updateDeepSeekConfig(_ config: DeepSeekToolsConfig) {
        deepSeekConfig = config
        try? store.saveDeepSeekConfig(config)
    }

    // MARK: - Bot 生命周期

    func createBot(_ bot: Bot) throws {
        try WorkspaceProvisioner.prepareWorkspace(
            for: bot,
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL
        )
        try store.upsertBot(bot)
        reloadFromStore()
        selectedBotId = bot.id
    }

    func updateBot(_ bot: Bot) {
        try? WorkspaceProvisioner.prepareWorkspace(
            for: bot,
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL
        )
        try? store.upsertBot(bot)
        reloadFromStore()
    }

    func deleteBot(_ bot: Bot) {
        try? store.deleteBot(id: bot.id)
        reloadFromStore()
    }

    @discardableResult
    func startConversationalBotCreation(engine: AgentEngine) -> DispatchTask? {
        let draft = store.makeDraftBot(engine: engine)
        do {
            try createBot(draft)
            let task = try store.writeInboxBundle(for: draft, prompt: "对话引导创建 Bot", context: ContextEnvelope())
            deliver(task: task, to: draft, message: WorkspaceProvisioner.formatOnboardingMessage(for: task, bot: draft))
            let running = tasks.first { $0.id == task.id } ?? task
            onPresentResult?(running)
            return running
        } catch {
            statusBanner = "创建失败：\(error.localizedDescription)"
            return nil
        }
    }

    func refreshBotStates() async {
        let runtime = activeRuntime
        for bot in bots {
            botStates[bot.id] = await runtime.queryState(for: bot)
        }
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
            tools: selectedBot?.enabledMCPs ?? []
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
        let dsConfig = deepSeekConfig
        let features = effectiveFeatures
        hidePanel()
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            if let result = await captureService.captureInteractiveRegionWithOCR(
                deepSeekConfig: dsConfig,
                features: features
            ) {
                currentContext.screenshotTempPath = result.path
                currentContext.screenshotOCRText = result.ocrText
            }
            isCapturingScreenshot = false
            showPanel()
        }
    }

    @discardableResult
    func attachFromClipboard(includePlainText: Bool = true) -> Bool {
        statusBanner = nil
        switch captureService.readClipboard(includePlainText: includePlainText) {
        case .items(let items, let ocrImagePath):
            appendAttachments(items)
            if let ocrImagePath, currentContext.screenshotOCRText == nil {
                let dsConfig = deepSeekConfig
                let features = effectiveFeatures
                Task {
                    if let ocr = await captureService.recognizeOCR(
                        imagePath: ocrImagePath,
                        deepSeekConfig: dsConfig,
                        features: features
                    ) {
                        currentContext.screenshotOCRText = ocr
                    }
                }
            }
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
            case .context: return nil
            }
        }
        let basePrompt = prompt.isEmpty ? "请分析附带的上下文内容并给出简明结论。" : prompt
        let effectivePrompt = prefixes.isEmpty ? basePrompt : "[\(prefixes.joined(separator: "、"))] \(basePrompt)"

        isDispatching = true
        statusBanner = nil
        do {
            try WorkspaceProvisioner.prepareWorkspace(
                for: bot,
                sharedMCPs: store.loadSharedMCPs(),
                sharedSkillsDir: store.sharedSkillsDirURL
            )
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
            deliver(task: task, to: bot, message: WorkspaceProvisioner.formatDispatchMessage(for: task))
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
        let isOnboardingTurn = bot.isOnboarding && tasks.filter { $0.botId == bot.id }.count == 1
        let message = isOnboardingTurn
            ? WorkspaceProvisioner.formatOnboardingMessage(for: retried, bot: bot)
            : WorkspaceProvisioner.formatDispatchMessage(for: retried)
        deliver(task: retried, to: bot, message: message, watchSince: Date())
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

    private func deliver(task: DispatchTask, to bot: Bot, message: String, watchSince: Date? = nil) {
        var running = task
        running.status = .running
        try? store.upsertTask(running)
        reloadFromStore()
        resultWatcher.watch(running, since: watchSince)

        let runtime = activeRuntime
        Task.detached { [weak self] in
            do {
                try await runtime.ensureSession(for: bot)
                try await runtime.dispatch(task: running, to: bot, message: message)
            } catch {
                await MainActor.run { self?.failTask(running, error: error) }
            }
        }
    }

    private func completeTask(_ task: DispatchTask, resultText: String) {
        if let applied = try? store.applyOnboardingProfile(botId: task.botId) {
            try? WorkspaceProvisioner.prepareWorkspace(
                for: applied,
                sharedMCPs: store.loadSharedMCPs(),
                sharedSkillsDir: store.sharedSkillsDirURL
            )
        }
        var updated = task
        updated.status = .completed
        updated.completedAt = Date()
        updated.resultSummary = resultText
        try? store.upsertTask(updated)
        reloadFromStore()
        onPresentResult?(updated)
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
        captureService.openTerminal(running: activeRuntime.attachShellCommand(for: bot))
    }
}

private struct TaskTimeoutError: LocalizedError {
    var errorDescription: String? {
        "等待结果超过 \(Int(ResultWatcher.resultTimeoutSeconds / 60)) 分钟，任务已标记为失败（可打开终端查看会话）"
    }
}
