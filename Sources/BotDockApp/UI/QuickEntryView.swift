import BotDockCore
import SwiftUI

/// 全局快速投递浮窗 UI：选 Bot + Context Chips 开关 + 指令输入框
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    @FocusState private var isPromptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            contextChipsBar
            promptEditor
            footerBar
        }
        .padding(16)
        .frame(width: QuickEntryPanel.defaultWidth)
        .background(.ultraThickMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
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

    // MARK: - 上下文 Chips（所见即所得，一键开关）

    private var contextChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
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

                if let selected = state.currentContext.selectedText, !selected.isEmpty {
                    ContextChip(
                        icon: "text.quote",
                        label: "选中文本 (\(selected.count)字)",
                        isActive: state.contextSelection.includeSelectedText
                    ) {
                        state.contextSelection.includeSelectedText.toggle()
                    }
                }

                if state.currentContext.browserURL != nil {
                    ContextChip(
                        icon: "globe",
                        label: "页面 URL",
                        isActive: state.contextSelection.includeBrowserURL
                    ) {
                        state.contextSelection.includeBrowserURL.toggle()
                    }
                }

                if !state.currentContext.selectedFilePaths.isEmpty {
                    ContextChip(
                        icon: "doc.on.doc",
                        label: "Finder 文件 (\(state.currentContext.selectedFilePaths.count))",
                        isActive: state.contextSelection.includeSelectedFiles
                    ) {
                        state.contextSelection.includeSelectedFiles.toggle()
                    }
                }

                ContextChip(
                    icon: "list.bullet.indent",
                    label: state.isCapturingAX ? "读取界面中…" : "界面结构(AX)",
                    isActive: state.contextSelection.includeAXTree
                ) {
                    state.toggleAXTree()
                }

                ContextChip(
                    icon: "camera.viewfinder",
                    label: state.isCapturingScreenshot ? "截图中…" : "窗口截图",
                    isActive: state.contextSelection.includeScreenshot
                ) {
                    state.toggleScreenshot()
                }
            }
        }
    }

    // MARK: - 指令输入框

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("输入给 Bot 的指令…（回车立即投递，可留空直接分析上下文）", text: $state.draftPrompt, axis: .vertical)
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
            Text("⌥Space 唤起 · ⏎ 发送 · Esc 关闭")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Spacer()

            Button("发送给 Bot") {
                submit()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(state.isDispatching)
            .keyboardShortcut(.return, modifiers: [.command])
        }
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
