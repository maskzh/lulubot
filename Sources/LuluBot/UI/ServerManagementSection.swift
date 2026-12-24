import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 集成页的服务器分组（紧跟在 Tailscale 下方，与 iOS 一致）：展示本机与远程服务器连接状态，并支持增删远程服务器
struct ServerManagementSection: View {
    @Bindable var state: AppState

    @State private var newAddress = ""
    @State private var errorMessage: String?
    /// 正在更换图标的远程服务器 ID（以 popover 展示图标选择）
    @State private var editingIconServerId: String?

    /// 服务器图标底块边长
    private static let iconBoxSize: CGFloat = DS.Avatar.lg
    /// 图标选择 popover 内单格尺寸
    private static let iconOptionCellSize: CGFloat = 36
    /// 图标选择 popover 每行列数
    private static let iconPickerColumns = 4
    /// 服务器第二行描述保持单行时允许缩小到的最小比例（过长先缩小字号，不省略）
    private static let detailMinimumScale: CGFloat = 0.7

    var body: some View {
        Section {
            localRow
            ForEach(state.remoteProfiles) { profile in
                remoteRow(profile)
            }
            ForEach(unaddedDiscoveredServers) { peer in
                discoveredRow(peer)
            }
            addServerRow
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            HStack {
                Text(L("服务端", "Servers"))
                Spacer()
                if state.isDiscoveringTailnetServers {
                    ProgressView().controlSize(.mini)
                } else if case .running = state.tailnetStatus {
                    Button {
                        Task { await state.discoverTailnetServers() }
                    } label: {
                        Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("查找服务端", "Find Servers"))
                }
            }
        } footer: {
            Text(L(
                "本机服务端始终连接；填写远程地址（主机:端口 或 ws(s)://地址）即可同时连接多台服务端。",
                "The local server is always connected; enter a remote address (host:port or ws(s)://address) to connect multiple servers."
            ))
        }
        .task(id: state.tailnetStatus) {
            guard case .running = state.tailnetStatus, !state.hasDiscoveredTailnetServers else { return }
            await state.discoverTailnetServers()
        }
    }

    /// 本次探测到但尚未添加为远程服务器的 tailnet 设备
    private var unaddedDiscoveredServers: [TailnetPeer] {
        let added = Set(state.remoteProfiles.map { ServerIdentifier.normalize($0.address) })
        return state.discoveredTailnetServers.filter {
            !added.contains(ServerIdentifier.normalize($0.dnsName))
        }
    }

    private var addServerRow: some View {
        HStack(spacing: DS.Spacing.sm) {
            TextField(L("添加远程服务端", "Add Remote Server"), text: $newAddress, prompt: Text("mac-mini.tail.ts.net:7788"))
                .labelsHidden()
                .onSubmit(addServer)
            Button(L("添加", "Add"), action: addServer)
                .disabled(newAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var localRow: some View {
        let connection = state.localConnection
        return HStack(alignment: .center, spacing: DS.Spacing.md) {
            serverIconBox(state.serverIcon(for: ServerIdentifier.local))
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(state.serverTitle(for: ServerIdentifier.local))
                    .lineLimit(1)
                Text(ServerIdentifier.local)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: DS.Spacing.xs)
            statusLabel(connection)
        }
    }

    private func remoteRow(_ profile: ServerProfile) -> some View {
        let connection = state.pool.connection(for: profile.id)
        let peer = state.tailnetPeers.first {
            ServerIdentifier.normalize($0.dnsName) == ServerIdentifier.normalize(profile.address)
        }
        let selectedIcon = currentProfile(profile.id)?.icon ?? profile.icon
        return HStack(alignment: .center, spacing: DS.Spacing.md) {
            Button {
                editingIconServerId = profile.id
            } label: {
                serverIconBox(selectedIcon)
            }
            .buttonStyle(.plain)
            .help(L("更换服务端图标", "Change Server Icon"))
            .accessibilityLabel(L("更换服务端图标", "Change Server Icon"))
            .popover(isPresented: Binding(
                get: { editingIconServerId == profile.id },
                set: { if !$0 && editingIconServerId == profile.id { editingIconServerId = nil } }
            ), arrowEdge: .bottom) {
                iconPickerPopover(for: profile.id, selected: selectedIcon)
            }

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                TextField("", text: Binding(
                    get: { currentProfile(profile.id)?.displayName ?? state.serverTitle(for: profile.id) },
                    set: { name in
                        guard var updated = currentProfile(profile.id) else { return }
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let fallback = ServerIdentifier.displayName(for: updated.address)
                        updated.displayName = (trimmed.isEmpty || trimmed == fallback) ? nil : trimmed
                        state.updateRemoteServer(updated)
                    }
                ), prompt: Text(ServerIdentifier.displayName(for: profile.address)))
                .labelsHidden()
                .textFieldStyle(.plain)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .accessibilityLabel(L("名称", "Name"))
                Text(peer?.detail ?? profile.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(Self.detailMinimumScale)
                    .help(peer?.detail ?? profile.address)
            }

            Spacer(minLength: DS.Spacing.xs)

            HStack(spacing: DS.Spacing.sm) {
                Button {
                    state.removeRemoteServer(serverId: profile.id)
                } label: {
                    Image(systemName: "bolt.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L("断开", "Disconnect"))
                .accessibilityLabel(L("断开", "Disconnect"))
                if let connection {
                    statusLabel(connection)
                }
            }
        }
    }

    private func iconPickerPopover(for serverId: String, selected: ServerIcon) -> some View {
        let columns = Array(repeating: GridItem(.fixed(Self.iconOptionCellSize), spacing: DS.Spacing.xs), count: Self.iconPickerColumns)
        return LazyVGrid(columns: columns, spacing: DS.Spacing.xs) {
            ForEach(ServerIcon.allCases) { icon in
                let isSelected = icon == selected
                Button {
                    if var updated = currentProfile(serverId) {
                        updated.icon = icon
                        state.updateRemoteServer(updated)
                    }
                    editingIconServerId = nil
                } label: {
                    Image(systemName: icon.symbolName)
                        .font(.system(size: DS.FontSize.base, weight: .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .frame(width: Self.iconOptionCellSize, height: Self.iconOptionCellSize)
                        .background(
                            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : DS.Surface.avatarNeutralFill)
                        )
                }
                .buttonStyle(.plain)
                .help(icon.label)
                .accessibilityLabel(icon.label)
            }
        }
        .padding(DS.Spacing.sm)
    }

    private func discoveredRow(_ peer: TailnetPeer) -> some View {
        let icon = ServerIcon.defaultIcon(for: peer.os, address: peer.dnsName)
        return HStack(alignment: .center, spacing: DS.Spacing.md) {
            serverIconBox(icon)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(peer.dnsName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = peer.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(Self.detailMinimumScale)
                        .help(detail)
                }
            }
            Spacer(minLength: DS.Spacing.xs)
            Button(L("连接", "Connect")) {
                if state.addRemoteServer(address: peer.dnsName, icon: icon) {
                    errorMessage = nil
                } else {
                    errorMessage = state.validationError(forNewServer: peer.dnsName)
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
