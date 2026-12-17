import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 设置 › 服务器：管理本机服务器与远程服务器连接状态、图标与名称
struct ServerManagementSection: View {
    @Bindable var state: AppState

    @State private var newAddress = ""
    @State private var errorMessage: String?

    /// 服务器图标底块边长
    private static let iconBoxSize: CGFloat = DS.Avatar.lg

    var body: some View {
        Form {
            Section {
                localRow
            } header: {
                Text(L("本机服务器", "Local Server"))
            } footer: {
                Text(L(
                    "始终连接本机，负责拉起本机后台服务并提供 Mac 系统能力。",
                    "Always connected on this Mac; launches the local server and provides Mac system capabilities."
                ))
            }

            Section {
                if state.remoteProfiles.isEmpty {
                    Text(L("还没有远程服务器", "No remote servers yet"))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.remoteProfiles) { profile in
                        remoteRow(profile)
                    }
                }
            } header: {
                Text(L("远程服务器", "Remote Servers"))
            } footer: {
                Text(L(
                    "移除服务器会断开连接并清理该服务器的本地缓存与已下载文件，不会影响对方服务端数据。",
                    "Removing a server disconnects it and clears its local cache and downloaded files without touching the server."
                ))
            }

            Section {
                TextField(L("服务器地址", "Server Address"), text: $newAddress, prompt: Text("mac-mini.tail.ts.net:7788"))
                    .onSubmit(addServer)
                HStack(spacing: DS.Spacing.sm) {
                    Button(L("添加", "Add"), action: addServer)
                        .disabled(newAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text(L("添加服务器", "Add Server"))
            } footer: {
                Text(L(
                    "填写远程 Lulu Bot 的地址（主机:端口 或 ws(s)://地址），添加后立即连接。",
                    "Enter the remote Lulu Bot address (host:port or ws(s)://address); it connects right after adding."
                ))
            }
        }
        .formStyle(.grouped)
    }

    private var localRow: some View {
        let connection = state.localConnection
        return HStack(spacing: DS.Spacing.md) {
            serverIconBox(state.serverIcon(for: ServerIdentifier.local))
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(spacing: DS.Spacing.sm) {
                    Text(state.serverTitle(for: ServerIdentifier.local))
                    Spacer(minLength: DS.Spacing.xs)
                    statusLabel(connection)
                }
                Text(ServerIdentifier.local)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func remoteRow(_ profile: ServerProfile) -> some View {
        let connection = state.pool.connection(for: profile.id)
        return HStack(alignment: .center, spacing: DS.Spacing.md) {
            Picker(L("图标", "Icon"), selection: Binding(
                get: { currentProfile(profile.id)?.icon ?? profile.icon },
                set: { icon in
                    guard var updated = currentProfile(profile.id) else { return }
                    updated.icon = icon
                    state.updateRemoteServer(updated)
                }
            )) {
                ForEach(ServerIcon.allCases) { icon in
                    Label(icon.label, systemImage: icon.symbolName).tag(icon)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .frame(width: Self.iconBoxSize, alignment: .center)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(spacing: DS.Spacing.sm) {
                    TextField(L("名称", "Name"), text: Binding(
                        get: { currentProfile(profile.id)?.displayName ?? "" },
                        set: { name in
                            guard var updated = currentProfile(profile.id) else { return }
                            updated.displayName = name
                            state.updateRemoteServer(updated)
                        }
                    ), prompt: Text(state.serverTitle(for: profile.id)))
                    .textFieldStyle(.plain)
                    .lineLimit(1)
                    Spacer(minLength: DS.Spacing.xs)
                    if let connection {
                        statusLabel(connection)
                    }
                }
                HStack(spacing: DS.Spacing.sm) {
                    Text(profile.address)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: DS.Spacing.xs)
                    Button(L("移除", "Remove"), role: .destructive) {
                        state.removeRemoteServer(serverId: profile.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        }
    }

    private func currentProfile(_ id: String) -> ServerProfile? {
        state.remoteProfiles.first { $0.id == id }
    }

    private func serverIconBox(_ icon: ServerIcon) -> some View {
        Image(systemName: icon.symbolName)
            .font(.system(size: DS.FontSize.base, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
            .background(DS.Surface.avatarNeutralFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }

    @ViewBuilder
    private func statusLabel(_ connection: MacConnection) -> some View {
        let session = connection.session
        if let reason = session.remoteRejection {
            Text(L("被拒绝：\(reason)", "Refused: \(reason)"))
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(1)
        } else if connection.isConnected {
            HStack(spacing: DS.Spacing.xs) {
                Circle().fill(Color.green).frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("已连接", "Connected")).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
        } else if session.isRemote && session.remoteConnected == false {
            HStack(spacing: DS.Spacing.xs) {
                Circle().fill(Color.orange).frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("已断开", "Disconnected")).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
        } else {
            HStack(spacing: DS.Spacing.xs) {
                ProgressView().controlSize(.mini)
                Text(L("连接中", "Connecting")).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
        }
    }

    private func addServer() {
        if let error = state.validationError(forNewServer: newAddress) {
            errorMessage = error
            return
        }
        if state.addRemoteServer(address: newAddress) {
            newAddress = ""
            errorMessage = nil
        }
    }
}
