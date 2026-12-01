import AppKit
import LuluBotCore
import Observation
import SwiftUI

/// 高性能对话记录（主窗口与 Bot 独立窗口共用同一套实现）：
/// - 数据源走按 Bot 隔离的 `BotConversationModel`（后台预编译 Markdown、附件、图片头尺寸与文件属性，并展平为细粒度块行）
/// - 滚动容器走 macOS 原生 SwiftUI `List`（底层 NSTableView 复用池），按块增量实例化，100% 保留系统原生 `safeAreaBar` 软边缘模糊虚化
/// - 拆分独立模块：行内子组件（ChatTranscriptComponents）、用户气泡（SentMessageBubbleView）、思考与子 Agent 面板（SubagentActivityView）、交互卡片（BotInteractionCards）
struct ChatTranscriptView: View {
    @Bindable var state: AppState
    let bot: Bot

    /// 对话内容的最大阅读宽度（与输入框共用 WindowLayout.maxContentWidth）
    static var readableWidth: CGFloat { WindowLayout.maxContentWidth }

    var body: some View {
        let model = state.conversationModel(for: bot.id)
        ChatTranscriptBody(state: state, bot: bot, model: model)
            .id(bot.id)
            .environment(\.openURL, OpenURLAction { url in
                handleOpenURL(url)
            })
    }

    /// 统一处理对话流中的链接点击：file:// 走 Quick Look / Finder，缺失给轻提示，其余交系统默认打开
    private func handleOpenURL(_ url: URL) -> OpenURLAction.Result {
        guard url.isFileURL else {
            return .systemAction
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            state.statusBanner = L("「\(name)」不存在或已移动", "\"\(name)\" does not exist or was moved")
            return .handled
        }
        if isDirectory.boolValue {
            NSWorkspace.shared.open(url)
        } else {
            QuickLookPresenter.shared.preview(url: url)
        }
        return .handled
    }
}

/// 隔离「回到底部」按钮的可见状态，跨越 120pt 阈值时只动画该浮层按钮，List 本体零重算
@MainActor
@Observable
private final class ScrollAwayState {
    var isAway = false
}

/// 收到回复时智能滚动所需的测量值：普通引用不参与渲染，读写不触发 List 重算
@MainActor
private final class ReplyScrollMeasure {
    /// 聊天视口可读高度（扣除顶栏与输入框遮挡）
    var viewportHeight: CGFloat = 0
    /// 已实例化行的实测高度（rowId -> height），每次判定后清空
    var rowHeights: [String: CGFloat] = [:]
}

/// 发送消息或重试后的滚底协调器：合并同帧触发并在新行（用户气泡与思考态）高度落定后补滚到底部，不触发 List 重算
@MainActor
private final class SendScrollState {
    /// 发送后持续跟踪新行异步布局并补滚到底部的窗口时长
    private static let followWindow: Duration = .milliseconds(450)

    /// 当前是否处于发送后跟随底部窗口内
    private(set) var isFollowing = false
    /// 合并同一帧内 latestUserKey 与 pendingCount 触发的重复滚底调度
    private var scheduledInitialScroll = false
    private var expireTask: Task<Void, Never>?

    func beginFollowing(scroll: @escaping @MainActor () -> Void) {
        isFollowing = true
        expireTask?.cancel()
        expireTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.followWindow)
            guard !Task.isCancelled else { return }
            self?.isFollowing = false
        }
        guard !scheduledInitialScroll else { return }
        scheduledInitialScroll = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledInitialScroll = false
            guard self.isFollowing else { return }
            scroll()
        }
    }

    func cancel() {
        isFollowing = false
        scheduledInitialScroll = false
        expireTask?.cancel()
        expireTask = nil
    }
}

/// 隔离层：只订阅当前 bot 自己的 `BotConversationModel`，后台其他 Bot 刷步数或完成回复零触发本视图重算
private struct ChatTranscriptBody: View {
    let state: AppState
    let bot: Bot
    @Bindable var model: BotConversationModel

    /// 空对话页头像直径
    private static let emptyAvatarSize: CGFloat = 56
    /// 空对话页斑点装饰区域相对头像的倍数
    private static let spotsScale: CGFloat = 3
    /// 距离底部超过该阈值时显示「回到底部」按钮
    private static let jumpButtonThreshold: CGFloat = 120
    /// 底部锚点行 ID
    private static let bottomAnchorId = "chat-transcript-bottom"

    @State private var scrollAway = ScrollAwayState()
    @State private var hoverTracker = ReplyHoverTracker()
    @State private var replyScrollMeasure = ReplyScrollMeasure()
    @State private var sendScroll = SendScrollState()
    @State private var hasAppeared = false
    /// 已展开「过程」折叠的回复 ID
    @State private var expandedProcessReplyIds: Set<String> = []

