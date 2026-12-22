import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 搜索结果分组标题的头像来源
enum MessageSearchAvatar {
    /// 单聊 Bot 头像
    case bot(Bot)
    /// 群聊成员拼图头像
    case group([Bot])
    /// 未找到对应会话时不显示头像
    case none
}

/// 跨服务器会话消息搜索结果分组
struct MessageSearchGroup: Identifiable {
    let ref: ConversationRef
    let name: String
    let avatar: MessageSearchAvatar
    /// 分组所属连接的远程文件环境（用于加载头像）
    let remoteFiles: RemoteFiles
    let totalHits: Int
    let hits: [SearchMessageHit]

    var id: String { ref.compositeKey }
}

/// iOS 首页会话消息搜索状态：输入防抖、跨所有已连接服务器请求并丢弃过期结果
@MainActor
@Observable
final class BotListSearchModel {
    /// 输入防抖等待时长
    private static let debounce: Duration = .milliseconds(220)

    /// 结果对应的查询词（与输入不同时视为仍在搜索，避免展示旧结果）
    private(set) var resultsQuery = ""
    /// 结果对应的搜索范围（查询词 + 服务器连接），范围变化时即使查询词不变也要重新搜索
    private var resultsKey = ""
    private(set) var groups: [MessageSearchGroup] = []
    private(set) var isSearching = false
    /// 请求代次：查询变化后旧请求的结果直接丢弃
    @ObservationIgnored private var generation: UInt64 = 0

    /// 按最新输入更新搜索；任务被取消（下一次输入或离开页面）时静默退出
    func update(query rawQuery: String, connections: [ServerConnection<ConversationModels>]) async {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "" : "\(trimmed)|\(connections.map(\.id).joined(separator: ","))"
        // 同一查询与范围已有结果时无需重搜；上次被取消而没拿到结果时允许重新搜索
        guard !(key == resultsKey && !isSearching) else { return }
        generation &+= 1
        let current = generation
        guard !trimmed.isEmpty else {
            resultsKey = ""
            resultsQuery = ""
            groups = []
            isSearching = false
            return
        }
        isSearching = true
        // 任务被取消（输入变化或页面离开）时若仍是最新代次，必须复位加载态，避免界面卡在加载圈
        defer {
            if current == generation { isSearching = false }
        }
        do {
            try await Task.sleep(for: Self.debounce)
        } catch {
            return
        }
        guard !Task.isCancelled, current == generation else { return }
        // 并发请求所有已连接服务器，避免服务器数量增加时耗时线性叠加
        let activeConnections = connections.filter(\.isConnected)
        let tasks = activeConnections.map { connection in
            Task { @MainActor in
                await self.searchGroups(on: connection, query: trimmed)
            }
        }
        var collected: [MessageSearchGroup] = []
        for task in tasks {
            collected.append(contentsOf: await task.value)
        }
        guard !Task.isCancelled, current == generation else { return }
        collected.sort { lhs, rhs in
            let left = lhs.hits.first?.createdAt ?? .distantPast
            let right = rhs.hits.first?.createdAt ?? .distantPast
            return left > right
        }
        groups = collected
        resultsQuery = trimmed
        resultsKey = key
        isSearching = false
    }

    /// 请求单个服务器的搜索命中并转换为带头像信息的结果分组
    private func searchGroups(on connection: ServerConnection<ConversationModels>, query: String) async -> [MessageSearchGroup] {
        guard let page = await connection.searchMessages(query: query) else { return [] }
        let mirror = connection.session.mirror
        return page.conversations.map { group in
            let avatar: MessageSearchAvatar
            switch mirror.target(for: group.conversationId) {
            case .bot(let bot): avatar = .bot(bot)
            case .group(let target): avatar = .group(mirror.members(of: target))
            case nil: avatar = .none
            }
            return MessageSearchGroup(
                ref: ConversationRef(serverId: connection.id, conversationId: group.conversationId),
                name: group.name,
                avatar: avatar,
                remoteFiles: connection.session.remoteFiles,
                totalHits: group.totalHits,
                hits: group.hits
            )
        }
    }
}

/// 消息搜索结果行：发送者、时间与带关键词高亮的命中片段
struct MessageSearchHitRow: View {
    let hit: SearchMessageHit
    let conversationName: String
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            HStack(spacing: DS.Spacing.sm) {
                Text(senderLabel)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: DS.Spacing.xs)
                Text(ChatTimeFormat.listStamp(hit.createdAt))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Text(searchHighlightedText(
                ConversationSearch.snippet(in: hit.text, query: query),
                query: query,
                baseFont: .subheadline
            ))
            .font(.subheadline)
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

/// 将文本中命中搜索词的部分标成品牌色加粗，其余保持原样
func searchHighlightedText(_ text: String, query: String, baseFont: Font) -> AttributedString {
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
