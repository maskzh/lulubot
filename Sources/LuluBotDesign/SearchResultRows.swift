import LuluBotClient
import LuluBotCore
import SwiftUI

/// 消息搜索结果行（Mac 侧栏与 iOS 搜索页共用）：发送者、时间与带关键词高亮的命中片段
public struct MessageSearchHitRow: View {
    let hit: SearchMessageHit
    let conversationName: String
    let query: String
    /// 命中会话已关闭（无开放目标），仅可查看历史摘要
    let isClosed: Bool

    public init(hit: SearchMessageHit, conversationName: String, query: String, isClosed: Bool) {
        self.hit = hit
        self.conversationName = conversationName
        self.query = query
        self.isClosed = isClosed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            HStack(spacing: DS.Spacing.sm) {
                Text(senderLabel)
                    .font(DS.Typography.compactMeta)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if isClosed {
                    Text(L("会话已关闭", "Session Closed"))
                        .font(DS.Typography.compactMeta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: DS.Spacing.xs)
                Text(ChatTimeFormat.listStamp(hit.createdAt))
                    .font(DS.Typography.compactMeta)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Text(searchHighlightedText(
                ConversationSearch.snippet(in: hit.text, query: query),
                query: query,
                baseFont: .subheadline
            ))
            .font(DS.Typography.listMeta)
            .foregroundStyle(.primary)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
        }
        .padding(.vertical, DS.Spacing.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var senderLabel: String {
        if hit.isFromUser { return L("我", "Me") }
        if let sender = hit.sender, !sender.isEmpty { return sender }
        return conversationName
    }
}

/// 消息搜索结果分组标题（Mac 侧栏与 iOS 搜索页共用）：左侧头像与会话名、右侧命中数量
public struct SearchResultGroupHeader: View {
    let group: MessageSearchGroup

    public init(group: MessageSearchGroup) {
        self.group = group
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            switch group.avatar {
            case .bot(let bot):
                BotAvatar(bot: bot, size: DS.Avatar.sm)
            case .none:
                EmptyView()
            }
            Text(group.name)
                .font(DS.Typography.compactTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: DS.Spacing.xs)
            Text(L("匹配 \(group.totalHits) 条", "\(group.totalHits) matches"))
                .font(DS.Typography.compactMeta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .environment(\.remoteFiles, group.remoteFiles)
        .textCase(nil)
    }
}

/// 将文本中命中搜索词的部分标成品牌色加粗，其余保持原样
public func searchHighlightedText(_ text: String, query: String, baseFont: Font) -> AttributedString {
    let ranges = ConversationSearch.matchRanges(in: text, query: query)
    guard !ranges.isEmpty else { return AttributedString(text) }
    var result = AttributedString()
    var cursor = text.startIndex
    for range in ranges {
        result += AttributedString(String(text[cursor..<range.lowerBound]))
        var matched = AttributedString(String(text[range]))
        matched.foregroundColor = BrandTheme.accent
        matched.font = baseFont.weight(.semibold)
        result += matched
        cursor = range.upperBound
    }
    result += AttributedString(String(text[cursor...]))
    return result
}
