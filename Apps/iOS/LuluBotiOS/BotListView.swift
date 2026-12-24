import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 会话列表：Bot 与群聊跨服务器扁平混排，按最近更新时间倒序展示，显示运行状态与最近一条回复；
/// 多台服务器时列表保持不分组，在顶栏「+」创建菜单中按服务器分组
struct BotListView: View {
    @Bindable var state: MobileState
    let onSelectConversation: (ConversationRef) -> Void
    let onOpenConversationFromRoot: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenSettings: () -> Void
    @State private var newGroupRequest: NewGroupRequest?
    @State private var didOpenDebugInitialBot = false
    @State private var searchText = ""
    @State private var messageSearch = BotListSearchModel()
    /// 顶栏服务器筛选：nil 表示全部
    @State private var selectedServerId: String?

    private static var avatarSize: CGFloat { BotListRowMetrics.avatarSize }
    private static var rowInsets: EdgeInsets { BotListRowMetrics.rowInsets }

    private var connections: [ServerConnection<ConversationModels>] { state.connections }
    private var isMultiServer: Bool { connections.count >= 2 }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部
    private var activeServerFilterId: String? {
        guard let selectedServerId, connections.contains(where: { $0.id == selectedServerId }) else { return nil }
        return selectedServerId
    }

    /// 筛选后的连接：未筛选时为全部服务器
    private var filteredConnections: [ServerConnection<ConversationModels>] {
        guard let serverId = activeServerFilterId else { return connections }
        return connections.filter { $0.id == serverId }
    }

    /// 扁平会话行（绑定所属服务器连接与会话目标）
    private struct ListEntry: Identifiable {
        let id: String
        let ref: ConversationRef
        let connection: ServerConnection<ConversationModels>
        let target: ChatTarget
    }

    private var entries: [ListEntry] {
        // 置顶优先 + 按最近更新时间倒序跨服混排（与 Mac 共用连接池内的统一排序实现），再按服务器筛选
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.sortedConversations().filter { visibleIds.contains($0.connection.id) }.map { item in
            ListEntry(id: item.ref.compositeKey, ref: item.ref, connection: item.connection, target: item.target)
        }
    }

    /// 新建群聊请求（绑定到发起创建的服务器连接）
    private struct NewGroupRequest: Identifiable {
        let id: String
        let session: EngineSession
        let bots: [Bot]
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_BOT 指定启动后直接打开的 Bot（截图验收用）
    private static var debugInitialBotId: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_BOT"]
        #else
        nil
        #endif
    }

