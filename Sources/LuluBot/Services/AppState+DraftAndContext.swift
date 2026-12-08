import AppKit
import LuluBotClient
import LuluBotCore
import Foundation

// MARK: - 输入草稿、内联 `@` 胶囊与桌面上下文采集

extension AppState {
    /// 兼容主窗口/深链访问当前选中 Bot 的纯文本草稿
    var draftPrompt: String {
        get { draft(for: selectedBot?.id).segments.plainText }
        set { setDraftPlainText(newValue, for: selectedBot?.id) }
    }

    func draft(for botId: String?) -> ComposerDraft {
        guard let botId else { return ComposerDraft() }
        return drafts.draft(for: botId)
    }

    func setDraftPlainText(_ text: String, for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        drafts.setPlainText(text, for: id)
    }

    /// 编辑器打字或 Backspace 删除后回写片段
    func syncDraftFromEditor(_ segments: [MessageSegment], for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        drafts.syncFromEditor(segments, for: id)
    }

    /// 在末尾插入纯文本触发符
    func appendTextTrigger(_ text: String, for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        drafts.appendTextTrigger(text, for: id)
    }

    /// 移除末尾正在输入的 `@query`（在执行框选截图/日程/提醒等上下文采集前调用）
    func removeActiveMentionQuery(for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        drafts.removeActiveMentionQuery(for: id)
    }

    /// 插入原子化内联 `@` 胶囊（同 contextKey 已存在时原地替换，避免重复叠加）
    func insertInlineToken(_ token: InlineToken, replacingActiveQuery: Bool = false, for botId: String?) {
        guard let id = botId ?? selectedBot?.id else { return }
        drafts.insertInlineToken(token, replacingActiveQuery: replacingActiveQuery, for: id)
    }

    /// 将历史消息（Bot 回复或用户发言）作为引用胶囊插入当前会话草稿并聚焦输入框
    func quoteMessage(
        taskId: String,
        source: QuotedMessage.Source = .reply,
        followUpId: String? = nil,
        text: String,
        for botId: String? = nil
    ) {
        guard let id = botId ?? selectedBot?.id,
              drafts.quoteMessage(taskId: taskId, source: source, followUpId: followUpId, text: text, for: id) else {
            return
        }
        bumpFocus(for: id)
    }

    func contextEnvelope(for botId: String?) -> ContextEnvelope {
        guard let botId else { return ContextEnvelope() }
        return drafts.context(for: botId)
    }

    func updateContext(for botId: String?, _ mutate: (inout ContextEnvelope) -> Void) {
        guard let id = botId ?? selectedBot?.id else { return }
        drafts.updateContext(for: id, mutate)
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

    // MARK: - `@` 能力目录与桌面上下文采集

    /// @ 菜单目录（与 iOS 共用 `EngineMirror.mentionCatalog`）；Mac 用本机扫描到的 Bot 专属技能
    func buildMentionCatalog(for target: ChatTarget?) -> [MentionItem] {
        mirror.mentionCatalog(for: target, botSkills: target?.bot.flatMap { cachedSkillsByBot[$0.id] })
    }

    func buildMentionCatalog(for targetBot: Bot? = nil) -> [MentionItem] {
        buildMentionCatalog(for: (targetBot ?? selectedBot).map(ChatTarget.bot))
    }

    /// 通过原生系统文件选择器添加文件、图片或目录到当前对话输入框
    func chooseFilesToAttach(for botId: String? = nil) {
        let resolvedBotId = botId ?? selectedBot?.id
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("添加", "Add")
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
                statusBanner = L("未检测到选中内容", "No selected content detected")
            }
        }
    }

    /// 划词浮条异步读取前台应用选区（优先多路 AX，必要时经「拷贝菜单启用门控」无感快照回退）
    func captureSelectionForPopup(for app: NSRunningApplication) async -> ContextEnvelope? {
        await captureService.captureSelectionForPopup(
            for: app,
            allowClipboardFallback: effectiveFeatures.clipboardFallback.isActive
        )
    }

    /// 划词浮条一键直发：把选中原文直接作为 prompt 投递（完整上下文仍附在 context.json），不覆盖该会话输入框里已有草稿
    func dispatchSelectionDirectly(_ captured: ContextEnvelope, to target: ChatTarget) {
        guard let text = captured.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        let directPrompt = SelectionCapturePolicy.directDispatchPrompt(for: text)
        let token = makeSelectionToken(from: captured, text: text)
        let segments: [MessageSegment] = [.token(token)]
        switch target {
        case .bot(let bot):
            send(.dispatchUserMessage(bot, prompt: directPrompt, displayPrompt: "", segments: segments, context: captured))
        case .group(let group):
            send(.postGroupMessage(groupId: group.id, prompt: directPrompt, segments: segments, context: captured))
        }
    }

    /// 划词浮条「补充指令」：切到目标会话并把选区胶囊填入输入框，聚焦等待用户输入补充说明
    func prepareSelectionForCompose(_ captured: ContextEnvelope, target: ChatTarget?) {
        if let target {
            focusConversation(for: target.id)
        }
        let targetId = target?.id ?? selectedTarget?.id
        applyCapturedSelection(captured, for: targetId)
        bumpFocus(for: targetId)
    }

    private func makeSelectionToken(from captured: ContextEnvelope, text: String) -> InlineToken {
        let source = captured.appName.map { L("\($0) 选中", "\($0) Selection") } ?? L("选中文本", "Selected Text")
        return InlineToken(
            kind: .selection,
            title: L("\(source) (\(text.count)字)", "\(source) (\(text.count) chars)"),
            symbol: "text.quote",
            detail: String(text.prefix(1200)),
            contextKey: "selection"
        )
    }

    @discardableResult
    private func applyCapturedSelection(_ captured: ContextEnvelope, for botId: String? = nil) -> Bool {
        let resolvedBotId = botId ?? selectedBot?.id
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
        insertInlineToken(makeSelectionToken(from: captured, text: text), for: resolvedBotId)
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
                    title: L("框选截图", "Screenshot"),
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
            statusBanner = L("剪贴板为空", "Clipboard is empty")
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
            applyCapturedSelection(ContextEnvelope(selectedText: text))
        }
        if !filePaths.isEmpty {
            addDroppedURLs(filePaths.map { URL(fileURLWithPath: $0) })
        }
    }
}
