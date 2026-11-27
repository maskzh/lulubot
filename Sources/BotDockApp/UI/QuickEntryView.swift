import BotDockCore
import SwiftUI
import UniformTypeIdentifiers

/// 全局快速输入浮层：大输入框 + 上下文开关 + 图标操作栏，全部使用系统标准控件
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void
    @FocusState private var isPromptFocused: Bool
    @State private var isDropTargeted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                botPicker
                TextField(placeholder, text: $state.draftPrompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.title2)
                    .lineLimit(1...6)
                    .focused($isPromptFocused)
                    .onSubmit(submit)
            }
            if let banner = state.statusBanner {
                Text(banner).font(.callout).foregroundStyle(.orange)
            }
            if hasContext {
                contextBar
            }
            toolbar
        }
        .padding(14)
        .frame(width: FloatingPanel.quickEntryWidth)
        .floatingGlass()
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: floatingCornerRadius).strokeBorder(.tint, lineWidth: 2)
            }
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted, perform: handleDrop)
        .onAppear { isPromptFocused = true }
    }

    private var placeholder: String {
        state.selectedBot.map { "让 \($0.name) 帮你…" } ?? "先在菜单栏新建一个 Bot"
    }

    private var botPicker: some View {
        Menu {
            Picker("Bot", selection: $state.selectedBotId) {
                ForEach(state.bots) { bot in
                    Text(bot.name).tag(Optional(bot.id))
                }
            }
            .pickerStyle(.inline)
        } label: {
            if let bot = state.selectedBot {
                BotAvatar(bot: bot, size: 24)
            } else {
                Image(systemName: "person.crop.circle")
            }
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("切换 Bot")
    }

    // MARK: - 上下文开关（点按切换是否随消息发送）

    private var hasContext: Bool {
        state.currentContext.appName != nil || !state.currentContext.attachments.isEmpty || state.isCapturingContext
    }

    private var contextBar: some View {
        let ctx = state.currentContext
        let features = state.effectiveFeatures
        return ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if let app = ctx.appName {
                    Toggle(isOn: $state.contextSelection.includeAppMetadata) {
                        Label(appLabel(app, ctx.windowTitle), systemImage: "macwindow")
                    }
                }
                if state.isCapturingContext {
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

    // MARK: - 图标操作栏

    private var toolbar: some View {
        let features = state.effectiveFeatures
        return HStack(spacing: 4) {
            Group {
                if features.screenshot.isActive {
                    Toggle(isOn: Binding(get: { state.contextSelection.includeScreenshot }, set: { _ in state.toggleScreenshot() })) {
                        Label("附带窗口截图", systemImage: "macwindow.badge.plus")
                    }
                    .help("附带窗口截图")
                    Button("框选截图", systemImage: "crop", action: onRegionScreenshot)
                        .help("框选截图")
                }
                if features.axTree.isActive {
                    Toggle(isOn: Binding(get: { state.contextSelection.includeAXTree }, set: { _ in state.toggleAXTree() })) {
                        Label("附带界面结构", systemImage: "list.bullet.indent")
                    }
                    .help("附带窗口界面结构")
                }
                if features.attachments.isActive {
                    Button("粘贴附件", systemImage: "paperclip") { state.attachFromClipboard() }
                        .keyboardShortcut("v", modifiers: [.command, .shift])
                        .help("粘贴剪贴板中的图片或文件 (⇧⌘V)")
                }
                if features.voiceInput.isActive {
                    Toggle(isOn: Binding(get: { state.isRecordingVoice }, set: { _ in state.toggleVoiceRecording() })) {
                        Label("语音输入", systemImage: state.isTranscribingVoice ? "ellipsis" : "mic")
                    }
                    .help(state.isRecordingVoice ? "停止录音并转写" : "语音输入")
                }
                if state.isCapturingScreenshot || state.isCapturingAX {
                    ProgressView().controlSize(.small)
                }
            }
            .toggleStyle(.button)

            Spacer()

            if let bundleId = state.automationPendingBundleId {
                Button("允许读取网址", systemImage: "globe.badge.chevron.backward") {
                    state.permissions.requestAutomation(bundleIds: [bundleId])
                    state.automationPendingBundleId = nil
                }
                .help("允许 BotDock 读取当前浏览器的网址")
            }
            if !features.missingPermissions.isEmpty {
                Button("授权", systemImage: "lock.shield", action: onShowPermissions)
                    .foregroundStyle(.orange)
                    .help("部分已开启的能力缺少系统权限：" + features.missingPermissions.map(\.title).joined(separator: "、"))
            }
            Image(systemName: "circle.fill")
                .font(.system(size: 6))
                .foregroundStyle(state.isHerdrAvailable ? .green : .orange)
                .help(state.isHerdrAvailable ? "herdr-core 持久会话" : "本地单次执行（未找到 herdr-core）")
            SettingsLink {
                Label("设置", systemImage: "gearshape")
            }
            .help("设置")
            Button("发送", systemImage: "arrow.up.circle.fill", action: submit)
                .disabled(state.selectedBot == nil || state.isDispatching)
                .help("发送 (↵)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .imageScale(.large)
    }

    // MARK: - 行为

    private func submit() {
        state.dispatchDraft { onDismiss() }
    }

    private var screenshotLabel: String {
        if let ocr = state.currentContext.screenshotOCRText, !ocr.isEmpty {
            return "截图 · \(ocr.count) 字"
        }
        return "截图"
    }

    private func appLabel(_ app: String, _ title: String?) -> String {
        guard let title, !title.isEmpty else { return app }
        let short = title.count > 24 ? String(title.prefix(24)) + "…" : title
        return "\(app) · \(short)"
    }

    private func attachmentIcon(_ kind: ContextAttachment.Kind) -> String {
        switch kind {
        case .file: return "doc"
        case .image: return "photo"
        case .url: return "link"
        }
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
