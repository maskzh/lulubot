import AppKit
import LuluBotCore
import SwiftUI

/// 高性能对话记录：
/// - 分窗渲染（默认最近 20 轮，顶部按需加载更早消息），兼顾 0px 锚点零抖动与长对话帧率
/// - LazyVStack 只实例化可见附近的行：内存不随历史长度增长，LRU 保活的隐藏 Bot 也只保留少量行
/// - 已完成历史轮次通过 `CompletedTurnView` 完全脱离 `AppState` 依赖并实现 `Equatable`，打字/思考时零重排
/// - 拆分独立模块：用户气泡（SentMessageBubbleView）、思考与子 Agent 面板（SubagentActivityView）、交互卡片（BotInteractionCards）
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot

    /// 对话内容的最大阅读宽度（与输入框共用 WindowLayout.maxContentWidth）
    static var readableWidth: CGFloat { WindowLayout.maxContentWidth }
    /// 首次渲染默认展示的最近对话轮数（超出部分通过顶部按钮按需展开）
    private static let initialVisibleTurnLimit = 20
    /// 空对话页头像直径
    private static let emptyAvatarSize: CGFloat = 56
    /// 空对话页斑点装饰区域相对头像的倍数
    private static let spotsScale: CGFloat = 3
    /// 距离底部超过该距离时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120
    private static let bottomAnchorId = "chat-transcript-bottom"

    @State private var visibleTurnLimit = initialVisibleTurnLimit
    @State private var isAwayFromBottom = false
    @State private var hasAppeared = false
    /// 用户正在拖动或惯性滚动：期间关闭内容命中测试，内容滚过指针时不再逐帧重算悬停
    @State private var isUserScrolling = false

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
            let latestReplyId = entries.last { $0.isReply && !$0.isProgress }?.id
            // 新发送的消息（新任务或插话）都会改变它，用来触发滚底
            let latestUserKey = displayed.last { $0.status != .contextReset }.map { "\($0.id)-\($0.followUps.count)" }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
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
                            .hoverRow(in: Capsule())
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
                            // 用户消息紧跟同一任务的回复 / 状态行时保持紧凑间距，否则按轮次分隔
                            let bottomSpacing: CGFloat = {
                                // 回复下方的操作栏（拷贝、时间）不悬停时透明但仍占位，已构成组间留白，只再补一点
                                if entry.isReply { return entry.isProgress ? DS.Spacing.md : DS.Spacing.lg }
                                guard entry.isUser, let next, next.task.id == entry.task.id else { return DS.Spacing.section }
                                return next.isNotice ? DS.Spacing.sm : (next.isReply ? DS.Spacing.lg : DS.Spacing.section)
                            }()
                            switch entry {
                            case .reset(let task):
                                ContextResetDivider(date: task.createdAt)
                                    .id(entry.id)
                                    .padding(.vertical, 14)
                            case .user(let task):
                                Group {
                                    if let senderId = task.senderBotId {
                                        BotMessagePill(
                                            sender: state.bots.first { $0.id == senderId },
                                            isReply: task.fromBotId == nil,
                                            text: task.userFacingPrompt
                                        )
                                    } else {
                                        userMessage(prompt: task.userFacingPrompt, segments: task.segments, date: task.createdAt)
                                    }
                                }
                                .id(entry.id)
                                .padding(.bottom, bottomSpacing)
                            case .followUp(_, let followUp):
                                userMessage(prompt: followUp.userFacingPrompt, segments: followUp.segments, date: followUp.createdAt)
                                    .id(entry.id)
                                    .padding(.bottom, bottomSpacing)
                            case .reply(let task, let reply, let quote, let progressIndex):
                                ReplyEntryView(
                                    reply: reply,
                                    // 过程折叠只挂在最终回复上
                                    steps: progressIndex == nil ? task.steps : [],
                                    isProgress: progressIndex != nil,
                                    startedAt: task.createdAt,
                                    quote: quote,
                                    isLatest: entry.id == latestReplyId,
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
                            SubagentActivityPanel(state: state, bot: bot)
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
                    .allowsHitTesting(!isUserScrolling)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                // 只看用户手势滚动；程序化滚动（含拖选文字时的自动滚动）不影响交互
                .onScrollPhaseChange { _, phase in
                    let scrolling = phase == .interacting || phase == .decelerating
                    if isUserScrolling != scrolling { isUserScrolling = scrolling }
                }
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
                        // LazyVStack 首次滚底按估算行高定位，末尾几行实例化后高度会变：下一轮再贴底一次
                        DispatchQueue.main.async {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                            hasAppeared = true
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .debugLoadAllTurns)) { _ in
                    visibleTurnLimit = max(visibleTurnLimit, allTasks.count)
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
                BotAvatar(bot: bot, size: Self.emptyAvatarSize)
                    .background { FawnSpots().frame(width: Self.emptyAvatarSize * Self.spotsScale, height: Self.emptyAvatarSize * Self.spotsScale) }
                Text(bot.name)
                    .font(.title2.weight(.semibold))
            }
        } description: {
            Text(bot.summary ?? L("输入消息开始对话，按 @ 可调用工具与上下文", "Type a message to start chatting. Press @ for tools and context."))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Bot 间消息

/// 其他 Bot 发来的请求 / 转交回来的回复：居中的单行胶囊（发送方头像、名字、请求或回复），点按在浮层中查看全文（不改变布局）
private struct BotMessagePill: View {
    let sender: Bot?
    let isReply: Bool
    let text: String

    @State private var isDetailPresented = false

    /// 胶囊内发送方头像直径
    private static let avatarSize: CGFloat = 16
    /// 浮层内发送方头像直径
    private static let detailAvatarSize: CGFloat = 22
    /// 胶囊正文（.caption）的大写字母高度，用于头像与文字垂直居中
    private static let captionCapHeight = NSFont.preferredFont(forTextStyle: .caption1).capHeight
    /// 胶囊最大宽度，避免长消息铺满整行
    private static let maxWidth: CGFloat = 480
    /// 全文浮层宽度
    private static let detailWidth: CGFloat = 360
    /// 全文浮层正文最大高度，超出滚动
    private static let detailMaxTextHeight: CGFloat = 320

    private var senderName: String { sender?.name ?? L("已删除的 Bot", "Deleted Bot") }
    private var verb: String { isReply ? L("回复", "replied") : L("请求", "requested") }

    var body: some View {
        Button { isDetailPresented.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.xs) {
                if let sender {
                    // 头像中心对齐文字中心（基线上方半个大写字母高度）
                    BotAvatar(bot: sender, size: Self.avatarSize, overflows: false)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.captionCapHeight / 2 }
                }
                (Text(senderName).fontWeight(.medium).foregroundStyle(.primary)
                    + Text(" \(verb)" + L("：", ": ")).foregroundStyle(.secondary)
                    + Text(text).foregroundStyle(.secondary))
                    .lineLimit(1)
            }
            .font(.caption)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.vertical, 5)
            .background(.fill.tertiary, in: Capsule())
            // 悬停底须在限宽 frame 之内，否则会铺满 maxWidth
            .hoverRow(in: Capsule())
            .frame(maxWidth: Self.maxWidth)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .help(L("查看全文", "Show full message"))
        .popover(isPresented: $isDetailPresented, arrowEdge: .bottom) { detail }
        .contextMenu {
            Button(L("复制", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(text) }
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(spacing: DS.Spacing.sm) {
                if let sender {
                    BotAvatar(bot: sender, size: Self.detailAvatarSize, overflows: false)
                }
                Text(senderName).font(.headline)
                Text(verb).font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { copyToPasteboard(text) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                // 浮层打开时不让复制按钮抢键盘焦点（否则带一圈焦点框）
                .focusable(false)
                .help(L("复制", "Copy"))
            }
            ScrollView {
                Text(text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.detailMaxTextHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DS.Spacing.lg)
        .frame(width: Self.detailWidth)
    }
}

// MARK: - 轮次视图

/// 对话时间线条目：一个任务展开为主消息、补充（插话）、各条回复、失败 / 停止提示，统一按时间排列。
/// 条目没有紧跟在同一任务之后时（中间插入了别的任务），回复带上原消息引用。
private enum TranscriptEntry: Identifiable {
    case user(DispatchTask)
    case followUp(DispatchTask, TaskFollowUp)
    /// progressIndex：progress 过程说明在任务中的序号（nil 为最终 reply）
    case reply(DispatchTask, TaskReply, quote: String?, progressIndex: Int?)
    /// 失败 / 停止状态行：紧贴该任务最后一条用户消息
    case notice(DispatchTask)
    case reset(DispatchTask)

    /// 回复引用摘要的最大长度
    private static let quoteMaxLength = 40

    var id: String {
        switch self {
        case .user(let task): return "u-\(task.id)"
        case .followUp(_, let followUp): return "f-\(followUp.id)"
        case .reply(let task, _, _, let progressIndex): return progressIndex.map { "p-\(task.id)-\($0)" } ?? "r-\(task.id)"
        case .notice(let task): return "n-\(task.id)"
        case .reset(let task): return "x-\(task.id)"
        }
    }

    var task: DispatchTask {
        switch self {
        case .user(let task), .followUp(let task, _), .reply(let task, _, _, _), .notice(let task), .reset(let task): return task
        }
    }

    var date: Date {
        switch self {
        case .user(let task), .reset(let task): return task.createdAt
        case .followUp(_, let followUp): return followUp.createdAt
        case .reply(_, let reply, _, _): return reply.createdAt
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
    var isReply: Bool { if case .reply = self { return true } else { return false } }
    var isProgress: Bool { if case .reply(_, _, _, let progressIndex) = self { return progressIndex != nil } else { return false } }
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
            raw += task.progressReplies.enumerated().map { .reply(task, $1, quote: nil, progressIndex: $0) }
            // 回传给其他 Bot 的回复只在发起方的对话里显示（胶囊），这里不重复展示
            if let reply = task.reply, task.fromBotId == nil { raw.append(.reply(task, reply, quote: nil, progressIndex: nil)) }
        }
        // 稳定排序：时间相同保持任务内原有先后
        let sorted = raw.enumerated().sorted { lhs, rhs in
            let l = lhs.element.date, r = rhs.element.date
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)

        return sorted.enumerated().map { index, entry in
            let previousTaskId = index > 0 ? sorted[index - 1].task.id : nil
            guard previousTaskId != entry.task.id, case .reply(let task, let reply, _, let progressIndex) = entry else { return entry }
            return .reply(task, reply, quote: quoteSnippet(task.userFacingPrompt), progressIndex: progressIndex)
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
    let steps: [TaskStep]
    /// progress 过程说明：不显示底部操作栏（拷贝与时间），连续几条更紧凑
    let isProgress: Bool
    let startedAt: Date
    let quote: String?
    let isLatest: Bool
    let language: ResolvedLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if let quote { ReplyQuoteLabel(quote: quote) }
            if !steps.isEmpty {
                TaskProcessDisclosure(steps: steps, startedAt: startedAt, finishedAt: reply.createdAt)
            }
            CompletedReplyView(text: reply.text, date: reply.createdAt, isLatest: isLatest, showsActions: !isProgress, language: language)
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

/// 回复顶部的「过程」折叠：默认收起显示步数与用时，展开后按顺序列出 Agent 做过的动作
private struct TaskProcessDisclosure: View {
    let steps: [TaskStep]
    let startedAt: Date
    let finishedAt: Date

    /// 折叠箭头占位宽度，展开后的竖线对齐到箭头中心
    private static let chevronWidth: CGFloat = 10
    /// 步骤列表左侧竖线宽度
    private static let ruleWidth: CGFloat = 1

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Button {
                withAnimation(DS.Motion.quick) { isExpanded.toggle() }
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: Self.chevronWidth)
                    Text(L(
                        "过程 · \(steps.count) 步 · 用时 \(Self.duration(finishedAt.timeIntervalSince(startedAt)))",
                        "Process · \(steps.count) steps · \(Self.duration(finishedAt.timeIntervalSince(startedAt)))"
                    ))
                    .font(.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTextButton()
            .accessibilityHint(isExpanded ? L("收起过程", "Collapse process") : L("展开过程", "Expand process"))

            if isExpanded {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        Text(step.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, DS.Spacing.xxs)
                // 步骤文字与标题文字左对齐
                .padding(.leading, Self.chevronWidth + DS.Spacing.sm)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: Self.ruleWidth)
                        .padding(.leading, (Self.chevronWidth - Self.ruleWidth) / 2)
                }
                .transition(.opacity)
            }
        }
    }

    /// 总用时：「42 秒」「3 分 5 秒」
    private static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let (m, sec) = (total / 60, total % 60)
        if m == 0 { return L("\(sec) 秒", "\(sec)s") }
        return sec == 0 ? L("\(m) 分", "\(m)m") : L("\(m) 分 \(sec) 秒", "\(m)m \(sec)s")
    }
}

// MARK: - 回复展示与操作栏

/// 缓存回复文本的媒体引用提取结果，避免悬停触发 body 重算时反复执行正则与磁盘检查
@MainActor
private enum ReplyAttachmentCache {
    /// 最多缓存的回复数（与 MarkdownCache 一致）
    private static let capacity = 512
    private static var storage = BoundedCache<String, [MediaReference]>(capacity: capacity)

    static func attachments(for markdown: String) -> [MediaReference] {
        if let cached = storage[markdown] { return cached }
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
    /// 是否显示底部操作栏（progress 过程说明不显示）
    let showsActions: Bool
    let language: ResolvedLanguage

    @State private var isHovering = false

    nonisolated static func == (lhs: CompletedReplyView, rhs: CompletedReplyView) -> Bool {
        lhs.text == rhs.text && lhs.date == rhs.date && lhs.isLatest == rhs.isLatest && lhs.showsActions == rhs.showsActions && lhs.language == rhs.language
    }

    var body: some View {
        let attachments = ReplyAttachmentCache.attachments(for: text)
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            MarkdownView(text)
            if !attachments.isEmpty {
                MediaAttachmentGallery(items: attachments, alignment: .leading)
            }
            if showsActions {
                ReplyActionBar(text: text, date: date)
                    .opacity(isHovering || isLatest ? 1 : 0)
            }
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
                    .contentShape(Circle())
            }
            .hoverIconButton()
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
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTextButton()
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
