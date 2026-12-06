import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 内置 Tailscale 的节点卡片与开关（信息结构参照 Rex）
struct BuiltInTailnetSection: View {
    @Bindable var tailnet: BuiltInTailnet
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            if tailnet.isEnabled { nodeCard }
            Toggle(isOn: Binding(get: { tailnet.isEnabled }, set: tailnet.setEnabled)) {
                Text(L("使用内置 Tailscale", "Use Built-in Tailscale"))
                Text(L("不装 Tailscale、不开 VPN，也能连 tailnet 上的电脑。", "Reach your tailnet without the Tailscale app's VPN."))
            }
        } header: {
            Text("Tailscale")
        }
    }

    /// 节点卡片：状态标题与域名（或登录 / 出错信息）
    private var nodeCard: some View {
        HStack(spacing: DS.Spacing.lg) {
            Image(systemName: "circle.grid.3x3.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(width: 40, height: 40)
                .background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(tailnet.status.title)
                    .font(.headline)
                if let subtitle = tailnet.status.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
            }
            Spacer()
            switch tailnet.status {
            case .needsLogin(let authURL):
                Button(L("登录", "Sign In")) {
                    if let url = URL(string: authURL) { openURL(url) }
                }
                .buttonStyle(.bordered)
            case .running(let info):
                Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = info.dnsName }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            default:
                EmptyView()
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = tailnet.status { return true }
        return false
    }
}

/// 内置 Tailscale 运行中时的连接详情与退出登录
struct BuiltInTailnetDetailSections: View {
    @Bindable var tailnet: BuiltInTailnet
    @State private var confirmsLogout = false

    var body: some View {
        if tailnet.isEnabled, case .running(let info) = tailnet.status {
            Section(L("连接", "Connection")) {
                TailnetConnectionRows(info: info)
            }
            Section {
                Button(L("退出登录…", "Sign Out…"), role: .destructive) { confirmsLogout = true }
                    .frame(maxWidth: .infinity)
                    .confirmationDialog(L("退出 Tailscale 登录？", "Sign out of Tailscale?"), isPresented: $confirmsLogout, titleVisibility: .visible) {
                        Button(L("退出登录", "Sign Out"), role: .destructive) { tailnet.logout() }
                    } message: {
                        Text(L("本机会从 tailnet 移除，需重新登录后才能连 tailnet 上的电脑。", "This device leaves your tailnet; sign in again to reach computers on it."))
                    }
            }
        }
    }
}
