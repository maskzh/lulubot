import LuluBotClient
import LuluBotCore

/// 远程 server 连接状态（会话列表的设置按钮、聊天页的更多按钮共用同一套判断与文案）
enum ServerConnectionStatus: Equatable {
    case connected
    case connecting
    case disconnected
    case rejected(reason: String)

    /// 异常时的警示图标（空心）
    static let warningSymbol = "exclamationmark.triangle"

    @MainActor
    init(session: EngineSession) {
        if let reason = session.remoteRejection {
            self = .rejected(reason: reason)
            return
        }
        switch session.remoteConnected {
        case true?: self = .connected
        case false?: self = .disconnected
        case nil: self = .connecting
        }
    }

    /// 连不上（断开重连中或被拒绝）
    var isFailing: Bool {
        switch self {
        case .disconnected, .rejected: true
        case .connected, .connecting: false
        }
    }

    /// 状态说明（读屏与菜单里的状态行）
    var title: String {
        switch self {
        case .connected: L("已连接", "Connected")
        case .connecting: L("正在连接", "Connecting")
        case .disconnected: L("连接已断开，正在重连", "Disconnected, reconnecting")
        case .rejected(let reason): L("无法连接：\(reason)", "Can't connect: \(reason)")
        }
    }
}
