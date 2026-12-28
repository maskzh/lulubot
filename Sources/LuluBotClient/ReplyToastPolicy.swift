import Foundation
import LuluBotCore
import LuluBotKit

/// 客户端前后台与聚焦会话上报载荷（Mac 与 iOS 共用，用于去重与同步到 server）
public struct ClientPresencePayload: Equatable, Sendable {
    /// macOS 客户端平台标识
    public static let macOSPlatform = "macos"
    /// iOS 客户端平台标识
    public static let iOSPlatform = "ios"

    public let platform: String
    public let isActive: Bool
    public let focusedConversationId: String?

    public init(platform: String, isActive: Bool, focusedConversationId: String?) {
        self.platform = platform
        self.isActive = isActive
        // 非活跃态恒不携带焦点会话，避免服务端按旧焦点误判前台查看
        self.focusedConversationId = isActive ? focusedConversationId : nil
    }
}

/// 会话深链解析（`lulubot://open?conversation=<id>&project=<pid>`，Mac 与 iOS 共用）
public enum ConversationDeepLink {
    /// 支持的 URL Scheme
    public static let scheme = "lulubot"
    /// 打开会话的 host 名称
    public static let openHost = "open"
    /// 指定目标会话 ID 的查询参数名
    public static let conversationQueryKey = "conversation"
    /// 指定目标项目 ID 的查询参数名
    public static let projectQueryKey = "project"

    /// 深链解析出的结构化目标（会话与项目至少一个非空）
    public struct Target: Equatable, Sendable {
        public let conversationId: String?
        public let projectId: String?

        public init(conversationId: String? = nil, projectId: String? = nil) {
            self.conversationId = conversationId
            self.projectId = projectId
        }
    }

    /// 解析结构化深链目标：支持仅会话、会话+项目与仅项目三种形式；不匹配或全部为空时返回 nil
    public static func parse(from url: URL) -> Target? {
        guard url.scheme?.lowercased() == scheme,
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
        guard conversationId != nil || projectId != nil else { return nil }
        return Target(conversationId: conversationId, projectId: projectId)
    }

    /// 解析 `lulubot://open?conversation=<id>` 并返回会话 ID；不匹配或为空时返回 nil
    public static func parseConversationId(from url: URL) -> String? {
        parse(from: url)?.conversationId
    }
}

/// 应用内通知的纯判定与横幅构建逻辑：支持全部 `BotNotificationKind`、Markdown 剥离、摘要截断与停留时长
public enum ReplyToastPolicy {
    /// 摘要最多保留的字符数，超出截断并加省略号（横幅正文最多两行）
    public static let summaryLimit = 60
    /// 应用内通知的停留时长：比普通 toast 长，留够读完两行摘要的时间
    public static let duration: Duration = .seconds(6)

    /// 是否应弹提示：App 在前台，且当前打开的会话不是该通知所属会话
    public static func shouldPresent(
        conversationId: String,
        visibleConversationId: String?,
        isForeground: Bool
    ) -> Bool {
        isForeground && visibleConversationId != conversationId
    }

    /// 剥离常见 Markdown 标记并折叠空白，生成干净的单行摘要
    public static func summary(_ text: String, limit: Int = summaryLimit) -> String {
        guard limit > 0 else { return "" }
        var cleaned = text
        cleaned = cleaned.replacingOccurrences(of: #"```[^\n]*"#, with: " ", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"(?m)^\s*(#{1,6}\s+|>\s+|[-*+]\s+|\d+\.\s+)"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"[`*_~]+"#, with: "", options: .regularExpression)
        let singleLine = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }

    /// 通知标题：默认话题为 Bot 名，其他话题为「话题名 · Bot 名」
    public static func title(botName: String, threadTitle: String?) -> String {
        threadTitle.map { "\($0) · \(botName)" } ?? botName
    }

    /// 按通知类型生成应用内横幅展示的副标题与正文摘要
    public static func messageText(for kind: BotNotificationKind, limit: Int = summaryLimit) -> String {
        switch kind {
        case .reply(let text):
            let preview = summary(text, limit: limit)
            return preview.isEmpty ? L("已完成回复", "Reply completed") : preview

        case .proactivePost(let label, let text):
            let prefix = DispatchTask.localizedProactiveLabel(label)
            let preview = summary(text, limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .taskFailed(let reason):
            let prefix = L("任务执行失败", "Task Failed")
            let preview = summary(reason, limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .question(let questionTitle):
            let prefix = L("需要你回答", "Needs Your Answer")
            let preview = summary(questionTitle, limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .blocked(let prompt):
            let prefix = blockedLabel(for: prompt?.kind, isScheduleSession: false)
            let preview = summary(prompt?.message ?? "", limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .subagentBlocked(let subagentName, let message):
            let prefix = L("子代理「\(subagentName)」等待处理", "Subagent \"\(subagentName)\" needs attention")
            let preview = summary(message ?? "", limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .scheduleFailed(_, let scheduleName, let reason):
            let prefix = L("定时任务「\(scheduleName)」触发失败", "Schedule \"\(scheduleName)\" Failed")
            let preview = summary(reason, limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .scheduleSessionBlocked(let prompt):
            let prefix = blockedLabel(for: prompt?.kind, isScheduleSession: true)
            let preview = summary(prompt?.message ?? "", limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"

        case .scheduleSessionError(let message):
            let prefix = L("后台定时会话异常", "Schedule Session Error")
            let preview = summary(message, limit: limit)
            return preview.isEmpty ? prefix : "\(prefix)：\(preview)"
        }
    }

    /// 为任意 `BotNotificationKind` 构造完整的 `InAppNotice`
    public static func buildNotice(
        kind: BotNotificationKind,
        botId: String,
        botName: String,
        threadTitle: String?,
        serverId: String?,
        conversationId: String
    ) -> InAppNotice {
        InAppNotice(
            title: title(botName: botName, threadTitle: threadTitle),
            message: messageText(for: kind),
            botId: botId,
            serverId: serverId,
            conversationId: conversationId,
            duration: duration
        )
    }

    private static func blockedLabel(for kind: BotBlockedPrompt.Kind?, isScheduleSession: Bool) -> String {
        if isScheduleSession {
            switch kind {
            case .permission: return L("后台定时会话等待批准操作", "Schedule Session Needs Permission")
            case .auth: return L("后台定时会话需要登录或授权", "Schedule Session Sign-in Required")
            case .question: return L("后台定时会话等待你回应", "Schedule Session Needs Reply")
            case .unknown, nil: return L("后台定时会话等待处理", "Schedule Session Needs Attention")
            }
        }
        switch kind {
        case .permission: return L("等待批准操作", "Permission Required")
        case .auth: return L("需要登录或授权", "Sign-in Required")
        case .question: return L("等待你回应", "Waiting for Reply")
        case .unknown, nil: return L("等待你处理", "Needs Attention")
        }
    }
}
