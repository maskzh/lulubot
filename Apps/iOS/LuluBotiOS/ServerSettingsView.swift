import LuluBotClient
import LuluBotCore
import LuluBotKit
import SwiftUI

/// 服务器设置：内置 Tailscale 连上后从 tailnet 上探测到的后台服务里选一个；关掉内置 Tailscale 时手动填写地址
struct ServerSettingsView: View {
    @Bindable var state: MobileState
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var isInvalid = false

    private var tailnet: BuiltInTailnet { state.tailnet }
    private var isTailnetRunning: Bool {
        if case .running = tailnet.status { return true }
        return false
    }

    var body: some View {
        Form {
            BuiltInTailnetSection(tailnet: tailnet)
            if tailnet.isEnabled {
                discoveredServers
            } else {
                manualAddress
            }
            BuiltInTailnetDetailSections(tailnet: tailnet)
        }
        .navigationTitle(L("服务器", "Server"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !tailnet.isEnabled {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("连接", "Connect"), action: save)
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onAppear { draft = state.address }
        .task(id: isTailnetRunning) { await tailnet.discover() }
    }

    /// tailnet 上探测到的后台服务，点选即连接
    @ViewBuilder
    private var discoveredServers: some View {
        Section {
            if !isTailnetRunning {
                Text(L("登录 Tailscale 后自动查找", "Sign in to Tailscale to find servers"))
                    .foregroundStyle(.secondary)
            } else if tailnet.isDiscovering && tailnet.servers.isEmpty {
                HStack {
                    Text(L("正在查找…", "Searching…")).foregroundStyle(.secondary)
                    Spacer()
                    ProgressView()
                }
            } else if tailnet.servers.isEmpty {
                Button(L("没有找到，重新查找", "None found. Search Again")) { Task { await tailnet.discover() } }
            } else {
                ForEach(tailnet.servers) { server in
                    Button { state.updateAddress(server.dnsName) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name).foregroundStyle(.primary)
                                Text(server.dnsName).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if state.address == server.dnsName {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
            statusRow
        } header: {
            Text(L("\(L10n.appName) 后台服务", "\(L10n.appName) Server"))
        } footer: {
            Text(L(
                "在电脑上的 \(L10n.appName) 打开 设置 → 服务 →「使用独立 Tailscale 节点」，这里会自动找到它。",
                "Turn on Settings → Server → Use Own Tailscale Node in \(L10n.appName) on your computer, and it shows up here."
            ))
        }
    }

    /// 不用内置 Tailscale 时手动填写地址
    private var manualAddress: some View {
        Section {
            TextField(L("地址:端口", "host:port"), text: $draft)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(save)
            statusRow
        } header: {
            Text(L("\(L10n.appName) 后台服务", "\(L10n.appName) Server"))
        } footer: {
            if isInvalid {
                Text(L("地址格式不对，例如 lulubot.xxx.ts.net", "Invalid address, e.g. lulubot.xxx.ts.net"))
                    .foregroundStyle(.red)
            } else {
                Text(L(
                    "在电脑上的 \(L10n.appName) 打开 设置 → 服务 →「使用独立 Tailscale 节点」，再填节点域名（如 lulubot.xxx.ts.net，走 HTTPS）。",
                    "On your computer, turn on Settings → Server → Use Own Tailscale Node in \(L10n.appName), then enter the node's domain (e.g. lulubot.xxx.ts.net, over HTTPS)."
                ))
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if let session = state.session {
            LabeledContent(L("状态", "Status")) {
                Text(statusText(session))
                    .foregroundStyle(session.remoteConnected == false ? .red : .secondary)
            }
        }
    }

    private func save() {
        isInvalid = !state.updateAddress(draft)
        if !isInvalid { dismiss() }
    }

    private func statusText(_ session: EngineSession) -> String {
        if let reason = session.remoteRejection { return L("被拒绝：\(reason)", "Refused: \(reason)") }
        switch session.remoteConnected {
        case true?: return L("已连接", "Connected")
        case false?: return L("连接已断开，正在重连", "Disconnected, reconnecting")
        case nil: return L("正在连接", "Connecting")
        }
    }
}
