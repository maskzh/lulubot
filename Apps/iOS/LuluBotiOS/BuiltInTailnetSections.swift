import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 内置 Tailscale 的节点卡片（信息结构参照 Rex；一直开启，不提供开关）
struct BuiltInTailnetSection: View {
    @Bindable var tailnet: BuiltInTailnet
    @Environment(\.openURL) private var openURL
    @State private var confirmsLogout = false

    var body: some View {
        Section {
            nodeCard
            if case .running(let info) = tailnet.status {
                TailnetConnectionRows(info: info)
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text(L("内置 Tailscale，登录后即可连接。", "Tailscale is built in. Sign in to connect."))
        }
    }

    /// 节点卡片：状态标题与域名（或登录 / 出错信息）
    private var nodeCard: some View {
        HStack(spacing: DS.Spacing.lg) {
            Image(systemName: "circle.grid.3x3.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(width: DS.Control.nodeIconSize, height: DS.Control.nodeIconSize)
                .background(DS.Surface.infoBadgeFill, in: Circle())
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(tailnet.status.title)
                    .font(.headline)
                if let subtitle = tailnet.status.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(isFailed ? AnyShapeStyle(DS.StatusColor.error) : AnyShapeStyle(.secondary))
                        // 域名较长时缩小字号，保证整行显示完整
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
            }
            Spacer()
            if case .needsLogin(let authURL) = tailnet.status {
                Button(L("登录", "Sign In")) {
                    if let url = URL(string: authURL) { openURL(url) }
                }
                .buttonStyle(.bordered)
            } else if case .running = tailnet.status {
                // 与 Mac 一致：退出登录放在节点卡片右侧，系统中性样式（灰底、文字随明暗切换，不用品牌色）
                Button { confirmsLogout = true } label: {
                    Text(L("退出登录", "Sign Out")).foregroundStyle(Color.primary)
                }
                .neutralBorderedButtonStyle()
                // 居中的确认框（confirmationDialog 在 iOS 26 会变成带箭头的气泡）
                .alert(L("退出 Tailscale 登录？", "Sign out of Tailscale?"), isPresented: $confirmsLogout) {
                    Button(L("退出登录", "Sign Out"), role: .destructive) { tailnet.logout() }
                    Button(L("取消", "Cancel"), role: .cancel) {}
                } message: {
                    Text(L("退出后需重新登录才能连接电脑。", "Sign in again to reconnect to your computer."))
                }
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = tailnet.status { return true }
        return false
    }
}
