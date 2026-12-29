import Foundation

/// 会话深链解析与构造（`lulubot://open?conversation=<id>&project=<pid>&server=<serverId>`，Mac、iOS 与菜单栏 Helper 共用）
public enum ConversationDeepLink {
    /// 主 URL Scheme
    public static let scheme = "lulubot"
    /// 兼容旧版菜单栏与外部调用方的 URL Scheme
    public static let legacyScheme = "lulu"
    /// 打开会话的 host 名称
    public static let openHost = "open"
    /// 指定目标会话 ID 的查询参数名
    public static let conversationQueryKey = "conversation"
    /// 指定目标项目 ID 的查询参数名
    public static let projectQueryKey = "project"
    /// 指定目标服务器标识的查询参数名
    public static let serverQueryKey = "server"

    /// 深链解析出的结构化目标（会话与项目至少一个非空）
    public struct Target: Equatable, Sendable {
        public let conversationId: String?
        public let projectId: String?
        public let serverId: String?

        public init(conversationId: String? = nil, projectId: String? = nil, serverId: String? = nil) {
            self.conversationId = conversationId
            self.projectId = projectId
            self.serverId = serverId
        }
    }

    /// 解析结构化深链目标：支持仅会话、会话+项目与仅项目三种形式；不匹配或全部为空时返回 nil
    public static func parse(from url: URL) -> Target? {
        guard let rawScheme = url.scheme?.lowercased(),
              rawScheme == scheme || rawScheme == legacyScheme,
              url.host?.lowercased() == openHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let queryItems = components.queryItems ?? []
        /// 读取并去除首尾空白，空串视为未提供
        func value(for key: String) -> String? {
            guard let raw = queryItems.first(where: { $0.name == key })?.value else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let conversationId = value(for: conversationQueryKey)
        let projectId = value(for: projectQueryKey)
        let serverId = value(for: serverQueryKey)
        guard conversationId != nil || projectId != nil else { return nil }
        return Target(conversationId: conversationId, projectId: projectId, serverId: serverId)
    }

    /// 构造规范化的打开深链：查询参数经 `URLComponents` 正确转义，未提供会话或项目目标时返回 nil
    public static func openURL(
        conversationId: String? = nil,
        projectId: String? = nil,
        serverId: String? = nil
    ) -> URL? {
        func normalize(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        let cid = normalize(conversationId)
        let pid = normalize(projectId)
        guard cid != nil || pid != nil else { return nil }
        var items: [URLQueryItem] = []
        if let cid { items.append(URLQueryItem(name: conversationQueryKey, value: cid)) }
        if let pid { items.append(URLQueryItem(name: projectQueryKey, value: pid)) }
        if let sid = normalize(serverId) { items.append(URLQueryItem(name: serverQueryKey, value: sid)) }
        var components = URLComponents()
        components.scheme = scheme
        components.host = openHost
        components.queryItems = items
        return components.url
    }

    /// 解析 `lulubot://open?conversation=<id>` 并返回会话 ID；不匹配或为空时返回 nil
    public static func parseConversationId(from url: URL) -> String? {
        parse(from: url)?.conversationId
    }
}
