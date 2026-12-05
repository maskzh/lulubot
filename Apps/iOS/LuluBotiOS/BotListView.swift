import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 会话列表：Bot 与群聊按侧栏顺序（置顶在前）混排，显示运行状态与最近一条回复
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

    /// 新建 Bot 可选的 Agent：手机无法探测 server 上装了哪些，优先列出已有 Bot 在用的（一定可用），还没有 Bot 时列出全部
    private var creatableAgents: [ExternalAgent] {
        let usedIds = Set(mirror.bots.map(\.agentId))
        let used = mirror.agents.filter { usedIds.contains($0.id) }
        return used.isEmpty ? mirror.agents : used
    }

    private var targets: [ChatTarget] {
        mirror.railIds.compactMap(mirror.target(for:))
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if session.remoteConnected != true {
                    connectionRow
                }
                ForEach(targets) { target in
                    NavigationLink(value: target.id) {
                        switch target {
                        case .bot(let bot): row(bot)
                        case .group(let group): row(group)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if mirror.hasLoadedSnapshot, targets.isEmpty {
                    ContentUnavailableView(
                        L("还没有 Bot", "No Bots Yet"),
                        systemImage: "person.crop.circle.badge.plus",
                        description: Text(L("点右上角 + 新建一个 Bot", "Tap + to create a Bot"))
                    )
                }
            }
            .navigationTitle(L10n.appName)
            .toolbarTitleDisplayMode(.inlineLarge)
            .navigationDestination(for: String.self) { id in
                ChatView(state: state, session: session, conversationId: id)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section(L("新建 Bot", "New Bot")) {
                            ForEach(creatableAgents) { agent in
                                Button(agent.name) { create(agent: agent) }
                            }
                        }
                    } label: {
                        Label(L("新建 Bot", "New Bot"), systemImage: "plus")
                    }
                    .disabled(session.remoteConnected != true || creatableAgents.isEmpty)
                }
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

    private func create(agent: ExternalAgent) {
        Task {
            if let bot = await state.createBot(agent: agent) { path.append(bot.id) }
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
            BotAvatar(bot: bot, size: Self.avatarSize)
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

    private func row(_ group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        let busy = mirror.busyMembers(of: group)
        return HStack(spacing: DS.Spacing.xl) {
            GroupAvatar(members: members, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: busy.isEmpty ? .idle : .working, avatarSize: Self.avatarSize)
                }
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(group.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(groupSubtitle(group, members: members, busy: busy.map(\.bot)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, DS.Spacing.xs)
    }

    /// 有成员在回应时显示谁在回应，否则显示最近一条发言（带发言人）
    private func groupSubtitle(_ group: BotGroup, members: [Bot], busy: [Bot]) -> String {
        if !busy.isEmpty {
            return L("\(busy.map(\.name).joined(separator: "、")) 正在回应", "\(busy.map(\.name).joined(separator: ", ")) responding")
        }
        guard let latest = mirror.tasks(for: group.id).last else {
            return members.map(\.name).joined(separator: "、")
        }
        if let text = latest.reply?.text, latest.isGroupMemberTask {
            return "\(latest.botName)：" + MarkdownDocument.plainPreview(text)
        }
        return latest.userFacingPrompt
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
