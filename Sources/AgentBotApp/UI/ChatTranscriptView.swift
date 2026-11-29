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
            // 操作栏只常驻在最新的结论上
            let latestReplyId = entries.last { $0.isConclusionReply }?.id
            // 新发送的消息（新任务或插话）都会改变它，用来触发滚底
            let latestUserKey = displayed.last { $0.status != .contextReset }.map { "\($0.id)-\($0.followUps.count)" }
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
                            // 同一任务内：用户消息与紧随的回复 / 状态行、进度与结论之间保持紧凑间距；不同任务之间按轮次分隔
                            let bottomSpacing: CGFloat = {
                                guard let next, next.task.id == entry.task.id else { return DS.Spacing.section }
                                if entry.isUser { return next.isNotice ? DS.Spacing.sm : (next.isReply ? DS.Spacing.lg : DS.Spacing.section) }
                                // 连续进度由时间线行自己留白（竖线要穿过这段空白）；进度之后紧跟结论时保持紧凑
                                if entry.isProgressReply { return next.isProgressReply ? 0 : DS.Spacing.lg }
                                return entry.isReply && next.isReply ? DS.Spacing.xl : DS.Spacing.section
                            }()
                            switch entry {
                            case .reset(let task):
                                ContextResetDivider(date: task.createdAt)
                                    .id(entry.id)
                                    .padding(.vertical, 14)
                            case .user(let task):
                                userMessage(prompt: task.userFacingPrompt, segments: task.segments, date: task.createdAt)
                                    .id(entry.id)
                                    .padding(.bottom, bottomSpacing)
                            case .followUp(_, let followUp):
                                userMessage(prompt: followUp.userFacingPrompt, segments: followUp.segments, date: followUp.createdAt)
                                    .id(entry.id)
                                    .padding(.bottom, bottomSpacing)
                            case .reply(let task, let index, let quote) where task.isConclusionReply(at: index):
                                ReplyEntryView(
                                    reply: task.replies[index],
                                    quote: quote,
                                    isLatest: entry.id == latestReplyId,
                                    language: L10n.resolved
                                )
                                .equatable()
                                .id(entry.id)
                                .padding(.bottom, bottomSpacing)
                            case .reply(let task, let index, let quote):
                                ProgressReplyRow(
                                    reply: task.replies[index],
                                    quote: quote,
                                    connectsToPrevious: previous?.isProgressReply(of: task.id) == true,
                                    connectsToNext: next?.isProgressReply(of: task.id) == true,
                                    language: L10n.resolved
                                )
                                .equatable()
                                .id(entry.id)
                                .padding(.bottom, bottomSpacing)
                            case .notice(let task):
                                TaskStatusFooter(task: task) { state.retryTask(task) }
                                    .frame(maxWidth: .infinity, alignment: .trailing)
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
                .onChange(of: latestUserKey) { oldId, newId in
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

    private func userMessage(prompt: String, segments: [MessageSegment]?, date: Date) -> some View {
        UserMessageView(
            prompt: prompt,
            segments: segments,
            date: date,
            language: L10n.resolved,
            onMissingFile: { title in state.statusBanner = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted") }
        )
        .equatable()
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

/// 对话时间线条目：一个任务展开为主消息、补充（插话）、各条回复、失败 / 停止提示，统一按时间排列。
/// 条目没有紧跟在同一任务之后时（中间插入了别的任务），回复带上原消息引用。
private enum TranscriptEntry: Identifiable {
    case user(DispatchTask)
    case followUp(DispatchTask, TaskFollowUp)
    case reply(DispatchTask, index: Int, quote: String?)
    /// 失败 / 停止状态行：紧贴该任务最后一条用户消息
    case notice(DispatchTask)
    case reset(DispatchTask)

    /// 回复引用摘要的最大长度
    private static let quoteMaxLength = 40

    var id: String {
        switch self {
        case .user(let task): return "u-\(task.id)"
        case .followUp(_, let followUp): return "f-\(followUp.id)"
        case .reply(let task, let index, _): return "r-\(task.id)-\(index)"
        case .notice(let task): return "n-\(task.id)"
        case .reset(let task): return "x-\(task.id)"
        }
    }

    var task: DispatchTask {
        switch self {
        case .user(let task), .followUp(let task, _), .reply(let task, _, _), .notice(let task), .reset(let task): return task
        }
    }

    var date: Date {
        switch self {
        case .user(let task), .reset(let task): return task.createdAt
        case .followUp(_, let followUp): return followUp.createdAt
        case .reply(let task, let index, _): return task.replies[index].createdAt
        case .notice(let task): return task.followUps.last?.createdAt ?? task.createdAt
        }
    }

    var isUser: Bool {
        switch self {
        case .user, .followUp: return true
        default: return false
        }
    }
    var isReset: Bool { if case .reset = self { return true } else { return false } }
    var isConclusionReply: Bool {
        if case .reply(let task, let index, _) = self { return task.isConclusionReply(at: index) }
        return false
    }
    var isProgressReply: Bool {
        if case .reply(let task, let index, _) = self { return !task.isConclusionReply(at: index) }
        return false
    }
    var isReply: Bool { if case .reply = self { return true } else { return false } }

    func isProgressReply(of taskId: String) -> Bool {
        task.id == taskId && isProgressReply
    }
    var isNotice: Bool { if case .notice = self { return true } else { return false } }

    static func timeline(for tasks: [DispatchTask]) -> [TranscriptEntry] {
        var raw: [TranscriptEntry] = []
        for task in tasks {
            if task.status == .contextReset {
                raw.append(.reset(task))
                continue
            }
            raw.append(.user(task))
            raw += task.followUps.map { .followUp(task, $0) }
            if task.status == .failed || task.status == .cancelled {
                raw.append(.notice(task))
            }
            raw += task.replies.indices.map { .reply(task, index: $0, quote: nil) }
        }
        // 稳定排序：时间相同保持任务内原有先后
        let sorted = raw.enumerated().sorted { lhs, rhs in
            let l = lhs.element.date, r = rhs.element.date
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)

        return sorted.enumerated().map { index, entry in
            let previousTaskId = index > 0 ? sorted[index - 1].task.id : nil
            guard previousTaskId != entry.task.id, case .reply(let task, let replyIndex, _) = entry else { return entry }
            return .reply(task, index: replyIndex, quote: quoteSnippet(task.userFacingPrompt))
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

/// 回复条目（完全不持有 AppState，Equatable 隔离实现打字/状态刷新零重排）
private struct ReplyEntryView: View, Equatable {
    let reply: TaskReply
    let quote: String?
    let isLatest: Bool
    let language: ResolvedLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if let quote { ReplyQuoteLabel(quote: quote) }
            CompletedReplyView(text: reply.text, date: reply.createdAt, isLatest: isLatest, language: language)
                .equatable()
        }
    }
}

/// 回复没有紧跟在原消息之后时，标明它回复的是哪条消息
private struct ReplyQuoteLabel: View {
    let quote: String

    var body: some View {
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
}

/// 进度回复：左侧圆点与竖线串成时间线，小一号次要色文字并附时间，与正文结论区分主次
private struct ProgressReplyRow: View, Equatable {
    let reply: TaskReply
    let quote: String?
    let connectsToPrevious: Bool
    let connectsToNext: Bool
    let language: ResolvedLanguage

    /// 时间线圆点直径
    private static let dotSize: CGFloat = 7
    /// 时间线竖线宽度
    private static let lineWidth: CGFloat = 1.5
    /// 圆点距行顶的距离（与首行文字垂直居中）
    private static let dotTopInset: CGFloat = 5
    /// 相邻两条进度之间的间距（竖线穿过这段空白把两条连起来）
    private static let rowSpacing: CGFloat = DS.Spacing.lg

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if let quote { ReplyQuoteLabel(quote: quote) }
            HStack(alignment: .top, spacing: DS.Spacing.md) {
                VStack(spacing: 0) {
                    timelineLine(visible: connectsToPrevious)
                        .frame(height: Self.dotTopInset)
                    Circle()
                        .fill(.tertiary)
                        .frame(width: Self.dotSize, height: Self.dotSize)
                    timelineLine(visible: connectsToNext)
                        .frame(maxHeight: .infinity)
                }
                .frame(width: Self.dotSize)
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
                    MarkdownView(reply.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(reply.createdAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                }
                .padding(.bottom, connectsToNext ? Self.rowSpacing : 0)
            }
        }
    }

    private func timelineLine(visible: Bool) -> some View {
        Rectangle()
            .fill(visible ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            .frame(width: Self.lineWidth)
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

/// 任务失败 / 已停止的状态行：右对齐紧贴用户消息，重试就在旁边（失败原因用红色说明）
private struct TaskStatusFooter: View {
    let task: DispatchTask
    let onRetry: () -> Void

    @State private var isHoveringRetry = false

    var body: some View {
        let failed = task.status == .failed
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
            Image(systemName: failed ? "exclamationmark.circle.fill" : "stop.circle")
                .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
            Text(failed ? (task.errorMessage ?? L("投递失败", "Delivery failed")) : L("已停止", "Stopped"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Button(action: onRetry) {
                Image(systemName: "arrow.clockwise")
                    .fontWeight(.medium)
                    .foregroundStyle(isHoveringRetry ? .primary : .secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringRetry = $0 }
            .accessibilityLabel(L("重试", "Retry"))
            .help(L("重新发送", "Resend"))
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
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