    var body: some View {
        let allEntries = entries
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearchActive = !trimmedQuery.isEmpty
        let resultGroups = messageSearch.resultsQuery == trimmedQuery ? messageSearch.groups : []
        let isAwaitingResults = isSearchActive
            && (messageSearch.isSearching || messageSearch.resultsQuery != trimmedQuery)
        List {
            if !isSearchActive {
                ForEach(allEntries) { entry in
                    entryButton(entry, isFirst: entry.id == allEntries.first?.id)
                }
            } else {
                ForEach(resultGroups) { group in
                    Section {
                        ForEach(group.hits) { hit in
                            Button {
                                onLocateMessage(group.ref, hit.jumpTarget)
                            } label: {
                                MessageSearchHitRow(hit: hit, conversationName: group.name, query: trimmedQuery)
                            }
                            .buttonStyle(.plain)
                            .tint(.primary)
                        }
                    } header: {
                        searchSectionHeader(group: group)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if allEntries.isEmpty {
                listOverlay(isEmpty: true)
            } else if isSearchActive, resultGroups.isEmpty {
                if isAwaitingResults {
                    ProgressView()
                } else {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
        }
        .task(id: searchTaskKey(query: trimmedQuery)) {
            await messageSearch.update(query: searchText, connections: filteredConnections)
        }
        .onChange(of: connections.map(\.id), initial: true) { _, ids in
            if let selectedServerId, !ids.contains(selectedServerId) {
                self.selectedServerId = nil
            }
        }
        .background(
            BotListToolbarBridge(
                serverIcon: homeServerIcon,
                status: toolbarStatus,
                showsCreate: true,
                canCreate: canCreate,
                showsFilter: isMultiServer,
                isFilterActive: activeServerFilterId != nil,
                onOpenSettings: onOpenSettings,
                createMenu: toolbarCreateMenu,
                filterMenu: toolbarFilterMenu,
                query: $searchText
            )
            .allowsHitTesting(false)
        )
        // 调试构建：拿到快照后直接打开指定 Bot
        .onChange(of: state.snapshotLoadedServerIds, initial: true) { _, _ in
            openDebugInitialBotIfNeeded()
        }
        .sheet(item: $newGroupRequest) { request in
            NavigationStack {
                NewGroupForm(bots: request.bots) { draft in
                    newGroupRequest = nil
                    Task {
                        if let group = await request.session.createGroup(draft) {
                            onSelectConversation(ConversationRef(serverId: request.id, conversationId: group.id))
                        }
                    }
                }
            }
        }
    }

    private func entryButton(_ entry: ListEntry, isFirst: Bool) -> some View {
        let session = entry.connection.session
        let mirror = session.mirror
        return Button {
            onSelectConversation(entry.ref)
        } label: {
            switch entry.target {
            case .bot(let bot): row(bot, mirror: mirror)
            case .group(let group): row(group, mirror: mirror)
            }
        }
        .tint(.primary)
        .environment(\.remoteFiles, session.remoteFiles)
        .listRowInsets(Self.rowInsets)
        // 列表顶部不画分隔线
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        // 同「信息」App：右滑置顶（纯文字抽屉按钮，品牌焦糖色置顶、柔和中性灰取消置顶），长按菜单也能置顶与标已读/未读
        .swipeActions(edge: .leading) {
            pinButton(entry.target, session: session, showsIcon: false)
                .tint(mirror.isPinned(entry.target.id) ? Color.secondary : BrandTheme.accent)
        }
        .nativeContextActions {
            let target = entry.target
            let pinned = mirror.isPinned(target.id)
            var elements: [MenuElement] = [
                .action(
                    title: pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"),
                    icon: .systemImage(pinned ? "pin.slash" : "pin")
                ) {
                    if let request = mirror.togglePin(target.id) { session.perform(request) }
                }
            ]
            if mirror.unreadCount(for: target.id) > 0 {
                elements.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                    session.markRead(conversationId: target.id)
                })
            } else if !mirror.tasks(for: target.id).isEmpty {
                elements.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                    session.markUnread(conversationId: target.id)
                })
            }
            return MenuModel(elements: elements)
        }
    }

    @ViewBuilder
    private func pinButton(_ target: ChatTarget, session: EngineSession, showsIcon: Bool = true) -> some View {
        let pinned = session.mirror.isPinned(target.id)
        let title = pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin")
        if showsIcon {
            Button(title, systemImage: pinned ? "pin.slash" : "pin") {
                if let request = session.mirror.togglePin(target.id) { session.perform(request) }
            }
        } else {
            Button(title) {
                if let request = session.mirror.togglePin(target.id) { session.perform(request) }
            }
        }
    }

    /// 搜索结果分组标题：左侧头像与会话名、右侧命中数量
    private func searchSectionHeader(group: MessageSearchGroup) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            searchAvatar(group.avatar)
            Text(group.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: DS.Spacing.xs)
            Text(L("匹配 \(group.totalHits) 条", "\(group.totalHits) matches"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .environment(\.remoteFiles, group.remoteFiles)
        .textCase(nil)
    }

    /// 搜索结果分组头像：单聊显示 Bot 头像、群聊显示成员拼图头像
    @ViewBuilder
    private func searchAvatar(_ avatar: MessageSearchAvatar) -> some View {
        switch avatar {
        case .bot(let bot):
            BotAvatar(bot: bot, size: DS.Avatar.sm, emojiScale: BotListRowMetrics.searchAvatarEmojiScale)
        case .group(let members):
            GroupAvatar(members: members, size: DS.Avatar.sm)
        case .none:
            EmptyView()
        }
    }

    /// 搜索任务标识：查询词、服务器筛选或连接变化时重新发起搜索
    private func searchTaskKey(query: String) -> String {
        "\(query)|\(activeServerFilterId ?? "all")|\(filteredConnections.map(\.id).joined(separator: ","))"
    }

    /// 列表空状态占位
    @ViewBuilder
    private func listOverlay(isEmpty: Bool) -> some View {
        if isEmpty {
            if activeServerFilterId != nil {
                ContentUnavailableView(
                    L("暂无会话", "No Conversations"),
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text(L("切换筛选查看其他服务器", "Switch filter to view other servers"))
                )
            } else if !connections.isEmpty && connections.allSatisfy({ $0.session.mirror.hasLoadedSnapshot }) {
                ContentUnavailableView(
                    L("还没有 Bot", "No Bots Yet"),
                    systemImage: "person.crop.circle.badge.plus",
                    description: Text(L("点右上角 + 新建一个 Bot", "Tap + at the top to create a Bot"))
                )
            } else if let connection = connections.first {
                connectionPlaceholder(for: connection)
            }
        }
    }

    private func create(agent: ExternalAgent, connection: ServerConnection<ConversationModels>) {
        Task {
            if let bot = await connection.session.createBot(.createBot(agent: agent)) {
                onSelectConversation(ConversationRef(serverId: connection.id, conversationId: bot.id))
            }
        }
    }

    /// 顶栏筛选菜单：「全部」加每台服务器（当前选中项带勾选态）
    private func toolbarFilterMenu() -> MenuModel {
        let selected = activeServerFilterId
        var elements: [MenuElement] = [
            .action(title: L("全部", "All"), icon: .systemImage("square.grid.2x2"), isChecked: selected == nil) {
                selectedServerId = nil
            }
        ]
        for connection in connections {
            elements.append(.action(
                title: connection.displayName,
                icon: .systemImage(state.icon(for: connection.address).symbolName),
                isChecked: selected == connection.id
            ) {
                selectedServerId = connection.id
            })
        }
        return MenuModel(elements: elements)
    }

    /// 顶栏「+」创建菜单：单服直接列 Agent 与新建群聊；多服按服务器分组展示
    private func toolbarCreateMenu() -> MenuModel {
        if !isMultiServer, let connection = connections.first {
            return createMenuModel(for: connection)
        }
        var groups: [MenuElement] = []
        for connection in connections {
            let mirror = connection.session.mirror
            guard connection.session.remoteConnected == true, !mirror.creatableAgents.isEmpty else { continue }
            var items: [MenuElement] = mirror.creatableAgents.map { agent in
                .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                    create(agent: agent, connection: connection)
                }
            }
            if mirror.bots.count >= BotGroup.minMembers {
                items.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) {
                    newGroupRequest = NewGroupRequest(id: connection.id, session: connection.session, bots: mirror.bots)
                })
            }
            groups.append(.group(title: connection.displayName, items))
        }
        return MenuModel(elements: groups)
    }

    /// 新建菜单：各可用 Agent（品牌图标保留原色）；Bot 足够多时提供新建群聊
    private func createMenuModel(for connection: ServerConnection<ConversationModels>) -> MenuModel {
        let mirror = connection.session.mirror
        var elements: [MenuElement] = [
            .group(title: L("新建 Bot", "New Bot"), mirror.creatableAgents.map { agent in
                .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                    create(agent: agent, connection: connection)
                }
            })
        ]
        if mirror.bots.count >= BotGroup.minMembers {
            elements.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) {
                newGroupRequest = NewGroupRequest(id: connection.id, session: connection.session, bots: mirror.bots)
            })
        }
        return MenuModel(elements: elements)
    }

    /// 还没拿到首份快照时的居中空状态：连接中、断开重连或被拒绝，异常时给出去服务器设置的入口
    @ViewBuilder
    private func connectionPlaceholder(for connection: ServerConnection<ConversationModels>) -> some View {
        let session = connection.session
        if let reason = session.remoteRejection {
            ContentUnavailableView {
                Label(L("无法连接", "Can't Connect"), systemImage: ServerConnectionStatus.warningSymbol)
            } description: {
                Text(reason)
            } actions: {
                Button(L("设置", "Settings")) { onOpenSettings() }
            }
        } else if session.remoteConnected == false {
            ContentUnavailableView {
                Label(L("连接已断开", "Disconnected"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(L("正在重新连接 \(connection.address)", "Reconnecting to \(connection.address)"))
            } actions: {
                Button(L("设置", "Settings")) { onOpenSettings() }
            }
        } else {
            ContentUnavailableView {
                Text(L("正在连接", "Connecting"))
            } description: {
                Text(connection.address)
            }
        }
    }

    /// 首页连接状态按钮展示的服务器图标：单服沿用该服务器图标，多服使用通用服务器图标
    private var homeServerIcon: ServerIcon {
        if connections.count == 1, let connection = connections.first {
            return state.icon(for: connection.address)
        }
        return .server
    }

    /// 顶部栏连接状态：单服沿用单连接状态，多服按汇总状态展示
    private var toolbarStatus: ServerConnectionStatus {
        if connections.count == 1, let connection = connections.first {
            return ServerConnectionStatus(session: connection.session)
        }
        return ServerConnectionStatus(sessions: connections.map(\.session))
    }

    private var canCreate: Bool {
        connections.contains { $0.session.remoteConnected == true && !$0.session.mirror.creatableAgents.isEmpty }
    }

    private func openDebugInitialBotIfNeeded() {
        guard !didOpenDebugInitialBot, let id = Self.debugInitialBotId else { return }
        for connection in connections {
            let mirror = connection.session.mirror
            guard mirror.hasLoadedSnapshot, mirror.target(for: id) != nil else { continue }
            didOpenDebugInitialBot = true
            onOpenConversationFromRoot(ConversationRef(serverId: connection.id, conversationId: id))
            return
        }
    }

    private func row(_ bot: Bot, mirror: EngineMirror) -> some View {
        let status = mirror.status(of: bot)
        let agent = mirror.agent(for: bot)
        let modelSummary = mirror.modelSummary(for: bot)
        return ConversationRow(
            title: bot.name,
            subtitle: subtitle(for: bot, status: status, mirror: mirror),
            date: mirror.lastActivity(for: bot.id),
            isPinned: bot.isPinned,
            unreadCount: mirror.unreadCount(for: bot.id)
        ) {
            BotAvatar(bot: bot, size: Self.avatarSize, status: status.state)
        } titleAccessory: {
            if let agent {
                AgentBrandIcon(agent: agent, size: BotListRowMetrics.agentIconSize)
                    .accessibilityLabel(agent.name)
            }
            if let modelSummary {
                BotModelTag(summary: modelSummary)
            }
            BotScheduleBadge(
                enabledCount: mirror.enabledScheduleCount(for: bot),
                alertLevel: mirror.scheduleAlertLevel(for: bot)
            )
        }
    }

    private func row(_ group: BotGroup, mirror: EngineMirror) -> some View {
        let members = mirror.members(of: group)
        let busy = mirror.busyMembers(of: group)
        return ConversationRow(
            title: group.name,
            subtitle: groupSubtitle(group, members: members, busy: busy.map(\.bot), mirror: mirror),
            date: mirror.lastActivity(for: group.id),
            isPinned: group.isPinned,
            unreadCount: mirror.unreadCount(for: group.id)
        ) {
            GroupAvatar(members: members, size: Self.avatarSize, isBusy: !busy.isEmpty)
        } titleAccessory: {
            EmptyView()
        }
    }

    /// 会话最近一次动静：最后一条消息的回复时间，没有回复时取发出时间
    private func lastActivity(of conversationId: String, mirror: EngineMirror) -> Date? {
        mirror.tasks(for: conversationId).last.map { $0.reply?.createdAt ?? $0.createdAt }
    }

    /// 有成员在回应时显示谁在回应，否则显示最近一条发言（带发言人）
    private func groupSubtitle(_ group: BotGroup, members: [Bot], busy: [Bot], mirror: EngineMirror) -> String {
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

    /// 工作中（仍有待回复任务）或等待处理时显示状态说明，否则显示最近一条回复
    private func subtitle(for bot: Bot, status: BotRuntimeStatus, mirror: EngineMirror) -> String {
        if status.state == .blocked {
            return status.message ?? status.state.title
        }
        if status.state == .working && mirror.earliestPendingByBot[bot.id] != nil {
            return status.thinkingLabel(agentName: mirror.agent(for: bot)?.name)
        }
        let latest = mirror.tasks(for: bot.id).last
        guard let text = latest?.reply?.text ?? latest?.postReplies.last?.text else {
            if let latest, latest.isSubagentWake {
                return SubagentWakePresentation.parse(latest.userFacingPrompt).inlinePreview
            }
            return latest?.userFacingPrompt ?? bot.summary ?? ""
        }
        return MarkdownDocument.plainPreview(text)
    }
}

/// iOS 首页会话列表行排版尺寸（对齐 Apple「信息」列表舒展比例）
private enum BotListRowMetrics {
    /// 首页会话列表头像直径（对齐 Apple「信息」列表大圆头像比例）
    static let avatarSize: CGFloat = 48
    /// 列表行上下内边距（配合标题与两行摘要，使总行高落在约 84pt 的舒展区间）
    static let rowVerticalInset: CGFloat = 11
    /// 列表行左右外边距（标准 iOS 列表边距）
    static let rowHorizontalInset: CGFloat = 16
    /// 列表行内边距
    static let rowInsets = EdgeInsets(
        top: rowVerticalInset,
        leading: rowHorizontalInset,
        bottom: rowVerticalInset,
        trailing: rowHorizontalInset
    )
    /// 摘要预览固定行数（对齐 Apple「信息」列表的 2 行等高节奏）
    static let previewLineLimit = 2
    /// 头像与右侧正文之间的水平间距（分隔线起端随之对齐到 16 + 48 + 12 = 76pt 正文左缘）
    static let avatarTextSpacing: CGFloat = 12
    /// 标题行与摘要行之间的垂直间距
    static let titleSubtitleSpacing: CGFloat = 4
    /// 摘要两行文本之间的行距
    static let subtitleLineSpacing: CGFloat = 2
    /// 左侧标题/摘要与右侧元信息之间的水平间距
    static let trailingMetaSpacing: CGFloat = 8
    /// 标题名称与右侧附带图标/定时任务标签之间的水平间距
    static let titleAccessorySpacing: CGFloat = DS.Spacing.sm
    /// 标题行右侧元信息（置顶图钉、时间）之间的紧凑间距
    static let headerMetaSpacing: CGFloat = 4
    /// 标题右侧 Agent 品牌图标尺寸（略小于标题字高，与定时任务胶囊协调）
    static let agentIconSize: CGFloat = DS.FontSize.sm
    /// 搜索结果分组小头像里 emoji 字号占直径的比例（比列表大头像更收敛，避免 emoji 显得撑满圆圈）
    static let searchAvatarEmojiScale: CGFloat = 0.44
}

/// 会话列表的一行（对齐 Apple「信息」App 节奏）：头像、标题行（含名称、附带图标与右侧置顶/时间），下方固定两行摘要与右侧未读胶囊
private struct ConversationRow<Avatar: View, TitleAccessory: View>: View {
    let title: String
    let subtitle: String
    let date: Date?
    let isPinned: Bool
    let unreadCount: Int
    @ViewBuilder let avatar: Avatar
    @ViewBuilder let titleAccessory: TitleAccessory

    var body: some View {
        HStack(alignment: .center, spacing: BotListRowMetrics.avatarTextSpacing) {
            avatar
            VStack(alignment: .leading, spacing: BotListRowMetrics.titleSubtitleSpacing) {
                HStack(alignment: .center, spacing: BotListRowMetrics.trailingMetaSpacing) {
                    HStack(alignment: .center, spacing: BotListRowMetrics.titleAccessorySpacing) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        titleAccessory
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if isPinned || date != nil {
                        HStack(spacing: BotListRowMetrics.headerMetaSpacing) {
                            if isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .accessibilityLabel(L("已置顶", "Pinned"))
                            }
                            if let date {
                                Text(ChatTimeFormat.listStamp(date))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: BotListRowMetrics.trailingMetaSpacing) {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineSpacing(BotListRowMetrics.subtitleLineSpacing)
                        .lineLimit(BotListRowMetrics.previewLineLimit, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if unreadCount > 0 {
                        UnreadCountBadge(count: unreadCount)
                    }
                }
            }
            // 分隔线两端分别对齐右侧正文左缘与右缘，避免起端侵入头像下方、尾端短于时间戳
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        }
    }
}

/// 新建群聊（同「信息」App 新建群组的选人表单）：群名与成员勾选，状态与 Mac 共用 `GroupDraft`
private struct NewGroupForm: View {
    let bots: [Bot]
    let onCreate: (GroupDraft) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = GroupDraft()

    /// 禁用态成员头像不透明度
    private static let disabledAvatarOpacity: Double = 0.45

    var body: some View {
        Form {
            Section {
                TextField(draft.namePlaceholder(bots: bots), text: $draft.name)
            }
            Section {
                ForEach(bots) { bot in
                    let disabledReason = GroupDraft.disabledReason(for: bot)
                    let isDisabled = !draft.canToggle(bot)
                    Button {
                        draft.toggle(bot)
                    } label: {
                        HStack(spacing: DS.Spacing.md) {
                            BotAvatar(bot: bot, size: DS.Avatar.lg)
                                .opacity(isDisabled ? Self.disabledAvatarOpacity : 1)
                            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                                Text(bot.name)
                                    .foregroundStyle(disabledReason == nil ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                if let disabledReason {
                                    Text(disabledReason)
                                        .font(.caption)
                                        .foregroundStyle(Color(.tertiaryLabel))
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if disabledReason != nil {
                                Image(systemName: "lock.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(Color(.tertiaryLabel))
                            } else if draft.isSelected(bot.id) {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(BrandTheme.accent)
                            }
                        }
                    }
                    .tint(.primary)
                    .disabled(isDisabled)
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