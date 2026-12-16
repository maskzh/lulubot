import LuluBotClient
import LuluBotCore
import SwiftUI

/// 远程 server 连接状态（会话列表的设置按钮、聊天页的更多按钮共用同一套判断与文案）
enum ServerConnectionStatus: Equatable {
    case connected
    case connecting
    case disconnected
    case rejected(reason: String)

    /// 异常时的警示图标（空心）
    static let warningSymbol = "exclamationmark.triangle"

    /// 多服务器汇总状态：任一被拒绝优先，其次断开、连接中，全部已连接才算已连接
    @MainActor
    init(sessions: [EngineSession]) {
        if let rejected = sessions.compactMap({ $0.remoteRejection }).first {
            self = .rejected(reason: rejected)
            return
        }
        if sessions.contains(where: { $0.remoteConnected == false }) {
            self = .disconnected
            return
        }
        if sessions.isEmpty || sessions.contains(where: { $0.remoteConnected == nil }) {
            self = .connecting
            return
        }
        self = .connected
    }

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


/// 连接状态图标：已连接为绿色实心勾，连接中为转圈，断开重连为橙色空心感叹号，被拒绝为红色空心感叹号
struct ServerStatusIcon: View {
    let session: EngineSession

    var body: some View {
        let status = ServerConnectionStatus(session: session)
        switch status {
        case .connected:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                .accessibilityLabel(status.title)
        case .connecting:
            ProgressView()
                .accessibilityLabel(status.title)
        case .disconnected:
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                .accessibilityLabel(status.title)
        case .rejected:
            Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                .accessibilityLabel(L("被拒绝", "Refused"))
        }
    }
}
