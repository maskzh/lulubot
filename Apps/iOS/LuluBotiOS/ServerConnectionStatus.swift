import LuluBotClient
import LuluBotCore
import LuluBotDesign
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

    /// 服务器图标角标圆点颜色
    var badgeColor: Color {
        switch self {
        case .connected: .green
        case .connecting: .secondary
        case .disconnected: .orange
        case .rejected: .red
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

/// 连接状态徽标（与设置页服务器行一致）：已连接绿点、连接中转圈、已断开橙点、被拒绝红点 + 文案
struct ServerConnectionStatusBadge: View {
    let status: ServerConnectionStatus

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            switch status {
            case .connected:
                Circle()
                    .fill(Color.green)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("已连接", "Connected"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .connecting:
                ProgressView()
                    .controlSize(.mini)
                Text(L("连接中", "Connecting"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .disconnected:
                Circle()
                    .fill(Color.orange)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("已断开", "Disconnected"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .rejected:
                Circle()
                    .fill(Color.red)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("被拒绝", "Refused"))
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .fixedSize()
    }
}

/// 首页导航栏左侧服务器按钮图标：服务器图标 + 连接状态角标，渲染成固定尺寸图片供标准系统 UIBarButtonItem 使用
@MainActor
enum ServerStatusBarIcon {
    /// 图标画布边长（点）：比 18pt 图标每侧多留 4pt，使角标相对图标向右下多偏移 1pt 且外描边不被裁切
    private static let canvasSize: CGFloat = 26
    /// 服务器图标字号
    private static let iconPointSize: CGFloat = 18
    /// 角标圆点外描边宽度（与背景同色，形成挖空感）
    private static let dotRingWidth: CGFloat = 1.5
    /// 角标圆点相对画布右下角的偏移（点），留出描边不贴边
    private static let dotOffset = CGSize(width: -1, height: -1)
    /// 渲染倍率：按 3x 生成避免导航栏图标发虚
    private static let renderScale: CGFloat = 3

    /// 按指定深浅色生成 26pt 按钮图片
    static func image(icon: ServerIcon, status: ServerConnectionStatus, style: UIUserInterfaceStyle) -> UIImage {
        let content = Image(systemName: icon.symbolName)
            .font(.system(size: Self.iconPointSize, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: Self.canvasSize, height: Self.canvasSize)
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(status.badgeColor)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: Self.dotRingWidth))
                    .offset(x: Self.dotOffset.width, y: Self.dotOffset.height)
            }
            .environment(\.colorScheme, style == .dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = Self.renderScale
        guard let cgImage = renderer.cgImage else { return UIImage() }
        return UIImage(cgImage: cgImage, scale: Self.renderScale, orientation: .up).withRenderingMode(.alwaysOriginal)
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
