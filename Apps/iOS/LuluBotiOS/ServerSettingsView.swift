import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务器设置：内置 Tailscale 登录后，手动查找 tailnet 上的服务端并勾选多台同时连接（第一次用只找到一台时自动选上）
struct ServerSettingsView: View {
    /// 设置入口与空态共用的 SF Symbol（镂空齿轮设置图标）
    static let symbolName = "gearshape"

    @Bindable var state: MobileState
    @Environment(\.dismiss) private var dismiss
    /// 正在编辑名称与图标的服务器地址（弹出编辑服务端半屏面板）
    @State private var editingServerAddress: String?

    /// 列表左侧服务器 Logo 徽章边长
    private static let logoBoxSize: CGFloat = 34
    /// 编辑服务端半屏面板高度
    private static let editorSheetHeight: CGFloat = 400
    /// 服务器行第二行描述保持单行时允许缩小到的最小比例（过长先缩小字号，不省略）
    private static let detailMinimumScale: CGFloat = 0.7

    private var tailnet: BuiltInTailnet { state.tailnet }
    private var isTailnetRunning: Bool {
        if case .running = tailnet.status { return true }
        return false
    }

    var body: some View {
        Form {
            BuiltInTailnetSection(tailnet: tailnet)
            servers
        }
        .navigationTitle(L("服务端", "Servers"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close) {
                    dismiss()
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { editingServerAddress != nil },
            set: { if !$0 { editingServerAddress = nil } }
        )) {
            if let address = editingServerAddress {
                ServerEditorSheet(
                    defaultName: ServerIdentifier.displayName(for: address),
                    initialName: state.hasCustomDisplayName(for: address) ? state.serverTitle(for: address) : "",
                    selectedIcon: state.icon(for: address),
                    onNameChange: { name in state.setDisplayName(name, for: address) },
                    onSelectIcon: { icon in state.setIcon(icon, for: address) }
                )
                .presentationDetents([.height(Self.editorSheetHeight)])
                .presentationDragIndicator(.visible)
            }
        }
    }

    /// 本次查找发现的地址
    private var discoveredAddresses: [String] {
        tailnet.servers.map(\.dnsName)
    }

    /// 已保存但本次未发现的离线服务器（保留在列表顶部）
    private var offlineSavedAddresses: [String] {
        state.addresses.filter { saved in
            !discoveredAddresses.contains { ServerIdentifier.normalize($0) == ServerIdentifier.normalize(saved) }
        }
    }

    /// 列表里的服务端地址：离线已保存的排最前，其后是本次探测到的（去重）
    private var rows: [String] {
        var result = offlineSavedAddresses
        for name in discoveredAddresses where !result.contains(where: { ServerIdentifier.normalize($0) == ServerIdentifier.normalize(name) }) {
            result.append(name)
        }
        return result
    }

    /// 服务端列表，轻点可切换勾选（加入 / 断开连接）；已选行右侧显示实时连接状态（查找由分组标题旁的刷新图标手动触发）
    @ViewBuilder
    private var servers: some View {
        Section {
            ForEach(rows, id: \.self) { dnsName in
                let isOfflineSaved = offlineSavedAddresses.contains(where: {
                    ServerIdentifier.normalize($0) == ServerIdentifier.normalize(dnsName)
                })
                serverRow(dnsName, isOfflineSaved: isOfflineSaved)
            }
            if rows.isEmpty {
                Text(tailnet.isDiscovering ? L("正在查找…", "Searching…") : L("未找到电脑", "No computers found"))
                    .foregroundStyle(.secondary)
            }
        } header: {
            // 同系统蓝牙设置：分组标题右侧，查找中显示转圈，否则是刷新图标
            HStack {
                Text(L("设备", "Devices"))
                Spacer()
                if tailnet.isDiscovering {
                    ProgressView().controlSize(.small)
                } else if isTailnetRunning {
                    // 与分组标题同为次要文字色，不用品牌色
                    Button { Task { await tailnet.discover() } } label: {
                        Image(systemName: "arrow.clockwise").foregroundStyle(Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("查找服务端", "Find Servers"))
                }
            }
        } footer: {
            Text(footerText)
        }
    }

    /// 一行一台：左侧为可点击编辑名称与图标的服务器 Logo，中间为展示名与地址/设备信息，右侧为连接状态；轻点行主体切换连接
    private func serverRow(_ dnsName: String, isOfflineSaved: Bool) -> some View {
        let isSelected = state.isSelected(dnsName)
        let session = isSelected ? state.connection(for: dnsName)?.session : nil
        let peer = tailnet.peers.first { ServerIdentifier.normalize($0.dnsName) == ServerIdentifier.normalize(dnsName) }
        let icon = state.icon(for: dnsName, os: peer?.os)
        let hasCustomName = state.hasCustomDisplayName(for: dnsName)
        return HStack(spacing: DS.Spacing.lg) {
            Button {
                editingServerAddress = dnsName
            } label: {
                Image(systemName: icon.symbolName)
                    .font(.system(size: DS.FontSize.base, weight: .medium))
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(width: Self.logoBoxSize, height: Self.logoBoxSize)
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                            .fill(Color.secondary.opacity(isSelected ? 0.15 : 0.08))
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("编辑服务端", "Edit Server"))

            Button {
                state.toggleAddress(dnsName)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hasCustomName ? state.serverTitle(for: dnsName) : dnsName)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        if let reason = session?.remoteRejection {
                            let refusal = L("被拒绝：\(reason)", "Refused: \(reason)")
                            Text(hasCustomName ? "\(dnsName) · \(refusal)" : refusal)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        } else if let detail = detailText(
                            for: dnsName,
                            hasCustomName: hasCustomName,
                            isOfflineSaved: isOfflineSaved,
                            peerDetail: peer?.detail,
                            session: session
                        ) {
                            Text(detail)
                                .font(.subheadline)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(Self.detailMinimumScale)
                        }
                    }
                    Spacer()
                    if let session { statusBadge(session) }
                }
                .contentShape(Rectangle())
                // 按钮里的 .primary 跟随品牌色，标题与第二行显式用系统文字色
                .foregroundStyle(Color.primary)
            }
            .buttonStyle(.plain)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if isOfflineSaved {
                Button(L("删除", "Delete"), role: .destructive) {
                    state.removeAddress(dnsName)
                }
            }
        }
    }

    /// 行副标题：自定义名时保留原地址方便多设备辨识，否则展示设备信息或未发现提示
    private func detailText(
        for dnsName: String,
        hasCustomName: Bool,
        isOfflineSaved: Bool,
        peerDetail: String?,
        session: EngineSession?
    ) -> String? {
        let offlineHint = (isOfflineSaved && tailnet.hasDiscovered && session?.remoteConnected != true)
            ? L("本次未发现", "Not found this time")
            : nil
        if hasCustomName {
            return [dnsName, peerDetail ?? offlineHint].compactMap { $0 }.joined(separator: " · ")
        }
        return peerDetail ?? offlineHint
    }

    /// 右侧连接状态：复用与首页大标题旁一致的连接状态徽标
    private func statusBadge(_ session: EngineSession) -> some View {
        ServerConnectionStatusBadge(status: ServerConnectionStatus(session: session))
    }

    private var footerText: String {
        if isTailnetRunning, !tailnet.servers.isEmpty, state.addresses.isEmpty {
            return L("轻点即可连接。", "Tap to connect.")
        }
        return L(
            "在电脑打开 \(L10n.appName) 并登录 Tailscale 后刷新。",
            "Open \(L10n.appName) on your computer, sign in to Tailscale, then refresh."
        )
    }
}

