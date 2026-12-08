import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 对话流单行宿主视图（与 Mac 共用 TranscriptRowBody，由 diffable snapshot 按行指纹按需重配）
struct ChatRowCell: View {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    let surface: BotSurface?
    let mentionNames: [String]
    let chatFontSize: ChatFontSize
    let isProcessExpanded: Bool
    let isUserMessageExpanded: Bool
    let onToggleProcess: (String) -> Void
    let onToggleUserMessageExpanded: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onQuoteMessage: (String, QuotedMessage.Source, String?, String) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let onSurfaceAction: (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    var body: some View {
        TranscriptRowBody(
            row: row,
            senderBot: senderBot,
            chatFontSize: chatFontSize,
            isProcessExpanded: isProcessExpanded,
            onToggleProcess: onToggleProcess,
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
                isExpanded: isUserMessageExpanded,
                onToggleExpanded: { onToggleUserMessageExpanded(row.id) },
                onJumpToQuote: onJumpToTarget,
                onQuote: { text in
                    onQuoteMessage(taskId, .user, followUpId, text)
                }
            )
            .equatable()
        case .groupReply(_, _, let blocks, let fallbackText, let items, let imagePixelSizes, _):
            if let senderBot {
                GroupReplyBubble(bot: senderBot) {
                    GroupReplyContent(blocks: blocks, fallbackText: fallbackText, mentionNames: mentionNames, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize) {
                        if !items.isEmpty {
                            RemoteAttachmentList(items: items)
                        }
                    }
                }
            }
        case .replyAttachments(_, let items, _, _):
            RemoteAttachmentList(items: items)
        case .a2uiSurface:
            if let surface {
                InlineA2UISurfaceCard(surface: surface) { name, context, data in
                    onSurfaceAction(surface, name, context, data)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        default:
            EmptyView()
        }
    }
}

/// 独立思考态尾行视图：只订阅当前 Bot 的实时状态与工具活动，高频更新不触发列表 snapshot diff
struct ChatThinkingTailView: View {
    let mirror: EngineMirror
    let bot: Bot
    let startedAt: Date

    var body: some View {
        let status = mirror.status(of: bot)
        let isWaitingForUser = mirror.isWaitingForUser(bot)
        let label = status.thinkingLabel(agentName: mirror.agent(for: bot)?.name, isWaitingForUser: isWaitingForUser)
        ThinkingStatusLine(label: label, isWaitingForUser: isWaitingForUser, progress: status.progress, startedAt: startedAt)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
