import BotDockCore
import SwiftUI
import UniformTypeIdentifiers

/// 全局快速投递浮窗 UI：选 Bot + Context Chips 开关 + 框选截图/粘贴/拖拽 + 指令输入框
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onRegionScreenshot: () -> Void
    let onOpenSettings: () -> Void
    @FocusState private var isPromptFocused: Bool
    @State private var isDropTargeted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            contextChipsBar
            if !state.currentContext.attachments.isEmpty {
                attachmentsBar
            }
            promptEditor
            footerBar
        }
        .padding(16)
        .frame(width: QuickEntryPanel.defaultWidth)
        .background(.ultraThickMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.primary.opacity(0.12),
                    lineWidth: isDropTargeted ? 2 : 1
                )
        )
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onAppear {
            isPromptFocused = true
        }
    }

    // MARK: - 顶部：Bot 选择器与运行时状态

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "paperplane.circle.fill")
                .font(.title3)
                .foregroundStyle(.tint)

            Picker("目标 Bot", selection: $state.selectedBotId) {
                ForEach(state.bots) { bot in
                    Text("\(bot.name) (\(bot.engine.rawValue))")
                        .tag(Optional(bot.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 240)

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(state.isHerdrAvailable ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(state.isHerdrAvailable ? "herdr-core" : "local-fallback")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.06), in: Capsule())

            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("功能开关与配置")

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
        }
    }

    // MARK: - 上下文 Chips（仅展示已开启且前提就绪的能力）

    private var contextChipsBar: some View {
        let features = state.effectiveFeatures
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let appName = state.currentContext.appName {
                    ContextChip(
                        icon: "macwindow",
                        label: appSummaryLabel(appName: appName, title: state.currentContext.windowTitle),
                        isActive: state.contextSelection.includeAppMetadata
                    ) {
                        state.contextSelection.includeAppMetadata.toggle()
                    }
                }

                if features.selectionCapture.isActive,
                   let selected = state.currentContext.selectedText, !selected.isEmpty {
                    ContextChip(
                        icon: "text.quote",
                        label: "选中文本 (\(selected.count)字)",
                        isActive: state.contextSelection.includeSelectedText
                    ) {
                        state.contextSelection.includeSelectedText.toggle()
                    }
                }

                if features.browserURL.isActive, state.currentContext.browserURL != nil {
                    ContextChip(
                        icon: "globe",
                        label: "页面 URL",
                        isActive: state.contextSelection.includeBrowserURL
                    ) {
                        state.contextSelection.includeBrowserURL.toggle()
                    }
                }

                if features.finderFiles.isActive, !state.currentContext.selectedFilePaths.isEmpty {
                    ContextChip(
                        icon: "doc.on.doc",
                        label: "Finder 文件 (\(state.currentContext.selectedFilePaths.count))",
                        isActive: state.contextSelection.includeSelectedFiles
                    ) {
                        state.contextSelection.includeSelectedFiles.toggle()
                    }
                }

                if features.axTree.isActive {
                    ContextChip(
                        icon: "list.bullet.indent",
                        label: state.isCapturingAX ? "读取界面中…" : "界面结构(AX)",
                        isActive: state.contextSelection.includeAXTree
                    ) {
                        state.toggleAXTree()
                    }
                }

                if features.screenshot.isActive {
                    ContextChip(
                        icon: "camera.viewfinder",
                        label: screenshotChipLabel,
                        isActive: state.contextSelection.includeScreenshot
                    ) {
                        state.toggleScreenshot()
                    }

                    ContextChip(
                        icon: "crop",
                        label: "框选截图",
                        isActive: false
                    ) {
                        onRegionScreenshot()
                    }
                }

                if features.attachments.isActive {
                    ContextChip(
                        icon: "paperclip",
                        label: "粘贴图/文件",
                        isActive: false
                    ) {
                        state.attachFromClipboard()
                    }
                }

                if features.voiceInput.isActive {
                    ContextChip(
                        icon: state.isRecordingVoice ? "stop.circle.fill" : "mic.fill",
                        label: voiceChipLabel,
                        isActive: state.isRecordingVoice || state.isTranscribingVoice
                    ) {
                        state.toggleVoiceRecording()
                    }
                }
            }
        }
    }

    // MARK: - 已附加的文件/图片/链接

    private var attachmentsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(state.currentContext.attachments) { item in
                    HStack(spacing: 4) {
                        Image(systemName: attachmentIcon(item.kind))
                            .font(.caption2)
                        Text(item.displayName)
                            .font(.caption)
                            .lineLimit(1)
                        Button {
                            state.removeAttachment(id: item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    // MARK: - 指令输入框

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("输入给 Bot 的指令…（回车立即投递，可拖入文件或留空直接分析上下文）", text: $state.draftPrompt, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .lineLimit(2...5)
                .focused($isPromptFocused)
                .onSubmit {
                    submit()
                }
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))

            if let banner = state.statusBanner {
                Text(banner)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - 底部操作栏

    private var footerBar: some View {
        HStack {
            Text("⌥Space 唤起 · ⇧⌘V 粘贴图/文件 · 拖入文件 · ⏎ 发送")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Spacer()

            // 隐形快捷键支持 ⇧⌘V 快速从剪贴板贴图/文件
            Button("") {
                state.attachFromClipboard()
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .hidden()

            Button("发送给 Bot") {
                submit()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(state.isDispatching)
            .keyboardShortcut(.return, modifiers: [.command])
        }
    }

    private var voiceChipLabel: String {
        if state.isRecordingVoice { return "录音中…(点停)" }
        if state.isTranscribingVoice { return "转写中…" }
        return "语音输入"
    }

    private var screenshotChipLabel: String {
        if state.isCapturingScreenshot { return "截图中…" }
        if state.contextSelection.includeScreenshot,
           let ocr = state.currentContext.screenshotOCRText,
           !ocr.isEmpty {
            return "截图 + OCR(\(ocr.count)字)"
        }
        return "窗口截图"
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
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url else { return }
                    Task { @MainActor in
                        state.addDroppedURLs([url])
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url else { return }
                    Task { @MainActor in
                        state.addDroppedURLs([url])
                    }
                }
            }
        }
        return handled
    }

    private func submit() {
        state.dispatchDraft {
            onDismiss()
        }
    }

    private func appSummaryLabel(appName: String, title: String?) -> String {
        guard let title, !title.isEmpty else { return appName }
        let shortTitle = title.count > 18 ? String(title.prefix(18)) + "…" : title
        return "\(appName): \(shortTitle)"
    }
}

/// 单个上下文开关胶囊
private struct ContextChip: View {
    let icon: String
    let label: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                Text(label)
                    .font(.caption)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                isActive ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }
}