/// 编辑服务端半屏面板：上方名称输入框（支持一键清空还原默认名），下方 4 列图标网格，轻点图标即生效
private struct ServerEditorSheet: View {
    let defaultName: String
    let onNameChange: (String) -> Void
    let onSelectIcon: (ServerIcon) -> Void
    @State private var name: String
    @State private var selectedIcon: ServerIcon
    @Environment(\.dismiss) private var dismiss

    /// 网格列数
    private static let columnCount = 4
    /// 图标格子内图形尺寸
    private static let iconSize: CGFloat = 22
    /// 图标格子高度
    private static let tileHeight: CGFloat = 64

    init(
        defaultName: String,
        initialName: String,
        selectedIcon: ServerIcon,
        onNameChange: @escaping (String) -> Void,
        onSelectIcon: @escaping (ServerIcon) -> Void
    ) {
        self.defaultName = defaultName
        self.onNameChange = onNameChange
        self.onSelectIcon = onSelectIcon
        _name = State(initialValue: initialName)
        _selectedIcon = State(initialValue: selectedIcon)
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: DS.Spacing.md), count: Self.columnCount)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        Text(L("显示名称", "Display Name"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        HStack(spacing: DS.Spacing.sm) {
                            TextField("", text: $name, prompt: Text(defaultName))
                                .textFieldStyle(.roundedBorder)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .accessibilityLabel(L("显示名称", "Display Name"))
                            if !name.isEmpty {
                                Button {
                                    name = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color(.tertiaryLabel))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L("清空名称", "Clear Name"))
                            }
                        }
                        Text(L(
                            "留空或填回「\(defaultName)」将使用默认名称。",
                            "Leave empty or enter \"\(defaultName)\" to use the default name."
                        ))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                        Text(L("图标", "Icon"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
                            ForEach(ServerIcon.allCases) { icon in
                                let isSelected = icon == selectedIcon
                                Button {
                                    selectedIcon = icon
                                    onSelectIcon(icon)
                                } label: {
                                    VStack(spacing: DS.Spacing.xs) {
                                        Image(systemName: icon.symbolName)
                                            .font(.system(size: Self.iconSize, weight: .medium))
                                            .foregroundStyle(Color.primary)
                                        Text(icon.label)
                                            .font(.caption2)
                                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .frame(height: Self.tileHeight)
                                    .background(
                                        RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                            .fill(Color.secondary.opacity(isSelected ? 0.16 : 0.08))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                            .strokeBorder(isSelected ? Color.primary.opacity(0.35) : Color.clear, lineWidth: 1.5)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, DS.Spacing.xxl)
                .padding(.vertical, DS.Spacing.md)
            }
            .navigationTitle(L("编辑服务端", "Edit Server"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
            .onChange(of: name) { _, newName in
                onNameChange(newName)
            }
        }
    }
}
