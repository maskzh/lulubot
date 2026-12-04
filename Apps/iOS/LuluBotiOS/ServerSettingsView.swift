import LuluBotClient
import LuluBotCore
import LuluBotKit
import SwiftUI

/// 服务器设置：填写远程 lulubot-server 的 `地址:端口`，并显示连接状态
struct ServerSettingsView: View {
    @Bindable var state: MobileState
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var isInvalid = false

    var body: some View {
        Form {
            Section {
                TextField(L("地址:端口", "host:port"), text: $draft)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(save)
                if let session = state.session {
                    LabeledContent(L("状态", "Status")) {
                        Text(statusText(session))
                            .foregroundStyle(session.remoteConnected == false ? .red : .secondary)
                    }
                }
            } header: {
                Text(L("鹿鹿后台服务", "LuluBot Server"))
            } footer: {
                if isInvalid {
                    Text(L("地址格式不对，例如 192.168.1.10:\(EngineProtocol.defaultPort)", "Invalid address, e.g. 192.168.1.10:\(EngineProtocol.defaultPort)"))
                        .foregroundStyle(.red)
                } else {
                    Text(L(
                        "在电脑上用 lulubot-server --listen 开启远程连接；端口默认 \(EngineProtocol.defaultPort)。server 不做鉴权，只应在私网（如 Tailscale）中访问。",
                        "Start lulubot-server with --listen on your computer; the default port is \(EngineProtocol.defaultPort). The server has no authentication, so only reach it over a private network such as Tailscale."
                    ))
                }
            }
        }
        .navigationTitle(L("服务器", "Server"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(L("连接", "Connect"), action: save)
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear { draft = state.address }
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
