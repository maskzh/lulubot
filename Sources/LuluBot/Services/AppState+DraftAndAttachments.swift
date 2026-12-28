import AppKit
import LuluBotClient
import LuluBotCore
import Foundation

// MARK: - 输入草稿、内联 `@` 胶囊与桌面上下文采集

extension AppState {
    /// 取跨服引用对应的会话（未找到返回 nil）
    func session(for ref: ConversationRef?) -> EngineSession? {
        connection(for: ref)?.session
    }

    /// 兼容主窗口/深链访问当前选中会话的纯文本草稿
    var draftPrompt: String {
        get { draft(for: selectedConversationRef).segments.plainText }
        set { setDraftPlainText(newValue, for: selectedConversationRef) }
    }

    func draft(for ref: ConversationRef?) -> ComposerDraft {
        guard let ref, let session = session(for: ref) else { return ComposerDraft() }
        return session.drafts.draft(for: ref.conversationId)
    }

    func setDraftPlainText(_ text: String, for ref: ConversationRef?) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.setPlainText(text, for: ref.conversationId)
    }

    /// 编辑器打字或 Backspace 删除后回写片段
    func syncDraftFromEditor(_ segments: [MessageSegment], for ref: ConversationRef?) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.syncFromEditor(segments, for: ref.conversationId)
    }

    /// 编辑器上报的当前活跃 `@` 查询（按光标位置与 IME 组字态实时维护）
    func activeMentionQuery(for ref: ConversationRef?) -> MentionQuery? {
        guard let ref, let session = session(for: ref) else { return nil }
        return session.drafts.activeMentionQuery(for: ref.conversationId)
    }

    func updateActiveMentionQuery(_ query: MentionQuery?, for ref: ConversationRef?) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.updateActiveMentionQuery(query, for: ref.conversationId)
    }

    /// 在末尾插入纯文本触发符
    func appendTextTrigger(_ text: String, for ref: ConversationRef?) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.appendTextTrigger(text, for: ref.conversationId)
    }

    /// 移除末尾正在输入的 `@query`（在执行框选截图/日程/提醒等上下文采集前调用）
    func removeActiveMentionQuery(for ref: ConversationRef?) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.removeActiveMentionQuery(for: ref.conversationId)
    }

    /// 插入原子化内联 `@` 胶囊（同 attachmentKey 已存在时原地替换，避免重复叠加）
    func insertInlineToken(_ token: InlineToken, replacingActiveQuery: Bool = false, for ref: ConversationRef?) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.insertInlineToken(token, replacingActiveQuery: replacingActiveQuery, for: ref.conversationId)
    }

    /// 将历史消息（Bot 回复或用户发言）作为引用胶囊插入当前会话草稿并聚焦输入框
    func quoteMessage(
        taskId: String,
        source: QuotedMessage.Source = .reply,
        followUpId: String? = nil,
        text: String,
        for ref: ConversationRef? = nil
    ) {
        let targetRef = ref ?? selectedConversationRef
        guard let targetRef, let session = session(for: targetRef),
              session.drafts.quoteMessage(
                  taskId: taskId, source: source, followUpId: followUpId, text: text, for: targetRef.conversationId
              ) else {
            return
        }
        bumpFocus(for: targetRef)
    }

    func attachments(for ref: ConversationRef?) -> MessageAttachments {
        guard let ref, let session = session(for: ref) else { return MessageAttachments() }
        return session.drafts.attachments(for: ref.conversationId)
    }

    func updateAttachments(for ref: ConversationRef?, _ mutate: (inout MessageAttachments) -> Void) {
        guard let ref, let session = session(for: ref) else { return }
        session.drafts.updateAttachments(for: ref.conversationId, mutate)
    }

    func focusRevision(for ref: ConversationRef?) -> Int {
        panelFocusRevision + (ref.flatMap { focusRevisionsByBot[$0.compositeKey] } ?? 0)
    }

    func bumpFocus(for ref: ConversationRef?) {
        if let ref {
            focusRevisionsByBot[ref.compositeKey, default: 0] += 1
        } else {
            panelFocusRevision += 1
        }
    }

    /// 项目独立窗口输入框聚焦修订号（按窗口隔离键独立计数，不随主窗口切换联动）
    func focusRevision(forWindowKey key: String) -> Int {
        focusRevisionsByWindowKey[key] ?? 0
    }

    /// 聚焦项目独立窗口的输入框
    func bumpFocus(forWindowKey key: String) {
        focusRevisionsByWindowKey[key, default: 0] += 1
    }

    // MARK: - 桌面上下文采集

    /// 通过原生系统文件选择器添加文件、图片或目录到当前对话输入框
    func chooseFilesToAttach(for ref: ConversationRef? = nil) {
        let resolvedRef = ref ?? selectedConversationRef
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("添加", "Add")
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.addDroppedURLs(panel.urls, for: resolvedRef)
                self?.bumpFocus(for: resolvedRef)
            }
        }
    }

    /// 通过系统照片选择器添加照片或视频到当前对话输入框
    func choosePhotosToAttach(for ref: ConversationRef? = nil) {
        let resolvedRef = ref ?? selectedConversationRef
        PhotoAttachmentPicker.present(in: NSApp.keyWindow ?? NSApp.mainWindow) { [weak self] urls in
            self?.addDroppedURLs(urls, for: resolvedRef)
            self?.bumpFocus(for: resolvedRef)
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

    /// 划词浮条异步读取前台应用选区（优先多路 AX，必要时经「拷贝菜单启用门控」无感快照回退）
    func captureSelectionForPopup(for app: NSRunningApplication) async -> MessageAttachments? {
        await captureService.captureSelectionForPopup(
            for: app,
            allowClipboardFallback: effectiveFeatures.clipboardFallback.isActive
        )
    }

    /// 划词浮条选定目标：切到目标会话并把选区胶囊填入输入框，聚焦等待用户编辑发送
    func prepareSelectionForCompose(_ captured: MessageAttachments, ref: ConversationRef) {
        selectConversation(ref)
        applyCapturedSelection(captured, for: ref)
        bumpFocus(for: ref)
    }

    /// 划词胶囊：和引用胶囊一样直接显示选中的文字（单行截断），悬停与点开看完整原文
    private func makeSelectionToken(text: String) -> InlineToken {
        InlineToken(
            kind: .selection,
            title: InlineToken.quoteTitle(from: text),
            symbol: "text.quote",
            detail: String(text.prefix(1200)),
            attachmentKey: "selection"
        )
    }

    @discardableResult
    private func applyCapturedSelection(_ captured: MessageAttachments, for ref: ConversationRef? = nil) -> Bool {
        let resolvedRef = ref ?? selectedConversationRef
        if !captured.items.isEmpty {
            updateAttachments(for: resolvedRef) { env in
                env.appName = captured.appName
                env.bundleIdentifier = captured.bundleIdentifier
                env.windowTitle = captured.windowTitle
                env.items.append(contentsOf: captured.items)
            }
            for item in captured.items {
                insertInlineToken(InlineToken.fromAttachment(item), for: resolvedRef)
            }
            return true
        }
        guard let text = captured.selectedText, !text.isEmpty else { return false }
        updateAttachments(for: resolvedRef) { env in
            env.appName = captured.appName
            env.bundleIdentifier = captured.bundleIdentifier
            env.windowTitle = captured.windowTitle
            env.selectedText = text
        }
        insertInlineToken(makeSelectionToken(text: text), for: resolvedRef)
        return true
    }

    @discardableResult
    func attachFromClipboard(for ref: ConversationRef? = nil, includePlainText: Bool = true) -> Bool {
        let resolvedRef = ref ?? selectedConversationRef
        let targetSession = session(for: resolvedRef) ?? selectedConnectionOrLocal.session
        targetSession.toast = nil
        switch captureService.readClipboard(includePlainText: includePlainText) {
        case .items(let items):
            appendAttachments(items, for: resolvedRef)
            return true
        case .empty:
            targetSession.toast = L("剪贴板为空", "Clipboard is empty")
            return false
        case .failure(let message):
            targetSession.toast = message
            return false
        }
    }

    func addDroppedURLs(_ urls: [URL], for ref: ConversationRef? = nil) {
        appendAttachments(captureService.attachments(from: urls), for: ref)
    }

    private func appendAttachments(
        _ items: [AttachmentItem],
        kindOverride: InlineToken.Kind? = nil,
        symbolOverride: String? = nil,
        detailOverride: String? = nil,
        for ref: ConversationRef? = nil
    ) {
        let resolvedRef = ref ?? selectedConversationRef
        var newlyAdded: [AttachmentItem] = []
        updateAttachments(for: resolvedRef) { env in
            for item in items where !env.items.contains(where: { $0.pathOrURL == item.pathOrURL }) {
                env.items.append(item)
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
            insertInlineToken(token, for: resolvedRef)
        }
    }

    func prepareContextFromService(selectedText: String?, filePaths: [String]) {
        statusBanner = nil
        if let text = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            applyCapturedSelection(MessageAttachments(selectedText: text))
        }
        if !filePaths.isEmpty {
            addDroppedURLs(filePaths.map { URL(fileURLWithPath: $0) })
        }
    }
}
