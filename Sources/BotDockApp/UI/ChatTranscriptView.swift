import AppKit
import BotDockCore
import SwiftUI

/// 对话记录：用户消息为气泡，Bot 回复为全宽 Markdown 文档（参考「信息」与 ChatGPT macOS）
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot
    let onPasteBack: (String) -> Void

    /// 对话内容的最大阅读宽度
    static let readableWidth: CGFloat = 720
    /// 距离底部超过该距离时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAwayFromBottom = false

    private var tasks: [DispatchTask] { state.currentBotTasks }
    /// 操作栏常驻在最后一条已完成的回复上
    private var lastCompletedId: String? { tasks.last { $0.status == .completed }?.id }

    var body: some View {
        if tasks.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                        let previous = index > 0 ? tasks[index - 1] : nil
                        if previous.map({ task.createdAt.timeIntervalSince($0.createdAt) > ChatTimeFormat.separatorGap }) ?? true {
                            Text(ChatTimeFormat.separator(task.createdAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, index == 0 ? 4 : 8)
                                .padding(.bottom, 12)
                        }
                        ChatTurnView(
                            state: state,
                            task: task,
                            isLatest: task.id == lastCompletedId,
                            onPasteBack: onPasteBack
                        )
                        .padding(.bottom, 20)
                    }
                }
                .frame(maxWidth: Self.readableWidth)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY > Self.jumpButtonThreshold
            } action: { _, away in
                isAwayFromBottom = away
            }
            .onChange(of: tasks.last?.id) { _, _ in scrollToBottom() }
            .onChange(of: tasks.last?.status) { _, _ in scrollToBottom() }
            .overlay(alignment: .bottom) {
                if isAwayFromBottom {
                    Button("回到底部", systemImage: "arrow.down", action: scrollToBottom)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                        .padding(.bottom, 8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: isAwayFromBottom)
        }
    }

    private func scrollToBottom() {
        withAnimation(.snappy(duration: 0.25)) { position.scrollTo(edge: .bottom) }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            VStack(spacing: 10) {
                BotAvatar(bot: bot, size: 56)
                Text(bot.name)
                    .font(.title2.weight(.semibold))
            }
        } description: {
            Text(bot.summary ?? "按 ↩ 发送，⇧↩ 换行。输入 @ 可附上框选截图、剪贴板或选中的文字。")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 一轮对话：用户消息 + Bot 回复
private struct ChatTurnView: View {
    @Bindable var state: AppState
    let task: DispatchTask
    let isLatest: Bool
    let onPasteBack: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            UserMessageView(prompt: task.userFacingPrompt, context: state.context(for: task), date: task.createdAt)
            AssistantMessageView(state: state, task: task, isLatest: isLatest, onPasteBack: onPasteBack)
        }
    }
}

// MARK: - 用户消息

private struct UserMessageView: View {
    let prompt: String
    let context: ContextEnvelope?
    let date: Date

    /// 气泡圆角（单行时接近胶囊）
    static let bubbleRadius: CGFloat = 16
    /// 气泡左侧至少保留的空白，避免长消息铺满整行
    private static let leadingInset: CGFloat = 80

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let context, !context.chips.isEmpty {
                FlowLayout(alignment: .trailing, spacing: 6) {
                    ForEach(context.chips) { chip in
                        SentContextChip(chip: chip)
                    }
                }
            }
            if !prompt.isEmpty {
                Text(prompt)
                    .foregroundStyle(.white)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: Self.bubbleRadius, style: .continuous))
                    .help(date.formatted(date: .abbreviated, time: .shortened))
                    .contextMenu {
                        Button("拷贝", systemImage: "doc.on.doc") { copyToPasteboard(prompt) }
                    }
            }
        }
        .padding(.leading, Self.leadingInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// 已发送消息附带的上下文标签（可点击打开原文件）
private struct SentContextChip: View {
    let chip: ContextChip

    var body: some View {
        if let url = chip.openURL {
            Button { NSWorkspace.shared.open(url) } label: { label }
                .buttonStyle(.plain)
                .help(chip.detail ?? chip.title)
        } else {
            label
                .help(chip.detail ?? chip.title)
        }
    }

    private var label: some View {
        Label(chip.title, systemImage: chip.symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 220)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.fill.tertiary, in: Capsule())
    }
}

// MARK: - Bot 回复

private struct AssistantMessageView: View {
    @Bindable var state: AppState
    let task: DispatchTask
    let isLatest: Bool
    let onPasteBack: (String) -> Void

