import AppKit
import AgentBotCore
import SwiftUI

/// 高性能对话记录：
/// - 分窗渲染（默认最近 20 轮，顶部按需加载更早消息），兼顾 0px 锚点零抖动与长对话帧率
/// - 已完成历史轮次通过 `CompletedTurnView` 完全脱离 `AppState` 依赖并实现 `Equatable`，打字/思考时零重排
/// - 拆分独立模块：用户气泡（SentMessageBubbleView）、思考与子 Agent 面板（SubagentActivityView）、交互卡片（BotInteractionCards）
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot

    /// 对话内容的最大阅读宽度（与输入框共用 WindowLayout.maxContentWidth）
    static var readableWidth: CGFloat { WindowLayout.maxContentWidth }
    /// 首次渲染默认展示的最近对话轮数（超出部分通过顶部按钮按需展开）
    private static let initialVisibleTurnLimit = 20
    /// 距离底部超过该距离时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120
    private static let bottomAnchorId = "chat-transcript-bottom"

    @State private var visibleTurnLimit = initialVisibleTurnLimit
    @State private var isAwayFromBottom = false
    @State private var hasAppeared = false

    private var allTasks: [DispatchTask] { state.tasks(for: bot.id) }
    private var visibleTasks: [DispatchTask] {
        if allTasks.count <= visibleTurnLimit { return allTasks }
        return Array(allTasks.suffix(visibleTurnLimit))
    }
    private var hiddenCount: Int {
        max(0, allTasks.count - visibleTasks.count)
    }
    private var lastCompletedId: String? {
        visibleTasks.last { $0.status == .completed }?.id
    }

    var body: some View {
        let displayed = visibleTasks
        if displayed.isEmpty {
            emptyState
        } else {
            let latestDoneId = lastCompletedId
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if hiddenCount > 0 {
                            Button {
                                visibleTurnLimit += Self.initialVisibleTurnLimit
                            } label: {
                                Label(L("加载更早的 \(hiddenCount) 条消息", "Load \(hiddenCount) earlier messages"), systemImage: "clock.arrow.circlepath")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, DS.Spacing.xl)
                                    .padding(.vertical, 5)
                                    .background(.fill.tertiary, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 14)
                        }

                        ForEach(displayed.indices, id: \.self) { index in
                            let task = displayed[index]
                            let previous = index > 0 ? displayed[index - 1] : nil
                            if task.status != .contextReset,
                               previous.map({ task.createdAt.timeIntervalSince($0.createdAt) > ChatTimeFormat.separatorGap }) ?? true {
                                Text(ChatTimeFormat.separator(task.createdAt))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, previous == nil ? DS.Spacing.xs : DS.Spacing.md)
                                    .padding(.bottom, DS.Spacing.xl)
                            }
                            if task.status == .contextReset {
                                ContextResetDivider(date: task.createdAt)
                                    .id(task.id)
                                    .padding(.vertical, 14)
                            } else if task.status.isPending {
                                PendingTurnView(state: state, bot: bot, task: task)
                                    .id(task.id)
                                    .padding(.bottom, DS.Spacing.section)
                            } else {
                                CompletedTurnView(
                                    task: task,
                                    isLatest: task.id == latestDoneId,
                                    language: L10n.resolved,
                                    onRetry: { state.retryTask(task) },
                                    onMissingFile: { title in state.statusBanner = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted") }
                                )
                                .equatable()
                                .id(task.id)
                                .padding(.bottom, DS.Spacing.section)
                            }
                        }

                        ForEach(state.pendingQuestions(for: bot)) { question in
                            QuestionCard(state: state, bot: bot, question: question)
                                .padding(.bottom, DS.Spacing.section)
                        }
                        let activeSubagents = state.subagents(for: bot)
                        if !(displayed.last?.status.isPending ?? false), !activeSubagents.isEmpty {
                            SubagentActivityPanel(state: state, subagents: activeSubagents)
                                .padding(.bottom, DS.Spacing.section)
                        }
                        if !(displayed.last?.status.isPending ?? false), state.status(of: bot).state == .blocked {
                            BlockedPromptCard(state: state, bot: bot, prompt: state.status(of: bot).blocked)
                                .padding(.bottom, DS.Spacing.section)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchorId)
                    }
                    .frame(maxWidth: Self.readableWidth)
                    .padding(.horizontal, WindowLayout.transcriptHorizontalPadding)
                    .padding(.top, DS.Spacing.md)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let overflow = geometry.contentSize.height - geometry.visibleRect.height
                    guard overflow > 1 else { return false }
                    return geometry.contentSize.height - geometry.visibleRect.maxY > Self.jumpButtonThreshold
                } action: { _, away in
                    guard hasAppeared, isAwayFromBottom != away else { return }
                    isAwayFromBottom = away
                }
                .onAppear {
                    if !hasAppeared {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        DispatchQueue.main.async { hasAppeared = true }
                    }
                }
                .onChange(of: displayed.last?.id) { oldId, newId in
                    guard hasAppeared, newId != nil, oldId != newId else { return }
                    // 等下一轮主线程事件循环（新消息气泡 + 思考中行布局提交完毕）后再滚底，确保 loading 完整露在输入框上方
                    DispatchQueue.main.async {
                        withAnimation(DS.Motion.standard) {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: displayed.last?.status) { _, newStatus in
                    // 仅在点击「重试」重新进入 pending 时滚入视野；收到回复（completed）时保持当前阅读位置不跳动
                    guard hasAppeared, newStatus?.isPending == true else { return }
                    DispatchQueue.main.async {
                        withAnimation(DS.Motion.standard) {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if isAwayFromBottom {
                        Button {
                            withAnimation(DS.Motion.standard) {
                                proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                            }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: DS.Control.jumpToBottomSize, height: DS.Control.jumpToBottomSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .padding(.bottom, DS.Spacing.md)
                        .accessibilityLabel(L("回到底部", "Scroll to Bottom"))
                        .help(L("回到底部", "Scroll to Bottom"))
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(DS.Motion.quick, value: isAwayFromBottom)
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            VStack(spacing: DS.Spacing.lg) {
                BotAvatar(bot: bot, size: 56)
                Text(bot.name)
                    .font(.title2.weight(.semibold))
            }
        } description: {
            Text(bot.summary ?? L("输入消息开始对话，按 @ 可调用工具与上下文", "Type a message to start chatting. Press @ for tools and context."))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 轮次视图

/// 进行中的对话轮次（仅此轮次观察实时状态）
private struct PendingTurnView: View {
    @Bindable var state: AppState
    let bot: Bot
    let task: DispatchTask

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            UserMessageView(
                prompt: task.userFacingPrompt,
                segments: task.segments,
                date: task.createdAt,
                language: L10n.resolved,
                onMissingFile: { title in state.statusBanner = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted") }
            )
            .equatable()
            AssistantThinkingView(
                state: state,
                bot: bot,
                startedAt: task.createdAt
            )
        }
    }
}

/// 已完结的历史轮次（完全不持有 AppState，Equatable 隔离实现打字/状态刷新零重排）
private struct CompletedTurnView: View, Equatable {
    let task: DispatchTask
    let isLatest: Bool
    let language: ResolvedLanguage
    let onRetry: () -> Void
    let onMissingFile: (String) -> Void

    nonisolated static func == (lhs: CompletedTurnView, rhs: CompletedTurnView) -> Bool {
        lhs.task == rhs.task && lhs.isLatest == rhs.isLatest && lhs.language == rhs.language
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            UserMessageView(
                prompt: task.userFacingPrompt,
                segments: task.segments,
                date: task.createdAt,
                language: language,
                onMissingFile: onMissingFile
            )
            .equatable()

            switch task.status {
            case .completed:
                CompletedReplyView(
                    text: task.resultSummary ?? "",
                    date: task.completedAt ?? task.createdAt,
                    isLatest: isLatest,
                    language: language
                )
                .equatable()
            case .failed:
                ReplyNoticeView(
                    kind: .failed,
                    message: task.errorMessage ?? L("投递失败", "Delivery failed"),
                    onRetry: onRetry
                )
            case .cancelled:
                ReplyNoticeView(
                    kind: .cancelled,
                    message: L("已停止", "Stopped"),
                    onRetry: onRetry
                )
            case .queued, .running, .contextReset:
                EmptyView()
            }
        }
    }
}

// MARK: - 回复展示与操作栏

/// 缓存回复文本的媒体引用提取结果，避免悬停触发 body 重算时反复执行正则与磁盘检查
@MainActor
private enum ReplyAttachmentCache {
    private static let capacity = 96
    private static var storage: [String: [MediaReference]] = [:]

    static func attachments(for markdown: String) -> [MediaReference] {
        if let cached = storage[markdown] { return cached }
        if storage.count >= capacity { storage.removeAll(keepingCapacity: true) }
        let blocks = MarkdownCache.blocks(for: markdown)
        var inlineImageURLs = Set<URL>()
        func collectImages(_ list: [MarkdownBlock]) {
            for b in list {
                switch b {
                case .image(_, let url):
                    inlineImageURLs.insert(url.standardizedFileURL)
                case .blockQuote(let children):
                    collectImages(children)
                case .list(_, _, let items):
                    for item in items { collectImages(item.blocks) }
                default:
                    break
                }
            }
        }
        collectImages(blocks)
        let extracted = MediaReferenceExtractor.extract(from: markdown, excludingURLs: inlineImageURLs)
        storage[markdown] = extracted
        return extracted
    }
}

/// 已完成的回复（Equatable 隔离 + 媒体引用缓存：悬停与打字零磁盘 I/O 与重排抖动）
private struct CompletedReplyView: View, Equatable {
    let text: String
    let date: Date
    let isLatest: Bool
    let language: ResolvedLanguage

    @State private var isHovering = false

    nonisolated static func == (lhs: CompletedReplyView, rhs: CompletedReplyView) -> Bool {
        lhs.text == rhs.text && lhs.date == rhs.date && lhs.isLatest == rhs.isLatest && lhs.language == rhs.language
    }

    var body: some View {
        let attachments = ReplyAttachmentCache.attachments(for: text)
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            MarkdownView(text)
            if !attachments.isEmpty {
                MediaAttachmentGallery(items: attachments, alignment: .leading)
            }
            ReplyActionBar(text: text, date: date)
                .opacity(isHovering || isLatest ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

/// 回复下方的操作栏：拷贝与完成时间（固定尺寸图标框，切换对勾零抖动）
private struct ReplyActionBar: View {
    let text: String
    let date: Date

    @State private var copied = false
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    private static let iconBoxSize: CGFloat = 20

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Button {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(copied ? .semibold : .regular))
                    .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                    .contentShape(Rectangle())
            }
            .help(copied ? L("已拷贝", "Copied") : L("拷贝", "Copy"))

            Text(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.leading, DS.Spacing.xs)
        }
        .buttonStyle(.plain)
    }
}

/// 会话上下文重置分割线（保留上方历史消息，清晰标示新上下文起点）
private struct ContextResetDivider: View {
    let date: Date

    var body: some View {
        let timeStr = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
        HStack(spacing: DS.Spacing.lg) {
            VStack { Divider() }
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "plus.bubble")
                    .font(.caption2)
                Text(L("已开启新话题 · \(timeStr)", "New topic · \(timeStr)"))
                    .font(.caption2)
            }
            .foregroundStyle(.tertiary)
            .fixedSize()
            VStack { Divider() }
        }
        .accessibilityElement(children: .combine)
    }
}

/// 失败或已停止时的状态提示与轻量重试（已停止保持极简行内态，失败以轻红细边卡片区分）
private struct ReplyNoticeView: View {
    enum Kind {
        case cancelled
        case failed
    }

    let kind: Kind
    let message: String
    let onRetry: () -> Void

    @State private var isHoveringRetry = false

    var body: some View {
        switch kind {
        case .cancelled:
            HStack(spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "stop.circle")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                retryButton
            }
            .padding(.vertical, DS.Spacing.xxs)

        case .failed:
            HStack(alignment: .center, spacing: DS.Spacing.lg) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.primary.opacity(0.85))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DS.Spacing.md)
                retryButton
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.vertical, DS.Spacing.lg)
            .background(.red.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            .hairlineBorder(cornerRadius: DS.Radius.lg, color: .red.opacity(0.24))
        }
    }

    private var retryButton: some View {
        Button(action: onRetry) {
            Label(L("重试", "Retry"), systemImage: "arrow.clockwise")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, DS.Spacing.xs)
                .background(
                    isHoveringRetry ? DS.Surface.selectionFill : Color.primary.opacity(0.04),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringRetry = $0 }
        .help(L("重新发送", "Resend"))
    }
}

extension ContextAttachment.Kind {
    var symbol: String {
        MediaFileClassifier.symbol(for: self)
    }
}

@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
