import AppKit
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务页的远程访问：独立 Tailscale 节点（状态、连接详情、退出登录，同在一个分组），信息结构参照 Rex；机器名固定为「电脑名-lulubot」，tag 等由用户在 Tailscale 后台调整
struct RemoteAccessSections: View {
    @Bindable var state: AppState
    @State private var confirmsLogout = false

    private var status: TailnetStatus { state.tailnetStatus }

    private var settings: ServerSettings { state.serverSettings }
    private var usesNode: Bool { settings.enableRemoteAccess }

    var body: some View {
        Section {
            nodeCard
                .confirmationDialog(L("退出 Tailscale 登录？", "Sign out of Tailscale?"), isPresented: $confirmsLogout) {
                    Button(L("退出登录", "Sign Out"), role: .destructive) {
                        state.tailnetStatus = .starting
                        Task { _ = try? await state.session.request(.tailnetLogout) }
                    }
                } message: {
                    Text(L("退出后手机将无法连接，需重新登录。", "Your phone can't connect until you sign in again."))
                }
            if usesNode, case .running(let info) = status {
                TailnetConnectionRows(info: info)
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text(L("手机通过 Tailscale 连接这台 Mac。", "Your phone connects to this Mac via Tailscale."))
        }
        .task(id: usesNode) {
            guard usesNode else {
                state.tailnetStatus = .disabled
                return
            }
            while !Task.isCancelled {
                if case .tailnetStatus(let latest)? = try? await state.session.request(.tailnetStatus) {
                    state.tailnetStatus = latest
                }
                try? await Task.sleep(for: TailnetDefaults.statusPollInterval)
            }
        }

    }

    /// 节点卡片：图标、状态标题与域名（或登录 / 出错信息）
    private var nodeCard: some View {
        HStack(spacing: DS.Spacing.xl) {
            Image(systemName: "circle.grid.3x3.fill")
                .font(.system(size: DS.FontSize.base))
                .foregroundStyle(.secondary)
                .frame(width: DS.Control.nodeIconSize, height: DS.Control.nodeIconSize)
                .background(DS.Surface.infoBadgeFill, in: Circle())
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(cardTitle)
                if let subtitle = cardSubtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(isFailed ? AnyShapeStyle(DS.StatusColor.error) : AnyShapeStyle(.secondary))
                        .textSelection(.enabled)
                }
            }
            Spacer()
            switch usesNode ? status : .disabled {
            case .needsLogin(let authURL):
                Button(L("登录", "Sign In")) {
                    if let url = URL(string: authURL) { NSWorkspace.shared.open(url) }
                }
            case .running:
                Button(L("退出登录", "Sign Out")) { confirmsLogout = true }
            default:
                EmptyView()
            }
        }
    }

    private var isFailed: Bool {
        if usesNode, case .failed = status { return true }
        return false
    }

    private var cardTitle: String { usesNode ? status.title : L("未使用独立节点", "Own Node Off") }

    private var cardSubtitle: String? { usesNode ? status.subtitle : nil }
}