    @State private var isHovering = false

    var body: some View {
        switch task.status {
        case .queued, .running:
            PendingReplyView(since: task.createdAt) { state.cancelTask(task) }
        case .failed:
            ReplyNoticeView(
                symbol: "exclamationmark.triangle.fill",
                tint: .red,
                message: task.errorMessage ?? "投递失败",
                onRetry: { state.retryTask(task) }
            )
        case .cancelled:
            ReplyNoticeView(
                symbol: "stop.circle",
                tint: .secondary,
                message: "已停止等待。Bot 可能仍在处理，可在终端中查看。",
                onRetry: { state.retryTask(task) }
            )
        case .completed:
            VStack(alignment: .leading, spacing: 6) {
                MarkdownView(task.resultSummary ?? "")
                ReplyActionBar(
                    text: task.resultSummary ?? "",
                    date: task.completedAt ?? task.createdAt,
                    onPasteBack: onPasteBack
                )
                .opacity(isHovering || isLatest ? 1 : 0)
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
        }
    }
}

/// 回复下方的操作栏：拷贝、粘贴回原 App、完成时间
private struct ReplyActionBar: View {
    let text: String
    let date: Date
    let onPasteBack: (String) -> Void

    @State private var copied = false

    /// 「已拷贝」提示持续时间
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)

    var body: some View {
        HStack(spacing: 2) {
            Button(copied ? "已拷贝" : "拷贝", systemImage: copied ? "checkmark" : "doc.on.doc") {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            }
            .help("拷贝回复")
            Button("粘贴到原 App", systemImage: "arrow.turn.down.left") { onPasteBack(text) }
                .help("粘贴回唤起前的 App")
            Text(date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.leading, 6)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.secondary)
    }
}

/// 等待回复：「信息」风格的输入中气泡 + 已等待时长 + 停止
private struct PendingReplyView: View {
    let since: Date
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            TypingIndicator()
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text("正在思考 · \(Duration.seconds(max(0, context.date.timeIntervalSince(since))).formatted(.time(pattern: .minuteSecond)))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button("停止", systemImage: "stop.circle", action: onCancel)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("停止等待结果")
        }
    }
}

private struct TypingIndicator: View {
    /// 三个圆点的直径
    private static let dotSize: CGFloat = 7

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                PhaseAnimator([0.35, 1.0, 0.35]) { opacity in
                    Circle()
                        .fill(.secondary)
                        .frame(width: Self.dotSize, height: Self.dotSize)
                        .opacity(opacity)
                } animation: { _ in
                    .easeInOut(duration: 0.45).delay(Double(index) * 0.15)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(.fill.secondary, in: RoundedRectangle(cornerRadius: UserMessageView.bubbleRadius, style: .continuous))
        .accessibilityLabel("正在思考")
    }
}

/// 失败或已停止时的提示 + 重试
private struct ReplyNoticeView: View {
    let symbol: String
    let tint: Color
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(message)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button("重试", action: onRetry)
                .controlSize(.small)
        }
    }
}

// MARK: - 上下文标签

/// 一条上下文在界面上的展示形态
struct ContextChip: Identifiable {
    let id: String
    let symbol: String
    let title: String
    var detail: String?
    var openURL: URL?
}

extension ContextEnvelope {
    var chips: [ContextChip] {
        var result: [ContextChip] = []
        if let text = selectedText, !text.isEmpty {
            let source = appName.map { "\($0) 中" } ?? ""
            result.append(ContextChip(
                id: "selection",
                symbol: "text.quote",
                title: "\(source)选中的 \(text.count) 字",
                detail: String(text.prefix(300))
            ))
        }
        if let path = screenshotTempPath {
            result.append(ContextChip(
                id: "screenshot",
                symbol: "crop",
                title: "框选截图",
                openURL: URL(fileURLWithPath: path)
            ))
        }
        for item in attachments {
            let url = item.kind == .url ? URL(string: item.pathOrURL) : URL(fileURLWithPath: item.pathOrURL)
            result.append(ContextChip(
                id: item.id,
                symbol: item.kind.symbol,
                title: item.displayName,
                detail: item.pathOrURL,
                openURL: url
            ))
        }
        return result
    }
}

extension ContextAttachment.Kind {
    var symbol: String {
        switch self {
        case .image: return "photo"
        case .url: return "link"
        case .file: return "doc"
        }
    }
}

@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
