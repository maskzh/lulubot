import Foundation

/// 应用内通知（通用横幅）：可选标题与头像、正文、停留时长，可绑定会话（点击跳转、正在看该会话时不显示）
public struct InAppNotice: Equatable, Identifiable, Sendable {
    /// 默认停留时长
    public static let defaultDuration: Duration = .seconds(4)

    /// 每条通知唯一，同文案的新通知也会重新计时与刷新动画
    public let id = UUID()
    public var title: String?
    public var message: String
    /// 左侧头像用的 Bot id，nil 时不显示头像
    public var botId: String?
    /// 所属服务器的规范化标识，用于跨服务器精确路由（nil 回退到首台连接）
    public var serverId: String?
    /// 所属会话：点击跳转到该会话，打开着该会话时不显示；nil 为不可点击的全局通知
    public var conversationId: String?
    public var duration: Duration

    public init(
        title: String? = nil,
        message: String,
        botId: String? = nil,
        serverId: String? = nil,
        conversationId: String? = nil,
        duration: Duration = defaultDuration
    ) {
        self.title = title
        self.message = message
        self.botId = botId
        self.serverId = serverId
        self.conversationId = conversationId
        self.duration = duration
    }
}
