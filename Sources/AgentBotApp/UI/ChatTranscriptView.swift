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

    var body: some View {
        let displayed = visibleTasks
        if displayed.isEmpty {
            emptyState
        } else {
            let entries = TranscriptEntry.timeline(for: displayed)
            let pendingTasks = displayed.filter { $0.status.isPending }
            let latestReplyId = entries.last { $0.isCompletedReply }?.id
            let latestUserId = displayed.last { $0.status != .contextReset }?.id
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

                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            let previous = index > 0 ? entries[index - 1] : nil
                            let next = index + 1 < entries.count ? entries[index + 1] : nil
                            if !entry.isReset,
                               previous.map({ entry.date.timeIntervalSince($0.date) > ChatTimeFormat.separatorGap }) ?? true {
                                Text(ChatTimeFormat.separator(entry.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, previous == nil ? DS.Spacing.xs : DS.Spacing.md)
                                    .padding(.bottom, DS.Spacing.xl)
                            }
                            // 用户消息紧跟自己的回复时保持紧凑间距，否则按轮次分隔
                            let bottomSpacing = (entry.isUser && next?.isReply(of: entry.task.id) == true) ? DS.Spacing.lg : DS.Spacing.section
                            switch entry {
                            case .reset(let task):
                                ContextResetDivider(date: task.createdAt)
                                    .id(entry.id)
                                    .padding(.vertical, 14)
                            case .user(let task):
                                UserMessageView(
                                    prompt: task.userFacingPrompt,
                                    segments: task.segments,
                                    date: task.createdAt,
                                    language: L10n.resolved,
                                    onMissingFile: { title in state.statusBanner = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted") }
                                )
                                .equatable()
                                .id(entry.id)
                                .padding(.bottom, bottomSpacing)
                            case .reply(let task, let quote):
                                ReplyEntryView(
                                    task: task,
                                    quote: quote,
                                    isLatest: entry.id == latestReplyId,
                                    language: L10n.resolved,
                                    onRetry: { state.retryTask(task) }
                                )
                                .equatable()
                                .id(entry.id)
                                .padding(.bottom, bottomSpacing)
                            }
                        }

                        // 唯一思考态始终位于时间线末尾：插话时新回复先到也不会把旧任务的 loading 留在上方
                        if let earliestPending = pendingTasks.min(by: { $0.createdAt < $1.createdAt }) {
                            AssistantThinkingView(
                                state: state,
                                bot: bot,
                                startedAt: earliestPending.createdAt
                            )
                            .padding(.bottom, DS.Spacing.section)
                        } else {
                            let activeSubagents = state.subagents(for: bot)
                            if !activeSubagents.isEmpty {
                                SubagentActivityPanel(state: state, subagents: activeSubagents)
                                    .padding(.bottom, DS.Spacing.section)
                            }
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
                .onChange(of: latestUserId) { oldId, newId in
                    guard hasAppeared, newId != nil, oldId != newId else { return }
                    // 等下一轮主线程事件循环（新消息气泡 + 思考中行布局提交完毕）后再滚底，确保 loading 完整露在输入框上方
                    DispatchQueue.main.async {
                        withAnimation(DS.Motion.standard) {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: pendingTasks.count) { oldCount, newCount in
                    // 仅在点击「重试」重新进入 pending 时滚入视野；收到回复（completed）时保持当前阅读位置不跳动
                    guard hasAppeared, newCount > oldCount else { return }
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

/// 对话时间线条目：用户消息按发送时间、回复按到达（完成）时间排列。
/// 插话时若后发的任务先回复，旧任务的回复会在真正到达时追加在下方，并带上被回复消息的引用。
private enum TranscriptEntry: Identifiable {
    case user(DispatchTask)
    case reply(DispatchTask, quote: String?)
    case reset(DispatchTask)

    /// 回复引用摘要的最大长度
    private static let quoteMaxLength = 40

    var id: String {
        switch self {
        case .user(let task): return "u-\(task.id)"
        case .reply(let task, _): return "r-\(task.id)"
        case .reset(let task): return "x-\(task.id)"
        }
    }

    var task: DispatchTask {
        switch self {
        case .user(let task), .reply(let task, _), .reset(let task): return task
        }
    }

    var date: Date {
        switch self {
        case .user(let task), .reset(let task): return task.createdAt
        case .reply(let task, _): return task.completedAt ?? task.createdAt
        }
    }

    var isUser: Bool { if case .user = self { return true } else { return false } }
    var isReset: Bool { if case .reset = self { return true } else { return false } }
    var isCompletedReply: Bool {
        if case .reply(let task, _) = self { return task.status == .completed }
        return false
    }

    func isReply(of taskId: String) -> Bool {
        if case .reply(let task, _) = self { return task.id == taskId }
        return false
    }

    static func timeline(for tasks: [DispatchTask]) -> [TranscriptEntry] {
        var raw: [(entry: TranscriptEntry, order: Int)] = []
        for (index, task) in tasks.enumerated() {
            if task.status == .contextReset {
                raw.append((.reset(task), index * 2))
                continue
            }
            raw.append((.user(task), index * 2))
            if task.status.isTerminal {
                raw.append((.reply(task, quote: nil), index * 2 + 1))
            }
        }
        let sorted = raw.sorted { lhs, rhs in
            let l = lhs.entry.date, r = rhs.entry.date
            return l == r ? lhs.order < rhs.order : l < r
        }.map(\.entry)

        // 回复没有紧跟在自己的提问之后时，附上引用，明确它回答的是哪条消息
        return sorted.enumerated().map { index, entry in
            guard case .reply(let task, _) = entry else { return entry }
            let previous = index > 0 ? sorted[index - 1] : nil
            if case .user(let asked)? = previous, asked.id == task.id { return entry }
            return .reply(task, quote: quoteSnippet(task.userFacingPrompt))
        }
    }

    private static func quoteSnippet(_ prompt: String) -> String {
        let singleLine = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > quoteMaxLength else { return singleLine }
        return String(singleLine.prefix(quoteMaxLength)) + "…"
    }
}

private extension DispatchTaskStatus {
    /// 已结束（有回复或失败 / 停止提示可展示）
    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        case .queued, .running, .contextReset: return false
        }
    }
}

/// 回复条目（完全不持有 AppState，Equatable 隔离实现打字/状态刷新零重排）
private struct ReplyEntryView: View, Equatable {
    let task: DispatchTask
    let quote: String?
    let isLatest: Bool
    let language: ResolvedLanguage
    let onRetry: () -> Void

    nonisolated static func == (lhs: ReplyEntryView, rhs: ReplyEntryView) -> Bool {
        lhs.task == rhs.task && lhs.quote == rhs.quote && lhs.isLatest == rhs.isLatest && lhs.language == rhs.language
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if let quote {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.caption2)
                    Text(L("回复「\(quote)」", "Re: \"\(quote)\""))
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(.tertiary)
                .accessibilityElement(children: .combine)
            }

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
