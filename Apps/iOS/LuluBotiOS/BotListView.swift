import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 会话列表：Bot 与群聊按侧栏顺序（置顶在前）混排，显示运行状态与最近一条回复
struct BotListView: View {
    @Bindable var state: MobileState
    let session: EngineSession
    @State private var isShowingSettings = false
    @State private var isShowingNewGroup = false
    @State private var path = Self.debugInitialPath
    @State private var editMode = EditMode.inactive

    private static var avatarSize: CGFloat { DS.Avatar.xl }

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
                ForEach(targets) { target in
                    NavigationLink(value: target.id) {
                        switch target {
                        case .bot(let bot): row(bot)
                        case .group(let group): row(group)
                        }
                    }
                    // 同「信息」App：箭头跟在右上角时间后面，不单独占一列；列表顶部不画分隔线
                    .navigationLinkIndicatorVisibility(.hidden)
                    .listRowSeparator(.hidden, edges: target.id == targets.first?.id ? .top : [])
                    // 同「信息」App：右滑置顶，长按菜单也能置顶
                    .swipeActions(edge: .leading) {
                        pinButton(target).tint(.yellow)
                    }
                    .contextMenu { pinButton(target) }
                }
                // 编辑模式下拖动排序（置顶的仍排在前面，与 Mac 侧栏同一规则）
                .onMove { source, destination in
                    var order = targets.map(\.id)
                    order.move(fromOffsets: source, toOffset: destination)
                    if let request = mirror.arrangeRail(order, pinned: mirror.pinnedRailIds) { session.perform(request) }
                }
            }
            .listStyle(.plain)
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
            // 同「邮件」的同步状态：连接异常时写在标题下方，正常时不显示
            .navigationSubtitle(connectionSubtitle)
            .toolbarTitleDisplayMode(.inlineLarge)
            .navigationDestination(for: String.self) { id in
                if let models = state.conversationModels {
                    ChatView(session: session, models: models, conversationId: id)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section(L("新建 Bot", "New Bot")) {
                            ForEach(creatableAgents) { agent in
                                Button { create(agent: agent) } label: {
                                    Label {
                                        Text(agent.name)
                                    } icon: {
                                        // 菜单默认把图标染成单色，品牌图标保留原色
                                        Image(AgentBrandIcon.imageName(for: agent)).renderingMode(.original)
                                    }
                                }
                            }
                        }
                        if mirror.bots.count >= BotGroup.minMembers {
                            Button(L("新建群聊", "New Group"), systemImage: "person.2.fill") { isShowingNewGroup = true }
                        }
                    } label: {
                        Label(L("新建 Bot", "New Bot"), systemImage: "plus")
                    }
                    .disabled(session.remoteConnected != true || creatableAgents.isEmpty)
                }
                // 服务器与编辑收进同组的「…」菜单；编辑中换成「完成」
                ToolbarItem(placement: .topBarTrailing) {
                    if editMode.isEditing {
                        Button(L("完成", "Done"), systemImage: "checkmark", role: .confirm) { editMode = .inactive }
                    } else {
                        Menu {
                            Button(L("服务器", "Server"), systemImage: "server.rack") { isShowingSettings = true }
                            Button(L("编辑", "Edit"), systemImage: "arrow.up.arrow.down") { editMode = .active }
                                .disabled(targets.isEmpty)
                        } label: {
                            Label(L("更多", "More"), systemImage: "ellipsis")
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .sheet(isPresented: $isShowingSettings) {
                NavigationStack {
                    ServerSettingsView(state: state)
                }
            }
            .sheet(isPresented: $isShowingNewGroup) {
                NavigationStack {
                    NewGroupForm(bots: mirror.bots) { draft in
                        isShowingNewGroup = false
                        Task {
                            if let group = await session.createGroup(draft) { path.append(group.id) }
                        }
                    }
                }
            }
        }
    }

    private func pinButton(_ target: ChatTarget) -> some View {
        let pinned = mirror.isPinned(target.id)
        return Button(pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"), systemImage: pinned ? "pin.slash" : "pin") {
            if let request = mirror.togglePin(target.id) { session.perform(request) }
        }
    }

    private func create(agent: ExternalAgent) {
        Task {
            if let bot = await session.createBot(.createBot(agent: agent)) { path.append(bot.id) }
        }
    }

    private var connectionSubtitle: String {
        if let reason = session.remoteRejection { return L("无法连接：\(reason)", "Can't connect: \(reason)") }
        switch session.remoteConnected {
        case true: return ""
        case false: return L("连接已断开，正在重连…", "Disconnected, reconnecting…")
        case nil: return L("正在连接…", "Connecting…")
        }
    }

    private func row(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        return ConversationRow(
            title: bot.name,
            subtitle: subtitle(for: bot, status: status),
            date: lastActivity(of: bot.id)
        ) {
            BotAvatar(bot: bot, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize, isLead: bot.isLead)
                }
        }
    }

    private func row(_ group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        let busy = mirror.busyMembers(of: group)
        return ConversationRow(
            title: group.name,
            subtitle: groupSubtitle(group, members: members, busy: busy.map(\.bot)),
            date: lastActivity(of: group.id)
        ) {
            GroupAvatar(members: members, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: busy.isEmpty ? .idle : .working, avatarSize: Self.avatarSize)
                }
        }
    }

    /// 会话最近一次动静：最后一条消息的回复时间，没有回复时取发出时间
    private func lastActivity(of conversationId: String) -> Date? {
        mirror.tasks(for: conversationId).last.map { $0.reply?.createdAt ?? $0.createdAt }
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

/// 会话列表的一行（同「信息」App）：头像、名称与右上角时间，下方一行预览
private struct ConversationRow<Avatar: View>: View {
    let title: String
    let subtitle: String
    let date: Date?
    @ViewBuilder let avatar: Avatar

    var body: some View {
        HStack(spacing: DS.Spacing.xl) {
            avatar
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.xs) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: DS.Spacing.md)
                    if let date {
                        Text(ChatTimeFormat.listStamp(date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, DS.Spacing.xxs)
    }
}

/// 新建群聊（同「信息」App 新建群组的选人表单）：群名与成员勾选，状态与 Mac 共用 `GroupDraft`
private struct NewGroupForm: View {
    let bots: [Bot]
    let onCreate: (GroupDraft) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = GroupDraft()

    var body: some View {
        Form {
            Section {
                TextField(draft.namePlaceholder(bots: bots), text: $draft.name)
            }
            Section {
                ForEach(bots) { bot in
                    Button {
                        draft.toggle(bot.id)
                    } label: {
                        HStack {
                            Label {
                                Text(bot.name).foregroundStyle(.primary)
                            } icon: {
                                BotAvatar(bot: bot, size: DS.Avatar.lg)
                            }
                            Spacer()
                            if draft.isSelected(bot.id) {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .disabled(!draft.canToggle(bot.id))
                }
            } header: {
                Text(L("成员", "Members"))
            } footer: {
                Text(L("选 \(BotGroup.minMembers)–\(BotGroup.maxMembers) 个", "Choose \(BotGroup.minMembers)–\(BotGroup.maxMembers)"))
            }
        }
        .navigationTitle(L("新建群聊", "New Group"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L("取消", "Cancel"), role: .cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(L("创建", "Create"), role: .confirm) { onCreate(draft) }
                    .disabled(!draft.isValid)
            }
        }
    }
}
