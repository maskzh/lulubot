import Foundation
import LuluBotCore
import Observation

/// 搜索结果分组标题的头像来源
public enum MessageSearchAvatar {
    /// 话题所属 Bot 头像
    case bot(Bot)
    /// 未找到对应话题时不显示头像
    case none
}

/// 跨服务器会话消息搜索结果分组
public struct MessageSearchGroup: Identifiable, @unchecked Sendable {
    public let ref: ConversationRef
    public let name: String
    public let avatar: MessageSearchAvatar
    /// 分组所属连接的远程文件环境（用于加载头像）
    public let remoteFiles: RemoteFiles
    public let totalHits: Int
    public let hits: [SearchMessageHit]
    /// 所属项目 ID（项目话题 / 项目角色默认话题），私聊为 nil
    public let projectId: String?

    public var id: String { ref.compositeKey }

    public init(
        ref: ConversationRef,
        name: String,
        avatar: MessageSearchAvatar,
        remoteFiles: RemoteFiles,
        totalHits: Int,
        hits: [SearchMessageHit],
        projectId: String? = nil
    ) {
        self.ref = ref
        self.name = name
        self.avatar = avatar
        self.remoteFiles = remoteFiles
        self.totalHits = totalHits
        self.hits = hits
        self.projectId = projectId
    }
}

/// 会话消息搜索状态机（Mac 与 iOS 共用）：输入防抖、跨所有已连接服务器并发请求并丢弃过期结果
@MainActor
@Observable
public final class ConversationSearchModel<Models: ServerConversationModels> {
    /// 默认输入防抖等待时长
    public static var defaultDebounce: Duration { .milliseconds(220) }

    /// 结果对应的查询词（与输入不同时视为仍在搜索，避免展示旧结果）
    public private(set) var resultsQuery = ""
    /// 结果对应的搜索范围（查询词 + 服务器连接），范围变化时即使查询词不变也要重新搜索
    private var resultsKey = ""
    public private(set) var groups: [MessageSearchGroup] = []
    public private(set) var isSearching = false
    /// 请求代次：查询变化后旧请求的结果直接丢弃
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private let debounce: Duration
    /// 单服搜索请求（缺省走连接上的 searchMessages，测试可注入替身）
    @ObservationIgnored private let search: @MainActor (ServerConnection<Models>, String) async -> SearchMessagesPage?
    /// 判定连接是否参与搜索（缺省取连接实际连接态）
    @ObservationIgnored private let isConnected: @MainActor (ServerConnection<Models>) -> Bool

    /// projectsOnly 为 true 时只搜项目会话（项目页），默认只搜单聊与群聊（对话页）
    public convenience init(debounce: Duration = ConversationSearchModel.defaultDebounce, projectsOnly: Bool = false) {
        self.init(
            debounce: debounce,
            search: { connection, query in await connection.searchMessages(query: query, projectsOnly: projectsOnly) },
            isConnected: { $0.isConnected }
        )
    }

    init(
        debounce: Duration,
        search: @escaping @MainActor (ServerConnection<Models>, String) async -> SearchMessagesPage?,
        isConnected: @escaping @MainActor (ServerConnection<Models>) -> Bool
    ) {
        self.debounce = debounce
        self.search = search
        self.isConnected = isConnected
    }

    /// 按最新输入更新搜索；任务被取消（下一次输入或离开页面）时静默退出
    public func update(query rawQuery: String, connections: [ServerConnection<Models>]) async {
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
            try await Task.sleep(for: debounce)
        } catch {
            return
        }
        guard !Task.isCancelled, current == generation else { return }
        // 并发请求所有已连接服务器，避免服务器数量增加时耗时线性叠加
        let activeConnections = connections.filter(isConnected)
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
    private func searchGroups(on connection: ServerConnection<Models>, query: String) async -> [MessageSearchGroup] {
        guard let page = await search(connection, query) else { return [] }
        let mirror = connection.session.mirror
        return page.conversations.filter { !mirror.isSystemBackgroundConversation($0.conversationId) }.map { group in
            let avatar: MessageSearchAvatar
            if let target = mirror.target(for: group.conversationId) {
                avatar = .bot(target.bot)
            } else {
                avatar = .none
            }
            return MessageSearchGroup(
                ref: ConversationRef(serverId: connection.id, conversationId: group.conversationId),
                name: group.name,
                avatar: avatar,
                remoteFiles: connection.session.remoteFiles,
                totalHits: group.totalHits,
                hits: group.hits,
                projectId: mirror.projectId(forConversation: group.conversationId)
            )
        }
    }
}
