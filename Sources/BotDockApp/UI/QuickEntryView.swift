import BotDockCore
import SwiftUI
import UniformTypeIdentifiers

/// 统一聊天与快速输入浮层（参考 Apple Messages macOS 26/27 Liquid Glass 规范）：
/// 顶部 Bot 头像（点按进入独立 Bot 设置面板）+ 会话气泡区 + 上下文附件条 + 底部胶囊输入框（新对话与追问合一）
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenBotSettings: (Bot) -> Void
    let onShowPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onRegionScreenshot: () -> Void

    /// 对话记录区最大高度
    private static let maxThreadHeight: CGFloat = 340

    @FocusState private var isPromptFocused: Bool
    @State private var isDropTargeted: Bool = false

    private var bot: Bot? { state.selectedBot }
    private var botTasks: [DispatchTask] { state.currentBotTasks }
    private var canSubmit: Bool {
        guard bot != nil, !state.isDispatching else { return false }
        let hasPrompt = !state.draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasCtx = !state.contextSelection.filtered(state.currentContext).isEmpty
        return hasPrompt || hasCtx
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar
            Divider().opacity(0.35)
            conversationThread

            if let banner = state.statusBanner {
                Label(banner, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 4)
            }

            if hasContextItems {
                contextAttachmentsBar
            }

            composerBar
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .floatingGlass()
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: floatingCornerRadius, style: .continuous)
                    .strokeBorder(.tint, lineWidth: 2)
            }
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted, perform: handleDrop)
        .onAppear { isPromptFocused = true }
        .onChange(of: state.panelFocusRevision) { _, _ in
            isPromptFocused = true
        }
    }

    // MARK: - 顶部栏（Apple Messages 会话栏：点头像进独立 Bot 设置面板，点名称切换 Bot）

    private var headerBar: some View {
        let features = state.effectiveFeatures
        return HStack(spacing: 10) {
            if let bot {
                Button {
                    onOpenBotSettings(bot)
                } label: {
                    BotAvatar(bot: bot, size: 30)
                        .overlay(alignment: .bottomTrailing) {
                            Circle()
                                .fill((state.botStates[bot.id] ?? .idle).color)
                                .frame(width: 8, height: 8)
                                .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                        }
                }
                .buttonStyle(.plain)
                .help("打开「\(bot.name)」的独立设置面板")
            }

            Menu {
                ForEach(state.bots) { item in
                    Button {
                        state.selectedBotId = item.id
                    } label: {
                        HStack {
                            Text(item.name)
                            if item.id == bot?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Menu("新建 Bot", systemImage: "plus") {
                    NewBotMenuItems(state: state)
                }
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(bot?.name ?? "选择 Bot")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if let bot {
                        Text(botSubtitle(bot))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            .help("切换 Bot 或新建 Bot")

            Spacer()

            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 4) {
                    if let bot {
                        Button {
                            state.openAttachInTerminal(for: bot)
                        } label: {
                            Image(systemName: "terminal")
                                .foregroundStyle(.secondary)
                        }
                        .help("在终端中接管「\(bot.name)」会话")
                    }

                    if let bundleId = state.automationPendingBundleId {
                        Button {
                            state.permissions.requestAutomation(bundleIds: [bundleId])
                            state.automationPendingBundleId = nil
                        } label: {
                            Image(systemName: "globe.badge.chevron.backward")
                                .foregroundStyle(.orange)
                        }
                        .help("允许读取当前浏览器网址")
                    }

                    if !features.missingPermissions.isEmpty {
                        Button(action: onShowPermissions) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(.orange)
                        }
                        .help("缺少系统权限：" + features.missingPermissions.map(\.title).joined(separator: "、"))
                    }

                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .foregroundStyle(.secondary)
                    }
                    .help("BotDock 应用设置")

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .foregroundStyle(.secondary)
                    }
                    .help("关闭 (Esc)")
                }
                .font(.system(size: 13, weight: .medium))
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Apple Messages 对话气泡区

    private var conversationThread: some View {
        Group {
            if botTasks.isEmpty {
                VStack(spacing: 8) {
                    if let bot {
                        BotAvatar(bot: bot, size: 44)
                        Text(bot.name)
                            .font(.headline)
                        Text(bot.summary ?? "输入消息或带入当前屏幕上下文，随时开始对话")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(botTasks) { task in
                                messageTurn(task, isLatest: task.id == botTasks.last?.id)
                                    .id(task.id)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scrollIndicators(.automatic)
                    .onAppear {
                        if let lastId = botTasks.last?.id {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                    .onChange(of: botTasks.last?.id) { _, lastId in
                        if let lastId {
                            withAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: botTasks.last?.resultSummary) { _, _ in
                        if let lastId = botTasks.last?.id {
                            withAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func messageTurn(_ task: DispatchTask, isLatest: Bool) -> some View {
        let isPending = task.status == .running || task.status == .queued

        // 用户发送气泡（右对齐，Apple Messages 蓝）
        if !task.prompt.isEmpty {
            HStack {
                Spacer(minLength: 80)
                Text(task.prompt)
                    .font(.body)
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }

        // Bot 回复气泡（左对齐，柔和材质）
        HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                if isPending {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在处理…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if task.status == .failed, let err = task.errorMessage, !err.isEmpty {
                    Label {
                        Text(err)
                            .font(.callout)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if let summary = task.resultSummary, !summary.isEmpty {
                    Text(renderedMarkdown(summary))
                        .font(.body)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    if isLatest {
                        HStack(spacing: 10) {
                            Button("复制", systemImage: "doc.on.doc") {
                                state.copyText(summary)
                            }
                            Button("粘贴回原窗口", systemImage: "arrow.uturn.backward") {
                                onDismiss()
                                state.pasteBackToLastApp(summary)
                            }
                            if let bot {
                                Button("打开终端", systemImage: "terminal") {
                                    state.openAttachInTerminal(for: bot)
                                }
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    }
                }
            }
            Spacer(minLength: 48)
        }
    }

    // MARK: - 上下文附件胶囊条（仅在有上下文或附件时出现）

    private var hasContextItems: Bool {
        let ctx = state.currentContext
        return ctx.appName != nil
            || ctx.screenshotTempPath != nil
            || state.contextSelection.includeAXTree
            || !ctx.attachments.isEmpty
            || state.isCapturingContext
            || state.isCapturingScreenshot
            || state.isCapturingAX
    }

    private var contextAttachmentsBar: some View {
        let ctx = state.currentContext
        let features = state.effectiveFeatures
        return ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if let app = ctx.appName {
                    Toggle(isOn: $state.contextSelection.includeAppMetadata) {
                        Label(appLabel(app, ctx.windowTitle), systemImage: "macwindow")
                    }
                }
                if state.isCapturingContext || state.isCapturingScreenshot || state.isCapturingAX {
                    ProgressView().controlSize(.small)
                }
                if features.selectionCapture.isActive, let text = ctx.selectedText, !text.isEmpty {
                    Toggle(isOn: $state.contextSelection.includeSelectedText) {
                        Label("\(text.count) 字", systemImage: "text.quote")
                    }
                    .help(String(text.prefix(300)))
                }
                if features.browserURL.isActive, let url = ctx.browserURL {
                    Toggle(isOn: $state.contextSelection.includeBrowserURL) {
                        Label(URL(string: url)?.host ?? url, systemImage: "globe")
                    }
                    .help(url)
                }
                if features.finderFiles.isActive, !ctx.selectedFilePaths.isEmpty {
                    Toggle(isOn: $state.contextSelection.includeSelectedFiles) {
                        Label("\(ctx.selectedFilePaths.count) 个文件", systemImage: "doc.on.doc")
                    }
                    .help(ctx.selectedFilePaths.joined(separator: "\n"))
                }
                if state.contextSelection.includeAXTree {
                    Toggle(isOn: Binding(get: { state.contextSelection.includeAXTree }, set: { _ in state.toggleAXTree() })) {
                        Label("界面结构", systemImage: "list.bullet.indent")
                    }
                }
                if ctx.screenshotTempPath != nil {
                    Toggle(isOn: $state.contextSelection.includeScreenshot) {
                        Label(screenshotLabel, systemImage: "photo")
                    }
                }
                ForEach(ctx.attachments) { item in
                    Button {
                        state.removeAttachment(id: item.id)
                    } label: {
                        Label(item.displayName, systemImage: attachmentIcon(item.kind))
                    }
                    .help("点按移除")
                }
            }
            .toggleStyle(.button)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - 底部 Apple Messages 风格胶囊输入栏（新对话 & 追问共用）

    private var composerBar: some View {
        let features = state.effectiveFeatures
        return HStack(alignment: .bottom, spacing: 8) {
            // 左侧 `+` 按钮（参考 Apple Messages 附件/能力菜单，全部受功能开关门控）
            if hasComposerTools(features) {
                Menu {
                    if features.screenshot.isActive {
                        Button(state.contextSelection.includeScreenshot ? "移除窗口截图" : "附带当前窗口截图", systemImage: "macwindow.badge.plus") {
                            state.toggleScreenshot()
                        }
                        Button("交互式框选截图…", systemImage: "crop", action: onRegionScreenshot)
                    }
                    if features.axTree.isActive {
                        Button(state.contextSelection.includeAXTree ? "移除窗口界面结构" : "附带窗口界面结构 (AX)", systemImage: "list.bullet.indent") {
                            state.toggleAXTree()
                        }
                    }
                    if features.attachments.isActive {
                        Button("粘贴剪贴板图片或文件", systemImage: "paperclip") {
                            state.attachFromClipboard()
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .background(.primary.opacity(0.08), in: Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("附加截图、界面结构或文件")
            }

            // 隐形快捷键支持 ⇧⌘V 快速贴图/文件
            if features.attachments.isActive {
                Button("") { state.attachFromClipboard() }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .frame(width: 0, height: 0)
                    .opacity(0)
            }

            // 中间 Apple Messages 胶囊输入框 + 内嵌发送/语音按钮
            HStack(alignment: .bottom, spacing: 6) {
                TextField(placeholder, text: $state.draftPrompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(1...8)
                    .focused($isPromptFocused)
                    .onSubmit(submit)
                    .padding(.vertical, 7)
                    .padding(.leading, 12)

                if features.voiceInput.isActive && (state.draftPrompt.isEmpty || state.isRecordingVoice || state.isTranscribingVoice) {
                    Button {
                        state.toggleVoiceRecording()
                    } label: {
                        Image(systemName: state.isRecordingVoice ? "stop.circle.fill" : (state.isTranscribingVoice ? "ellipsis.circle" : "mic.fill"))
                            .font(.system(size: 16))
                            .foregroundStyle(state.isRecordingVoice ? .red : .secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 6)
                    .help(state.isRecordingVoice ? "停止录音并转写" : "语音输入")
                }

                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(canSubmit ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .padding(.trailing, 5)
                .padding(.bottom, 4)
                .help("发送 (↵)")
            }
            .background(.background.opacity(0.45), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.primary.opacity(0.14), lineWidth: 0.75)
            )
        }
    }

    // MARK: - 辅助逻辑

    private var placeholder: String {
        guard let bot else { return "请先新建一个 Bot" }
        if bot.isOnboarding { return "回复 \(bot.name)…" }
        return "发消息给 \(bot.name)…"
    }

    private func botSubtitle(_ bot: Bot) -> String {
        if bot.isOnboarding { return "正在对话引导创建…" }
        if let summary = bot.summary, !summary.isEmpty { return summary }
        let runtime = state.isHerdrAvailable ? (state.botStates[bot.id] ?? .idle).title : "本地单次执行"
        return "\(bot.engine.displayName) · \(runtime)"
    }

    private func hasComposerTools(_ features: EffectiveFeatures) -> Bool {
        features.screenshot.isActive || features.axTree.isActive || features.attachments.isActive
    }

    private func submit() {
        guard canSubmit else { return }
        // 在同一个聊天浮层中原地展示用户消息气泡与回复进度（随时可按 Esc 或点外部收起）
        state.dispatchDraft(dismissAfterAccept: false) {
            onDismiss()
        }
    }

    private var screenshotLabel: String {
        if let ocr = state.currentContext.screenshotOCRText, !ocr.isEmpty {
            return "截图 · \(ocr.count) 字"
        }
        return "截图"
    }

    private func appLabel(_ app: String, _ title: String?) -> String {
        guard let title, !title.isEmpty else { return app }
        let short = title.count > 22 ? String(title.prefix(22)) + "…" : title
        return "\(app) · \(short)"
    }

    private func attachmentIcon(_ kind: ContextAttachment.Kind) -> String {
        switch kind {
        case .file: return "doc"
        case .image: return "photo"
        case .url: return "link"
        }
    }

    private func renderedMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            let type = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? UTType.fileURL : UTType.url
            guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { continue }
            handled = true
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                let url = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? item as? URL
                guard let url else { return }
                Task { @MainActor in state.addDroppedURLs([url]) }
            }
        }
        return handled
    }
}
