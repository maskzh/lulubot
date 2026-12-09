import LuluBotClient
import LuluBotCore
import LuluBotKit
import SwiftUI

/// 服务器设置：内置 Tailscale 登录后，手动查找 tailnet 上的服务端并点选一台连接（第一次用只找到一台时自动选上）
struct ServerSettingsView: View {
    /// 设置入口与空态共用的 SF Symbol
    static let symbolName = "gearshape"

    @Bindable var state: MobileState
    @Environment(\.dismiss) private var dismiss

    private var tailnet: BuiltInTailnet { state.tailnet }
    private var isTailnetRunning: Bool {
        if case .running = tailnet.status { return true }
        return false
    }
    /// 当前地址是否是列表里的某一台
    private var hasSelection: Bool {
        tailnet.servers.contains { $0.dnsName == state.address }
    }

    var body: some View {
        Form {
            BuiltInTailnetSection(tailnet: tailnet)
            servers
        }
        .navigationTitle(L("设置", "Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close) {
                    dismiss()
                }
            }
        }
    }

    /// 列表里的服务端地址：探测到的，加上当前连着但这次没探测到的那台（排最前）
    private var rows: [String] {
        let found = tailnet.servers.map(\.dnsName)
        guard !state.address.isEmpty, !hasSelection else { return found }
        return [state.address] + found
    }

    /// 服务端列表，点选即连接；当前那台显示连接状态（查找由分组标题旁的刷新图标手动触发）
    @ViewBuilder
    private var servers: some View {
        Section {
            ForEach(rows, id: \.self) { dnsName in
                serverRow(dnsName)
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

    /// 一行一台：标题为完整 tailnet 地址，第二行为系统 · 地址 · 连接路径（被拒绝时改写原因）；当前那台右侧用实心图标同时表示选中与连接状态
    private func serverRow(_ dnsName: String) -> some View {
        let session = state.address == dnsName ? state.session : nil
        return Button { state.updateAddress(dnsName) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(dnsName)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    if let reason = session?.remoteRejection {
                        Text(L("被拒绝：\(reason)", "Refused: \(reason)"))
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    } else if let detail = tailnet.peers.first(where: { $0.dnsName == dnsName })?.detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if let session { statusIcon(session) }
            }
            // 按钮里的 .primary 跟随品牌色，标题与第二行显式用系统文字色
            .foregroundStyle(Color.primary)
        }
    }

    /// 已连接为绿色实心勾，连接中为转圈，断开重连为橙色、被拒绝为红色实心感叹号
    @ViewBuilder
    private func statusIcon(_ session: EngineSession) -> some View {
        if session.remoteRejection != nil {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                .accessibilityLabel(L("被拒绝", "Refused"))
        } else {
            switch session.remoteConnected {
            case true?:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityLabel(L("已连接", "Connected"))
            case false?:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    .accessibilityLabel(L("连接已断开，正在重连", "Disconnected, reconnecting"))
            case nil:
                ProgressView()
                    .accessibilityLabel(L("正在连接", "Connecting"))
            }
        }
    }

    private var footerText: String {
        if isTailnetRunning, !tailnet.servers.isEmpty, state.address.isEmpty {
            return L("轻点即可连接。", "Tap to connect.")
        }
        return L(
            "在电脑上打开 \(L10n.appName) 并登录 Tailscale，然后轻点刷新。",
            "Open \(L10n.appName) on your computer and sign in to Tailscale, then tap Refresh."
        )
    }
}
