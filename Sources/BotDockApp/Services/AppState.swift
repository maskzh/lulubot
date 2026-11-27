import AppKit
import BotDockCore
import Foundation
import Observation

/// 全局应用状态中心：串联 Bot 管理、上下文采集、任务投递与结果回显
@MainActor
@Observable
final class AppState {
    let store: BotStore
    let captureService: ContextCaptureService
    private let herdrRuntime: HerdrCoreRuntime
    private let fallbackRuntime: LocalFallbackRuntime
    private let resultWatcher: ResultWatcher
    private let audioRecorder = AudioRecorder()

    var bots: [Bot] = []
    var selectedBotId: String?
    var botStates: [String: BotRuntimeState] = [:]
    var tasks: [DispatchTask] = []
    var sharedMCPs: [SharedMCPServer] = []
    var sharedSkills: [String] = []

    /// 当前浮窗采集到的系统上下文与用户勾选项
    var currentContext: ContextEnvelope = ContextEnvelope()
    var contextSelection: ContextSelection = ContextSelection()
    var draftPrompt: String = ""
    /// 当前采集目标是浏览器但尚未获得自动化授权时，记录其 bundle id（浮层显示授权入口）
    var automationPendingBundleId: String?
    /// 浮窗已显示、L1 上下文仍在采集中
    var isCapturingContext: Bool = false
    var isCapturingAX: Bool = false
    var isCapturingScreenshot: Bool = false
    var isRecordingVoice: Bool = false
    var isTranscribingVoice: Bool = false
    var isDispatching: Bool = false
    var statusBanner: String?

    /// 用户功能开关与外部工具配置
    var featureSettings: FeatureSettings = FeatureSettings()
    var deepSeekConfig: DeepSeekToolsConfig = DeepSeekToolsConfig()
    /// 系统权限状态中心（引导与设置页共用，状态变化自动驱动功能门控）
    let permissions = PermissionCenter()

    var prerequisites: FeaturePrerequisites {
        FeaturePrerequisites(
            hasDeepSeekAPIKey: deepSeekConfig.isConfigured,
            hasAccessibilityPermission: permissions.isGranted(.accessibility),
            hasScreenRecordingPermission: permissions.isGranted(.screenRecording)
        )
    }

    var effectiveFeatures: EffectiveFeatures {
        EffectiveFeatures.evaluate(settings: featureSettings, prerequisites: prerequisites)
    }

    /// 当前弹窗展示的最新结果任务
    var activeResultTask: DispatchTask?
    var onPresentResult: ((DispatchTask) -> Void)?
    /// 统一聊天浮层是否展开展示当前 Bot 的消息记录
    var isShowingThread: Bool = false
    /// 聊天浮层每次唤起时递增，驱动输入框聚焦
    var panelFocusRevision: Int = 0

    /// 当前选中 Bot 最近的对话任务（按时间正序，便于气泡列表从上到下渲染）
    var currentBotTasks: [DispatchTask] {
        guard let botId = selectedBot?.id else { return [] }
        return Array(tasks.filter { $0.botId == botId }.prefix(8).reversed())
    }

    var activeRuntime: any SessionRuntime {
        herdrRuntime.isAvailable() ? herdrRuntime : fallbackRuntime
    }

    var isHerdrAvailable: Bool {
        herdrRuntime.isAvailable()
    }

    var activeTaskCount: Int {
        tasks.filter { $0.status == .running || $0.status == .queued }.count
    }

    var selectedBot: Bot? {
        bots.first { $0.id == selectedBotId } ?? bots.first
    }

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
        self.resultWatcher = ResultWatcher()

