import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 对话流单行宿主视图（与 Mac 共用 TranscriptRowBody，由 diffable snapshot 按行指纹按需重配）
struct ChatRowCell: View {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    let surface: BotSurface?
    /// 历史归档卡片只读，不响应交互
    let isSurfaceReadOnly: Bool
    let chatFontSize: ChatFontSize
    let isRowExpanded: Bool
    let onToggleRowExpanded: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onQuoteMessage: (String, QuotedMessage.Source, String?, String) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let onSurfaceAction: (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    var body: some View {
        TranscriptRowBody(
            row: row,
            senderBot: senderBot,
            chatFontSize: chatFontSize,
            onRetryTask: onRetryTask,
            onJumpToTarget: onJumpToTarget
        ) {
            iOSRow
        }
        .transcriptRowSpacing(row)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var iOSRow: some View {
        switch row.kind {
        case .userMessage(let taskId, let followUpId, let prompt, let segments, let date, let imSource, let reachableFilePaths, let attributedTexts):
            UserMessageView(
                prompt: prompt,
                segments: segments,
                date: date,
                imSource: imSource,
                chatFontSize: chatFontSize,
                reachableFilePaths: reachableFilePaths,
                attributedTexts: attributedTexts,
                isExpanded: isRowExpanded,
                onToggleExpanded: { onToggleRowExpanded(row.id) },
                onJumpToQuote: onJumpToTarget,
                onQuote: { text in
                    onQuoteMessage(taskId, .user, followUpId, text)
                }
            )
            .equatable()
        case .replyAttachments(_, let items, let imagePixelSizes, let fileSubtitles):
            RemoteAttachmentList(allItems: items, imagePixelSizes: imagePixelSizes, fileSubtitles: fileSubtitles)
        case .a2uiSurface:
            if let surface {
                InlineA2UISurfaceCard(surface: surface, isReadOnly: isSurfaceReadOnly) { name, context, data in
                    onSurfaceAction(surface, name, context, data)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            EmptyView()
        }
    }
}

/// 独立思考态尾行视图：只订阅当前话题的实时状态与工具活动，高频更新不触发列表 snapshot diff
struct ChatThinkingTailView: View {
    let mirror: EngineMirror
    let bot: Bot
    let threadId: String
    let startedAt: Date

    var body: some View {
        // 订阅工具动作最短展示到期刷新，收口在展示思考态文案的叶子视图
        let _ = mirror.activityDisplayTick
        let status = mirror.status(ofThread: threadId)
        let isWaitingForUser = mirror.isWaitingForUser(threadId: threadId)
        let label = status.thinkingLabel(agentName: mirror.agent(for: bot)?.name, isWaitingForUser: isWaitingForUser)
        let step = mirror.activityStep(forThread: threadId)
        ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt, step: step)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 回复正文单元格内容：原生 Markdown 视图（与 Mac 共用 `TranscriptMarkdownView`），行高由列表控制器按宽度预先算出
struct ReplyMarkdownContentConfiguration: UIContentConfiguration, Equatable {
    let markdown: TranscriptMarkdownView.Configuration
    /// 列表顶部留白（行外）
    let topMargin: CGFloat
    /// 列表尾部留白（行外）
    let bottomMargin: CGFloat
    /// 行上外补（含在正文块预览 / 高亮区域内）
    let blockTopPadding: CGFloat
    /// 行下外补（含在正文块预览 / 高亮区域内）
    let blockBottomPadding: CGFloat
    /// 左右边距（与其他行的 `UIHostingConfiguration.margins` 一致）
    let horizontalMargin: CGFloat
    var onOpenURL: (URL) -> Void = { _ in }

    func makeContentView() -> UIView & UIContentView { ReplyMarkdownContentView(configuration: self) }
    func updated(for _: UIConfigurationState) -> Self { self }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown && lhs.topMargin == rhs.topMargin && lhs.bottomMargin == rhs.bottomMargin
            && lhs.blockTopPadding == rhs.blockTopPadding && lhs.blockBottomPadding == rhs.blockBottomPadding
            && lhs.horizontalMargin == rhs.horizontalMargin
    }
}

private final class ReplyMarkdownContentView: UIView, UIContentView {
    /// 正文块容器（含行上下外补）：长按预览与定位高亮只框它，不含列表首尾留白
    private let blockView = UIView()
    private let markdownView = TranscriptMarkdownView()
    private var current: ReplyMarkdownContentConfiguration

    var configuration: UIContentConfiguration {
        get { current }
        set {
            guard let next = newValue as? ReplyMarkdownContentConfiguration else { return }
            current = next
            apply()
        }
    }

    init(configuration: ReplyMarkdownContentConfiguration) {
        current = configuration
        super.init(frame: .zero)
        // 长按交给列表弹整条回复的菜单，正文划词由菜单「选择文本」进入
        markdownView.allowsLongPressSelection = false
        blockView.clipsToBounds = false
        blockView.addSubview(markdownView)
        addSubview(blockView)
        apply()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    private func apply() {
        markdownView.configure(current.markdown)
        markdownView.onOpenURL = current.onOpenURL
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        blockView.frame = CGRect(
            x: 0,
            y: current.topMargin,
            width: bounds.width,
            height: max(0, bounds.height - current.topMargin - current.bottomMargin)
        )
        markdownView.frame = CGRect(
            x: current.horizontalMargin,
            y: current.blockTopPadding,
            width: max(0, blockView.bounds.width - 2 * current.horizontalMargin),
            height: max(0, blockView.bounds.height - current.blockTopPadding - current.blockBottomPadding)
        )
    }
}
