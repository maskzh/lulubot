import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 列表：按侧栏顺序（置顶在前）排列，显示运行状态与最近一条回复
struct BotListView: View {
    @Bindable var state: MobileState
    let session: EngineSession
    @State private var isShowingSettings = false
    @State private var path = Self.debugInitialPath

    /// 列表头像直径
    private static let avatarSize: CGFloat = 44

    private var mirror: EngineMirror { session.mirror }

    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_BOT 指定启动后直接打开的 Bot（截图验收用）
    private static var debugInitialPath: [String] {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_BOT"].map { [$0] } ?? []
        #else
        []
        #endif
    }

    private var bots: [Bot] {
        let byId = Dictionary(mirror.bots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return mirror.railIds.compactMap { byId[$0] }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if session.remoteConnected != true {
                    connectionRow
                }
                ForEach(bots) { bot in
                    NavigationLink(value: bot.id) {
                        row(bot)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if mirror.hasLoadedSnapshot, bots.isEmpty {
                    ContentUnavailableView(
                        L("还没有 Bot", "No Bots Yet"),
                        systemImage: "person.crop.circle.badge.plus",
                        description: Text(L("在电脑上的鹿鹿里创建 Bot 后会出现在这里", "Bots created in LuluBot on your computer appear here"))
                    )
                }
            }
            .navigationTitle(L10n.appName)
            .navigationDestination(for: String.self) { botId in
                ChatView(state: state, session: session, botId: botId)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isShowingSettings = true
                    } label: {
                        Label(L("服务器", "Server"), systemImage: "server.rack")
                    }
                }
            }
            .sheet(isPresented: $isShowingSettings) {
                NavigationStack {
                    ServerSettingsView(state: state)
                }
            }
        }
    }

    private var connectionRow: some View {
        HStack(spacing: DS.Spacing.lg) {
            if session.remoteRejection == nil {
                ProgressView()
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(connectionTitle)
                Text(state.address)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var connectionTitle: String {
        if let reason = session.remoteRejection { return L("被拒绝：\(reason)", "Refused: \(reason)") }
        return session.remoteConnected == false
            ? L("连接已断开，正在重连", "Disconnected, reconnecting")
            : L("正在连接", "Connecting")
    }

    private func row(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        return HStack(spacing: DS.Spacing.xl) {
            BotAvatarView(bot: bot, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize, isLead: bot.isLead)
                }
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(bot.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle(for: bot, status: status))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, DS.Spacing.xs)
    }

    /// 工作中 / 等待处理时显示状态说明，否则显示最近一条回复
    private func subtitle(for bot: Bot, status: BotRuntimeStatus) -> String {
        if status.state == .working || status.state == .blocked {
            return status.message ?? status.state.title
        }
        let latest = mirror.tasks(for: bot.id).last
        guard let text = latest?.reply?.text ?? latest?.postReplies.last?.text else {
            return latest?.userFacingPrompt ?? bot.summary ?? ""
        }
        return MarkdownDocument.plainPreview(text)
    }
}
