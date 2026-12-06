import AppKit
import LuluBotCore
import LuluBotKit
import SwiftUI

/// 服务页的远程访问：独立 Tailscale 节点（状态、机器名、Tag、连接详情、退出登录）与本机 VPN 转发，信息结构参照 Rex
struct RemoteAccessSections: View {
    @Bindable var state: AppState
    @State private var hostname = ""
    @State private var tags = ""
    @State private var status: TailnetStatus = .starting
    @State private var confirmsLogout = false

    /// 节点状态的查询间隔
    private static let pollInterval: Duration = .seconds(2)

    private var settings: FeatureSettings { state.featureSettings }
    private var usesNode: Bool { settings.enableRemoteAccess && settings.remoteAccessMethod == .tailnetNode }
    private var usesLocalVPN: Bool { settings.enableRemoteAccess && settings.remoteAccessMethod == .localVPN }

    var body: some View {
        Section {
            nodeCard
            Toggle(isOn: Binding(get: { usesNode }, set: { update(enabled: $0, method: .tailnetNode) })) {
                Text(L("使用独立 Tailscale 节点", "Use Own Tailscale Node"))
                Text(L("Lulu Bot 以自己的设备加入 tailnet，手机填域名即经 HTTPS 连接，无需本机 VPN 转发端口。",
                       "Lulu Bot joins your tailnet as its own device; your phone connects over HTTPS by its domain, without this Mac's VPN."))
            }
        } header: {
            Text("Tailscale")
        }
        .task(id: usesNode) {
            guard usesNode else { return }
            while !Task.isCancelled {
                if case .tailnetStatus(let latest)? = try? await state.session.request(.tailnetStatus) { status = latest }
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
        .onAppear {
            hostname = settings.tailnetHostname
            tags = settings.tailnetTags.joined(separator: ", ")
        }

        if usesNode {
            Section {
                TextField(L("机器名", "Preferred Hostname"), text: $hostname, prompt: Text(FeatureSettings.defaultTailnetHostname))
                    .onSubmit(applyNodeSettings)
            } footer: {
                Text(L("用于生成 Tailscale 地址。", "Used to generate the Tailscale address."))
            }
            Section {
                TextField("Tag", text: $tags, prompt: Text(L("可选，如 tag:lulubot", "Optional, e.g. tag:lulubot")))
                    .onSubmit(applyNodeSettings)
            } footer: {
                Text(L("给节点打 tag，便于在 ACL 里控制谁能访问；需先在 tagOwners 中声明。",
                       "Tag the node to control access in your ACL; declare it in tagOwners first."))
            }
            if case .running(let info) = status {
                Section(L("连接", "Connection")) {
                    if let address = info.address { LabeledContent(L("地址", "Address"), value: address) }
                    LabeledContent(L("登录过期", "Sign-In Expires"),
                                   value: info.keyExpiry.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? L("不过期", "Never"))
                    if let relay = info.relay { LabeledContent(L("中继", "Relay"), value: relay) }
                    if let peerCount = info.peerCount { LabeledContent(L("设备", "Devices"), value: L("\(peerCount) 台可见", "\(peerCount) visible")) }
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
        } else {
            Section {
                Toggle(L("经本机 VPN 访问", "Use This Mac's VPN"), isOn: Binding(get: { usesLocalVPN }, set: { update(enabled: $0, method: .localVPN) }))
            } footer: {
                Text(L("手机经本机的 Tailscale 或 VPN 连 本机地址:\(EngineProtocol.defaultPort)，不鉴权，只监听本机与 Tailscale 地址。",
                       "Your phone connects to this Mac's address on port \(EngineProtocol.defaultPort) through this Mac's Tailscale or VPN. There is no authentication; it only listens on this Mac and its Tailscale address."))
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

    private var cardTitle: String {
        guard usesNode else { return L("未使用独立节点", "Own Node Off") }
        switch status {
        case .disabled, .starting: return L("正在连接…", "Connecting…")
        case .needsLogin: return L("需要登录 Tailscale", "Sign In to Tailscale")
        case .running: return L("已登录 Tailscale", "Signed in to Tailscale")
        case .failed: return L("连接失败", "Connection Failed")
        }
    }

    private var cardSubtitle: String? {
        guard usesNode else { return nil }
        switch status {
        case .needsLogin: return L("在浏览器中批准节点加入 tailnet", "Approve the node in your browser")
        case .running(let info): return info.dnsName
        case .failed(let message): return message
        case .disabled, .starting: return nil
        }
    }

    private func update(enabled: Bool, method: RemoteAccessMethod) {
        var updated = settings
        updated.enableRemoteAccess = enabled
        updated.remoteAccessMethod = method
        state.updateFeatureSettings(updated)
    }

    private func applyNodeSettings() {
        var updated = settings
        updated.tailnetHostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tailnetTags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        state.updateFeatureSettings(updated)
    }
}