        bootstrapData()
        resultWatcher.start(
            onResultReady: { [weak self] task, resultText in
                self?.handleTaskResult(task: task, resultText: resultText)
            },
            onTimeout: { [weak self] task in
                self?.handleTaskFailure(task: task, error: TaskTimeoutError())
            }
        )
        // 重启后继续监听上次未完成的任务（herdr 会话可能仍在执行）
        for task in tasks where task.status == .running || task.status == .queued {
            resultWatcher.watch(task)
        }
    }

    private func bootstrapData() {
        try? store.bootstrap()
        reloadFromStore()
        // 首次启动时创建一个默认 agy 助理 Bot，开箱即用
        if bots.isEmpty {
            let defaultPath = store.defaultWorkspaceURL(forBotName: "assistant").path
            let starter = Bot(
                name: "Assistant",
                engine: .agy,
                workspacePath: defaultPath,
                memoryNamespace: "bot-assistant"
            )
            try? createBot(starter)
        }
        selectedBotId = bots.first?.id
    }

    func reloadFromStore() {
        bots = store.loadBots()
        tasks = store.loadTasks()
        sharedMCPs = store.loadSharedMCPs()
        sharedSkills = store.listSharedSkills()
        featureSettings = store.loadFeatureSettings()
        deepSeekConfig = DeepSeekToolsConfig.load(from: store.rootURL)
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

    func refreshPermissions() {
        permissions.refresh()
    }

    // MARK: - Bot 管理

    func createBot(_ bot: Bot) throws {
        let adapter = AgentAdapterRegistry.adapter(for: bot.engine)
        try adapter.prepareWorkspace(
            for: bot,
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL,
            fileManager: .default
        )
        try store.upsertBot(bot)
        reloadFromStore()
        selectedBotId = bot.id
    }

    /// 更新 Bot 名称、简介或共享技能开关，并同步刷新工作区配置
    func updateBot(_ bot: Bot) {
        let adapter = AgentAdapterRegistry.adapter(for: bot.engine)
        try? adapter.prepareWorkspace(
            for: bot,
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL,
            fileManager: .default
        )
        try? store.upsertBot(bot)
        reloadFromStore()
    }

    /// 当前开放对话式创建的引擎（目前只聚焦 agy）
    static let creatableEngines: Set<AgentEngine> = [.agy]

    /// 对话式创建 Bot：只确定引擎，随后由 agent 主导对话完成命名与职责设定
    @discardableResult
    func startConversationalBotCreation(engine: AgentEngine) -> DispatchTask? {
        let draft = store.makeDraftBot(engine: engine)
        do {
            try createBot(draft)
            let task = try store.writeInboxBundle(for: draft, prompt: "对话引导创建 Bot", context: ContextEnvelope())
            let message = AgentAdapterRegistry.adapter(for: engine).formatOnboardingMessage(for: task, bot: draft)
            deliver(task: task, to: draft, message: message)
            // 立即弹出结果浮层的等待态，agent 的第一个问题写回后自动刷新
            let running = tasks.first { $0.id == task.id } ?? task
            onPresentResult?(running)
            return running
        } catch {
            statusBanner = "创建失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 本机是否能找到该引擎的 CLI（GUI 进程 PATH 很短，按常见安装位置探测）
    func isAgentCLIInstalled(_ engine: AgentEngine) -> Bool {
        let name = engine.executableName
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.local/share/mise/shims"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return dirs.contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(name)") }
    }

    /// 内置 herdr-core 的版本号（未内置时为 nil）
    var bundledHerdrCoreVersion: String? {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Herdr Core.app/Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plist) else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }

    func deleteBot(_ bot: Bot) {
        try? store.deleteBot(id: bot.id)
        reloadFromStore()
    }

    func refreshBotStates() async {
        let runtime = activeRuntime
        for bot in bots {
            botStates[bot.id] = await runtime.queryState(for: bot)
        }
    }

    // MARK: - 上下文采集

    /// 浮窗上屏前的占位状态：先显示目标 App 名，采集完成后再补全
    func beginQuickEntry() {
        statusBanner = nil
        let target = captureService.resolveTargetApp()
        currentContext = ContextEnvelope(appName: target?.localizedName, bundleIdentifier: target?.bundleIdentifier)
        contextSelection = ContextSelection(includeAppMetadata: target != nil)
        isCapturingContext = true
    }

    /// 聚焦到指定 Bot 的对话视图（用于结果到达、菜单栏「最近」或设置页发起对话）
    func focusConversation(for botId: String, task: DispatchTask? = nil) {
        selectedBotId = botId
        if let task { activeResultTask = task }
        isShowingThread = true
        statusBanner = nil
    }

    /// 浮窗呼出时按当前已生效的功能开关采集 L1 上下文（需在浮窗取得 key 之前调用，⌘C 回退才会落在目标 App）
    func prepareQuickEntryContext() {
        defer { isCapturingContext = false }
        statusBanner = nil
        refreshPermissions()
        let features = effectiveFeatures
        currentContext = captureService.captureImmediateL1(features: features)
        if features.browserURL.isActive,
           let bundleId = currentContext.bundleIdentifier,
           PermissionCenter.browserBundleIds.contains(bundleId),
           !PermissionCenter.canAutomate(bundleId: bundleId) {
            automationPendingBundleId = bundleId
        } else {
            automationPendingBundleId = nil
        }
        contextSelection = ContextSelection(
            includeAppMetadata: currentContext.appName != nil,
            includeSelectedText: features.selectionCapture.isActive && !(currentContext.selectedText?.isEmpty ?? true),
            includeBrowserURL: features.browserURL.isActive && currentContext.browserURL != nil,
            includeSelectedFiles: features.finderFiles.isActive && !currentContext.selectedFilePaths.isEmpty,
            includeAXTree: false,
            includeScreenshot: false,
            includeAttachments: features.attachments.isActive
        )
    }

    func toggleAXTree() {
        if contextSelection.includeAXTree {
            contextSelection.includeAXTree = false
            return
        }
        if currentContext.axTreeMarkdown != nil {
            contextSelection.includeAXTree = true
            return
        }
        isCapturingAX = true
        let tree = captureService.captureAXTreeForCurrentTarget()
        isCapturingAX = false
        if let tree, !tree.isEmpty {
            currentContext.axTreeMarkdown = tree
            contextSelection.includeAXTree = true
        } else {
            statusBanner = "未读取到窗口结构，请确认已授予「辅助功能」权限"
        }
    }

    func toggleScreenshot() {
        if contextSelection.includeScreenshot {
            contextSelection.includeScreenshot = false
            return
        }
        if currentContext.screenshotTempPath != nil {
            contextSelection.includeScreenshot = true
            return
        }
        isCapturingScreenshot = true
        let dsConfig = deepSeekConfig
        let features = effectiveFeatures
        Task {
            let captured = await captureService.captureScreenshotForCurrentTarget(
                deepSeekConfig: dsConfig,
                features: features
            )
            isCapturingScreenshot = false
            if let captured {
                currentContext.screenshotTempPath = captured.path
                currentContext.screenshotOCRText = captured.ocrText
                contextSelection.includeScreenshot = true
            } else {
                statusBanner = "窗口截图失败，请确认已授予「屏幕录制」权限"
            }
        }
    }

    /// 交互式框选截图（先收起浮窗避免遮挡，截完自动 OCR 并重新弹出浮窗）
    func captureRegionScreenshot(hidePanel: @escaping () -> Void, showPanel: @escaping () -> Void) {
        guard effectiveFeatures.screenshot.isActive else { return }
        isCapturingScreenshot = true
        statusBanner = nil
        let dsConfig = deepSeekConfig
        let features = effectiveFeatures
        hidePanel()
        Task {
            // 留出短暂动画时间确保浮窗完全隐藏
            try? await Task.sleep(nanoseconds: 120_000_000)
            let captured = await captureService.captureInteractiveRegionWithOCR(
                deepSeekConfig: dsConfig,
                features: features
            )
            isCapturingScreenshot = false
            if let captured {
                currentContext.screenshotTempPath = captured.path
                currentContext.screenshotOCRText = captured.ocrText
                contextSelection.includeScreenshot = true
            }
            showPanel()
        }
    }

    /// 切换语音输入：点击开始录音，再次点击停止并调用 DeepSeek /v1/tools/asr 转写填入输入框
    func toggleVoiceRecording() {
        statusBanner = nil
        if isRecordingVoice {
            isRecordingVoice = false
            guard let wavURL = audioRecorder.stopRecording() else { return }
            let config = deepSeekConfig
            guard config.isConfigured else {
                statusBanner = "未配置 DeepSeek API Key，请在环境变量 DEEPSEEK_API_KEY 或 ~/.botdock/deepseek.json 中设置"
                return
            }
            isTranscribingVoice = true
            Task {
                do {
                    let client = DeepSeekToolsClient(config: config)
                    let text = try await client.transcribeAudio(fileURL: wavURL)
                    isTranscribingVoice = false
                    if draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draftPrompt = text
                    } else {
                        draftPrompt += " " + text
                    }
                } catch {
                    isTranscribingVoice = false
                    statusBanner = "语音转写失败：\(error.localizedDescription)"
                }
            }
        } else {
            do {
                try audioRecorder.startRecording()
                isRecordingVoice = true
            } catch {
                statusBanner = error.localizedDescription
            }
        }
    }

    /// 从系统剪贴板导入图片/文件/URL 为附件（图片自动落盘并执行本地 OCR）
    @discardableResult
    func attachFromClipboard() -> Bool {
        let pasteboard = NSPasteboard.general

        // 1. 优先识别剪贴板中的文件 URL
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            addDroppedURLs(urls)
            return true
        }

        // 2. 识别剪贴板中的图片（如系统截图 ⌃⇧⌘4 或复制的图片）
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let pngData = rep.representation(using: .png, properties: [:]) {
            let fileName = "clipboard-\(UUID().uuidString.prefix(6)).png"
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            do {
                try pngData.write(to: tempURL, options: .atomic)
                let attachment = ContextAttachment(
                    kind: .image,
                    displayName: "剪贴板图片",
                    pathOrURL: tempURL.path,
                    isTemporary: true
                )
                currentContext.attachments.append(attachment)
                contextSelection.includeAttachments = true
                // 如果尚未有主截图，同时跑一次 OCR 供纯文本模型参考
                if currentContext.screenshotOCRText == nil {
                    let dsConfig = deepSeekConfig
                    let features = effectiveFeatures
                    Task {
                        if let ocr = await captureService.recognizeOCRWithFallback(
                            imagePath: tempURL.path,
                            deepSeekConfig: dsConfig,
                            features: features
                        ) {
                            currentContext.screenshotOCRText = ocr
                        }
                    }
                }
                return true
            } catch {
                statusBanner = "保存剪贴板图片失败：\(error.localizedDescription)"
                return false
            }
        }

        statusBanner = "剪贴板中没有可附加的图片或文件"
        return false
    }

    /// 处理拖入浮窗的文件/图片/网页链接
    func addDroppedURLs(_ urls: [URL]) {
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff"]
        for url in urls {
            if url.isFileURL {
                let ext = url.pathExtension.lowercased()
                let kind: ContextAttachment.Kind = imageExts.contains(ext) ? .image : .file
                let item = ContextAttachment(
                    kind: kind,
                    displayName: url.lastPathComponent,
                    pathOrURL: url.path,
                    isTemporary: false
                )
                if !currentContext.attachments.contains(where: { $0.pathOrURL == item.pathOrURL }) {
                    currentContext.attachments.append(item)
                }
            } else {
                let item = ContextAttachment(
                    kind: .url,
                    displayName: url.host ?? url.absoluteString,
                    pathOrURL: url.absoluteString,
                    isTemporary: false
                )
                if !currentContext.attachments.contains(where: { $0.pathOrURL == item.pathOrURL }) {
                    currentContext.attachments.append(item)
                }
            }
        }
        if !currentContext.attachments.isEmpty {
            contextSelection.includeAttachments = true
        }
    }

    func removeAttachment(id: String) {
        currentContext.attachments.removeAll { $0.id == id }
    }

    /// 承接 macOS 右键 Services 菜单传入的文本或文件
    func prepareContextFromService(selectedText: String?, filePaths: [String]) {
        prepareQuickEntryContext()
        if let selectedText, !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            currentContext.selectedText = selectedText
            contextSelection.includeSelectedText = true
        }
        if !filePaths.isEmpty {
            let urls = filePaths.map { URL(fileURLWithPath: $0) }
            addDroppedURLs(urls)
        }
    }

    /// 在结果浮层中直接回复同一个 Bot（不影响快速输入浮层的草稿与上下文）
    func sendFollowUp(for previousTask: DispatchTask, prompt: String) {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let bot = bots.first(where: { $0.id == previousTask.botId }) else {
            return
        }
        do {
            let task = try store.writeInboxBundle(for: bot, prompt: cleaned, context: ContextEnvelope())
            deliver(task: task, to: bot, message: AgentAdapterRegistry.adapter(for: bot.engine).formatDispatchMessage(for: task))
        } catch {
            statusBanner = "投递失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 投递与结果处理

    func dispatchDraft(dismissAfterAccept: Bool = true, onAccepted: @escaping () -> Void) {
        guard let bot = selectedBot else {
            statusBanner = "请先创建一个 Bot"
            return
        }
        let prompt = draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredContext = contextSelection.filtered(currentContext)
        guard !prompt.isEmpty || !filteredContext.isEmpty else {
            statusBanner = "请输入指令或至少勾选一项上下文"
            return
        }

        let effectivePrompt = prompt.isEmpty ? "请分析当前界面上下文并给出简明结论。" : prompt
        isDispatching = true
        statusBanner = nil

        do {
            let adapter = AgentAdapterRegistry.adapter(for: bot.engine)
            try adapter.prepareWorkspace(
                for: bot,
                sharedMCPs: store.loadSharedMCPs(),
                sharedSkillsDir: store.sharedSkillsDirURL,
                fileManager: .default
            )
            let task = try store.writeInboxBundle(for: bot, prompt: effectivePrompt, context: filteredContext)
            draftPrompt = ""
            // 已投递的附件/截图/选区清空，避免在同一对话浮层继续追问时重复携带上一轮上下文
            currentContext = ContextEnvelope()
            contextSelection = ContextSelection(
                includeAppMetadata: false,
                includeSelectedText: false,
                includeBrowserURL: false,
                includeSelectedFiles: false,
                includeAXTree: false,
                includeScreenshot: false,
                includeAttachments: false
            )
            isDispatching = false
            if dismissAfterAccept {
                onAccepted()
            } else {
                isShowingThread = true
            }
            deliver(task: task, to: bot, message: adapter.formatDispatchMessage(for: task))
        } catch {
            isDispatching = false
            statusBanner = "投递失败：\(error.localizedDescription)"
        }
    }

    /// 标记任务运行中并在后台把消息投递到 Bot 会话
    private func deliver(task: DispatchTask, to bot: Bot, message: String) {
        var running = task
        running.status = .running
        try? store.upsertTask(running)
        reloadFromStore()
        resultWatcher.watch(running)

        let adapter = AgentAdapterRegistry.adapter(for: bot.engine)
        let launchCmd = adapter.interactiveLaunchCommand(for: bot)
        let oneShotCmd = adapter.oneShotCommand(for: bot, message: message)
        let runtime = activeRuntime
        Task.detached { [weak self] in
            do {
                try await runtime.ensureSession(for: bot, launchCommand: launchCmd)
                try await runtime.dispatch(task: running, to: bot, message: message, oneShotCommand: oneShotCmd)
            } catch {
                await MainActor.run {
                    self?.handleTaskFailure(task: running, error: error)
                }
            }
        }
    }

    private func handleTaskResult(task: DispatchTask, resultText: String) {
        // 对话引导创建中的 Bot：agent 写回 profile.json 后完成创建并刷新指令文件
        if let applied = try? store.applyOnboardingProfile(botId: task.botId) {
            try? AgentAdapterRegistry.adapter(for: applied.engine).prepareWorkspace(
                for: applied,
                sharedMCPs: store.loadSharedMCPs(),
                sharedSkillsDir: store.sharedSkillsDirURL,
                fileManager: .default
            )
        }
        var updated = task
        updated.status = .completed
        updated.completedAt = Date()
        updated.resultSummary = resultText
        try? store.upsertTask(updated)
        reloadFromStore()
        activeResultTask = updated
        onPresentResult?(updated)
    }

    private func handleTaskFailure(task: DispatchTask, error: Error) {
        resultWatcher.stopWatching(taskId: task.id)
        var updated = task
        updated.status = .failed
        updated.completedAt = Date()
        updated.errorMessage = error.localizedDescription
        try? store.upsertTask(updated)
        reloadFromStore()
        activeResultTask = updated
        onPresentResult?(updated)
    }

    // MARK: - 快捷结果操作

    func copyText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// 将结果写入剪贴板并切回上一个外部 App 粘贴
    func pasteBackToLastApp(_ text: String) {
        copyText(text)
        guard let target = captureService.lastExternalApp else { return }
        target.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let src = CGEventSource(stateID: .hidSystemState)
            let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true) // 'v'
            keyDown?.flags = .maskCommand
            let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
            keyUp?.flags = .maskCommand
            keyDown?.post(tap: .cghidEventTap)
            keyUp?.post(tap: .cghidEventTap)
        }
    }

    /// 在系统 Terminal.app 中 attach 到该 Bot 对应的会话
    func openAttachInTerminal(for bot: Bot) {
        let cmd = activeRuntime.attachShellCommand(for: bot)
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(cmd)"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var err: NSDictionary?
            appleScript.executeAndReturnError(&err)
        }
    }
}

/// 任务等待结果超时
private struct TaskTimeoutError: LocalizedError {
    var errorDescription: String? {
        "等待结果超过 \(Int(ResultWatcher.resultTimeoutSeconds / 60)) 分钟，任务已标记为失败（可打开终端查看会话）"
    }
}
