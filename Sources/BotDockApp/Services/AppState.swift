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
    var isCapturingAX: Bool = false
    var isCapturingScreenshot: Bool = false
    var isDispatching: Bool = false
    var statusBanner: String?

    /// 当前弹窗展示的最新结果任务
    var activeResultTask: DispatchTask?
    var onPresentResult: ((DispatchTask) -> Void)?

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
        resultWatcher.start { [weak self] task, resultText in
            self?.handleTaskResult(task: task, resultText: resultText)
        }
    }

    private func bootstrapData() {
        try? store.bootstrap()
        reloadFromStore()
        // 首次启动时创建一个默认私人助理 Bot，开箱即用
        if bots.isEmpty {
            let defaultPath = store.defaultWorkspaceURL(forBotName: "assistant").path
            let starter = Bot(
                name: "Assistant",
                engine: .claudeCode,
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
        if selectedBotId == nil || !bots.contains(where: { $0.id == selectedBotId }) {
            selectedBotId = bots.first?.id
        }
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

    /// 浮窗呼出时瞬时采集 L1 上下文
    func prepareQuickEntryContext() {
        statusBanner = nil
        currentContext = captureService.captureImmediateL1()
        contextSelection = ContextSelection(
            includeAppMetadata: currentContext.appName != nil,
            includeSelectedText: !(currentContext.selectedText?.isEmpty ?? true),
            includeBrowserURL: currentContext.browserURL != nil,
            includeSelectedFiles: !currentContext.selectedFilePaths.isEmpty,
            includeAXTree: false,
            includeScreenshot: false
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
        Task {
            let path = await captureService.captureScreenshotForCurrentTarget()
            isCapturingScreenshot = false
            if let path {
                currentContext.screenshotTempPath = path
                contextSelection.includeScreenshot = true
            } else {
                statusBanner = "窗口截图失败，请确认已授予「屏幕录制」权限"
            }
        }
    }

    // MARK: - 投递与结果处理

    func dispatchDraft(onAccepted: @escaping () -> Void) {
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
            var task = try store.writeInboxBundle(for: bot, prompt: effectivePrompt, context: filteredContext)
            task.status = .running
            try store.upsertTask(task)
            reloadFromStore()
            resultWatcher.watch(task)

            let message = adapter.formatDispatchMessage(for: task)
            let launchCmd = adapter.interactiveLaunchCommand(for: bot)
            let oneShotCmd = adapter.oneShotCommand(for: bot, message: message)
            let runtime = activeRuntime

            draftPrompt = ""
            isDispatching = false
            // 立刻收起浮窗，后台异步投递，不阻塞用户当前工作流
            onAccepted()

            Task.detached { [weak self] in
                do {
                    try await runtime.ensureSession(for: bot, launchCommand: launchCmd)
                    try await runtime.dispatch(task: task, to: bot, message: message, oneShotCommand: oneShotCmd)
                } catch {
                    await MainActor.run {
                        self?.handleTaskFailure(task: task, error: error)
                    }
                }
            }
        } catch {
            isDispatching = false
            statusBanner = "投递失败：\(error.localizedDescription)"
        }
    }

    private func handleTaskResult(task: DispatchTask, resultText: String) {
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
