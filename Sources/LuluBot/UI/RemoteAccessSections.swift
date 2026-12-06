import AppKit
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务页的远程访问：独立 Tailscale 节点（状态、连接详情、退出登录），信息结构参照 Rex；机器名固定为「电脑名-lulubot」，tag 等由用户在 Tailscale 后台调整
struct RemoteAccessSections: View {
    @Bindable var state: AppState
    @State private var status: TailnetStatus = .starting
    @State private var confirmsLogout = false


    private var settings: FeatureSettings { state.featureSettings }
    private var usesNode: Bool { settings.enableRemoteAccess }

    var body: some View {
        Section {
            nodeCard
            Toggle(isOn: Binding(get: { usesNode }, set: setRemoteAccess)) {
                Text(L("使用独立 Tailscale 节点", "Use Own Tailscale Node"))
                Text(L("Lulu Bot 以自己的设备加入 tailnet，手机填域名即经 HTTPS 连接；谁能访问由 tailnet ACL 决定。",
                       "Lulu Bot joins your tailnet as its own device; your phone connects over HTTPS by its domain, and your tailnet ACL decides who can connect."))
            }
        } header: {
            Text("Tailscale")
        }
        .task(id: usesNode) {
            guard usesNode else { return }
            while !Task.isCancelled {
                if case .tailnetStatus(let latest)? = try? await state.session.request(.tailnetStatus) { status = latest }
                try? await Task.sleep(for: TailnetDefaults.statusPollInterval)
            }
        }

        if usesNode {
            if case .running(let info) = status {
                Section(L("连接", "Connection")) {
                    TailnetConnectionRows(info: info)
                }
                Section {
                    Button(L("退出登录…", "Sign Out…"), role: .destructive) { confirmsLogout = true }
                        .frame(maxWidth: .infinity)
                        .confirmationDialog(L("退出 Tailscale 登录？", "Sign out of Tailscale?"), isPresented: $confirmsLogout) {
                            Button(L("退出登录", "Sign Out"), role: .destructive) {
                                status = .starting
                                Task { _ = try? await state.session.request(.tailnetLogout) }
                            }
                        } message: {
                            Text(L("节点会从 tailnet 移除，需重新登录后手机才能连接。", "The node leaves your tailnet; sign in again before your phone can connect."))
                        }
                }
            }
        }
    }

    /// 节点卡片：图标、状态标题与域名（或登录 / 出错信息）
    private var nodeCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "circle.grid.3x3.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(cardTitle)
                if let subtitle = cardSubtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .textSelection(.enabled)
                }
            }
            Spacer()
            switch usesNode ? status : .disabled {
            case .needsLogin(let authURL):
                Button(L("登录", "Sign In")) {
                    if let url = URL(string: authURL) { NSWorkspace.shared.open(url) }
                }
            case .running(let info):
                Button(L("拷贝", "Copy"), systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(info.dnsName, forType: .string)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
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

    private func setRemoteAccess(_ enabled: Bool) {
        var updated = settings
        updated.enableRemoteAccess = enabled
        state.updateFeatureSettings(updated)
    }
}
