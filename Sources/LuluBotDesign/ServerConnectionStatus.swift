import LuluBotClient
import LuluBotCore
import SwiftUI

/// 服务器连接状态（Mac 侧栏 / 设置页与 iOS 顶栏 / 设置页 / 聊天页共用同一套判断与精炼文案）
public enum ServerConnectionStatus: Equatable, Sendable {
    case connected
    case connecting
    case disconnected
    case rejected(reason: String)

    /// 异常时的警示图标（空心）
    public static let warningSymbol = "exclamationmark.triangle"

    /// 单连接解析（兼容本机与远程连接）
    @MainActor
    public init<Models: ServerConversationModels>(connection: ServerConnection<Models>) {
        let session = connection.session
        if let reason = session.remoteRejection {
            self = .rejected(reason: reason)
            return
        }
        if connection.isConnected {
            self = .connected
            return
        }
        if session.isRemote, session.remoteConnected == false {
            self = .disconnected
            return
        }
        self = .connecting
    }

    /// 多连接汇总状态：任一被拒绝优先，其次断开、连接中，全部已连接才算已连接
    @MainActor
    public init<Models: ServerConversationModels>(connections: [ServerConnection<Models>]) {
        if let rejected = connections.compactMap({ $0.session.remoteRejection }).first {
            self = .rejected(reason: rejected)
            return
        }
        if connections.isEmpty {
            self = .connecting
            return
        }
        if connections.allSatisfy(\.isConnected) {
            self = .connected
            return
        }
        if connections.contains(where: { $0.session.isRemote && $0.session.remoteConnected == false }) {
            self = .disconnected
            return
        }
        self = .connecting
    }

    /// 单会话解析（iOS 远程连接快捷入口）
    @MainActor
    public init(session: EngineSession) {
        if let reason = session.remoteRejection {
            self = .rejected(reason: reason)
            return
        }
        if !session.isRemote {
            self = session.isConnectionReady ? .connected : .connecting
            return
        }
        switch session.remoteConnected {
        case true?: self = .connected
        case false?: self = .disconnected
        case nil: self = .connecting
        }
    }

    /// 多会话汇总状态（iOS 远程连接列表快捷入口）
    @MainActor
    public init(sessions: [EngineSession]) {
        if let rejected = sessions.compactMap({ $0.remoteRejection }).first {
            self = .rejected(reason: rejected)
            return
        }
        if sessions.contains(where: { $0.isRemote && $0.remoteConnected == false }) {
            self = .disconnected
            return
        }
        if sessions.isEmpty || sessions.contains(where: { $0.isRemote ? $0.remoteConnected == nil : !$0.isConnectionReady }) {
            self = .connecting
            return
        }
        self = .connected
    }

    /// 连不上（断开重连中或被拒绝）
    public var isFailing: Bool {
        switch self {
        case .disconnected, .rejected: true
        case .connected, .connecting: false
        }
    }

    /// 服务器图标角标圆点颜色
    public var badgeColor: Color {
        switch self {
        case .connected: DS.StatusColor.success
        case .connecting: DS.StatusColor.connecting
        case .disconnected: DS.StatusColor.warning
        case .rejected: DS.StatusColor.error
        }
    }

    /// 右侧状态徽标短文案
    public var badgeLabel: String {
        switch self {
        case .connected: L("已连接", "Connected")
        case .connecting: L("连接中", "Connecting")
        case .disconnected: L("已断开", "Disconnected")
        case .rejected: L("已拒绝", "Refused")
        }
    }

    /// 被拒绝时的精炼原因（用于列表副标题或提示，不含多余前缀与分号）
    public var rejectionDetail: String? {
        guard case .rejected(let reason) = self else { return nil }
        let cleaned = reason
            .replacingOccurrences(of: "；", with: "，")
            .replacingOccurrences(of: ";", with: ",")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// 完整状态说明（读屏、悬停提示与菜单状态行共用，精炼无分号）
    public var title: String {
        switch self {
        case .connected: L("已连接", "Connected")
        case .connecting: L("连接中", "Connecting")
        case .disconnected: L("已断开，重连中", "Disconnected, reconnecting")
        case .rejected:
            if let detail = rejectionDetail {
                L("连接被拒绝（\(detail)）", "Connection refused (\(detail))")
            } else {
                L("连接被拒绝", "Connection refused")
            }
        }
    }
}

public extension ServerConnectionStatus {
    /// 服务器图标角标圆点直径（小于输入态圆点，避免盖住服务器图标）
    static let iconBadgeDotSize: CGFloat = DS.Spacing.sm
}

public extension View {
    /// 服务器图标右下角连接状态圆点（Mac 侧栏与 iOS 顶栏共用）：连接正常不显示；
    /// `ringColor` 取图标所在底色形成挖空感，`offset` 为圆点相对右下角的偏移
    func serverStatusBadge(_ status: ServerConnectionStatus, ringColor: Color, offset: CGFloat) -> some View {
        overlay(alignment: .bottomTrailing) {
            if status != .connected {
                Circle()
                    .fill(status.badgeColor)
                    .frame(width: ServerConnectionStatus.iconBadgeDotSize, height: ServerConnectionStatus.iconBadgeDotSize)
                    .overlay { Circle().strokeBorder(ringColor, lineWidth: DS.Stroke.hairline) }
                    .offset(x: offset, y: offset)
            }
        }
    }
}

/// 连接状态徽标（Mac 与 iOS 服务端列表共用）：已连接绿点、连接中转圈、已断开橙点、已拒绝红点 + 精炼文案
public struct ServerConnectionStatusBadge: View {
    public let status: ServerConnectionStatus

    public init(status: ServerConnectionStatus) {
        self.status = status
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            if case .connecting = status {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(status.badgeColor)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
            }
            Text(status.badgeLabel)
                .font(.caption)
                .foregroundStyle(status.isRejected ? DS.StatusColor.error : Color.secondary)
        }
        .fixedSize()
        .help(status.title)
    }
}

private extension ServerConnectionStatus {
    var isRejected: Bool {
        if case .rejected = self { return true }
        return false
    }
}
