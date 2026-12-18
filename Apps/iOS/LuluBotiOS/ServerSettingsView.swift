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
    /// 作为独立 Tab 展示时隐藏右上角关闭按钮，仅弹框模式显示
    var showsCloseButton: Bool = true
    @Environment(\.dismiss) private var dismiss
    /// 正在更换图标的服务器地址（弹出图标选择半屏面板）
    @State private var editingIconAddress: String?

    /// 列表左侧服务器 Logo 徽章边长
    private static let logoBoxSize: CGFloat = 34
    /// 图标选择半屏面板高度
    private static let iconPickerSheetHeight: CGFloat = 280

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
        .navigationTitle(L("设置", "Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) {
                        dismiss()
                    }
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { editingIconAddress != nil },
            set: { if !$0 { editingIconAddress = nil } }
        )) {
            if let address = editingIconAddress {
                ServerIconPickerSheet(
                    title: ServerIdentifier.displayName(for: address),
                    selected: state.icon(for: address)
                ) { icon in
                    state.setIcon(icon, for: address)
                    editingIconAddress = nil
                }
                .presentationDetents([.height(Self.iconPickerSheetHeight)])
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
                Text(L("服务端", "Server"))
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

    /// 一行一台：左侧为可点击更换的服务器 Logo，中间为地址与设备信息，右侧为小圆点 + 连接状态；轻点行主体切换连接
    private func serverRow(_ dnsName: String, isOfflineSaved: Bool) -> some View {
        let isSelected = state.isSelected(dnsName)
        let session = isSelected ? state.connection(for: dnsName)?.session : nil
        let peer = tailnet.peers.first { ServerIdentifier.normalize($0.dnsName) == ServerIdentifier.normalize(dnsName) }
        let icon = state.icon(for: dnsName, os: peer?.os)
        return HStack(spacing: DS.Spacing.lg) {
            Button {
                editingIconAddress = dnsName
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
            .accessibilityLabel(L("更换服务器图标", "Change Server Icon"))

            Button {
                state.toggleAddress(dnsName)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dnsName)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        if let reason = session?.remoteRejection {
                            Text(L("被拒绝：\(reason)", "Refused: \(reason)"))
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        } else if let detail = peer?.detail {
                            Text(detail)
                                .font(.subheadline)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        } else if isOfflineSaved, tailnet.hasDiscovered, session?.remoteConnected != true {
                            Text(L("本次未发现", "Not found this time"))
                                .font(.subheadline)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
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

    /// 右侧连接状态：小圆点 + 文字（与左侧勾选框明确区分语义）
    @ViewBuilder
    private func statusBadge(_ session: EngineSession) -> some View {
        let status = ServerConnectionStatus(session: session)
        HStack(spacing: DS.Spacing.xs) {
            switch status {
            case .connected:
                Circle()
                    .fill(Color.green)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("已连接", "Connected"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .connecting:
                ProgressView()
                    .controlSize(.mini)
                Text(L("连接中", "Connecting"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .disconnected:
                Circle()
                    .fill(Color.orange)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("已断开", "Disconnected"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .rejected:
                Circle()
                    .fill(Color.red)
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                Text(L("被拒绝", "Refused"))
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .fixedSize()
    }

    private var footerText: String {
        if isTailnetRunning, !tailnet.servers.isEmpty, state.addresses.isEmpty {
            return L("轻点即可连接。", "Tap to connect.")
        }
        return L(
            "在电脑上打开 \(L10n.appName) 并登录 Tailscale，然后轻点刷新。",
            "Open \(L10n.appName) on your computer and sign in to Tailscale, then tap Refresh."
        )
    }
}

/// 服务器图标选择半屏面板：4 列网格展示 Mac 设备与服务器图标，轻点即生效
private struct ServerIconPickerSheet: View {
    let title: String
    let selected: ServerIcon
    let onSelect: (ServerIcon) -> Void
    @Environment(\.dismiss) private var dismiss

    /// 网格列数
    private static let columnCount = 4
    /// 图标格子内图形尺寸
    private static let iconSize: CGFloat = 22
    /// 图标格子高度
    private static let tileHeight: CGFloat = 64

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: DS.Spacing.md), count: Self.columnCount)
    }

    var body: some View {
        NavigationStack {
            LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
                ForEach(ServerIcon.allCases) { icon in
                    let isSelected = icon == selected
                    Button {
                        onSelect(icon)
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
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.top, DS.Spacing.md)
            .navigationTitle(L("选择图标 · \(title)", "Choose Icon · \(title)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
    }
}
