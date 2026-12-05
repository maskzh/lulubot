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

    /// 在末尾插入纯文本触发符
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
        if env.prune(keeping: activeKeys) {
            contextsByBot[botId] = env
        }
    }

    /// 将整条历史回复作为引用胶囊插入当前 Bot 草稿并聚焦输入框
    func quoteReply(taskId: String, text: String, for botId: String? = nil) {
        let resolvedBotId = botId ?? selectedBot?.id
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let id = resolvedBotId else { return }
        var targetQuote: QuotedMessage?
        updateContext(for: id) { env in
            if let existing = env.quotedMessages.first(where: { $0.taskId == taskId && $0.text == trimmed }) {
                targetQuote = existing
            } else {
                let quote = QuotedMessage(taskId: taskId, text: trimmed)
                env.quotedMessages.append(quote)
                targetQuote = quote
            }
        }
        guard let quote = targetQuote else { return }
        insertInlineToken(InlineToken.fromQuote(quote), for: id)
        bumpFocus(for: id)
    }

    static func coalesced(_ segments: [MessageSegment]) -> [MessageSegment] {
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

    static func trimmedSegments(_ segments: [MessageSegment]) -> [MessageSegment] {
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

    // MARK: - `@` 能力目录与桌面上下文采集

    /// 群聊的 @ 菜单只列 Bot 与上下文（技能、工具属于单个 Bot，群里不提供）；@ 群外 Bot 即拉它进群
    func buildMentionCatalog(for target: ChatTarget?) -> [MentionItem] {
        guard case .group = target else { return buildMentionCatalog(for: target?.bot) }
        return MentionParser.buildCatalog(
            settings: featureSettings,
            skills: [],
            extraTools: [],
            bots: bots.map { ($0.name, $0.summary) }
        )
    }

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
        let source = captured.appName.map { L("\($0) 选中", "\($0) Selection") } ?? L("选中文本", "Selected Text")
        let token = InlineToken(
            kind: .selection,
            title: L("\(source) (\(text.count)字)", "\(source) (\(text.count) chars)"),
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