    var body: some View {
        if model.displayRows.isEmpty && model.hiddenCount == 0 && model.pendingStartDate == nil {
            emptyState
        } else {
            ScrollViewReader { proxy in
                List {
                    if model.hiddenCount > 0 {
                        rowContainer(topPadding: DS.Spacing.md) {
                            Button {
                                model.loadMore()
                            } label: {
                                Label(
                                    L("加载更早的 \(model.hiddenCount) 条消息", "Load \(model.hiddenCount) earlier messages"),
                                    systemImage: "clock.arrow.circlepath"
                                )
                                .font(.subheadline)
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
                        .id("__load_more__")
                    }

                    ForEach(model.displayRows) { row in
                        let isFirst = model.hiddenCount == 0 && row.id == model.displayRows.first?.id
                        let senderBot: Bot? = {
                            if case .botPill(let senderId, _, _) = row.kind {
                                return state.bots.first { $0.id == senderId }
                            }
                            return nil
                        }()
                        let isProcessExpanded: Bool = {
                            if case .replyHeader(let replyId, _, _, _, _) = row.kind {
                                return expandedProcessReplyIds.contains(replyId)
                            }
                            return false
                        }()

                        rowContainer(topPadding: isFirst ? DS.Spacing.md : 0) {
                            FlatTranscriptRowView(
                                row: row,
                                senderBot: senderBot,
                                language: L10n.resolved,
                                chatFontSize: state.featureSettings.chatFontSize,
                                isProcessExpanded: isProcessExpanded,
                                hoverTracker: hoverTracker,
                                onToggleProcess: { replyId in
                                    withAnimation(DS.Motion.quick) {
                                        if expandedProcessReplyIds.contains(replyId) {
                                            expandedProcessReplyIds.remove(replyId)
                                        } else {
                                            expandedProcessReplyIds.insert(replyId)
                                        }
                                    }
                                },
                                onRetryTask: { state.retryTask($0) },
                                onQuoteReply: { taskId, text in
                                    state.quoteReply(taskId: taskId, text: text, for: bot.id)
                                },
                                onMissingFile: { title in
                                    state.statusBanner = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted")
                                }
                            )
                            .equatable()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                replyScrollMeasure.rowHeights[row.id] = height
                            }
                        }
                        .id(row.id)
                    }

                    // 唯一思考态 / 子 Agent 面板始终位于时间线末尾
                    if let pendingStartDate = model.pendingStartDate {
                        rowContainer {
                            AssistantThinkingView(
                                state: state,
                                bot: bot,
                                startedAt: pendingStartDate
                            )
                            .padding(.bottom, DS.Spacing.section)
                        }
                        .id("__thinking__")
                    } else if !state.subagents(for: bot).isEmpty {
                        rowContainer {
                            SubagentActivityPanel(state: state, bot: bot)
                                .padding(.bottom, DS.Spacing.section)
                        }
                        .id("__subagents__")
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorId)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 1)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let overflow = geometry.contentSize.height - geometry.visibleRect.height
                    guard overflow > 1 else { return false }
                    return geometry.contentSize.height - geometry.visibleRect.maxY > Self.jumpButtonThreshold
                } action: { _, away in
                    guard hasAppeared, scrollAway.isAway != away else { return }
                    scrollAway.isAway = away
                }
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
                } action: { _, height in
                    replyScrollMeasure.viewportHeight = height
                }
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentSize.height
                } action: { oldHeight, newHeight in
                    // 发送消息后若思考态等新行晚一帧完成真实行高布局，补滚到最底部确保 loading 完整可见
                    guard hasAppeared, sendScroll.isFollowing, newHeight > oldHeight else { return }
                    withAnimation(DS.Motion.standard) {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                    }
                }
                .onAppear {
                    if !hasAppeared {
                        proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        DispatchQueue.main.async {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                            hasAppeared = true
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .debugLoadAllTurns)) { _ in
                    model.loadAll()
                }
                .onChange(of: model.latestUserKey) { oldKey, newKey in
                    guard hasAppeared, newKey != nil, oldKey != newKey else { return }
                    sendScroll.beginFollowing {
                        withAnimation(DS.Motion.standard) {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: model.pendingCount) { oldCount, newCount in
                    // 仅在点击「重试」或新任务进入 pending 时滚底；收到回复由 arrivedReplyId 按高度智能滚动
                    guard hasAppeared, newCount > oldCount else { return }
                    sendScroll.beginFollowing {
                        withAnimation(DS.Motion.standard) {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: model.arrivedReplyId) { _, replyId in
                    // 收到回复时终止发送跟随，交由 ReplyScrollPolicy 判定；用户翻阅历史时不打扰
                    sendScroll.cancel()
                    guard hasAppeared, let replyId, !scrollAway.isAway else { return }
                    DispatchQueue.main.async {
                        scrollToArrivedReply(replyId, proxy: proxy)
                    }
                }
                .overlay(alignment: .bottom) {
                    JumpToBottomOverlay(scrollAway: scrollAway) {
                        withAnimation(DS.Motion.standard) {
                            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    /// 回复不超过视口高度时滚到底部，否则让回复顶部对齐视口顶部
    private func scrollToArrivedReply(_ replyId: String, proxy: ScrollViewProxy) {
        let rowIds = model.displayRows.filter { $0.kind.replyId == replyId }.map(\.id)
        let target = ReplyScrollPolicy.target(
            rowHeights: rowIds.map { replyScrollMeasure.rowHeights[$0] },
            viewportHeight: replyScrollMeasure.viewportHeight
        )
        replyScrollMeasure.rowHeights = [:]
        guard let target, let firstRowId = rowIds.first else { return }
        withAnimation(DS.Motion.standard) {
            switch target {
            case .bottom:
                proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
            case .replyTop:
                proxy.scrollTo(firstRowId, anchor: .top)
            }
        }
    }

    private func rowContainer<Content: View>(
        topPadding: CGFloat = 0,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: ChatTranscriptView.readableWidth, alignment: .leading)
            .padding(.horizontal, WindowLayout.transcriptHorizontalPadding)
            .padding(.top, topPadding)
            .frame(maxWidth: .infinity, alignment: .center)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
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

/// 独立的「回到底部」浮层按钮：只订阅 ScrollAwayState，显隐动画绝不触发 List 重算
private struct JumpToBottomOverlay: View {
    var scrollAway: ScrollAwayState
    let onTap: () -> Void

    var body: some View {
        Group {
            if scrollAway.isAway {
                Button(action: onTap) {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.semibold))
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
        .animation(DS.Motion.quick, value: scrollAway.isAway)
    }
}

// MARK: - 扁平单行渲染（完全脱离 AppState，顶层 Equatable 隔离）

private struct FlatTranscriptRowView: View, Equatable {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    let language: ResolvedLanguage
    let chatFontSize: ChatFontSize
    let isProcessExpanded: Bool
    let hoverTracker: ReplyHoverTracker
    let onToggleProcess: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onQuoteReply: (String, String) -> Void
    let onMissingFile: (String) -> Void

    nonisolated static func == (lhs: FlatTranscriptRowView, rhs: FlatTranscriptRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.senderBot == rhs.senderBot
            && lhs.language == rhs.language
            && lhs.chatFontSize == rhs.chatFontSize
            && lhs.isProcessExpanded == rhs.isProcessExpanded
    }

    var body: some View {
        // 属于某条回复的扁平行携带统一 replyId，把悬停热区覆盖到含 bottomPadding 的整行，跨块移动零缝隙
        if let replyId = row.kind.replyId {
            rowBody
                .padding(.bottom, row.bottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { hoverTracker.setHovering($0, rowId: row.id, replyId: replyId) }
        } else {
            rowBody
                .padding(.bottom, row.bottomPadding)
        }
    }

    @ViewBuilder
    private var rowBody: some View {
        switch row.kind {
        case .timeSeparator(let date, let isFirst):
            Text(ChatTimeFormat.separator(date))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, isFirst ? DS.Spacing.xs : DS.Spacing.md)
                .padding(.bottom, DS.Spacing.xl)

        case .reset(let date):
            ContextResetDivider(date: date)
                .padding(.vertical, 14)

        case .botPill(_, let isReply, let text):
            BotMessagePill(sender: senderBot, isReply: isReply, text: text)

        case .userMessage(let prompt, let segments, let date, let reachableFilePaths, let attributedTexts):
            UserMessageView(
                prompt: prompt,
                segments: segments,
                date: date,
                language: language,
                chatFontSize: chatFontSize,
                reachableFilePaths: reachableFilePaths,
                attributedTexts: attributedTexts,
                onMissingFile: onMissingFile
            )
            .equatable()

        case .replyHeader(let replyId, let quote, let steps, let startedAt, let finishedAt):
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                if let quote { ReplyQuoteLabel(quote: quote) }
                if !steps.isEmpty {
                    TaskProcessDisclosure(
                        steps: steps,
                        startedAt: startedAt,
                        finishedAt: finishedAt,
                        isExpanded: isProcessExpanded,
                        onToggle: { onToggleProcess(replyId) }
                    )
                }
            }

        case .replyBlock(_, let block, let imagePixelSizes):
            MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

        case .replyFallbackText(_, let text):
            Text(text)
                .font(.system(size: chatFontSize.bodyPointSize))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

        case .replyAttachments(_, let items, let imagePixelSizes, let fileSubtitles):
            MediaAttachmentGallery(
                items: items,
                alignment: .leading,
                imagePixelSizes: imagePixelSizes,
                fileSubtitles: fileSubtitles
            )
            .equatable()

        case .replyActions(let replyId, let taskId, let text, let date, let isLatest):
            ReplyActionBar(
                replyId: replyId,
                text: text,
                date: date,
                isLatest: isLatest,
                hoverTracker: hoverTracker,
                onQuote: { onQuoteReply(taskId, text) }
            )

        case .notice(let task):
            TaskStatusFooter(task: task) { onRetryTask(task) }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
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
